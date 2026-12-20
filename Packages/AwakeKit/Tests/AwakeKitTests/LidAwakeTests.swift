import Foundation
import Synchronization
import Testing
import EyrieCore
@testable import AwakeKit

/// Stands in for the privileged side and the machine's sensors. Nothing here
/// can reach the real `SleepDisabled`.
@MainActor
private final class FakeMac {
    var readings = LidReadings(power: .adapter, isLidClosed: false, isSleepDisabled: false)
    let backend = FakeBackend()
    let displaySleeps = Mutex(0)
    let notifications = Mutex<[String]>([])
    let clock = ManualSleep()

    var environment: LidAwakeEnvironment {
        LidAwakeEnvironment(
            backend: backend,
            read: { [self] in
                var current = readings
                current.isSleepDisabled = backend.state.withLock { $0.flag }
                return current
            },
            sleepDisplays: { [self] in displaySleeps.withLock { $0 += 1 } },
            notify: { [self] _, body in notifications.withLock { $0.append(body) } }
        )
    }

    func makeModule(defaults: UserDefaults? = nil) -> AwakeModule {
        let module = AwakeModule(
            defaults: defaults ?? Self.makeDefaults(),
            trustCheck: { true },
            lidEnvironment: environment,
            sleep: { [clock] in try await clock.sleep($0) }
        )
        module.setModuleEnabled(true)
        return module
    }

    static func makeDefaults() -> UserDefaults {
        let name = "AwakeKitLidTests"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    var flag: Bool { backend.state.withLock { $0.flag } }
}

private final class FakeBackend: LidSleepBackend {
    struct State {
        var flag = false
        var authorized = true
        var failure: LidAwakeIssue?
        var releaseWorks = true
        var reconcileWorks = true
        var guardAlive = true
        var acquires = 0
        var reconciles = 0
        var beats = 0
        var sleepOnRelease: Bool?
        var releasedBlocking = false
    }

    let state = Mutex(State())

    func isAuthorized() async -> Bool { state.withLock { $0.authorized } }

    func reconcile() async -> Bool {
        state.withLock { $0.reconciles += 1; return $0.reconcileWorks }
    }

    func acquire(sleepOnRelease: Bool) async -> Result<any LidSleepLease, LidAwakeIssue> {
        state.withLock { state in
            state.acquires += 1
            if !state.authorized { return .failure(.notAuthorized) }
            if let failure = state.failure { return .failure(failure) }
            state.flag = true
            return .success(FakeLease(backend: self))
        }
    }

    func installPermission() async -> LidPermissionResult {
        state.withLock { $0.authorized = true }
        return .done
    }

    func removePermission() async -> LidPermissionResult {
        state.withLock { $0.authorized = false }
        return .done
    }
}

private struct FakeLease: LidSleepLease {
    let backend: FakeBackend

    var isAlive: Bool { backend.state.withLock { $0.guardAlive } }

    func beat(sleepOnRelease: Bool) { backend.state.withLock { $0.beats += 1 } }

    func release(sleepOnRelease: Bool) async -> Bool {
        releaseBlocking(sleepOnRelease: sleepOnRelease, timeout: 0)
    }

    func releaseBlocking(sleepOnRelease: Bool, timeout: TimeInterval) -> Bool {
        backend.state.withLock {
            $0.sleepOnRelease = sleepOnRelease
            $0.releasedBlocking = timeout > 0
            if $0.releaseWorks { $0.flag = false }
            return $0.releaseWorks
        }
    }
}

/// A clock that stands still until a test fires it.
private final class ManualSleep: Sendable {
    private struct State {
        var next = 0
        var waiting: [Int: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    }
    private let state = Mutex(State())

    func sleep(_ duration: Duration) async throws {
        let id = state.withLock { $0.next += 1; return $0.next }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.waiting[id] = (duration, continuation) }
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func cancel(_ id: Int) {
        state.withLock { $0.waiting.removeValue(forKey: id) }?.1.resume(throwing: CancellationError())
    }

    /// Ends every sleep at least this long.
    func fire(atLeast minimum: Duration) {
        let due = state.withLock { state in
            let due = state.waiting.filter { $0.value.0 >= minimum }
            due.keys.forEach { state.waiting.removeValue(forKey: $0) }
            return due
        }
        due.values.forEach { $0.1.resume() }
    }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// Serialized: sessions share the process-wide assertion service.
@MainActor
@Suite(.serialized)
struct LidAwakeModuleTests {
    private let mac = FakeMac()

    private func makeRunningModule() async -> AwakeModule {
        let module = mac.makeModule()
        module.start()
        module.stayAwakeWithLidClosed = true
        await module.lid.settle()
        return module
    }

    private func expectOff(_ module: AwakeModule, issue: LidAwakeIssue?) async {
        await module.lid.settle()
        #expect(!mac.flag)
        #expect(!module.lid.isOn)
        #expect(module.lid.issue == issue)
        if issue != nil { #expect(!module.stayAwakeWithLidClosed) }
    }

    // MARK: 1 — separate, session-only switch

    @Test func switchIsOffByDefaultAndNotPersisted() async {
        let defaults = FakeMac.makeDefaults()
        let module = mac.makeModule(defaults: defaults)
        #expect(!module.stayAwakeWithLidClosed)
        module.stayAwakeWithLidClosed = true
        module.shutdown()
        #expect(!mac.makeModule(defaults: defaults).stayAwakeWithLidClosed)
    }

    @Test func switchOnlyWorksDuringASession() async {
        let module = mac.makeModule()
        defer { module.stop() }
        module.stayAwakeWithLidClosed = true
        await module.lid.settle()
        #expect(!mac.flag)

        module.start()
        await module.lid.settle()
        #expect(mac.flag)
        #expect(module.lid.isOn)
    }

    // MARK: 2 — back to normal sleep

    @Test func turningTheSwitchOffRestoresSleep() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        #expect(module.lid.isOn)
        module.stayAwakeWithLidClosed = false
        await expectOff(module, issue: nil)
        #expect(module.isSessionActive)
    }

    @Test func endingTheSessionRestoresSleep() async {
        let module = await makeRunningModule()
        module.stop()
        await expectOff(module, issue: nil)
    }

    @Test func timerExpiryRestoresSleep() async {
        let module = mac.makeModule()
        module.selectedPreset = .minutes15
        module.start()
        module.stayAwakeWithLidClosed = true
        await module.lid.settle()
        #expect(mac.flag)

        #expect(await eventually {
            mac.clock.fire(atLeast: .seconds(60))
            return !module.isSessionActive
        })
        await expectOff(module, issue: nil)
    }

    @Test func disablingTheModuleRestoresSleep() async {
        let module = await makeRunningModule()
        module.setModuleEnabled(false)
        await expectOff(module, issue: nil)
    }

    @Test func quittingRestoresSleepBeforeShutdownReturns() async {
        let module = await makeRunningModule()
        module.shutdown()
        #expect(!mac.flag, "must not depend on a task that runs after termination")
        #expect(mac.backend.state.withLock { $0.releasedBlocking })
    }

    @Test func rapidTogglingEndsInTheLastState() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        for value in [false, true, false, true, false] { module.stayAwakeWithLidClosed = value }
        await expectOff(module, issue: nil)
    }

    // MARK: 3 — battery

    @Test func lowBatteryTurnsTheModeOffAndNotifies() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        mac.readings.power = .battery(percent: 20)
        module.lid.tick()
        #expect(module.lid.isOn, "the threshold itself is still allowed")

        mac.readings.power = .battery(percent: 19)
        module.lid.tick()
        await expectOff(module, issue: .batteryLow(percent: 19))
        #expect(await eventually { mac.notifications.withLock { $0.count } == 1 })
    }

    @Test func batteryLevelIsIgnoredOnAdapterPower() async {
        mac.readings.power = .adapter
        let module = await makeRunningModule()
        defer { module.stop() }
        module.lid.tick()
        #expect(module.lid.isOn)
    }

    @Test func thresholdIsAdjustableAndPersists() async {
        let defaults = FakeMac.makeDefaults()
        let module = mac.makeModule(defaults: defaults)
        defer { module.stop() }
        #expect(module.lidBatteryThreshold == 20)
        mac.readings.power = .battery(percent: 45)
        module.start()
        module.stayAwakeWithLidClosed = true
        await module.lid.settle()
        #expect(module.lid.isOn)

        module.lidBatteryThreshold = 50
        module.lid.tick()
        await expectOff(module, issue: .batteryLow(percent: 45))
        #expect(mac.makeModule(defaults: defaults).lidBatteryThreshold == 50)
    }

    @Test func loweringTheThresholdClearsTheBatteryWarning() async {
        mac.readings.power = .battery(percent: 63)
        let module = mac.makeModule()
        defer { module.stop() }
        module.lidBatteryThreshold = 65
        module.start()
        module.stayAwakeWithLidClosed = true
        await expectOff(module, issue: .batteryLow(percent: 63))

        module.lidBatteryThreshold = 70
        #expect(module.lid.issue == .batteryLow(percent: 63), "still too low")
        module.lidBatteryThreshold = 20
        #expect(module.lid.issue == nil)
        #expect(!module.stayAwakeWithLidClosed, "only the warning goes; the switch stays off")
    }

    @Test func unreadablePowerTurnsTheModeOff() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        mac.readings.power = nil
        module.lid.tick()
        await expectOff(module, issue: .powerUnreadable)
    }

    @Test func lowBatteryRefusesToTurnOn() async {
        mac.readings.power = .battery(percent: 5)
        let module = await makeRunningModule()
        defer { module.stop() }
        await expectOff(module, issue: .batteryLow(percent: 5))
        #expect(mac.backend.state.withLock { $0.acquires } == 0)
    }

    @Test func monitorLoopNoticesLowBatteryByItself() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        mac.readings.power = .battery(percent: 3)
        #expect(await eventually {
            mac.clock.fire(atLeast: .seconds(1))
            return module.lid.issue == .batteryLow(percent: 3)
        })
    }

    // MARK: 4 — heat

    @Test(arguments: [ProcessInfo.ThermalState.serious, .critical])
    func heatTurnsTheModeOff(state: ProcessInfo.ThermalState) async {
        let module = await makeRunningModule()
        defer { module.stop() }
        mac.readings.thermalState = .fair
        module.lid.tick()
        #expect(module.lid.isOn)

        mac.readings.thermalState = state
        module.lid.tick()
        await expectOff(module, issue: .overheating)
    }

    // MARK: 5 and 6 — leftovers and other people's settings

    @Test func launchRepairsLeftoversEvenWhenDisabled() async {
        let module = AwakeModule(
            defaults: FakeMac.makeDefaults(), trustCheck: { true }, lidEnvironment: mac.environment
        )
        module.setModuleEnabled(false)
        await module.lid.settle()
        module.setModuleEnabled(true)
        await module.lid.settle()
        #expect(mac.backend.state.withLock { $0.reconciles } == 1)
    }

    @Test func failedRepairIsReportedAsCritical() async {
        mac.backend.state.withLock { $0.reconcileWorks = false }
        let module = mac.makeModule()
        await module.lid.settle()
        #expect(module.lid.issue == .restoreFailed)
        #expect(module.lid.issue?.tone == .critical)
    }

    @Test func aSettingMadeElsewhereIsNotClaimed() async {
        mac.backend.state.withLock { $0.failure = .alreadyDisabledElsewhere; $0.flag = true }
        let module = await makeRunningModule()
        module.stop()
        await module.lid.settle()
        #expect(mac.flag, "Eyrie must not clear what it didn't set")
        #expect(module.lid.issue == .alreadyDisabledElsewhere)
    }

    @Test func clearingTheSettingElsewhereIsRespected() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        mac.backend.state.withLock { $0.flag = false }
        module.lid.tick()
        await expectOff(module, issue: .clearedElsewhere)
        #expect(mac.backend.state.withLock { $0.acquires } == 1, "must not be set again")
    }

    // MARK: 7 — display

    @Test func closedLidLetsTheDisplaySleepAndPausesNudges() async {
        let module = await makeRunningModule()
        defer { module.setModuleEnabled(false) }
        module.allowDisplaySleep = false
        module.simulateActivity = true
        #expect(module.assertionMode == .preventDisplaySleep)

        mac.readings.isLidClosed = true
        mac.readings.isBuiltInDisplayAwake = true
        module.lid.tick()
        #expect(module.assertionMode == .allowDisplaySleep)
        #expect(!module.isSimulatingActivity)
        #expect(await eventually { mac.displaySleeps.withLock { $0 } == 1 })

        mac.readings.isLidClosed = false
        module.lid.tick()
        #expect(module.assertionMode == .preventDisplaySleep)
        #expect(module.isSimulatingActivity)
        #expect(!module.allowDisplaySleep, "the user's setting itself never changes")
    }

    @Test func externalDisplayIsLeftAlone() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        mac.readings.isLidClosed = true
        mac.readings.hasExternalDisplay = true
        mac.readings.isBuiltInDisplayAwake = true
        module.lid.tick()
        #expect(module.assertionMode == .preventDisplaySleep)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(mac.displaySleeps.withLock { $0 } == 0)
    }

    @Test func closedLidSleepsAfterReleaseUnlessDocked() {
        var readings = LidReadings(power: .adapter, isLidClosed: true)
        #expect(readings.shouldSleepWhenLidCloses)
        readings.hasExternalDisplay = true
        #expect(!readings.shouldSleepWhenLidCloses)
        readings.power = .battery(percent: 50)
        #expect(readings.shouldSleepWhenLidCloses)
    }

    // MARK: 8 — never claim what isn't true

    @Test func missingPermissionIsReported() async {
        mac.backend.state.withLock { $0.authorized = false }
        let module = await makeRunningModule()
        defer { module.stop() }
        await expectOff(module, issue: .notAuthorized)
        #expect(module.lid.issue?.tone == .caution)
    }

    @Test func missingPermissionIsReportedWithoutASession() async {
        mac.backend.state.withLock { $0.authorized = false }
        let module = mac.makeModule()
        module.stayAwakeWithLidClosed = true
        #expect(await eventually { module.lid.issue == .notAuthorized })
        #expect(!module.stayAwakeWithLidClosed)
    }

    @Test func failedCommandIsReported() async {
        mac.backend.state.withLock { $0.failure = .commandFailed }
        let module = await makeRunningModule()
        defer { module.stop() }
        await expectOff(module, issue: .commandFailed)
    }

    @Test func failedRestoreIsReported() async {
        let module = await makeRunningModule()
        mac.backend.state.withLock { $0.releaseWorks = false }
        module.stop()
        await module.lid.settle()
        #expect(module.lid.issue == .restoreFailed)
    }

    @Test func lostGuardIsReported() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        mac.backend.state.withLock { $0.guardAlive = false }
        module.lid.tick()
        await expectOff(module, issue: .guardLost)
    }

    @Test func removingThePermissionRestoresSleepFirst() async {
        let module = await makeRunningModule()
        defer { module.stop() }
        #expect(await module.lid.removePermission() == .done)
        #expect(!mac.flag)
        #expect(module.lid.isAuthorized == false)
    }

    @Test func defaultEnvironmentIsInert() async {
        let module = AwakeModule(defaults: FakeMac.makeDefaults(), trustCheck: { true })
        #expect(!module.lid.isSupported)
    }
}

/// Runs the real guard script and the real process handling against
/// file-backed stand-ins for sudo, pmset and ioreg.
struct LidSleepGuardTests {
    private let directory: URL
    private let backend: SudoLidSleepBackend

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "eyrie-guard-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "No".write(to: directory.appending(path: "flag"), atomically: true, encoding: .utf8)
        backend = SudoLidSleepBackend(
            directory: directory,
            systemCommands: """
            d='\(directory.path)'
            set_flag() {
              echo "set $1" >> "$d/log"
              [ -e "$d/deny" ] && return 1
              if [ "$1" = 1 ]; then printf Yes > "$d/flag"; else printf No > "$d/flag"; fi
            }
            flag() { /bin/cat "$d/flag"; }
            # Reads through a command substitution, like the real one.
            lid_closed() { [ "$(/bin/cat "$d/lid" 2>/dev/null)" = Yes ]; }
            sleep_now() {
              echo sleep >> "$d/log"
              # With "drop" present the first request is accepted but ignored.
              if [ -e "$d/drop" ]; then /bin/rm "$d/drop"; else echo x >> "$d/slept"; fi
            }
            last_sleep() { /bin/cat "$d/slept" 2>/dev/null; }
            note() { :; }
            """,
            lease: 2,
            lockWait: 1
        )
    }

    private func touch(_ name: String) { FileManager.default.createFile(atPath: directory.appending(path: name).path, contents: nil) }
    private func closeLid() throws {
        try "Yes".write(to: directory.appending(path: "lid"), atomically: true, encoding: .utf8)
    }
    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appending(path: name).path) }
    private func text(_ name: String) -> String {
        (try? String(contentsOf: directory.appending(path: name), encoding: .utf8)) ?? ""
    }
    private func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    private func waitFor(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func holdsAndReleases() async throws {
        defer { cleanUp() }
        let lease = try await backend.acquire(sleepOnRelease: false).get()
        #expect(text("flag") == "Yes")
        #expect(exists("lid-sleep.owned"))
        #expect(lease.isAlive)
        #expect(await lease.release(sleepOnRelease: false))
        #expect(text("flag") == "No")
        #expect(!exists("lid-sleep.owned"))
        #expect(!text("log").contains("sleep"))
    }

    @Test func blockingReleaseFinishesBeforeItReturns() async throws {
        defer { cleanUp() }
        let lease = try await backend.acquire(sleepOnRelease: false).get()
        #expect(lease.releaseBlocking(sleepOnRelease: false, timeout: 3))
        #expect(text("flag") == "No")
    }

    @Test func closedLidSleepsOnlyAfterTheFlagCleared() async throws {
        defer { cleanUp() }
        try closeLid()
        let lease = try await backend.acquire(sleepOnRelease: true).get()
        #expect(await lease.release(sleepOnRelease: true))
        #expect(await waitFor(seconds: 5) { text("log").hasSuffix("sleep\n") })
        #expect(text("log") == "set 1\nset 0\nsleep\n")
    }

    /// `pmset sleepnow` only queues a request, which the kernel may still drop.
    @Test func droppedSleepRequestIsRepeated() async throws {
        defer { cleanUp() }
        try closeLid()
        touch("drop")
        let lease = try await backend.acquire(sleepOnRelease: true).get()
        #expect(await lease.release(sleepOnRelease: true))
        #expect(await waitFor(seconds: 10) { exists("slept") })
        #expect(text("log") == "set 1\nset 0\nsleep\nsleep\n")
    }

    @Test func openingTheLidStopsSleepRequests() async throws {
        defer { cleanUp() }
        try closeLid()
        touch("drop")
        let lease = try await backend.acquire(sleepOnRelease: true).get()
        #expect(await lease.release(sleepOnRelease: true))
        #expect(await waitFor(seconds: 3) { text("log").hasSuffix("sleep\n") })
        try FileManager.default.removeItem(at: directory.appending(path: "lid"))
        try await Task.sleep(for: .seconds(6))
        #expect(text("log") == "set 1\nset 0\nsleep\n")
    }

    /// A killed Eyrie closes both pipes. The broken *output* pipe matters: bash
    /// keeps a line it couldn't write and leaks it into the next `$(…)`, which
    /// once made the guard misread a closed lid and leave the Mac awake.
    @Test func deathOfTheAppRestoresSleep() async throws {
        defer { cleanUp() }
        try closeLid()
        let input = Pipe()
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        process.arguments = backend.guardArguments(mode: "hold", lockWait: 1)
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try output.fileHandleForWriting.close()
        try input.fileHandleForWriting.write(contentsOf: Data("beat 1\n".utf8))
        #expect(await waitFor(seconds: 5) { text("flag") == "Yes" })
        try output.fileHandleForReading.close()
        try input.fileHandleForWriting.close()
        #expect(await waitFor(seconds: 5) { text("flag") == "No" && text("log").contains("sleep") })
        #expect(await waitFor(seconds: 5) { !process.isRunning })
        #expect(!exists("lid-sleep.owned"))
    }

    /// A hung Eyrie keeps the pipe open but stops sending beats.
    @Test func silenceRestoresSleep() async throws {
        defer { cleanUp() }
        let lease = try await backend.acquire(sleepOnRelease: false).get()
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(500))
            lease.beat(sleepOnRelease: false)
        }
        #expect(text("flag") == "Yes", "beats must extend the lease")
        #expect(await waitFor(seconds: 10) { text("flag") == "No" && !lease.isAlive })
        lease.beat(sleepOnRelease: false) // writing to a dead guard must not kill us
        #expect(await lease.release(sleepOnRelease: false), "the guard already restored it")
    }

    @Test func foreignSettingIsNeitherClaimedNorCleared() async throws {
        defer { cleanUp() }
        try "Yes".write(to: directory.appending(path: "flag"), atomically: true, encoding: .utf8)
        guard case .failure(let issue) = await backend.acquire(sleepOnRelease: false) else {
            Issue.record("must not acquire"); return
        }
        #expect(issue == .alreadyDisabledElsewhere)
        #expect(await backend.reconcile())
        #expect(text("flag") == "Yes")
        #expect(text("log").isEmpty)
        #expect(!exists("lid-sleep.owned"))
    }

    @Test func refusedCommandFailsWithoutLeavingAMarker() async {
        defer { cleanUp() }
        touch("deny")
        guard case .failure(let issue) = await backend.acquire(sleepOnRelease: false) else {
            Issue.record("must not acquire"); return
        }
        #expect(issue == .commandFailed)
        #expect(!exists("lid-sleep.owned"))
    }

    @Test func reconcileClearsALeftover() async throws {
        defer { cleanUp() }
        touch("lid-sleep.owned")
        try "Yes".write(to: directory.appending(path: "flag"), atomically: true, encoding: .utf8)
        #expect(await backend.reconcile())
        #expect(text("flag") == "No")
        #expect(!exists("lid-sleep.owned"))
    }

    @Test func reconcileDropsAStaleMarkerWithoutTouchingTheFlag() async {
        defer { cleanUp() }
        touch("lid-sleep.owned")
        #expect(await backend.reconcile())
        #expect(text("log").isEmpty)
        #expect(!exists("lid-sleep.owned"))
    }

    @Test func failedReconcileKeepsTheMarker() async throws {
        defer { cleanUp() }
        touch("lid-sleep.owned")
        touch("deny")
        try "Yes".write(to: directory.appending(path: "flag"), atomically: true, encoding: .utf8)
        #expect(await !backend.reconcile())
        #expect(exists("lid-sleep.owned"))
    }

    @Test func secondCopyCannotTakeOver() async throws {
        defer { cleanUp() }
        let lease = try await backend.acquire(sleepOnRelease: false).get()
        let feeder = Task {
            while !Task.isCancelled {
                lease.beat(sleepOnRelease: false)
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        guard case .failure(let issue) = await backend.acquire(sleepOnRelease: false) else {
            Issue.record("must not acquire"); return
        }
        #expect(issue == .busy)
        #expect(await backend.reconcile())
        #expect(text("flag") == "Yes", "the live guard's setting must survive")
        feeder.cancel()
        #expect(await lease.release(sleepOnRelease: false))
    }

    @Test func permissionCoversExactlyTwoCommands() {
        #expect(SudoLidSleepBackend.sudoersRule(uid: 501)
            == "#501 ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1")
        #expect(SudoLidSleepBackend.installScript(uid: 501).contains("visudo -cf"))
    }

    /// Read-only against the real machine.
    @Test func systemReadingsAreReadable() async {
        #expect(await MainActor.run { LidReadings.system() }.isSleepDisabled != nil)
    }
}
