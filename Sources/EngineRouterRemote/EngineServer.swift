#if os(macOS)
import EngineRouter
import Foundation
import Synchronization
import XPC

/// A companion endpoint advertises only registrations it owns. Workers keep
/// the original token protocol, including the Rust and vMLX helpers.
public protocol LibraryEngine: InferenceEngine {
    var library: [LibraryModel] { get }
    var libraryStatus: EngineLibraryStatus? { get }
    func resetCrashCount(of model: EngineModel) async
}

public extension LibraryEngine {
    var libraryStatus: EngineLibraryStatus? { nil }
}

/// Serves engines to clients in other processes, which reach them through
/// ``RemoteEngines``.
///
/// It serves one app at a time: each app keeps its own account of the
/// machine's memory, and two would grant the same free memory twice. The
/// first app to connect holds the server. Another is refused until the first
/// has no connection left and every model it opened has closed, because a
/// model can still be closing after its app's connection ends. When the app
/// that holds it connects again, it learns which of its models are still
/// closing.
///
/// Each connection is a session of its own, over a pair of pipes. The models
/// it opens are its own, and they close when its side of the pipe ends.
public actor EngineServer {
    private struct OpenModel {
        let session: Int
        let app: String
        let engine: String
        let model: EngineModel
        let memoryLimit: Int?
        /// Nil while the engine opens the model.
        var loaded: (any LoadedModel)?
        /// Set once the model has begun to close. It takes no more requests,
        /// and every close of it waits for this one.
        var closing: Task<Void, Never>?
    }

    private struct ClosingWaiter {
        let app: String
        let session: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    nonisolated let engines: [String: any InferenceEngine]
    private let descriptions: [RemoteEngineDescription]
    private let version: String
    /// The app each session serves, from its greeting until its pipe ends.
    private var sessions: [Int: String] = [:]
    private var nextSession = 1
    private var models: [Int: OpenModel] = [:]
    private var nextHandle = 1
    private var closingWaiters: [ClosingWaiter] = []
    private var updating = false
    private var updateObservers: [Int: FrameWriter] = [:]

    /// - Parameters:
    ///   - engines: The engines to serve. A client names an engine by its
    ///     name, so only the first of a name is served, and announced.
    ///   - version: The version of the app that serves them, which clients
    ///     can show.
    public init(engines: [any InferenceEngine], version: String) {
        var served: [String: any InferenceEngine] = [:]
        var descriptions: [RemoteEngineDescription] = []
        for engine in engines where served[engine.name] == nil {
            served[engine.name] = engine
            descriptions.append(RemoteEngineDescription(engine))
        }
        self.engines = served
        self.descriptions = descriptions
        self.version = version
    }

    /// Serves one client: reads its requests from `input` and writes the
    /// answers to `output` until `input` ends. Then it cancels the client's
    /// requests, closes every model the client opened and returns.
    ///
    /// A process that a host starts for its engines calls this with its
    /// standard input and output.
    public nonisolated func serve(input: FileHandle, output: FileHandle) async {
        let writer = FrameWriter(output)
        let session = ServerSession(server: self, id: await newSession(), writer: writer)
        let (requests, continuation) = AsyncStream<RemoteRequest>.makeStream()
        readFrames(from: input, threadName: "enginerouter.remote.server") { frame in
            if let request = try? JSONDecoder().decode(RemoteRequest.self, from: frame) {
                continuation.yield(request)
            } else if let message = try? JSONDecoder().decode(UnreadableMessage.self, from: frame) {
                // Perhaps from a client of another version: say which this server speaks.
                writer.send(RemoteReply(
                    id: message.id, result: .unreadable(contractVersion: RemoteContract.contractVersion)))
            }
        } ended: {
            continuation.finish()
        }
        for await request in requests { await session.handle(request) }
        await session.end()
    }

    private func newSession() -> Int {
        defer { nextSession += 1 }
        return nextSession
    }

    /// A probe never acquires a session or receives model information.
    func checkRegistration(_ expected: RemoteRequest.Registration) -> RemoteReply.Result {
        if !updating, expected.version == version,
           expected.bundlePath == Bundle.main.bundleURL.resolvingSymlinksInPath().path {
            return .bool(true)
        }
        if let holder = sessions.values.first ?? models.values.first?.app {
            return .failure(.remote(.heldByAnotherApp(holder)))
        }
        return .bool(false)
    }

    /// Lets the session serve `app`, unless another app holds the server.
    func admit(session: Int, app: String) -> RemoteReply.Result {
        if let holder = sessions.values.first ?? models.values.first?.app, holder != app {
            return .failure(.remote(.heldByAnotherApp(holder)))
        }
        sessions[session] = app
        return .hello(
            contractVersion: RemoteContract.contractVersion, version: version, engines: descriptions,
            closingModels: closingModels(of: app, besides: session).map {
                ClosingModel(engine: $0.engine, model: $0.model, memoryLimit: $0.memoryLimit)
            })
    }

    /// The models of `app` that sessions other than `session` left.
    private func closingModels(of app: String, besides session: Int) -> [OpenModel] {
        models.values.filter { $0.app == app && $0.session != session && sessions[$0.session] == nil }
    }

    /// Only clients opting in at hello may receive an unsolicited frame.
    /// A session accepted just before drain sees the update in its greeting.
    func observeUpdates(session: Int, writer: FrameWriter) -> Bool {
        if !updating { updateObservers[session] = writer }
        return updating
    }

    /// Tell subscribed clients to disconnect once idle. Existing requests
    /// can finish. For an XPC listener, use EngineListener.drain instead.
    public func announceUpdate() {
        updating = true
        for writer in updateObservers.values {
            writer.send(RemoteReply(id: 0, result: .done, updatePending: true))
        }
        updateObservers.removeAll()
    }

    /// Counts a model the engine is about to open, and returns its number.
    /// From now until it fails to open or has closed, it holds the server for
    /// its app, even after the session ends: the engine may already be taking
    /// memory for it.
    func beginOpen(session: Int, app: String, engine: String, model: EngineModel, memoryLimit: Int?) -> Int {
        let handle = nextHandle
        nextHandle += 1
        models[handle] = OpenModel(session: session, app: app, engine: engine, model: model, memoryLimit: memoryLimit)
        return handle
    }

    func opened(_ handle: Int, _ loaded: any LoadedModel) {
        models[handle]?.loaded = loaded
    }

    /// The model `handle` names, if `session` opened it and it isn't closing.
    func model(_ handle: Int, session: Int) -> (any LoadedModel)? {
        guard let open = models[handle], open.session == session, open.closing == nil else { return nil }
        return open.loaded
    }

    /// Starts closing the model, for the session that opened it, and returns
    /// the close, which ends once the model's memory is free. A model already
    /// closing returns the close under way.
    func beginClose(_ handle: Int, session: Int) -> Task<Void, Never>? {
        guard let open = models[handle], open.session == session, let loaded = open.loaded else { return nil }
        if let closing = open.closing { return closing }
        let closing = Task {
            await loaded.close()
            closed(handle)
        }
        models[handle]?.closing = closing
        return closing
    }

    /// The model has closed, or failed to open, and its memory is free.
    func closed(_ handle: Int) {
        models[handle] = nil
        closingWaiters.removeAll { waiter in
            guard closingModels(of: waiter.app, besides: waiter.session).isEmpty else { return false }
            waiter.continuation.resume()
            return true
        }
    }

    /// Returns once every model `app`'s other sessions left has closed.
    func waitForClosingModels(app: String, session: Int) async {
        guard !closingModels(of: app, besides: session).isEmpty else { return }
        await withCheckedContinuation { continuation in
            closingWaiters.append(ClosingWaiter(app: app, session: session, continuation: continuation))
        }
    }

    /// The session's pipe has ended. Its models now count as closing.
    func endSession(_ session: Int) {
        sessions[session] = nil
        updateObservers[session] = nil
        // Nothing waits for a session that has gone. Two sessions waiting on
        // each other's models would otherwise never end.
        closingWaiters.removeAll { waiter in
            guard waiter.session == session else { return false }
            waiter.continuation.resume()
            return true
        }
    }

    /// Starts closing every model the session opened, and returns the closes.
    func closeModels(of session: Int) -> [Task<Void, Never>] {
        models.filter { $0.value.session == session }.keys.compactMap { beginClose($0, session: session) }
    }
}

/// Serves an ``EngineServer``'s engines to every client that connects over
/// XPC, each in a session of its own. Make one the delegate of the
/// `NSXPCListener` for the Mach service clients connect to, and keep it for
/// as long as the listener runs.
public final class EngineListener: NSObject, NSXPCListenerDelegate, RemoteEngineXPC, Sendable {
    private let server: EngineServer
    private let codeSigningRequirement: String
    private let accepting = Mutex(true)
    private let sessions = DispatchGroup()

    /// - Parameters:
    ///   - codeSigningRequirement: The signature a client must have, such as
    ///     ``codeSigningRequirement(team:appStoreIdentifiers:)`` gives.
    public init(server: EngineServer, codeSigningRequirement: String) {
        self.server = server
        self.codeSigningRequirement = codeSigningRequirement
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard accepting.withLock({ $0 }) else { return false }
        connection.setCodeSigningRequirement(codeSigningRequirement)
        connection.exportedInterface = NSXPCInterface(with: RemoteEngineXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    /// Refuse new sessions and call `completion` on the main queue once
    /// existing pipes have closed and their models have finished closing.
    public func drain(completion: @escaping @Sendable () -> Void) {
        accepting.withLock { $0 = false }
        Task { await server.announceUpdate() }
        sessions.notify(queue: .main, execute: completion)
    }

    func serve(input: FileHandle, output: FileHandle, reply: @escaping () -> Void) {
        // A connection accepted just before drain() can still ask for a
        // session. Admit it and count it in the same critical section.
        let admitted = accepting.withLock { accepting in
            if accepting { sessions.enter() }
            return accepting
        }
        guard admitted else {
            try? input.close()
            try? output.close()
            reply()
            return
        }
        // Once the reply is sent no message is in flight, and the system may
        // end an idle service; the session's transaction keeps it running.
        xpc_transaction_begin()
        reply()
        let server = server
        Task.detached { [sessions] in
            await server.serve(input: input, output: output)
            try? input.close()
            try? output.close()
            xpc_transaction_end()
            sessions.leave()
        }
    }
}

/// One client's connection: the app it serves, and its running requests.
actor ServerSession {
    private let server: EngineServer
    private let id: Int
    private let writer: FrameWriter
    /// Set once the server has let the session serve its app.
    private var app: String?
    /// Requests that stream, by request ID, so a cancel can end them.
    private var streams: [UInt64: Task<Void, Never>] = [:]
    /// Every request still running, so the session can end after them.
    private var running: [UInt64: Task<Void, Never>] = [:]

    init(server: EngineServer, id: Int, writer: FrameWriter) {
        self.server = server
        self.id = id
        self.writer = writer
    }

    /// Starts answering `request`. Requests are taken in the order they
    /// arrive, so a request after a close finds the model closed. Anything
    /// that waits on an engine runs in a task of its own, so a slow open
    /// doesn't hold up the others.
    func handle(_ request: RemoteRequest) async {
        let id = request.id
        if case .hello(let contractVersion, let app) = request.call {
            guard contractVersion == RemoteContract.contractVersion else {
                return reply(id, .unreadable(contractVersion: RemoteContract.contractVersion))
            }
            guard self.app == nil else { return reply(id, .failure(.message(ServerError.secondHello.description))) }
            if let expected = request.registration {
                return reply(id, await server.checkRegistration(expected))
            }
            if request.supportsLibraries != true, server.engines.values.contains(where: { $0 is any LibraryEngine }) {
                return reply(id, .failure(.message("Update Pico to use EngineRouter model libraries.")))
            }
            let greeting = await server.admit(session: self.id, app: app)
            if case .hello = greeting {
                self.app = app
                if request.observeUpdates == true {
                    let pending = await server.observeUpdates(session: self.id, writer: writer)
                    return reply(id, greeting, updatePending: pending)
                }
            }
            return reply(id, greeting)
        }
        guard let app else { return reply(id, .failure(.message(ServerError.noHello.description))) }
        let server = server
        let session = self.id
        // A token API must never bypass the companion's chat adapter.
        switch request.call {
        case .tokenize, .detokenize, .generate, .stopTokens:
            if server.engines.values.contains(where: { $0 is any LibraryEngine }) {
                return reply(id, .failure(.message("EngineRouter model libraries support chat only.")))
            }
        default: break
        }
        switch request.call {
        case .hello:
            break
        case .waitForClosingModels:
            run(id) {
                await server.waitForClosingModels(app: app, session: session)
                return .done
            }
        case .canServe(let name, let model):
            run(id, engine: name) { .bool(await $0.canServe(model)) }
        case .loadBytes(let name, let model):
            run(id, engine: name) { .number(try await $0.loadBytes(model)) }
        case .minimumMemoryLimit(let name, let model):
            run(id, engine: name) { .number(try await $0.minimumMemoryLimit(model)) }
        case .resetCrashCount(let name, let model):
            run(id, engine: name) { engine in
                // Only an engine that runs its models in a process of its own counts crashes.
                if let library = engine as? any LibraryEngine {
                    await library.resetCrashCount(of: model)
                } else {
                    await (engine as? ProcessEngine)?.resetCrashCount(of: model)
                }
                return .done
            }
        case .open(let name, let model, let memoryLimit):
            guard let engine = server.engines[name] else {
                return reply(id, .failure(.message(ServerError.unknownEngine(name).description)))
            }
            if let library = engine as? any LibraryEngine,
               !library.library.contains(where: { $0.reference == model }) {
                return reply(id, .failure(.message("Unknown EngineRouter model.")))
            }
            // Counted before the session takes its next request, so it holds
            // the server even if the session ends while the engine opens it.
            let handle = await server.beginOpen(
                session: session, app: app, engine: name, model: model, memoryLimit: memoryLimit)
            run(id) {
                do {
                    let loaded = try await engine.open(model, memoryLimit: memoryLimit)
                    await server.opened(handle, loaded)
                    return .opened(
                        model: handle, acceptsStopTokens: loaded.acceptsStopTokens, isChat: loaded is any ChatModel)
                } catch {
                    await server.closed(handle)
                    throw error
                }
            }
        case .tokenize(let handle, let text):
            await run(id, model: handle) { .tokens(try await $0.tokenize(text)) }
        case .detokenize(let handle, let tokens):
            await run(id, model: handle) { .text(try await $0.detokenize(tokens)) }
        case .generate(let handle, let engineRequest):
            await stream(id, model: handle) { loaded in
                loaded.generate(engineRequest).map { RemoteReply.Result.engineEvent($0) }
            }
        case .chat(let handle, let chatRequest):
            await stream(id, model: handle) { loaded in
                guard let chat = loaded as? any ChatModel else { return nil }
                return chat.chat(chatRequest).map { RemoteReply.Result.chatEvent($0) }
            }
        case .countPromptTokens(let handle, let chatRequest):
            await run(id, model: handle) { loaded in
                guard let chat = loaded as? any ChatModel else { throw ServerError.notChat }
                return .number(try await chat.countPromptTokens(chatRequest))
            }
        case .cancel(let target):
            streams[target]?.cancel()
        case .stopTokens(let handle):
            await run(id, model: handle) { .stopTokens(try await $0.stopTokens()) }
        case .memory(let handle):
            await run(id, model: handle) { .memory(await $0.memory()) }
        case .trim(let handle, let bytes):
            await run(id, model: handle) { .number(await $0.trim(toFree: bytes)) }
        case .close(let handle):
            // The number stops naming the model at once, so a later request
            // fails as one on a closed model does. A second close of it
            // returns when the first does.
            guard let closing = await server.beginClose(handle, session: session) else {
                return reply(id, .failure(.message(ServerError.unknownModel(handle).description)))
            }
            run(id) {
                await closing.value
                return .done
            }
        }
    }

    /// The client is gone: ends what it started and closes its models.
    func end() async {
        await server.endSession(id)
        for task in streams.values { task.cancel() }
        for task in Array(running.values) { await task.value }
        for closing in await server.closeModels(of: id) { await closing.value }
    }

    private func reply(_ id: UInt64, _ result: RemoteReply.Result, updatePending: Bool? = nil) {
        guard !writer.send(RemoteReply(id: id, result: result, updatePending: updatePending)) else { return }
        // Too large for a message, or the client is gone. A client that is
        // still there learns why instead of waiting.
        writer.send(RemoteReply(id: id, result: .failure(.message(ServerError.answerTooLarge.description))))
    }

    /// File errors from the agent or a worker can contain private directory names.
    private func failure(_ error: any Error) -> RemoteFailure {
        let failure = RemoteFailure(error)
        guard server.engines.values.contains(where: { $0 is any LibraryEngine }) else { return failure }
        switch failure {
        case .router, .remote(.stoppedAfterCrashes), .remote(.engineProcessEnded), .remote(.malformedReply):
            return failure
        default:
            if let chat = error as? ChatError { return .message(chat.description) }
            return .message("EngineRouter could not serve the request. Check the model files and folder access in EngineRouter.")
        }
    }

    private func run(_ id: UInt64, _ work: @escaping @Sendable () async throws -> RemoteReply.Result) {
        running[id] = Task {
            let result: RemoteReply.Result
            do {
                result = try await work()
            } catch {
                result = .failure(failure(error))
            }
            reply(id, result)
            running[id] = nil
        }
    }

    private func run(
        _ id: UInt64, engine name: String,
        _ work: @escaping @Sendable (any InferenceEngine) async throws -> RemoteReply.Result
    ) {
        guard let engine = server.engines[name] else {
            return reply(id, .failure(.message(ServerError.unknownEngine(name).description)))
        }
        run(id) { try await work(engine) }
    }

    private func run(
        _ id: UInt64, model handle: Int,
        _ work: @escaping @Sendable (any LoadedModel) async throws -> RemoteReply.Result
    ) async {
        guard let loaded = await server.model(handle, session: self.id) else {
            return reply(id, .failure(.message(ServerError.unknownModel(handle).description)))
        }
        run(id) { try await work(loaded) }
    }

    /// Runs a request that streams: each event goes to the client as it
    /// comes, then, unless an event finished it, one message that ends it.
    /// `events` returns `nil` for a model that takes no such request.
    private func stream(
        _ id: UInt64, model handle: Int,
        _ events: (any LoadedModel) -> (any AsyncSequence<RemoteReply.Result, any Error>)?
    ) async {
        guard let loaded = await server.model(handle, session: self.id) else {
            return reply(id, .failure(.message(ServerError.unknownModel(handle).description)))
        }
        guard let sequence = events(loaded) else {
            return reply(id, .failure(.message(ServerError.notChat.description)))
        }
        let task = Task {
            do {
                for try await result in sequence {
                    let message = RemoteReply(id: id, result: result)
                    reply(id, result)
                    if message.endsRequest {
                        return finish(id)
                    }
                }
                // Cancelled, or the engine ended the stream without finishing it.
                reply(id, .ended)
            } catch {
                reply(id, .failure(failure(error)))
            }
            finish(id)
        }
        streams[id] = task
        running[id] = task
    }

    private func finish(_ id: UInt64) {
        streams[id] = nil
        running[id] = nil
    }
}

enum ServerError: Error, CustomStringConvertible {
    case noHello
    case secondHello
    case unknownEngine(String)
    case unknownModel(Int)
    case notChat
    case answerTooLarge

    var description: String {
        switch self {
        case .noHello: "The connection's first request must be hello."
        case .secondHello: "The connection has already said hello."
        case .unknownEngine(let name): "This process has no engine named \(name)."
        case .unknownModel(let handle): "Model \(handle) isn't open: it was closed, or never opened."
        case .notChat: "The model doesn't lay out its own prompts, so it takes no chat request."
        case .answerTooLarge: "The answer is larger than one message may hold."
        }
    }
}
#endif
