import EyrieCore
import Foundation

/// Why the lid mode is off although the user wanted it on.
enum LidAwakeIssue: Error, Equatable, Sendable {
    case notAuthorized
    case commandFailed
    /// Sleep was already disabled by someone else; Eyrie never claims that.
    case alreadyDisabledElsewhere
    /// Another copy of Eyrie holds the setting.
    case busy
    case batteryLow(percent: Int)
    case powerUnreadable
    case overheating
    case clearedElsewhere
    case guardLost
    /// Normal sleep could not be confirmed restored.
    case restoreFailed

    var tone: StatusTone { self == .restoreFailed ? .critical : .caution }

    var message: String {
        switch self {
        case .notAuthorized: "Needs one-time permission. Click to set it up."
        case .commandFailed: "macOS didn't accept the change. Lid sleep still works normally."
        case .alreadyDisabledElsewhere: "Sleep is already disabled outside Eyrie, so Eyrie leaves it alone."
        case .busy: "Another copy of Eyrie is controlling lid sleep."
        case .batteryLow(let percent): "Turned off because the battery is at \(percent)%."
        case .powerUnreadable: "Turned off because the battery level can't be read."
        case .overheating: "Turned off because your Mac is getting too hot."
        case .clearedElsewhere: "Turned off because sleep was enabled again outside Eyrie."
        case .guardLost: "Turned off because Eyrie's sleep guard stopped."
        case .restoreFailed: "Couldn't restore normal sleep. Run: sudo pmset -a disablesleep 0"
        }
    }
}

/// Keeps the Mac awake with the lid closed while it is `wanted`, and gives
/// that up by itself when battery, heat or the guard process say so.
@MainActor
@Observable
final class LidAwakeController {
    /// True only after the kernel reported the setting as active.
    private(set) var isOn = false
    private(set) var issue: LidAwakeIssue?
    /// Nil until first checked.
    private(set) var isAuthorized: Bool?
    private(set) var isChangingPermission = false
    /// Lid closed with no external display, while the mode is on.
    private(set) var isRunningLidClosed = false

    @ObservationIgnored var batteryThreshold: Int {
        didSet {
            // The warning is stale once the new threshold allows that level.
            if case .batteryLow(let percent) = issue, percent >= batteryThreshold { issue = nil }
        }
    }
    /// The mode gave up; the owner flips its switch off.
    @ObservationIgnored var onGiveUp: (() -> Void)?
    @ObservationIgnored var onLidChange: (() -> Void)?

    @ObservationIgnored private let environment: LidAwakeEnvironment
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var needsReconcile = false
    @ObservationIgnored private var isShutDown = false
    @ObservationIgnored private var lease: (any LidSleepLease)?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var ticksUntilDisplayRetry = 0

    static let tickInterval: Duration = .seconds(3)
    private static let displayRetryTicks = 10

    init(
        environment: LidAwakeEnvironment,
        batteryThreshold: Int,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.environment = environment
        self.batteryThreshold = batteryThreshold
        self.sleep = sleep
    }

    var isSupported: Bool { environment.backend != nil && environment.read().isLidClosed != nil }

    // MARK: Wanted state

    /// Repairs a setting left behind by a crash or power loss. Runs even when
    /// the module is disabled.
    func reconcileAtLaunch() {
        needsReconcile = true
        startWorker()
    }

    func setWanted(_ newValue: Bool) {
        guard wanted != newValue, !isShutDown else { return }
        wanted = newValue
        startWorker()
    }

    func clearIssue() {
        // A failed restore stays visible until a later restore succeeds.
        if issue != .restoreFailed { issue = nil }
    }

    /// Waits for all pending changes to finish.
    func settle() async {
        while let worker { await worker.value }
    }

    /// Called while the app terminates. Blocks briefly on purpose: the guard
    /// is a separate process, so nothing here waits on the main actor, and it
    /// finishes the job on its own if the timeout passes.
    func shutdown() {
        isShutDown = true
        wanted = false
        guard let lease else { return }
        self.lease = nil
        stopMonitoring()
        _ = lease.releaseBlocking(
            sleepOnRelease: environment.read().shouldSleepWhenLidCloses,
            timeout: 3
        )
    }

    /// One worker at a time, so changes apply in order however fast the
    /// switches flip.
    private func startWorker() {
        guard worker == nil, let backend = environment.backend else { return }
        worker = Task {
            while !isShutDown {
                if needsReconcile {
                    needsReconcile = false
                    if await !backend.reconcile() { issue = .restoreFailed }
                } else if wanted, lease == nil {
                    await acquire(from: backend)
                } else if !wanted, let lease {
                    await release(lease)
                } else {
                    break
                }
            }
            worker = nil
        }
    }

    private func acquire(from backend: any LidSleepBackend) async {
        let readings = environment.read()
        if let reason = reasonToStop(readings) {
            giveUp(reason)
            return
        }
        switch await backend.acquire(sleepOnRelease: readings.shouldSleepWhenLidCloses) {
        case .success(let newLease):
            guard !isShutDown else {
                _ = newLease.releaseBlocking(sleepOnRelease: false, timeout: 3)
                return
            }
            lease = newLease
            isAuthorized = true
            issue = nil
            startMonitoring()
            tick()
        case .failure(let reason):
            if reason == .notAuthorized { isAuthorized = false }
            giveUp(reason)
        }
    }

    private func release(_ lease: any LidSleepLease) async {
        self.lease = nil
        stopMonitoring()
        let restored = await lease.release(sleepOnRelease: environment.read().shouldSleepWhenLidCloses)
        // A guard that died or let go early can't confirm; the kernel can.
        if !restored, environment.read().isSleepDisabled != false { issue = .restoreFailed }
    }

    private func giveUp(_ reason: LidAwakeIssue) {
        issue = reason
        wanted = false
        onGiveUp?()
    }

    // MARK: Monitoring

    private func startMonitoring() {
        // App Nap would delay the beats and the battery checks behind them.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Watching battery and temperature while the lid may be closed"
        )
        ticksUntilDisplayRetry = 0
        monitor = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(Self.tickInterval) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    private func stopMonitoring() {
        monitor?.cancel()
        monitor = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        isOn = false
        setRunningLidClosed(false)
    }

    /// One check. The beat comes from here, after the safety checks, so the
    /// guard also notices when the checks themselves stop running.
    func tick() {
        guard let lease, wanted else { return }
        let readings = environment.read()

        if let reason = leaseProblem(lease, readings) ?? reasonToStop(readings) {
            isOn = false
            giveUp(reason)
            // Not awaited: a permission prompt must never delay the release.
            let notify = environment.notify
            Task { await notify("Lid sleep is back on", reason.message) }
            startWorker()
            return
        }

        lease.beat(sleepOnRelease: readings.shouldSleepWhenLidCloses)
        isOn = true
        setRunningLidClosed(readings.isLidClosed == true && !readings.hasExternalDisplay)
        keepBuiltInDisplayOff(readings)
    }

    private func leaseProblem(_ lease: any LidSleepLease, _ readings: LidReadings) -> LidAwakeIssue? {
        if !lease.isAlive { return .guardLost }
        if readings.isSleepDisabled != true { return .clearedElsewhere }
        return nil
    }

    private func reasonToStop(_ readings: LidReadings) -> LidAwakeIssue? {
        if readings.thermalState == .serious || readings.thermalState == .critical { return .overheating }
        switch readings.power {
        case .adapter: return nil
        case .battery(let percent): return percent < batteryThreshold ? .batteryLow(percent: percent) : nil
        case nil: return .powerUnreadable
        }
    }

    private func setRunningLidClosed(_ newValue: Bool) {
        guard isRunningLidClosed != newValue else { return }
        isRunningLidClosed = newValue
        ticksUntilDisplayRetry = 0
        onLidChange?()
    }

    /// `displaysleepnow` is one-shot, and a notification can light the panel
    /// again, so this repeats while the panel reports itself awake.
    private func keepBuiltInDisplayOff(_ readings: LidReadings) {
        guard isRunningLidClosed, readings.isBuiltInDisplayAwake else { return }
        if ticksUntilDisplayRetry > 0 {
            ticksUntilDisplayRetry -= 1
            return
        }
        ticksUntilDisplayRetry = Self.displayRetryTicks
        let sleepDisplays = environment.sleepDisplays
        Task { await sleepDisplays() }
    }

    // MARK: Permission

    func refreshAuthorization() async {
        guard let backend = environment.backend else { return }
        isAuthorized = await backend.isAuthorized()
    }

    /// For a switch flipped outside a session, when nothing is acquired yet.
    func requireAuthorization() async {
        await refreshAuthorization()
        if isAuthorized == false { giveUp(.notAuthorized) }
    }

    func installPermission() async -> LidPermissionResult {
        await changePermission { await $0.installPermission() }
    }

    func removePermission() async -> LidPermissionResult {
        // The guard needs the rule to restore normal sleep, so let it finish.
        setWanted(false)
        onGiveUp?()
        await settle()
        return await changePermission { await $0.removePermission() }
    }

    private func changePermission(
        _ change: (any LidSleepBackend) async -> LidPermissionResult
    ) async -> LidPermissionResult {
        guard let backend = environment.backend, !isChangingPermission else { return .failed }
        isChangingPermission = true
        defer { isChangingPermission = false }
        let result = await change(backend)
        await refreshAuthorization()
        if isAuthorized == true, issue == .notAuthorized { issue = nil }
        return result
    }
}
