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
    private static var service: SMAppService { .agent(plistName: "com.starlingprotocol.enginerouter.agent.plist") }

    /// The agent's status, asked off the main thread like ``change(add:)``.
    @concurrent static func status() async -> SMAppService.Status { service.status }

    /// Adds or removes the agent. Off the main thread: adding checks the
    /// app's signature, which macOS flags when it blocks the window.
    @concurrent static func change(add: Bool) async throws {
        if add {
            try service.register()
        } else {
            try await service.unregister()
        }
    }

    /// Our team, whose Developer ID and Apple Development certificates sign Pico.
    private static let team = "TPKP4XK352"
    /// Pico's own apps, which Apple signs for the App Store with a
    /// certificate that doesn't name our team.
    private static let picoIdentifiers = ["com.starlingprotocol.PicoServer", "com.starlingprotocol.Pico"]
    private static let log = Logger(subsystem: "com.starlingprotocol.enginerouter", category: "agent")

    @MainActor private static var listening: (NSXPCListener, EngineListener)?
    @MainActor private static var bundleMonitor: DispatchSourceFileSystemObject?

    static func run() -> Never {
        Task { @MainActor in
            let record = ProcessRecord(url: supportFolder.appending(path: "engine-processes.json"))
            let version = AppVersion.current
            let engines = EngineRecord.read().map { description in
                ProcessEngine(description) {
                    try EngineProcess.start(
                        executable: Bundle.main.executableURL!, arguments: ["--engine", description.name, version],
                        record: record)
                }
            }
            let server = EngineServer(engines: engines, version: version)
            let delegate = EngineListener(
                server: server,
                codeSigningRequirement: codeSigningRequirement(team: team, appStoreIdentifiers: picoIdentifiers))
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

    private static var supportFolder: URL {
        URL.applicationSupportDirectory.appending(path: "com.starlingprotocol.enginerouter")
    }
}
