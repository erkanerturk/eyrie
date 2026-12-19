import CoreGraphics
import EyrieCore
import Foundation
import IOKit
import IOKit.ps

/// One sample of everything the lid mode decides on.
struct LidReadings: Equatable, Sendable {
    enum Power: Equatable, Sendable {
        case adapter
        case battery(percent: Int)
    }

    /// Nil when the power source can't be read.
    var power: Power?
    var thermalState: ProcessInfo.ThermalState = .nominal
    /// Nil on Macs without a lid.
    var isLidClosed: Bool?
    /// The kernel's `SleepDisabled`; nil when unreadable.
    var isSleepDisabled: Bool?
    var hasExternalDisplay = false
    var isBuiltInDisplayAwake = false

    /// The Mac normally stays awake with the lid closed only when it drives an
    /// external display on adapter power.
    var shouldSleepWhenLidCloses: Bool { !(hasExternalDisplay && power == .adapter) }
}

extension LidReadings {
    static func system() -> LidReadings {
        // `pmset -g` omits SleepDisabled until it was set once; the registry
        // always has it and needs no privileges.
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { if root != 0 { IOObjectRelease(root) } }
        func flag(_ key: String) -> Bool? {
            guard root != 0 else { return nil }
            return IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool
        }

        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count)
        let displays = ids.prefix(Int(count))

        return LidReadings(
            power: systemPower(),
            thermalState: ProcessInfo.processInfo.thermalState,
            isLidClosed: flag("AppleClamshellState"),
            isSleepDisabled: flag("SleepDisabled"),
            hasExternalDisplay: displays.contains { CGDisplayIsBuiltin($0) == 0 },
            isBuiltInDisplayAwake: displays.contains { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsAsleep($0) == 0 }
        )
    }

    private static func systemPower() -> Power? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        else { return nil }
        if source == kIOPMACPowerKey { return .adapter }

        let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [CFTypeRef]? ?? []
        for entry in list {
            guard let battery = IOPSGetPowerSourceDescription(info, entry)?
                .takeUnretainedValue() as? [String: Any],
                battery[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                let current = battery[kIOPSCurrentCapacityKey] as? Int,
                let maximum = battery[kIOPSMaxCapacityKey] as? Int, maximum > 0
            else { continue }
            return .battery(percent: current * 100 / maximum)
        }
        return nil
    }
}

/// Everything the lid mode needs from outside. The default is inert, so a
/// module built without it (every test that isn't about the lid) can't touch
/// the real setting; the app passes `.live`.
public struct LidAwakeEnvironment: Sendable {
    var backend: (any LidSleepBackend)?
    var read: @MainActor @Sendable () -> LidReadings
    var sleepDisplays: @Sendable () async -> Void
    var notify: @Sendable (_ title: String, _ body: String) async -> Void

    public static let inert = LidAwakeEnvironment(
        backend: nil,
        read: { LidReadings() },
        sleepDisplays: {},
        notify: { _, _ in }
    )

    public static let live = LidAwakeEnvironment(
        backend: SudoLidSleepBackend(),
        read: { LidReadings.system() },
        sleepDisplays: { _ = try? await ProcessRunner.run("/usr/bin/pmset", arguments: ["displaysleepnow"]) },
        notify: { await NotificationService.shared.send(title: $0, body: $1) }
    )
}
