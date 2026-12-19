import SwiftUI
import EyrieCore

/// Keep-awake sessions backed by IOKit power assertions (Amphetamine core).
@MainActor
@Observable
public final class AwakeModule: EyrieModule {
    public let id = "awake"
    public let name = "Keep Awake"
    /// The cup is the "your Mac is held awake" symbol and sits right next to
    /// the session toggle, so it tracks the session only — the menu bar bird
    /// (`isActive`) is the union of both features.
    public var symbolName: String { isSessionActive ? "cup.and.heat.waves.fill" : "cup.and.heat.waves" }

    public var isActive: Bool { isSessionActive || isSimulatingActivity }

    /// Whether a keep-awake power assertion session is running.
    public private(set) var isSessionActive = false
    /// True only while the tick loop runs AND the Accessibility grant is
    /// present — an untrusted simulator delivers nothing, so it must not
    /// report itself (or light the menu bar) as working.
    public private(set) var isSimulatingActivity = false
    /// Stored (not computed over `AXIsProcessTrusted()`) so `@Observable`
    /// tracks it; refreshed on toggle, on module enable, and on every tick.
    public private(set) var hasAccessibilityTrust: Bool
    /// Nil while active means the session runs until manually stopped.
    public private(set) var sessionEndDate: Date?

    public var selectedPreset: AwakePreset {
        didSet { defaults.set(selectedPreset.rawValue, forKey: Self.presetKey) }
    }

    /// When true the display may sleep while the system stays awake.
    public var allowDisplaySleep: Bool {
        didSet {
            defaults.set(allowDisplaySleep, forKey: Self.displaySleepKey)
            // Only re-mode a running session: `isActive` also covers the
            // simulator, which must never create an assertion of its own.
            if isSessionActive { holdAssertion() }
        }
    }

    /// Periodically nudges the pointer while the user is idle so chat apps
    /// don't mark them away. Runs with the panel closed, so enable/disable
    /// goes through `setModuleEnabled(_:)`, not view lifecycle.
    ///
    /// Deliberately session-only (not persisted): like the Keep Awake switch,
    /// it always comes back off after a relaunch — a feature that synthesizes
    /// input must not silently resume itself.
    public var simulateActivity: Bool {
        didSet {
            syncSimulator()
            if simulateActivity, !hasAccessibilityTrust {
                ActivitySimulator.promptForAccessibilityTrust()
            }
        }
    }

    /// Keeps the Mac awake with the lid closed, but only while a Keep Awake
    /// session runs. Session-only like `simulateActivity`: it weakens the
    /// Mac's own battery and heat protection, so it must never come back on
    /// its own. Whether it is in effect is `lid.isOn`, not this switch.
    public var stayAwakeWithLidClosed = false {
        didSet {
            guard stayAwakeWithLidClosed != oldValue else { return }
            if stayAwakeWithLidClosed { lid.clearIssue() }
            syncLid()
            if stayAwakeWithLidClosed, !isSessionActive {
                Task { await lid.requireAuthorization() }
            }
        }
    }

    /// Battery percentage below which the lid mode turns itself off.
    public var lidBatteryThreshold: Int {
        didSet {
            defaults.set(lidBatteryThreshold, forKey: Self.lidBatteryThresholdKey)
            lid.batteryThreshold = lidBatteryThreshold
        }
    }

    static let lidBatteryThresholds = Array(stride(from: 10, through: 80, by: 5))

    public var activityInterval: AwakeActivityInterval {
        didSet {
            defaults.set(activityInterval.rawValue, forKey: Self.activityIntervalKey)
            simulator.interval = activityInterval.seconds
            // The in-flight sleep was scheduled with the old duration; bounce
            // the loop so the change applies now, not one old-interval later.
            if simulator.isRunning {
                simulator.stop()
                simulator.start()
            }
        }
    }

    let lid: LidAwakeController

    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var sessionTask: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let simulator: ActivitySimulator
    @ObservationIgnored private let trustCheck: () -> Bool
    /// The registry calls `setModuleEnabled(_:)` at launch, so the simulator
    /// stays parked until then even if the switch was flipped before it.
    @ObservationIgnored private var isModuleEnabled = false
    @ObservationIgnored private var hasReconciledLid = false

    private static let presetKey = "awake.preset"
    private static let displaySleepKey = "awake.allowDisplaySleep"
    /// Only used to clear the value written by ≤ v0.5.1, which persisted the
    /// switch; see `simulateActivity`.
    private static let legacySimulateActivityKey = "awake.simulateActivity"
    private static let activityIntervalKey = "awake.activityInterval"
    private static let lidBatteryThresholdKey = "awake.lidBatteryThreshold"

    /// Everything is injectable so tests never write the real preferences,
    /// depend on the runner's TCC state, wait for real time, or reach the
    /// system-wide sleep setting (`lidEnvironment` is inert unless the app
    /// passes `.live`).
    public init(
        defaults: UserDefaults = .standard,
        trustCheck: (() -> Bool)? = nil,
        lidEnvironment: LidAwakeEnvironment = .inert,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.defaults = defaults
        self.sleep = sleep
        let storedThreshold = defaults.integer(forKey: Self.lidBatteryThresholdKey)
        let threshold = Self.lidBatteryThresholds.contains(storedThreshold) ? storedThreshold : 20
        lidBatteryThreshold = threshold
        lid = LidAwakeController(environment: lidEnvironment, batteryThreshold: threshold, sleep: sleep)
        let trustCheck = trustCheck ?? { ActivitySimulator.hasAccessibilityTrust }
        self.trustCheck = trustCheck
        hasAccessibilityTrust = trustCheck()
        selectedPreset = AwakePreset(rawValue: defaults.integer(forKey: Self.presetKey)) ?? .indefinite
        allowDisplaySleep = defaults.bool(forKey: Self.displaySleepKey)
        simulateActivity = false
        defaults.removeObject(forKey: Self.legacySimulateActivityKey)
        let interval = AwakeActivityInterval(rawValue: defaults.integer(forKey: Self.activityIntervalKey)) ?? .minute1
        activityInterval = interval
        simulator = ActivitySimulator(interval: interval.seconds)
        simulator.onTick = { [weak self] in self?.refreshAccessibilityTrust() }
        lid.onGiveUp = { [weak self] in self?.stayAwakeWithLidClosed = false }
        lid.onLidChange = { [weak self] in self?.lidStateChanged() }
    }

    public func start() {
        sessionTask?.cancel()
        guard holdAssertion() else { return }
        isSessionActive = true

        if let minutes = selectedPreset.minutes {
            let end = Date.now.addingTimeInterval(TimeInterval(minutes * 60))
            sessionEndDate = end
            sessionTask = Task { [weak self, sleep] in
                try? await sleep(.seconds(end.timeIntervalSinceNow))
                guard !Task.isCancelled else { return }
                self?.sessionExpired()
            }
        } else {
            sessionEndDate = nil
        }
        syncLid()
    }

    public func stop() {
        sessionTask?.cancel()
        sessionTask = nil
        sessionEndDate = nil
        isSessionActive = false
        PowerAssertionService.shared.release(token: id)
        syncLid()
    }

    /// The kernel drops assertions with the process, but releasing explicitly
    /// keeps `pmset -g assertions` clean even if termination is slow. The lid
    /// setting is different: it outlives the process, so it goes first and is
    /// waited for.
    public func shutdown() {
        lid.shutdown()
        stayAwakeWithLidClosed = false
        stop()
        isModuleEnabled = false
        syncSimulator()
    }

    public func setModuleEnabled(_ enabled: Bool) {
        isModuleEnabled = enabled
        if !hasReconciledLid {
            hasReconciledLid = true
            lid.reconcileAtLaunch()
        }
        if !enabled { stop() }
        syncSimulator()
    }

    /// Re-polls the Accessibility grant and derives the reported simulation
    /// state. The loop keeps running while untrusted (that's the polling that
    /// notices a grant made in System Settings), but an undelivered nudge
    /// must not present as "simulating".
    func refreshAccessibilityTrust() {
        hasAccessibilityTrust = trustCheck()
        isSimulatingActivity = simulator.isRunning && hasAccessibilityTrust
    }

    private func syncSimulator() {
        // A nudge would light the built-in display inside a closed lid.
        let shouldRun = simulateActivity && isModuleEnabled && !lid.isRunningLidClosed
        if shouldRun, !simulator.isRunning {
            simulator.start()
        } else if !shouldRun, simulator.isRunning {
            simulator.stop()
        }
        refreshAccessibilityTrust()
    }

    private func syncLid() {
        lid.setWanted(stayAwakeWithLidClosed && isSessionActive)
    }

    private func lidStateChanged() {
        if isSessionActive { holdAssertion() }
        syncSimulator()
    }

    /// With the lid closed the display may always sleep, whatever the setting
    /// says; opening the lid brings the user's choice back.
    var assertionMode: PowerAssertionService.Mode {
        allowDisplaySleep || lid.isRunningLidClosed ? .allowDisplaySleep : .preventDisplaySleep
    }

    @discardableResult
    private func holdAssertion() -> Bool {
        PowerAssertionService.shared.hold(
            token: id,
            mode: assertionMode,
            reason: "Eyrie Keep Awake session"
        )
    }

    private func sessionExpired() {
        stop()
        Task {
            await NotificationService.shared.send(
                title: "Keep Awake ended",
                body: "The session finished — your Mac can sleep again."
            )
        }
    }

    public var panelContent: AnyView { AnyView(AwakePanelView(module: self)) }
    public var panelAccessory: AnyView { AnyView(AwakeToggle(module: self)) }
    public var settingsContent: AnyView { AnyView(AwakeSettingsView(module: self)) }
}

public enum AwakePreset: Int, CaseIterable, Identifiable, Sendable {
    case indefinite = 0
    case minutes15 = 15
    case minutes30 = 30
    case hour1 = 60
    case hours2 = 120
    case hours4 = 240
    case hours8 = 480

    public var id: Int { rawValue }

    /// Nil means run indefinitely.
    public var minutes: Int? { self == .indefinite ? nil : rawValue }

    public var label: String {
        switch self {
        case .indefinite: "Infinity"
        case .minutes15: "15 minutes"
        case .minutes30: "30 minutes"
        case .hour1: "1 hour"
        case .hours2: "2 hours"
        case .hours4: "4 hours"
        case .hours8: "8 hours"
        }
    }
}
