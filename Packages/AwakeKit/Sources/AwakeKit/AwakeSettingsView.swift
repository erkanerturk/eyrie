import SwiftUI
import EyrieCore

struct AwakeSettingsView: View {
    @Bindable var module: AwakeModule
    @State private var permissionError: String?

    var body: some View {
        Form {
            Toggle("Allow display to sleep during sessions", isOn: $module.allowDisplaySleep)
            Text("The system stays awake either way; this only controls whether the screen may turn off.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Nudge after this long without input", selection: $module.activityInterval) {
                ForEach(AwakeActivityInterval.allCases) { interval in
                    Text(interval.label).tag(interval)
                }
            }
            Text("While Simulate activity is on, the pointer is nudged once you've been idle this long — pick a value below your chat app's away timeout. The 1 pt nudge can briefly wake the cursor, e.g. flashing playback controls over fullscreen video.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if module.lid.isSupported { lidSection }
        }
        .formStyle(.grouped)
        .task { await module.lid.refreshAuthorization() }
    }

    private var lidSection: some View {
        Section("Stay awake with lid closed") {
            LabeledContent("Permission") {
                HStack(spacing: 8) {
                    if let isAuthorized = module.lid.isAuthorized {
                        StatusDot(isAuthorized ? .normal : .inactive)
                        Text(isAuthorized ? "Installed" : "Not installed")
                        Button(isAuthorized ? "Remove…" : "Set Up…") {
                            changePermission(install: !isAuthorized)
                        }
                        .disabled(module.lid.isChangingPermission)
                    }
                }
            }
            if let permissionError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StatusDot(.caution)
                    Text(permissionError)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Text("macOS asks for an administrator password once; Eyrie never sees it. The permission covers two commands only, turning lid sleep off and back on, but any app running under your account can use them. Remove it here before you delete Eyrie, or run: \(SudoLidSleepBackend.removalCommand)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            Picker("On battery, turn off below", selection: $module.lidBatteryThreshold) {
                ForEach(AwakeModule.lidBatteryThresholds, id: \.self) { Text("\($0)%").tag($0) }
            }
            Text("A Mac that stays awake with the lid closed keeps using the battery and can overheat in a bag or sleeve. While this is on, macOS also can't sleep to protect itself from low battery or heat. Eyrie turns it off below this level or when the Mac gets hot, but don't carry it in a bag this way.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func changePermission(install: Bool) {
        permissionError = nil
        Task {
            let result = install ? await module.lid.installPermission() : await module.lid.removePermission()
            if result == .failed {
                permissionError = install
                    ? "The permission couldn't be installed."
                    : "The permission couldn't be removed."
            }
        }
    }
}
