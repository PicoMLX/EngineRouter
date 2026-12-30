#if os(macOS)
import Darwin
import EngineRouter
import Foundation
import Synchronization

/// The messages a client and a server exchange, and how they travel.
///
/// A message in either direction is a 4-byte big-endian length followed by
/// that many bytes of JSON, as with the vmlx helper. Every request carries an
/// ID, and the server's answers carry the same one. A request that streams,
/// such as a generation, is answered with any number of events and then one
/// message that ends it.
///
/// The client and the server may come from different builds, so the first
/// request says which version of these messages the client speaks, and the
/// client refuses a server that speaks another. Change ``contractVersion``
/// with any change here that an older peer can't read, including a change to
/// the coded form of the engine types the messages carry. Each side answers a
/// message it can't read with its own version, so a peer of another version
/// learns why instead of waiting. Whatever else changes, keep these where
/// they are: each message's `id`, and the version in the answer to `hello`
/// (`result.hello.contractVersion`) and in `result.unreadable.contractVersion`.
enum RemoteContract {
    static let contractVersion = 1
    static let maximumFrameBytes = 64 << 20
}

/// The code-signing requirement for the apps of one team, for either side of
/// a connection to check the other with.
///
/// It accepts the team's own certificates: Apple Development, and the
/// Developer ID an engine app ships with. Apple re-signs App Store and
/// TestFlight builds using different certificates. Restrict both to the
/// listed signing identifiers and check the team entitlement for TestFlight.
///
/// - Parameters:
///   - team: The team's ID, such as `ABCDE12345`.
///   - appStoreIdentifiers: The bundle identifiers of the team's apps that
///     ship through the App Store or TestFlight. A client of the engine app passes
///     none.
public func codeSigningRequirement(team: String, appStoreIdentifiers: [String] = []) -> String {
    let teamCertificate = "certificate leaf[subject.OU] = \"\(team)\""
    guard !appStoreIdentifiers.isEmpty else { return "anchor apple generic and \(teamCertificate)" }
    let identifiers = appStoreIdentifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
    let appStore = "certificate leaf[field.1.2.840.113635.100.6.1.9] exists"
    let testFlight = "certificate leaf[field.1.2.840.113635.100.6.1.25.1] exists"
        + " and entitlement[\"com.apple.developer.team-identifier\"] = \"\(team)\""
    return "anchor apple generic and (\(teamCertificate) or "
        + "((\(identifiers)) and (\(appStore) or (\(testFlight)))))"
}

/// What a server says about one of its engines, when a client connects.
public struct RemoteEngineDescription: Codable, Equatable, Sendable {
    /// Non-nil only on the companion boundary. An empty library is still ID-only.
    public var library: [LibraryModel]?
    /// Optional for earlier companions. Preserve unknown future values on the wire.
    public var libraryStatus: String?
    public var name: String
    public var buildInfo: EngineBuildInfo?
    public var modelSupport: EngineModelSupport?
    public var samplingSettings: Set<SamplingSetting>
    public var isExclusive: Bool
    public var acceptsMemoryLimit: Bool

    /// Older vMLX records advertised concurrent models even though the
    /// helper has one memory pool and no per-model memory limits.
    var requiresExclusiveUse: Bool { isExclusive || name == "vmlx" || name == "magnitude" }

    /// What `engine` reports about itself. A ``ProcessEngine`` takes this
    /// from a record, so nothing loads the engine to list it.
    public init(_ engine: any InferenceEngine) {
        library = (engine as? any LibraryEngine)?.library
        libraryStatus = (engine as? any LibraryEngine)?.libraryStatus?.rawValue
        name = engine.name
        buildInfo = engine.buildInfo
        modelSupport = engine.modelSupport
        samplingSettings = engine.samplingSettings
        isExclusive = engine.isExclusive
        acceptsMemoryLimit = engine.acceptsMemoryLimit
    }
}

/// A model an earlier connection of the same app left, which the engines'
/// process is still closing. Its memory isn't free until it has closed.
public struct ClosingModel: Codable, Equatable, Sendable {
    /// The engine the model is open on.
    public var engine: String
    public var model: EngineModel
    /// The limit the model opened with, if its engine takes one.
    public var memoryLimit: Int?

    public init(engine: String, model: EngineModel, memoryLimit: Int?) {
        self.engine = engine
        self.model = model
        self.memoryLimit = memoryLimit
    }
}

/// A client's request. `model` is the number the server gave an open model.
struct RemoteRequest: Codable, Equatable, Sendable {
    enum Call: Codable, Equatable, Sendable {
        /// `app` names the app connecting, such as its bundle identifier. The
        /// server serves one app at a time.
        case hello(contractVersion: Int, app: String)
        /// Answered once every model an earlier connection of the same app
        /// left has closed.
        case waitForClosingModels
        case canServe(engine: String, model: EngineModel)
        case loadBytes(engine: String, model: EngineModel)
        case minimumMemoryLimit(engine: String, model: EngineModel)
        case open(engine: String, model: EngineModel, memoryLimit: Int?)
        /// Lets the engine open the model again after it stopped opening it
        /// (`stoppedAfterCrashes`). Answered once it would.
        case resetCrashCount(engine: String, model: EngineModel)
        case tokenize(model: Int, text: String)
        case detokenize(model: Int, tokens: [Int])
        case generate(model: Int, request: EngineRequest)
        case chat(model: Int, request: ChatRequest)
        case countPromptTokens(model: Int, request: ChatRequest)
        /// Ends the generation or chat turn with this request ID. Not answered.
        case cancel(request: UInt64)
        case stopTokens(model: Int)
        case memory(model: Int)
        case trim(model: Int, bytes: Int)
        /// Answered once the model has closed and its memory is free.
        case close(model: Int)
    }

    var id: UInt64
    var call: Call
    /// On hello only. Version 1 peers can ignore the extra JSON key.
    var observeUpdates: Bool?
    var supportsLibraries: Bool?
    /// A registration check from the windowed app. Old agents ignore
    /// this key and answer with a normal greeting, or report a busy app.
    var registration: Registration?

    struct Registration: Codable, Equatable, Sendable {
        let version: String
        let bundlePath: String
    }
}

/// A server's answer to the request with the same ID.
struct RemoteReply: Codable, Equatable, Sendable {
    enum Result: Codable, Equatable, Sendable {
        /// The answer to `hello`: the messages and the app the server speaks
        /// for, its engines, and the models an earlier connection of the same
        /// app left that are still closing.
        case hello(contractVersion: Int, version: String, engines: [RemoteEngineDescription], closingModels: [ClosingModel])
        case bool(Bool)
        case number(Int)
        /// `isChat` says whether the model is a `ChatModel`.
        case opened(model: Int, acceptsStopTokens: Bool, isChat: Bool)
        case tokens([Int])
        case text(String)
        case stopTokens(Set<Int>?)
        case memory(EngineMemory)
        case done
        case engineEvent(EngineEvent)
        case chatEvent(ChatEvent)
        /// A generation or chat turn ended without finishing, as a cancelled one does.
        case ended
        case failure(RemoteFailure)
        /// The server couldn't read the request. It speaks this version of the messages.
        case unreadable(contractVersion: Int)
    }

    var id: UInt64
    var result: Result
    /// The hello reply acknowledges the subscription with the current
    /// state. Later, an id-zero notification asks the client to reconnect
    /// when idle. Older agents leave this nil and never send notifications.
    var updatePending: Bool?

    /// Whether this is the last answer to its request. Events leave a request
    /// running until the one that finishes it.
    var endsRequest: Bool {
        switch result {
        case .engineEvent(.tokens): false
        case .chatEvent(let event): if case .finished = event { true } else { false }
        default: true
        }
    }
}

/// Why a request failed. Errors that callers match on cross as themselves, so
/// a remote engine fails the way the same engine does in the app's process.
enum RemoteFailure: Codable, Equatable, Sendable {
    case router(RouterError)
    case remote(RemoteEngineError)
    /// Any other error, as its description.
    case message(String)

    init(_ error: any Error) {
        switch error {
        case let error as RouterError: self = .router(error)
        case RemoteEngineError.engine(let message): self = .message(message)
        // This server's own engine has gone, not the connection to it, so the
        // client hears that the engine's process ended.
        case RemoteEngineError.disconnected: self = .remote(.engineProcessEnded)
        case let error as RemoteEngineError: self = .remote(error)
        default: self = .message(String(describing: error))
        }
    }

    /// The error the client throws for it.
    var error: any Error {
        switch self {
        case .router(let error): error
        case .remote(let error): error
        case .message(let message): RemoteEngineError.engine(message)
        }
    }
}

/// What can be read from a message of any version: its request ID, and the
/// sender's version where a greeting or a refusal to read gives it.
struct UnreadableMessage: Decodable {
    var id: UInt64
    var contractVersion: Int?

    private enum Keys: String, CodingKey { case id, result, hello, unreadable, contractVersion }

    init(from decoder: any Decoder) throws {
        let message = try decoder.container(keyedBy: Keys.self)
        id = try message.decode(UInt64.self, forKey: .id)
        let result = try? message.nestedContainer(keyedBy: Keys.self, forKey: .result)
        let answer = (try? result?.nestedContainer(keyedBy: Keys.self, forKey: .hello))
            ?? (try? result?.nestedContainer(keyedBy: Keys.self, forKey: .unreadable))
        contractVersion = try? answer?.decode(Int.self, forKey: .contractVersion)
    }
}

/// Writes whole frames to a pipe, one at a time, from any thread.
final class FrameWriter: Sendable {
    private let handle: FileHandle
    private let writing = Mutex(())

    init(_ handle: FileHandle) {
        // A peer that has gone makes a write fail rather than raise SIGPIPE,
        // which would end the process.
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        self.handle = handle
    }

    /// Returns whether the frame was written: false when the message doesn't
    /// encode, is too large, or the peer has gone.
    @discardableResult
    func send(_ message: some Encodable) -> Bool {
        guard let body = try? JSONEncoder().encode(message), body.count <= RemoteContract.maximumFrameBytes else {
            return false
        }
        var frame = Data(capacity: body.count + 4)
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(body)
        return writing.withLock { _ in (try? handle.write(contentsOf: frame)) != nil }
    }

    func close() {
        writing.withLock { _ in try? handle.close() }
    }
}

/// Reads frames from `handle` on a thread of its own and hands each to
/// `frame`, in order. Calls `ended` once the pipe ends, or holds something
/// that isn't a frame.
func readFrames(
    from handle: FileHandle, threadName: String, _ frame: @escaping @Sendable (Data) -> Void,
    ended: @escaping @Sendable () -> Void
) {
    let reader = Thread {
        while let body = nextFrame(from: handle) { frame(body) }
        ended()
    }
    reader.name = threadName
    reader.start()
}

private func nextFrame(from handle: FileHandle) -> Data? {
    guard let header = read(4, from: handle) else { return nil }
    let length = header.reduce(0) { $0 << 8 | Int($1) }
    guard length <= RemoteContract.maximumFrameBytes else { return nil }
    return read(length, from: handle)
}

private func read(_ count: Int, from handle: FileHandle) -> Data? {
    var data = Data()
    while data.count < count {
        guard let chunk = try? handle.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
        data.append(chunk)
    }
    return data
}

/// The service an engine's process offers over XPC: it hands the process a
/// pair of pipes, and the messages then travel over those.
@objc(EngineRouterRemoteEngineXPC)
protocol RemoteEngineXPC {
    /// Serves one client: reads requests from `input` and writes answers to
    /// `output` until `input` ends. Replies once the session has started.
    func serve(input: FileHandle, output: FileHandle, reply: @escaping () -> Void)
}
#endif
