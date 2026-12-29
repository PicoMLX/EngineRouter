import EngineRouterRemote
import Foundation
import os
import ServiceManagement

/// The launch agent Pico connects to. launchd starts it when Pico looks up its
/// Mach service; it serves each engine the build carries from a process of
/// its own, which it starts when a model on that engine opens.
enum Agent {
    /// Named under Pico's app group: a sandboxed app can only look up a
    /// service whose name starts with one of its groups.
    static let machServiceName = "group.com.starlingprotocol.pico.engines"
    private static var processRecord: ProcessRecord {
        ProcessRecord(url: supportFolder.appending(path: "engine-processes.json"))
    }

    /// Only the window uses Service Management. Its signature checks can block.
    @MainActor final class RegistrationService: AgentService {
        nonisolated private static var service: SMAppService {
            .agent(plistName: "com.starlingprotocol.enginerouter.agent.plist")
        }

        var removedByUser: Bool {
            get { UserDefaults.standard.bool(forKey: "agentRemovedByUser") }
            set { UserDefaults.standard.set(newValue, forKey: "agentRemovedByUser") }
        }

        @concurrent func hasRunningWorkers() async -> Bool { processRecord.hasRunningProcesses }
        @concurrent func status() async -> SMAppService.Status { Self.service.status }
        @concurrent func register() async throws { try Self.service.register() }
        @concurrent func unregister() async throws { try await Self.service.unregister() }

        func matchesRunningAgent() async throws -> Bool {
            try await RemoteEngines.checkAgent(
                machServiceName: machServiceName,
                codeSigningRequirement: codeSigningRequirement(team: team) + #" and identifier "com.starlingprotocol.enginerouter""#,
                version: AppVersion.current)
        }
    }

    /// Our team, whose Developer ID and Apple Development certificates sign Pico.
    private static let team = "TPKP4XK352"
    /// Pico apps that Apple re-signs for the Mac App Store and TestFlight.
    private static let picoIdentifiers = ["com.starlingprotocol.PicoServer", "com.starlingprotocol.Pico"]
    private static let log = Logger(subsystem: "com.starlingprotocol.enginerouter", category: "agent")

    @MainActor private static var listening: (NSXPCListener, EngineListener)?
    @MainActor private static var libraryMonitor: DispatchSourceFileSystemObject?
    @MainActor private static var bundleMonitor: DispatchSourceFileSystemObject?

    static func run() -> Never {
        Task { @MainActor in
            let record = processRecord
            let version = AppVersion.current
            let settings = (try? LibrarySettings.read()) ?? LibrarySettings()
            let engines = await Task.detached {
                EngineRecord.read().map { description in
                    let selection = settings.folders[description.name]
                    let root = selection?.models.flatMap { try? LibraryAccess($0) }
                    let cache = selection?.cache.flatMap { try? LibraryAccess($0) }
                    let entries = root.map { LibraryEntry.scan($0.url, cache: cache?.url, engine: description) } ?? []
                    let worker = ProcessEngine(description) {
                        try Engines.startWorker(description.name, version: version, record: record,
                                                folders: [root?.url, cache?.url].compactMap { $0 })
                    }
                    return CompanionEngine(worker: worker, entries: entries)
                }
            }.value
            let server = EngineServer(engines: engines, version: version)
            let delegate = EngineListener(
                server: server,
                codeSigningRequirement: codeSigningRequirement(team: team, appStoreIdentifiers: picoIdentifiers))
            watchLibraries(settings, delegate: delegate)
            watchForReplacement(of: Bundle.main.bundleURL, delegate: delegate)
            // An agent that crashed left its engines' processes closing their
            // models. Pico counts their memory as taken until they have exited.
            await record.waitForEarlierProcesses(grace: .seconds(30))
            let listener = NSXPCListener(machServiceName: machServiceName)
            listener.delegate = delegate
            listener.resume()
            listening = (listener, delegate)
            log.info("Serving \(engines.map(\.name), privacy: .public) as \(machServiceName, privacy: .public)")
        }
        dispatchMain()
    }

    /// Sparkle replaces the whole bundle when the windowed app quits. The
    /// agent can outlive it. Finish serving Pico before letting launchd
    /// start the new executable on the next connection.
    @MainActor private static func watchForReplacement(of bundle: URL, delegate: EngineListener) {
        let descriptor = open(bundle.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            log.error("Could not watch the app bundle for replacement")
            exit(1)
        }
        let monitor = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.rename, .delete, .revoke], queue: .main)
        monitor.setCancelHandler { close(descriptor) }
        monitor.setEventHandler {
            bundleMonitor?.cancel()
            delegate.drain { exit(0) }
        }
        bundleMonitor = monitor
        monitor.activate()
    }

    /// Atomic saves replace the settings file. Watch its parent, ignoring
    /// the process record and other unrelated writes in the same directory.
    @MainActor private static func watchLibraries(_ initial: LibrarySettings, delegate: EngineListener) {
        try? FileManager.default.createDirectory(at: supportFolder, withIntermediateDirectories: true)
        let fd = open(supportFolder.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let monitor = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        let check: @Sendable () -> Void = {
            guard let current = try? LibrarySettings.read(), current.revision != initial.revision else { return }
            delegate.drain { exit(0) }
        }
        monitor.setCancelHandler { close(fd) }
        monitor.setEventHandler(handler: check)
        monitor.setRegistrationHandler(handler: check)
        monitor.activate()
        libraryMonitor = monitor
    }

    private static var supportFolder: URL {
        URL.applicationSupportDirectory.appending(path: "com.starlingprotocol.enginerouter")
    }
}
