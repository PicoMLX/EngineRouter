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
    static var service: SMAppService { .agent(plistName: "com.starlingprotocol.enginerouter.agent.plist") }

    /// Our team, whose Developer ID and Apple Development certificates sign Pico.
    private static let team = "TPKP4XK352"
    /// Pico's own apps, which Apple signs for the App Store with a
    /// certificate that doesn't name our team.
    private static let picoIdentifiers = ["com.starlingprotocol.PicoServer", "com.starlingprotocol.Pico"]
    private static let log = Logger(subsystem: "com.starlingprotocol.enginerouter", category: "agent")

    @MainActor private static var listening: (NSXPCListener, EngineListener)?

    static func run() -> Never {
        Task { @MainActor in
            let record = ProcessRecord(url: supportFolder.appending(path: "engine-processes.json"))
            // An agent that crashed left its engines' processes closing their
            // models. Pico counts their memory as taken until they have exited.
            await record.waitForEarlierProcesses(grace: .seconds(30))
            let engines = EngineRecord.read().map { description in
                ProcessEngine(description) {
                    try EngineProcess.start(
                        executable: Bundle.main.executableURL!, arguments: ["--engine", description.name],
                        record: record)
                }
            }
            let server = EngineServer(engines: engines, version: AppVersion.current)
            let delegate = EngineListener(
                server: server,
                codeSigningRequirement: codeSigningRequirement(team: team, appStoreIdentifiers: picoIdentifiers))
            let listener = NSXPCListener(machServiceName: machServiceName)
            listener.delegate = delegate
            listener.resume()
            listening = (listener, delegate)
            log.info("Serving \(engines.map(\.name), privacy: .public) as \(machServiceName, privacy: .public)")
        }
        dispatchMain()
    }

    private static var supportFolder: URL {
        URL.applicationSupportDirectory.appending(path: "com.starlingprotocol.enginerouter")
    }
}
