import SwiftUI

public extension EnvironmentValues {
    /// Opens the Settings window on the tab of the module with this id. The app
    /// shell provides it; panels use it to lead from a problem to its fix.
    @Entry var openModuleSettings: @MainActor @Sendable (_ moduleID: String) -> Void = { _ in }
}
