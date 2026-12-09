import EngineRouter
import EngineRouterRemote
import ServiceManagement
import SwiftUI

/// The window a person opens once: opening it adds the agent, which then runs
/// whenever Pico asks for an engine, with nothing more to approve.
struct EngineRouterApp: App {
    var body: some Scene {
        Window("EngineRouter", id: "main") {
            AgentView()
        }
        .windowResizability(.contentSize)
    }
}

struct AgentView: View {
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
                    LabeledContent(engine.name, value: engine.buildInfo.map(Self.text(for:)) ?? "")
                }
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
        let name = build.tag ?? String(build.revision.prefix(8))
        return build.dirty == true ? "\(name), with local changes" : name
    }
}
