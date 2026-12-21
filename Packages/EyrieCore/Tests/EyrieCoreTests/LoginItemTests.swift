import ServiceManagement
import Testing
@testable import EyrieCore

@MainActor
@Suite struct LoginItemTests {
    /// In-memory stand-in; the real login item is never touched.
    @MainActor
    private final class FakeService {
        struct Refused: Error {}

        var status: SMAppService.Status = .notRegistered
        var statusAfterRegister: SMAppService.Status = .enabled
        var refuses = false
        var calls: [String] = []

        var service: LoginItem.Service {
            LoginItem.Service(
                status: { self.status },
                register: {
                    self.calls.append("register")
                    if self.refuses { throw Refused() }
                    self.status = self.statusAfterRegister
                },
                unregister: {
                    self.calls.append("unregister")
                    if self.refuses { throw Refused() }
                    self.status = .notRegistered
                }
            )
        }
    }

    @Test func enablesAndDisables() {
        let fake = FakeService()
        let item = LoginItem(service: fake.service)
        item.setEnabled(true)
        #expect(item.isEnabled)
        #expect(item.issue == nil)
        item.setEnabled(false)
        #expect(!item.isEnabled)
        #expect(item.issue == nil)
    }

    @Test func refusedRegisterReportsIssueWithoutUnregistering() {
        let fake = FakeService()
        fake.status = .notFound
        fake.refuses = true
        let item = LoginItem(service: fake.service)
        item.setEnabled(true)
        #expect(!item.isEnabled)
        #expect(item.issue == .enableFailed)
        #expect(fake.calls == ["register"])
    }

    @Test(arguments: [false, true])
    func pendingApprovalIsNotAFailure(throwing: Bool) {
        let fake = FakeService()
        fake.status = throwing ? .requiresApproval : .notRegistered
        fake.statusAfterRegister = .requiresApproval
        fake.refuses = throwing
        let item = LoginItem(service: fake.service)
        item.setEnabled(true)
        #expect(!item.isEnabled)
        #expect(item.issue == .needsApproval)
    }

    @Test func refusedUnregisterKeepsSwitchOn() {
        let fake = FakeService()
        fake.status = .enabled
        fake.refuses = true
        let item = LoginItem(service: fake.service)
        item.setEnabled(false)
        #expect(item.isEnabled)
        #expect(item.issue == .disableFailed)
    }

    @Test func refreshFollowsSystemSettings() {
        let fake = FakeService()
        fake.statusAfterRegister = .requiresApproval
        let item = LoginItem(service: fake.service)
        item.setEnabled(true)
        item.refresh()
        #expect(item.issue == .needsApproval)

        fake.status = .enabled
        item.refresh()
        #expect(item.isEnabled)
        #expect(item.issue == nil)

        fake.status = .requiresApproval
        item.refresh()
        #expect(!item.isEnabled)
        #expect(item.issue == nil)
    }
}
