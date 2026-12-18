import EngineRouterRemote
import Foundation
import ServiceManagement
import Testing

@MainActor
struct AgentRegistrationTests {
    private final class Service: AgentService {
        var removedByUser = false
        var current: SMAppService.Status = .enabled
        var afterProbe: SMAppService.Status?
        var answers: [Result<Bool, RemoteEngineError>] = []
        var events: [String] = []
        var workers = false
        var registrationError: RemoteEngineError?

        func hasRunningWorkers() async -> Bool { workers }

        func status() async -> SMAppService.Status {
            events.append("status")
            return current
        }

        func register() async throws {
            events.append("register")
            if let registrationError { throw registrationError }
            current = .enabled
        }

        func unregister() async throws {
            events.append("unregister")
            current = .notRegistered
        }

        func matchesRunningAgent() async throws -> Bool {
            events.append("probe")
            if let afterProbe { current = afterProbe }
            return answers.isEmpty ? true : try answers.removeFirst().get()
        }
    }

    @Test func unsafeLocationsNeverTouchTheLoginItem() async {
        let translocated = URL(filePath: "/private/var/folders/x/T/AppTranslocation/CE8EF795-250B-47F5-B726-3A50EE010355/d/EngineRouter.app")
        let safe = URL(filePath: "/Applications/EngineRouter.app")
        #expect(AgentRegistration.warning(for: translocated, readOnly: true) == .translocated)
        #expect(AgentRegistration.warning(for: translocated, readOnly: false) == .translocated)
        #expect(AgentRegistration.warning(for: safe, readOnly: true) == .readOnly)
        #expect(AgentRegistration.warning(for: safe, readOnly: false) == nil)
        #expect(AgentRegistration.warning(for: URL(filePath: "/AppTranslocation/EngineRouter.app"), readOnly: false) == nil)

        for warning in [AgentRegistration.State.translocated, .readOnly] {
            let service = Service()
            let registration = AgentRegistration(service: service, locationWarning: warning)
            await registration.check()
            await registration.check(add: true)
            await registration.remove()
            #expect(registration.state == warning)
            #expect(service.events.isEmpty)
        }
    }

    @Test func currentAgentStaysRegistered() async {
        let service = Service()
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .ready)
        #expect(service.events == ["status", "probe"])
    }

    @Test func replacesStaleAgentAndVerifiesReplacement() async {
        let service = Service()
        service.answers = [.success(false), .success(true)]
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .ready)
        #expect(service.events == ["status", "probe", "status", "unregister", "register", "status", "probe"])
    }

    @Test func neverLoopsOnFailedRepair() async {
        let service = Service()
        service.answers = [.failure(.connection("spawn failed")), .failure(.disconnected), .success(false)]
        let registration = AgentRegistration(service: service)
        await registration.check()
        guard case .failed = registration.state else {
            Issue.record("Expected failed verification")
            return
        }
        #expect(service.events == ["status", "probe", "probe", "status", "unregister", "register", "status", "probe"])
    }

    @Test func refusesToReplaceAnUnreachableAgentWithLiveWorkers() async {
        let service = Service()
        service.workers = true
        service.answers = [.failure(.disconnected), .failure(.disconnected)]
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .busy)
        #expect(service.events == ["status", "probe", "probe"])
    }

    @Test func temporaryFailureDoesNotRestartAgent() async {
        let service = Service()
        service.answers = [.failure(.disconnected), .success(true)]
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .ready)
        #expect(service.events == ["status", "probe", "probe"])
    }

    @Test func waitForBusyAgentBeforeRepair() async {
        let service = Service()
        let busy = RemoteEngineError.heldByAnotherApp("Pico")
        service.answers = [.failure(busy), .failure(busy), .success(false)]
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .busy)
        #expect(service.events == ["status", "probe"])
        await registration.retryWhileBusy(interval: .milliseconds(1))
        #expect(registration.state == .ready)
        #expect(service.events.filter { $0 == "probe" }.count == 4)
        #expect(service.events.filter { $0 == "register" }.count == 1)
    }

    @Test func respectsLoginItemsEvenIfApprovalChangesDuringCheck() async {
        let service = Service()
        service.current = .requiresApproval
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .approval)
        #expect(service.events == ["status"])
        service.current = .enabled
        service.afterProbe = .requiresApproval
        service.answers = [.success(false)]
        await registration.check()
        #expect(registration.state == .approval)
        #expect(service.events == ["status", "status", "probe", "status"])
    }

    @Test func firstInstallAndExplicitRemoval() async {
        let service = Service()
        service.current = .notFound
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .ready)
        #expect(service.events == ["status", "register", "status", "probe"])
        await registration.remove()
        let reopened = AgentRegistration(service: service)
        await reopened.check()
        #expect(reopened.state == .removed)
        #expect(service.removedByUser)
        await reopened.check(add: true)
        #expect(reopened.state == .ready)
        #expect(!service.removedByUser)
    }

    @Test func failedRegistrationCanBeRetried() async {
        let service = Service()
        service.registrationError = .engine("Registration failed")
        service.answers = [.success(false)]
        let registration = AgentRegistration(service: service)
        await registration.check()
        #expect(registration.state == .failed("Registration failed"))
        service.registrationError = nil
        await registration.check()
        #expect(registration.state == .ready)
    }
}
