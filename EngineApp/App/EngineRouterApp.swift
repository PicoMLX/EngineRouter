import UniformTypeIdentifiers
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
    @State private var libraries = LibrarySettings()
    @State private var issue: String?
    @State private var counts: [String: Int] = [:]
    @State private var statuses: [String: EngineLibraryStatus] = [:]
    @State private var expanded: Set<String> = []
    @State private var choosing: String?
    @State private var cache = false
    @State private var importing = false

    var body: some View {
        ScrollViewReader { scroll in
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
                        DisclosureGroup(isExpanded: Binding(
                            get: { expanded.contains(engine.name) },
                            set: { open in
                                if open { expanded.insert(engine.name) } else { expanded.remove(engine.name) }
                            }
                        )) {
                            folder(engine.name, cache: false)
                            if libraries.folders[engine.name]?.models != nil {
                                folder(engine.name, cache: true)
                                Text("Add a cache folder if this library links to files elsewhere, such as the Hugging Face cache.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } label: {
                            LabeledContent(Engines.title(for: engine.name)) {
                                if let count = counts[engine.name] {
                                    Text("\(count) models")
                                } else {
                                    Text(engine.buildInfo.map(Self.text(for:)) ?? "Choose a folder")
                                }
                            }
                        }
                        .id(engine.name)
                    }
                }
                if !engines.isEmpty {
                    Section {
                        Button("Rescan Libraries") { save(libraries) }
                        Text("Choose a checkpoint or model library for each engine. Files stay in place. Pico refreshes after active requests finish.")
                            .foregroundStyle(.secondary).font(.caption)
                    }
                }
                if let updates {
                    UpdatePreferences(updates: updates)
                }
            }
            .formStyle(.grouped)
            .frame(width: 510, height: 560)
            .onOpenURL { url in
                guard let name = EngineLibraryLink.engine(in: url),
                      engines.contains(where: { $0.name == name }) else { return }
                expanded.insert(name)
                scroll.scrollTo(name, anchor: .center)
            }
        }
        .task {
            do { libraries = try LibrarySettings.read() }
            catch { issue = error.localizedDescription }
        }
        .task(id: libraries.revision) {
            let settings = libraries
            let records = engines
            let result = await Task.detached {
                var counts: [String: Int] = [:]
                var statuses: [String: EngineLibraryStatus] = [:]
                for engine in records {
                    let library = EngineLibrary(selection: settings.folders[engine.name], engine: engine)
                    statuses[engine.name] = library.status
                    if library.status != .noFolder { counts[engine.name] = library.entries.count }
                }
                return (counts, statuses)
            }.value
            if !Task.isCancelled { (counts, statuses) = result }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { result in
            guard let choosing else { return }
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                var copy = libraries
                let folder = try LibrarySettings.Folder(url)
                if cache { copy.folders[choosing, default: .init()].cache = folder }
                else { copy.folders[choosing, default: .init()].models = folder }
                save(copy)
            } catch { issue = error.localizedDescription }
        }
        .alert("Couldn’t set the model folder", isPresented: Binding(
            get: { issue != nil }, set: { if !$0 { issue = nil } }
        )) { Button("OK") { issue = nil } } message: { Text(issue ?? "") }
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

    private func save(_ settings: LibrarySettings) {
        var copy = settings
        copy.revision = UUID()
        do {
            try copy.save()
            libraries = copy
        } catch { issue = error.localizedDescription }
    }

    private func folder(_ name: String, cache: Bool) -> some View {
        let folder = cache ? libraries.folders[name]?.cache : libraries.folders[name]?.models
        return LabeledContent {
            Button("Choose…") {
                choosing = name
                self.cache = cache
                importing = true
            }
            if folder != nil {
                Button("Remove") {
                    var copy = libraries
                    if cache { copy.folders[name]?.cache = nil }
                    else { copy.folders[name] = nil }
                    save(copy)
                }
            }
        } label: {
            Text(cache ? "Linked cache" : "Models")
            if let folder {
                Text(verbatim: folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
            }
            if cache && statuses[name] == .cacheUnavailable {
                Text("Choose the cache folder that contains the linked files.").foregroundStyle(.orange)
            } else if !cache && statuses[name] == .folderUnavailable {
                Text("Can’t read the model folder. Choose it again to restore access.").foregroundStyle(.orange)
            } else if !cache && statuses[name] == .empty {
                Text("No compatible models found. Check the model format.").foregroundStyle(.orange)
            }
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
