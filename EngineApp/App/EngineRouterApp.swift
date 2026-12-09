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
    @State private var status = Agent.service.status
    @State private var problem: String?
    private let engines = EngineRecord.read()

    var body: some View {
        Form {
            Section("Agent") {
                LabeledContent("Status", value: Self.text(for: status))
                if status == .requiresApproval {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let problem {
                    Text(problem).foregroundStyle(.red)
                }
                Button(status == .enabled ? "Remove the Agent" : "Add the Agent") {
                    change(add: status != .enabled)
                }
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
            // macOS reports an agent never added as `.notFound`, not
            // `.notRegistered`; a plist really missing fails the add, which
            // the window shows.
            if status == .notRegistered || status == .notFound { change(add: true) }
        }
    }

    private func change(add: Bool) {
        do {
            if add {
                try Agent.service.register()
            } else {
                try Agent.service.unregister()
            }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        status = Agent.service.status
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
