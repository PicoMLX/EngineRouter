import Combine
import EngineRouter
import EngineRouterRemote
import ServiceManagement
import Sparkle
import SwiftUI

/// The window a person opens once: opening it adds the agent, which then runs
/// whenever Pico asks for an engine, with nothing more to approve.
struct EngineRouterApp: App {
    // Only the windowed app reaches this entry point. The launch agent,
    // engine workers and build tools all run the same executable.
    #if DEBUG
    private let updates: AppUpdates? = nil
    #else
    private let updates: AppUpdates? = AppUpdates()
    #endif

    var body: some Scene {
        Window("EngineRouter", id: "main") {
            AgentView(updates: updates)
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
    /// `nil` while the window asks, or while it adds or removes the agent.
    @State private var status: SMAppService.Status?
    @State private var problem: String?
    private let engines = EngineRecord.read()

    var body: some View {
        Form {
            Section("Agent") {
                LabeledContent("Status", value: status.map(Self.text(for:)) ?? "Checking…")
                if status == .requiresApproval {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let problem {
                    Text(problem).foregroundStyle(.red)
                }
                Button(status == .enabled ? "Remove the Agent" : "Add the Agent") {
                    let add = status != .enabled
                    Task { await change(add: add) }
                }
                .disabled(status == nil)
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
        .task {
            status = await Agent.status()
            // macOS reports an agent never added as `.notFound`, not
            // `.notRegistered`; a plist really missing fails the add, which
            // the window shows.
            if status == .notRegistered || status == .notFound { await change(add: true) }
        }
    }

    private func change(add: Bool) async {
        status = nil
        do {
            try await Agent.change(add: add)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        status = await Agent.status()
    }

    private static func text(for status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "On: starts when Pico asks for an engine"
        case .requiresApproval: "Off in System Settings → Login Items"
        case .notRegistered, .notFound: "Not added"
        @unknown default: "Unknown"
        }
    }

    private static func text(for build: EngineBuildInfo) -> String {
        let name = build.displayVersion ?? "EngineRouter \(AppVersion.current)"
        return build.dirty == true ? "\(name), with local changes" : name
    }
}
