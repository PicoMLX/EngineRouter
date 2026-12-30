import Darwin
import EngineRouter
import EngineRouterLocalCode
import EngineRouterMLXServe
import EngineRouterRemote
import EngineRouterTensorFold
import EngineRouterVMLX
import Foundation
import Metal
import os

/// Only these fixed paths in the signed companion can supply an engine.
enum Engines {
    private enum Kind: String, CaseIterable {
        case mlxServe = "mlx-serve"
        case tensorFold = "tensorfold"
        case magnitude
        case layr
        case splash
        case vmlx
        case localCode = "local-code"

        // The Swift host also runs on macOS 15. A newer Metal library
        // bundled on the build Mac must not appear on an older client.
        var supportedHere: Bool {
            switch self {
            case .mlxServe, .layr:
                if #available(macOS 26.2, *) { return true }
                return false
            case .tensorFold:
                if #available(macOS 26.0, *) { return true }
                return false
            case .localCode:
                if #available(macOS 27, *) { return true }
                return false
            case .splash:
                if #available(macOS 26.4, *) { return MTLCreateSystemDefaultDevice()?.supportsFamily(.apple9) == true }
                return false
            case .magnitude, .vmlx: return true
            }
        }

        var url: URL {
            switch self {
            case .mlxServe: Bundle.main.privateFrameworksURL!.appending(path: "libPicoMlxServe.dylib")
            case .tensorFold: Bundle.main.privateFrameworksURL!.appending(path: "libPicoTensorFold.dylib")
            case .magnitude, .layr, .splash:
                Bundle.main.bundleURL.appending(path: "Contents/Helpers/enginerouter-\(rawValue)")
            case .vmlx: Bundle.main.bundleURL.appending(path: "Contents/Helpers/enginerouter-vmlx-helper")
            case .localCode: Bundle.main.privateFrameworksURL!.appending(path: "PicoLocalCodeNative.dylib")
            }
        }

        /// These workers speak the same protocol themselves. Replace this process
        /// before redirecting stdout so the agent's pipes, PID, crash tracking
        /// and cancellation all refer to the actual worker.
        func start(describe: Bool) async throws -> any InferenceEngine {
            switch self {
            case .mlxServe: return try MLXServeEngine(libraryURL: url)
            case .localCode:
                let engine = try LocalCodeEngine(libraryURL: url)
                guard engine.modelSupport != nil else {
                    throw LocalCodeError.library("Local Code needs a native library with chat support.")
                }
                return engine
            case .tensorFold:
                let engine = try TensorFoldEngine(libraryURL: url)
                guard engine.modelSupport != nil else {
                    throw TensorFoldError.library("Rebuild TensorFold with the companion's model and stop-token support.")
                }
                return engine
            case .magnitude, .layr, .splash:
                let path = url.path
                if self == .magnitude {
                    let cache = URL.cachesDirectory.appending(path: "EngineRouter/Magnitude")
                    guard setenv("PICO_MAGNITUDE_CACHE", cache.path, 1) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                let arguments = [strdup(path), strdup(describe ? "--describe-engine" : "--serve-engine"), nil]
                defer { arguments.forEach { free($0) } }
                execv(path, arguments)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            case .vmlx:
                // Standalone --engine and build-time description only.
                // The agent supervises the helper directly in startWorker.
                let engine = try await VMLXEngine(helperURL: url, onUnexpectedExit: { _exit(1) })
                guard engine.modelSupport != nil else {
                    throw VMLXError.launch("Rebuild vMLX using Helpers/VMLX/build.sh.")
                }
                return engine
            }
        }
    }

    private static let log = Logger(subsystem: "com.starlingprotocol.enginerouter", category: "engine")

    static func title(for name: String) -> String {
        switch Kind(rawValue: name) {
        case .tensorFold: "TensorFold"
        case .magnitude: "Magnitude"
        case .layr: "Layr MLXFast"
        case .splash: "Splash"
        case .vmlx: "vMLX"
        case .localCode: "Local Code"
        case .mlxServe, nil: name
        }
    }

    /// The engines this build embedded, in picker order.
    static var embedded: [String] {
        Kind.allCases.filter { FileManager.default.fileExists(atPath: $0.url.path) }.map(\.rawValue)
    }

    static func supportedHere(_ name: String) -> Bool {
        Kind(rawValue: name)?.supportedHere == true
    }

    /// The host can be universal while a helper or native library is thin.
    /// Inspect the signed files without loading any native engine.
    static func hasCompatibleBinary(_ name: String) -> Bool {
        guard let kind = Kind(rawValue: name) else { return false }
        return supportsCurrentArchitecture(at: kind.url)
    }

    static func supportsCurrentArchitecture(at url: URL) -> Bool {
        guard let types = CFBundleCopyExecutableArchitecturesForURL(url as CFURL) as? [Int32] else { return false }
        #if arch(arm64)
        return types.contains(CPU_TYPE_ARM64)
        #elseif arch(x86_64)
        return types.contains(CPU_TYPE_X86_64)
        #else
        return false
        #endif
    }

    static func startWorker(_ name: String, version: String, record: ProcessRecord, folders: [URL]) throws -> EngineProcess {
        if Kind(rawValue: name) == .vmlx {
            // This child doesn't run our --engine entry point. Check the
            // bundle on disk as it may have been replaced since agent launch.
            let info = Bundle.main.bundleURL.appending(path: "Contents/Info.plist")
            guard let data = try? Data(contentsOf: info),
                let fields = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                AppVersion.string(from: fields) == version
            else { throw EngineAppError.updated }
            let helper = try EngineProcess.start(executable: Kind.vmlx.url, arguments: [], record: record, folders: folders)
            return VMLXEngine.supervised(helper, version: version)
        }
        return try EngineProcess.start(
            executable: Bundle.main.executableURL!, arguments: ["--engine", name, version], record: record, folders: folders)
    }

    /// Serves engine `name` over standard input and output until the input
    /// ends: the agent has let go of it, or has ended. Then exits.
    static func serve(_ name: String, agentVersion: String?) -> Never {
        let output = answersOnly(for: name)
        Task {
            // exec workers must redeem their grants in the final executable.
            let grants: [URL]
            switch Kind(rawValue: name) {
            case .magnitude, .layr, .splash: grants = []
            default:
                do { grants = try WorkerAccess.receive() }
                catch { exit(EX_NOPERM) }
            }
            defer { withExtendedLifetime(grants) {} }
            let engine: any InferenceEngine
            do {
                // An existing session can start a worker lazily after Sparkle
                // swaps the app. Its old engine record may no longer apply.
                if let agentVersion, agentVersion != AppVersion.current {
                    throw EngineAppError.updated
                }
                engine = try await make(name, describe: false)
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
        let output = answersOnly(for: name)
        Task {
            do {
                let engine = try await make(name, describe: true)
                try output.write(contentsOf: JSONEncoder().encode(RemoteEngineDescription(engine)))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(name) didn't load: \(error)\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func make(_ name: String, describe: Bool) async throws -> any InferenceEngine {
        guard let kind = Kind(rawValue: name) else { throw EngineAppError.unknownEngine(name) }
        // A build Mac can package Splash for a newer GPU. Describing the
        // worker only reads metadata. Keep the hardware check for serving.
        if describe, kind == .splash, #available(macOS 26.4, *) {
            return try await kind.start(describe: true)
        }
        guard kind.supportedHere else { throw EngineAppError.unsupported(name) }
        return try await kind.start(describe: describe)
    }

    /// A copy of standard output for the answers alone. Anything an engine's
    /// library prints goes to standard error instead, so it can't break the
    /// answers' framing.
    private static func answersOnly(for name: String) -> FileHandle {
        switch Kind(rawValue: name) {
        case .magnitude, .layr, .splash: return .standardOutput
        default: break
        }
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
        return decode(data).filter { Engines.hasCompatibleBinary($0.name) }
    }

    static func decode(_ data: Data) -> [RemoteEngineDescription] {
        let record = (try? JSONDecoder().decode([RemoteEngineDescription].self, from: data)) ?? []
        return record.filter { Engines.supportedHere($0.name) }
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
        return try decodeDescription(data, for: name)
    }

    static func decodeDescription(_ data: Data, for name: String) throws -> RemoteEngineDescription {
        let description = try JSONDecoder().decode(RemoteEngineDescription.self, from: data)
        guard description.name == name else { throw EngineAppError.notDescribed(name) }
        return description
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
    case unsupported(String)
    case notDescribed(String)

    var description: String {
        switch self {
        case .updated: "EngineRouter was updated. Reconnect to load the new engines."
        case .unknownEngine(let name): "This app has no engine named \(name)."
        case .unsupported("splash"): "Splash needs an M3 or newer and macOS 26.4 or later."
        case .unsupported(let name): "\(Engines.title(for: name)) needs a newer version of macOS."
        case .notDescribed(let name): "\(name) didn't describe itself; its library may not have loaded."
        }
    }
}

enum AppVersion {
    /// The app's version and build, such as `0.1.0 (1)`.
    static var current: String { string(from: Bundle.main.infoDictionary ?? [:]) }

    static func string(from info: [String: Any]) -> String {
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
