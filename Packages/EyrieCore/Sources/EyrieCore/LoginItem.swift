import Foundation
import Observation
import ServiceManagement

/// The "launch at login" registration. The system owns the truth, so
/// `isEnabled` is only ever copied from the service status, and a refused
/// request surfaces as an `issue` instead of a switch that snaps back.
@MainActor
@Observable
public final class LoginItem {
    public enum Issue: Equatable, Sendable {
        /// Registered, but the user has to allow it in System Settings.
        case needsApproval
        case enableFailed
        case disableFailed
    }

    /// Seam for tests, which must never touch the real login item.
    public struct Service {
        var status: @MainActor () -> SMAppService.Status
        var register: @MainActor () throws -> Void
        var unregister: @MainActor () throws -> Void

        public static var mainApp: Service {
            Service(
                status: { SMAppService.mainApp.status },
                register: { try SMAppService.mainApp.register() },
                unregister: { try SMAppService.mainApp.unregister() }
            )
        }
    }

    public private(set) var isEnabled: Bool
    public private(set) var issue: Issue?

    private let service: Service

    public init(service: Service = .mainApp) {
        self.service = service
        isEnabled = service.status() == .enabled
    }

    public func setEnabled(_ enabled: Bool) {
        // Errors are judged by the resulting status: `register()` also throws
        // when the item merely awaits approval.
        var failed = false
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            failed = true
        }

        let status = service.status()
        isEnabled = status == .enabled
        if enabled {
            switch status {
            case .enabled: issue = nil
            case .requiresApproval: issue = .needsApproval
            default: issue = .enableFailed
            }
        } else {
            issue = failed && isEnabled ? .disableFailed : nil
        }
    }

    /// Picks up changes made in System Settings. Drops an issue once the state
    /// the user asked for has been reached, and never raises a new one.
    public func refresh() {
        isEnabled = service.status() == .enabled
        switch issue {
        case .needsApproval, .enableFailed:
            if isEnabled { issue = nil }
        case .disableFailed:
            if !isEnabled { issue = nil }
        case nil:
            break
        }
    }

    public func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
