import SwiftUI
import EyrieCore

struct AwakePanelView: View {
    @Bindable var module: AwakeModule
    @Environment(\.openModuleSettings) private var openModuleSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .leading) {
                // The picker stays in the layout while a session is active so the
                // card keeps a constant height; the status line renders on top.
                Picker("Duration", selection: $module.selectedPreset) {
                    ForEach(AwakePreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .opacity(module.isSessionActive ? 0 : 1)
                .allowsHitTesting(!module.isSessionActive)
                .accessibilityHidden(module.isSessionActive)

                if module.isSessionActive {
                    HStack(spacing: 6) {
                        Image(systemName: "moon.zzz.fill")
                            .foregroundStyle(.tint)
                        if let end = module.sessionEndDate {
                            Text("Awake for \(Text(timerInterval: Date.timerRange(until: end), countsDown: true).monospacedDigit().bold())")
                        } else {
                            Text("Awake until turned off")
                        }
                    }
                    .font(.callout)
                }
            }

            if module.allowDisplaySleep {
                Text(module.isSessionActive ? "Display is allowed to sleep" : "Display will be allowed to sleep")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if module.lid.isSupported { lidSection }

            // Same row shape as the card header (label, Spacer, bare switch)
            // so this switch shares the header toggle's trailing column.
            HStack {
                Text("Simulate activity")
                Spacer(minLength: 0)
                Toggle("Simulate activity", isOn: $module.simulateActivity)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            Text("Nudges the pointer after \(module.activityInterval.label) idle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if module.simulateActivity, !module.hasAccessibilityTrust {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StatusDot(.caution)
                    Text("Needs Accessibility access — allow Eyrie in System Settings → Privacy & Security → Accessibility.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var lidSection: some View {
        HStack {
            Text("Stay awake with lid closed")
            Spacer(minLength: 0)
            Toggle("Stay awake with lid closed", isOn: $module.stayAwakeWithLidClosed)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        if let issue = module.lid.issue {
            if issue == .notAuthorized {
                Button { openModuleSettings(module.id) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        issueLine(issue)
                        Image(systemName: "chevron.forward")
                            .accessibilityHidden(true)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHint("Opens Keep Awake settings")
            } else {
                issueLine(issue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if module.stayAwakeWithLidClosed {
            Text(lidCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func issueLine(_ issue: LidAwakeIssue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            StatusDot(issue.tone)
            Text(issue.message)
        }
    }

    private var lidCaption: String {
        if module.lid.isOn { return "On. Turns off below \(module.lidBatteryThreshold)% battery or if it gets hot" }
        return module.isSessionActive ? "Turning on…" : "Takes effect while Keep Awake is on"
    }
}

struct AwakeToggle: View {
    @Bindable var module: AwakeModule

    var body: some View {
        Toggle("Keep Awake", isOn: Binding(
            get: { module.isSessionActive },
            set: { $0 ? module.start() : module.stop() }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
    }
}
