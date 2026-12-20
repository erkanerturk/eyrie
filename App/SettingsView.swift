import SwiftUI
import EyrieCore

struct SettingsView: View {
    @Bindable var registry: ModuleRegistry

    private var selection: String? { registry.settingsSelection }

    var body: some View {
        NavigationSplitView {
            List(selection: $registry.settingsSelection) {
                Label("General", systemImage: "gearshape")
                    .tag("general")
                ForEach(registry.modules, id: \.id) { module in
                    Label(module.name, systemImage: module.symbolName)
                        .tag(module.id)
                }
                Label("About", systemImage: "info.circle")
                    .tag("about")
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detailContent
                .navigationTitle(selectionTitle)
        }
        .frame(width: 640, height: 420)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selection {
        case "general", nil:
            GeneralSettingsView(registry: registry)
        case "about":
            AboutSettingsView()
        default:
            if let module = registry.modules.first(where: { $0.id == selection }) {
                module.settingsContent
            } else {
                GeneralSettingsView(registry: registry)
            }
        }
    }

    private var selectionTitle: String {
        switch selection {
        case "general", nil: "General"
        case "about": "About"
        default: registry.modules.first(where: { $0.id == selection })?.name ?? "Settings"
        }
    }
}

private struct GeneralSettingsView: View {
    var registry: ModuleRegistry
    @State private var loginItem = LoginItem()

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { loginItem.setEnabled($0) }
                ))
                if let issue = loginItem.issue {
                    LoginItemIssueRow(issue: issue, openSettings: loginItem.openSystemSettings)
                }
            }
            Section("Modules") {
                ForEach(registry.modules, id: \.id) { module in
                    Toggle(isOn: Binding(
                        get: { registry.isEnabled(module) },
                        set: { registry.setEnabled($0, for: module) }
                    )) {
                        Label(module.name, systemImage: module.symbolName)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loginItem.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
    }
}

private struct LoginItemIssueRow: View {
    let issue: LoginItem.Issue
    let openSettings: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusDot(issue == .needsApproval ? .caution : .critical)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Open Login Items…", action: openSettings)
                .controlSize(.small)
        }
    }

    private var message: String {
        switch issue {
        case .needsApproval:
            "Allow Eyrie in Login Items to finish turning this on."
        case .enableFailed:
            "macOS refused to add Eyrie. If Login Items already lists an older copy, remove it, reopen Eyrie and try again."
        case .disableFailed:
            "macOS refused to remove Eyrie. Remove it in Login Items instead."
        }
    }
}
