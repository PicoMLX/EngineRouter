import Combine
import EngineRouter
import EngineRouterRemote
import ServiceManagement
import Sparkle
import SwiftUI

/// The window verifies the agent that launchd starts for Pico.
struct EngineRouterApp: App {
    // Only the windowed app reaches this entry point. The launch agent,
    // engine workers and build tools all run the same executable.
    private let updates: AppUpdates?
    @State private var registration: AgentRegistration

    init() {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let readOnly = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
        let warning = AgentRegistration.warning(for: bundle, readOnly: readOnly)
        _registration = State(initialValue: AgentRegistration(service: Agent.RegistrationService(), locationWarning: warning))
        #if DEBUG
        updates = nil
        #else
        updates = warning == nil ? AppUpdates() : nil
        #endif
    }

    var body: some Scene {
        Window("EngineRouter", id: "main") {
            AgentView(updates: updates, registration: registration)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                if let updates {
                    Button("Check for Updates…") { updates.checkForUpdates() }
                        .disabled(!updates.canCheckForUpdates)
                }
            }
        }
    }
}

@MainActor
@Observable
final class AppUpdates {
    private let controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
    )
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    private(set) var canCheckForUpdates = false
    private(set) var automaticChecks = false
    private(set) var automaticDownloads = false

    init() {
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] in self?.automaticChecks = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyDownloadsUpdates)
            .sink { [weak self] in self?.automaticDownloads = $0 }
            .store(in: &subscriptions)
        controller.startUpdater()
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }
    func setAutomaticChecks(_ enabled: Bool) { controller.updater.automaticallyChecksForUpdates = enabled }
    func setAutomaticDownloads(_ enabled: Bool) { controller.updater.automaticallyDownloadsUpdates = enabled }
}

private struct UpdatePreferences: View {
    let updates: AppUpdates

    var body: some View {
        Section("Updates") {
            Toggle("Check for updates automatically", isOn: Binding(
                get: { updates.automaticChecks }, set: updates.setAutomaticChecks
            ))
            Toggle("Download updates automatically", isOn: Binding(
                get: { updates.automaticDownloads }, set: updates.setAutomaticDownloads
            ))
            .disabled(!updates.automaticChecks)
        }
    }
}

struct AgentView: View {
    let updates: AppUpdates?
    let registration: AgentRegistration
    @Environment(\.scenePhase) private var phase
    private let engines = EngineRecord.read()

    var body: some View {
        Form {
            Section("Agent") {
                LabeledContent("EngineRouter", value: AppVersion.current)
                agentControls
            }
            Section("Engines") {
                if engines.isEmpty {
                    Text("This build carries no engines.").foregroundStyle(.secondary)
                }
                ForEach(engines, id: \.name) { engine in
                    LabeledContent(Engines.title(for: engine.name), value: engine.buildInfo.map(Self.text(for:)) ?? "")
                }
            }
            if let updates {
                UpdatePreferences(updates: updates)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .task { await registration.check() }
        .onChange(of: phase) { _, phase in
            if phase == .active, registration.state == .approval || registration.state == .ready {
                Task { await registration.check() }
            }
        }
        .task(id: registration.state == .busy) {
            await registration.retryWhileBusy()
        }
    }

    @ViewBuilder private var agentControls: some View {
        switch registration.state {
        case .translocated, .readOnly:
            Label(registration.state == .translocated ? "Running from a temporary location" : "Running from a read-only volume",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Quit EngineRouter. In Finder, drag EngineRouter.app into Applications, then open it from there. This copy won’t register an agent or install updates.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Quit EngineRouter") { NSApplication.shared.terminate(nil) }
        case .checking: Text("Checking the agent…")
        case .repairing: Text("Updating the agent registration…")
        case .approval:
            Text("Allow EngineRouter in System Settings → Login Items.")
            Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
        case .ready:
            LabeledContent("Status", value: "On · Agent verified")
            Button("Remove the Agent") { Task { await registration.remove() } }
        case .removed:
            LabeledContent("Status", value: "Not added")
            Button("Add the Agent") { Task { await registration.check(add: true) } }
        case .busy:
            Text("The agent is still in use. Finish active requests and quit Pico if needed. EngineRouter will retry automatically.")
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            Button("Try Again") { Task { await registration.check() } }
            Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
        }
    }

    private static func text(for build: EngineBuildInfo) -> String {
        let name = build.displayVersion ?? "EngineRouter \(AppVersion.current)"
        return build.dirty == true ? "\(name), with local changes" : name
    }
}
