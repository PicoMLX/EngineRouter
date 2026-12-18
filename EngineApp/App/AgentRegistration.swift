import EngineRouterRemote
import Foundation
import Observation
import ServiceManagement

/// Keep the window and tests independent of the real login item.
@MainActor
protocol AgentService: AnyObject {
    var removedByUser: Bool { get set }
    func status() async -> SMAppService.Status
    func register() async throws
    func unregister() async throws
    func hasRunningWorkers() async -> Bool
    func matchesRunningAgent() async throws -> Bool
}

@MainActor
@Observable
final class AgentRegistration {
    enum State: Equatable {
        case checking, repairing, ready, removed, approval, busy, translocated, readOnly
        case failed(String)
    }

    private(set) var state: State = .checking
    private let service: any AgentService
    private let locationWarning: State?
    private var working = false

    /// Gate registration and Sparkle before either can bind to a temporary copy.
    nonisolated static func warning(for url: URL, readOnly: Bool) -> State? {
        let parts = url.pathComponents
        if let index = parts.lastIndex(of: "AppTranslocation"),
           parts.count > index + 3, parts[index + 2] == "d" {
            return .translocated
        }
        return readOnly ? .readOnly : nil
    }

    init(service: any AgentService, locationWarning: State? = nil) {
        self.service = service
        self.locationWarning = locationWarning
        if let locationWarning { state = locationWarning }
    }

    func remove() async {
        guard !working, locationWarning == nil else { return }
        working = true
        defer { working = false }
        state = .checking
        do {
            try await service.unregister()
            service.removedByUser = true
            state = .removed
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Keep waiting while this window is visible, even if consecutive probes
    /// give the same answer and SwiftUI sees no state change.
    func retryWhileBusy(interval: Duration = .seconds(10)) async {
        while state == .busy {
            do { try await Task.sleep(for: interval) } catch { return }
            guard state == .busy, !Task.isCancelled else { return }
            // Switching to .repairing cancels the view's retry task. Let the
            // unregister/register pair complete independently once started.
            await Task { await check() }.value
        }
    }

    /// One pass per launch or explicit retry. An enabled job can still refer
    /// to an old copy. Defer repair when the agent reports a client.
    func check(add: Bool = false) async {
        guard !working, locationWarning == nil else { return }
        working = true
        defer { working = false }
        if state != .busy { state = .checking }
        do {
            let status = await service.status()
            try Task.checkCancellation()
            switch status {
            case .requiresApproval:
                state = .approval
                return
            case .notRegistered, .notFound:
                guard add || !service.removedByUser else {
                    state = .removed
                    return
                }
            case .enabled:
                if try await matches() {
                    state = .ready
                    return
                }
                // Consent may have changed while launchd was trying to spawn.
                let latest = await service.status()
                try Task.checkCancellation()
                guard latest == .enabled else {
                    state = latest == .requiresApproval ? .approval : .removed
                    return
                }
                state = .repairing
                try await service.unregister()
                // Once unregistered, finish the pair even if the window closes.
            @unknown default:
                state = .failed("macOS returned an unknown agent status.")
                return
            }

            try await service.register()
            service.removedByUser = false
            switch await service.status() {
            case .requiresApproval: state = .approval
            case .enabled:
                state = try await service.matchesRunningAgent() ? .ready :
                    .failed("A different EngineRouter copy answered after registration. Quit other copies and try again.")
            default:
                state = .failed("macOS did not enable the agent. Open Login Items to check its status.")
            }
        } catch is CancellationError {
            return
        } catch RemoteEngineError.heldByAnotherApp {
            state = .busy
        } catch {
            state = await service.status() == .requiresApproval ? .approval : .failed(error.localizedDescription)
        }
    }

    /// Retry transient XPC failures once before replacing a broken launch job.
    private func matches() async throws -> Bool {
        do {
            return try await service.matchesRunningAgent()
        } catch RemoteEngineError.connection, RemoteEngineError.disconnected {
            try await Task.sleep(for: .seconds(1))
            do {
                return try await service.matchesRunningAgent()
            } catch RemoteEngineError.connection, RemoteEngineError.disconnected {
                // A draining agent refuses new connections while finishing requests.
                if await service.hasRunningWorkers() {
                    throw RemoteEngineError.heldByAnotherApp("Pico")
                }
                return false
            }
        }
    }
}
