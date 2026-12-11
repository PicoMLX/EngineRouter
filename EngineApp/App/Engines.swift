import Darwin
import EngineRouter
import EngineRouterMLXServe
import EngineRouterRemote
import Foundation
import os

/// The engines this app can carry. The build embeds an engine's library in
/// the app's Frameworks folder when it has one; the engine record lists those.
enum Engines {
    private struct Kind: Sendable {
        let name: String
        /// The library's file name in the Frameworks folder.
        let library: String
        let make: @Sendable (URL) throws -> any InferenceEngine
    }

    private static let kinds = [
        Kind(name: "mlx-serve", library: "libPicoMlxServe.dylib") { try MLXServeEngine(libraryURL: $0) },
    ]

    private static let log = Logger(subsystem: "com.starlingprotocol.enginerouter", category: "engine")

    /// The engines whose library this build embedded.
    static var embedded: [String] {
        kinds.filter { FileManager.default.fileExists(atPath: libraryURL($0).path) }.map(\.name)
    }

    /// Serves engine `name` over standard input and output until the input
    /// ends: the agent has let go of it, or has ended. Then exits.
    static func serve(_ name: String, agentVersion: String?) -> Never {
        let output = answersOnly()
        Task {
            let engine: any InferenceEngine
            do {
                // An existing session can start a worker lazily after Sparkle
                // swaps the app. Its old engine record may no longer apply.
                if let agentVersion, agentVersion != AppVersion.current {
                    throw EngineAppError.updated
                }
                engine = try make(name)
            } catch {
                log.error("\(name, privacy: .public) didn't load: \(String(describing: error), privacy: .public)")
                engine = UnavailableEngine(name: name, reason: String(describing: error))
            }
            await EngineServer(engines: [engine], version: AppVersion.current)
                .serve(input: .standardInput, output: output)
            exit(0)
        }
        dispatchMain()
    }

    /// Writes how engine `name` describes itself to standard output, for the
    /// engine record, and exits. Fails when its library doesn't load.
    static func describe(_ name: String) -> Never {
        let output = answersOnly()
        do {
            let engine = try make(name)
            try output.write(contentsOf: JSONEncoder().encode(RemoteEngineDescription(engine)))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("\(name) didn't load: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func make(_ name: String) throws -> any InferenceEngine {
        guard let kind = kinds.first(where: { $0.name == name }) else { throw EngineAppError.unknownEngine(name) }
        return try kind.make(libraryURL(kind))
    }

    private static func libraryURL(_ kind: Kind) -> URL {
        Bundle.main.privateFrameworksURL!.appending(path: kind.library)
    }

    /// A copy of standard output for the answers alone. Anything an engine's
    /// library prints goes to standard error instead, so it can't break the
    /// answers' framing.
    private static func answersOnly() -> FileHandle {
        let answers = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        return answers
    }
}

/// The engines this build carries, as each describes itself. The app's build
/// writes it, so the agent lists the engines without loading any: an engine's
/// library sets limits for its whole process.
enum EngineRecord {
    static func read() -> [RemoteEngineDescription] {
        guard let url = Bundle.main.url(forResource: "engines", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else { return [] }
        return (try? JSONDecoder().decode([RemoteEngineDescription].self, from: data)) ?? []
    }

    /// Asks each embedded engine to describe itself, each in a process of its
    /// own, and writes the record to `url`. Exits, failing when an engine
    /// doesn't load.
    static func write(to url: URL) -> Never {
        do {
            let descriptions = try Engines.embedded.map(describe)
            try JSONEncoder().encode(descriptions).write(to: url)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("error: The engine record wasn't written: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func describe(_ name: String) throws -> RemoteEngineDescription {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--describe-engine", name]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw EngineAppError.notDescribed(name) }
        return try JSONDecoder().decode(RemoteEngineDescription.self, from: data)
    }
}

/// Stands in for an engine whose library didn't load in its process, so that
/// the app learns why when it opens a model, instead of losing the process.
private struct UnavailableEngine: InferenceEngine {
    let name: String
    let reason: String
    let isExclusive = false

    func canServe(_ model: EngineModel) async -> Bool { false }

    func loadBytes(_ model: EngineModel) async throws -> Int {
        throw RemoteEngineError.engine("\(name) didn't load: \(reason)")
    }

    func open(_ model: EngineModel) async throws -> any LoadedModel {
        throw RemoteEngineError.engine("\(name) didn't load: \(reason)")
    }
}

enum EngineAppError: Error, CustomStringConvertible {
    case updated
    case unknownEngine(String)
    case notDescribed(String)

    var description: String {
        switch self {
        case .updated: "EngineRouter was updated. Reconnect to load the new engines."
        case .unknownEngine(let name): "This app has no engine named \(name)."
        case .notDescribed(let name): "\(name) didn't describe itself; its library may not have loaded."
        }
    }
}

enum AppVersion {
    /// The app's version and build, such as `0.1.0 (1)`.
    static var current: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
