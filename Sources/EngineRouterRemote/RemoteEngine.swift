#if os(macOS)
import EngineRouter
import Foundation
import Synchronization

/// The engines another process serves, as an app reaches them.
///
/// The process serves them with an ``EngineServer``. Connecting asks it which
/// engines it has, and gives one ``RemoteEngine`` for each. A router treats
/// those as any other engine: opening a model opens it in that process, and
/// its requests run there.
///
/// When the process ends, every request in flight fails, and so does every
/// later one, with ``RemoteEngineError/disconnected``. Connect again for
/// engines that work.
public struct RemoteEngines: Sendable {
    /// The version of the app that serves the engines.
    public let version: String
    /// The engines, in the order the process lists them.
    public let engines: [RemoteEngine]
    /// Models an earlier connection of this app left, which the process is
    /// still closing. Their memory isn't free until
    /// ``waitForClosingModels()`` returns.
    public let closingModels: [ClosingModel]

    private let session: RemoteSession

    /// Connects to the engines a launch agent offers under `machServiceName`.
    ///
    /// - Parameters:
    ///   - app: Names this app, such as its bundle identifier. The service
    ///     serves one app at a time; while another holds it, this throws
    ///     ``RemoteEngineError/heldByAnotherApp(_:)``.
    ///   - codeSigningRequirement: The signature the service must have, such
    ///     as ``codeSigningRequirement(team:appStoreIdentifiers:)`` gives.
    public static func connect(
        machServiceName: String, app: String, codeSigningRequirement: String
    ) async throws -> RemoteEngines {
        let connection = NSXPCConnection(machServiceName: machServiceName)
        connection.setCodeSigningRequirement(codeSigningRequirement)
        return try await connect(xpcConnection: connection, app: app)
    }

    /// Hands the service one end of each of two pipes and talks over the
    /// other ends. Tests pass a connection to a listener in their own process.
    static func connect(xpcConnection: sending NSXPCConnection, app: String) async throws -> RemoteEngines {
        let session = try await openSession(xpcConnection)
        return try await connect(session: session, app: app)
    }

    /// The companion window checks its own signed agent before trusting
    /// Service Management's enabled status. Never claim Pico's engine slot.
    public static func checkAgent(
        machServiceName: String, codeSigningRequirement: String, version: String
    ) async throws -> Bool {
        let connection = NSXPCConnection(machServiceName: machServiceName)
        connection.setCodeSigningRequirement(codeSigningRequirement)
        return try await checkAgent(connection, version: version, bundleURL: Bundle.main.bundleURL)
    }

    static func checkAgent(
        _ connection: sending NSXPCConnection, version: String, bundleURL: URL
    ) async throws -> Bool {
        // An agent recovering from a crash waits up to 30 seconds for old workers.
        let session = try await openSession(connection, timeout: .seconds(45))
        defer { session.disconnect() }
        return try await session.checkRegistration(
            .init(version: version, bundlePath: bundleURL.resolvingSymlinksInPath().path))
    }

    private static func openSession(
        _ xpcConnection: sending NSXPCConnection, timeout: Duration? = nil
    ) async throws -> RemoteSession {
        xpcConnection.remoteObjectInterface = NSXPCInterface(with: RemoteEngineXPC.self)
        xpcConnection.resume()
        let toServer = Pipe()
        let fromServer = Pipe()
        let started: Result<Void, any Error>
        do {
            try await startSession(
                xpcConnection, input: toServer.fileHandleForReading, output: fromServer.fileHandleForWriting, timeout: timeout)
            started = .success(())
        } catch {
            started = .failure(error)
        }
        // The service holds its own copies. These close before the greeting,
        // so the pipe ends if the service does.
        try? toServer.fileHandleForReading.close()
        try? fromServer.fileHandleForWriting.close()
        if case .failure(let error) = started {
            xpcConnection.invalidate()
            throw error
        }
        return RemoteSession(
            toServer: toServer.fileHandleForWriting, fromServer: fromServer.fileHandleForReading,
            xpcConnection: xpcConnection)
    }

    /// Returns once the service has started the session.
    private static func startSession(
        _ xpcConnection: NSXPCConnection, input: FileHandle, output: FileHandle, timeout: Duration?
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            // XPC calls either the reply or the error handler; this guards against both.
            let pending = Mutex<CheckedContinuation<Void, any Error>?>(continuation)
            // launchd can leave the request pending when a registered app has moved.
            let timer = timeout.map { duration in
                Task {
                    do { try await Task.sleep(for: duration) } catch { return }
                    pending.withLock { $0.take() }?.resume(throwing: RemoteEngineError.connection(
                        "Timed out waiting for macOS to start the agent."))
                }
            }
            let failed: @Sendable (any Error) -> Void = { error in
                timer?.cancel()
                pending.withLock { $0.take() }?.resume(throwing: RemoteEngineError.connection(
                    "The engine service did not start: \(error.localizedDescription)"))
            }
            guard let service = xpcConnection.remoteObjectProxyWithErrorHandler(failed) as? RemoteEngineXPC else {
                return failed(RemoteEngineError.connection("The connection offers no engine service."))
            }
            service.serve(input: input, output: output) {
                timer?.cancel()
                pending.withLock { $0.take() }?.resume()
            }
        }
    }

    /// Connects over a pair of pipes that are already open, such as a child
    /// process's standard input and output.
    ///
    /// - Parameters:
    ///   - app: Names this app. The server serves one app at a time.
    ///   - toServer: Where requests are written.
    ///   - fromServer: Where the server's answers are read.
    public static func connect(app: String, toServer: FileHandle, fromServer: FileHandle) async throws -> RemoteEngines {
        try await connect(
            session: RemoteSession(toServer: toServer, fromServer: fromServer, xpcConnection: nil), app: app)
    }

    private static func connect(session: RemoteSession, app: String) async throws -> RemoteEngines {
        let greeting = try await session.call(.hello(contractVersion: RemoteContract.contractVersion, app: app))
        guard case .hello(let contractVersion, let version, let engines, let closingModels) = greeting else {
            throw RemoteEngineError.malformedReply
        }
        guard contractVersion == RemoteContract.contractVersion else {
            throw RemoteEngineError.incompatible(serverVersion: contractVersion)
        }
        return RemoteEngines(
            version: version, engines: engines.map { RemoteEngine(description: $0, session: session) },
            closingModels: closingModels, session: session)
    }

    private init(version: String, engines: [RemoteEngine], closingModels: [ClosingModel], session: RemoteSession) {
        self.version = version
        self.engines = engines
        self.closingModels = closingModels
        self.session = session
    }

    /// Whether the connection to the engines' process is up. Once it is
    /// down, every request fails with ``RemoteEngineError/disconnected``, and
    /// the models this app opened there are closing: their memory is free
    /// once ``waitForClosingModels()`` returns on a new connection.
    public var isConnected: Bool { session.isConnected }

    /// Whether the connected agent has asked for a reconnect when idle.
    public var isUpdating: Bool { session.isUpdating }

    /// Returns once the connection is down, or once the task waiting is
    /// cancelled. The wait holds these engines, and with them the
    /// connection, so cancel it when letting them go.
    public func disconnected() async {
        await session.disconnected()
    }

    /// True when this agent is draining for an update. False if the agent
    /// predates update notifications, the connection ends or the wait is
    /// cancelled. Cancel the wait before retiring a connection.
    public func waitForUpdate() async -> Bool {
        await session.waitForUpdate()
    }

    /// Reject new requests immediately and let existing calls and streams
    /// finish or be cancelled before closing the request pipe. Await
    /// disconnected() for the server to close its models and end the session.
    public func disconnect() {
        session.disconnect()
    }

    /// Returns once every model in ``closingModels`` has closed and its
    /// memory is free.
    public func waitForClosingModels() async throws {
        guard case .done = try await session.call(.waitForClosingModels) else { throw RemoteEngineError.malformedReply }
    }
}

/// An engine that runs in another process. ``RemoteEngines`` gives one for
/// each engine the process serves, with the name, build, models and settings
/// the engine reports there.
public struct RemoteEngine: InferenceEngine {
    public let name: String
    public let buildInfo: EngineBuildInfo?
    public let library: [LibraryModel]?
    public let libraryStatus: EngineLibraryStatus?
    public let modelSupport: EngineModelSupport?
    public let samplingSettings: Set<SamplingSetting>
    public let isExclusive: Bool
    public let acceptsMemoryLimit: Bool

    private let session: RemoteSession

    fileprivate init(description: RemoteEngineDescription, session: RemoteSession) {
        name = description.name
        buildInfo = description.buildInfo
        library = description.library
        libraryStatus = description.libraryStatus.flatMap(EngineLibraryStatus.init(rawValue:))
        modelSupport = description.modelSupport
        samplingSettings = description.samplingSettings
        isExclusive = description.requiresExclusiveUse
        acceptsMemoryLimit = description.acceptsMemoryLimit
        self.session = session
    }

    public func canServe(_ model: EngineModel) async -> Bool {
        (try? await canServeRemote(model)) ?? false
    }

    /// What ``canServe(_:)`` asks, failing instead of answering `false` when
    /// the connection ends, for a caller that tries again.
    func canServeRemote(_ model: EngineModel) async throws -> Bool {
        guard case .bool(let serves) = try await session.call(.canServe(engine: name, model: model)) else {
            throw RemoteEngineError.malformedReply
        }
        return serves
    }

    public func loadBytes(_ model: EngineModel) async throws -> Int {
        try await number(.loadBytes(engine: name, model: model))
    }

    public func minimumMemoryLimit(_ model: EngineModel) async throws -> Int {
        try await number(.minimumMemoryLimit(engine: name, model: model))
    }

    /// Has the engine open `model` again after it stopped with
    /// ``RemoteEngineError/stoppedAfterCrashes(_:)``. Its next open, or the
    /// next request on it where it is already open, opens it in a new
    /// process, and three more crashes in a row stop it again. An engine
    /// that counts no crashes has nothing to reset.
    public func resetCrashCount(of model: EngineModel) async throws {
        guard case .done = try await session.call(.resetCrashCount(engine: name, model: model)) else {
            throw RemoteEngineError.malformedReply
        }
    }

    public func open(_ model: EngineModel) async throws -> any LoadedModel {
        try await open(model, memoryLimit: nil)
    }

    public func open(_ model: EngineModel, memoryLimit: Int?) async throws -> any LoadedModel {
        let (loaded, isChat) = try await openRemote(model, memoryLimit: memoryLimit)
        return isChat ? RemoteChatModel(loaded: loaded) : loaded
    }

    /// Opens `model` and says whether it lays out its own prompts.
    func openRemote(_ model: EngineModel, memoryLimit: Int?) async throws -> (model: RemoteModel, isChat: Bool) {
        let reply = try await session.call(.open(engine: name, model: model, memoryLimit: memoryLimit))
        guard case .opened(let handle, let acceptsStopTokens, let isChat) = reply else {
            throw RemoteEngineError.malformedReply
        }
        return (RemoteModel(session: session, handle: handle, acceptsStopTokens: acceptsStopTokens), isChat)
    }

    private func number(_ call: RemoteRequest.Call) async throws -> Int {
        guard case .number(let value) = try await session.call(call) else { throw RemoteEngineError.malformedReply }
        return value
    }
}

/// A model open in the engine's process.
struct RemoteModel: LoadedModel {
    let session: RemoteSession
    let handle: Int
    let acceptsStopTokens: Bool

    func tokenize(_ text: String) async throws -> [Int] {
        guard case .tokens(let tokens) = try await session.call(.tokenize(model: handle, text: text)) else {
            throw RemoteEngineError.malformedReply
        }
        return tokens
    }

    func detokenize(_ tokens: [Int]) async throws -> String {
        guard case .text(let text) = try await session.call(.detokenize(model: handle, tokens: tokens)) else {
            throw RemoteEngineError.malformedReply
        }
        return text
    }

    func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error> {
        session.stream(.generate(model: handle, request: request)) { result in
            if case .engineEvent(let event) = result { event } else { nil }
        }
    }

    func stopTokens() async throws -> Set<Int>? {
        guard case .stopTokens(let tokens) = try await session.call(.stopTokens(model: handle)) else {
            throw RemoteEngineError.malformedReply
        }
        return tokens
    }

    /// Nothing held when the process can't say.
    func memory() async -> EngineMemory {
        guard case .memory(let memory)? = try? await session.call(.memory(model: handle)) else {
            return EngineMemory(active: 0, cache: 0, peak: 0)
        }
        return memory
    }

    func trim(toFree bytes: Int) async -> Int {
        guard case .number(let freed)? = try? await session.call(.trim(model: handle, bytes: bytes)) else { return 0 }
        return freed
    }

    /// Returns once the process has closed the model and freed its memory, or
    /// has ended.
    func close() async {
        try? await closeInProcess()
    }

    /// Closes the model, and throws ``RemoteEngineError/disconnected`` when
    /// the process's pipe ended first.
    func closeInProcess() async throws {
        _ = try await session.call(.close(model: handle))
    }
}

/// A model open in the engine's process that lays out its own prompts.
struct RemoteChatModel: ChatModel {
    let loaded: RemoteModel

    func chat(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        loaded.session.stream(.chat(model: loaded.handle, request: request)) { result in
            if case .chatEvent(let event) = result { event } else { nil }
        }
    }

    func countPromptTokens(_ request: ChatRequest) async throws -> Int {
        let reply = try await loaded.session.call(.countPromptTokens(model: loaded.handle, request: request))
        guard case .number(let count) = reply else { throw RemoteEngineError.malformedReply }
        return count
    }

    var acceptsStopTokens: Bool { loaded.acceptsStopTokens }
    func tokenize(_ text: String) async throws -> [Int] { try await loaded.tokenize(text) }
    func detokenize(_ tokens: [Int]) async throws -> String { try await loaded.detokenize(tokens) }
    func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error> { loaded.generate(request) }
    func stopTokens() async throws -> Set<Int>? { try await loaded.stopTokens() }
    func memory() async -> EngineMemory { await loaded.memory() }
    func trim(toFree bytes: Int) async -> Int { await loaded.trim(toFree: bytes) }
    func close() async { await loaded.close() }
}

/// The pipes to an engine's process, for as long as an engine or one of its
/// models refers to them. Letting go of the last closes the pipe to the
/// process, which then closes every model this client opened.
final class RemoteSession: Sendable {
    private let connection: RemoteConnection
    /// The XPC connection that handed over the pipes, kept until the end.
    private let xpcConnection: Mutex<NSXPCConnection?>

    init(toServer: FileHandle, fromServer: FileHandle, xpcConnection: sending NSXPCConnection?) {
        connection = RemoteConnection(toServer: toServer, fromServer: fromServer)
        self.xpcConnection = Mutex(xpcConnection)
    }

    deinit {
        connection.close()
        xpcConnection.withLock { $0 }?.invalidate()
    }

    func call(_ call: RemoteRequest.Call) async throws -> RemoteReply.Result {
        try await connection.call(call)
    }

    var isConnected: Bool { connection.isOpen }
    var isUpdating: Bool { connection.isUpdating }

    func checkRegistration(
        _ expected: RemoteRequest.Registration, timeout: Duration = .seconds(5)
    ) async throws -> Bool {
        // A successful XPC handoff doesn't guarantee a reply on the pipe.
        let timer = Task { [connection] in
            do { try await Task.sleep(for: timeout) } catch { return }
            connection.end()
        }
        defer { timer.cancel() }
        let result = try await connection.call(
            .hello(contractVersion: RemoteContract.contractVersion, app: "com.starlingprotocol.enginerouter.registration"),
            registration: expected)
        switch result {
        case .bool(let matches): return matches
        case .hello: return false  // A legacy agent cannot attest to its location.
        default: throw RemoteEngineError.malformedReply
        }
    }

    func disconnected() async {
        await connection.ended()
    }

    func waitForUpdate() async -> Bool {
        await connection.ended(orUpdating: true)
        return !Task.isCancelled && connection.isUpdating
    }

    func disconnect() {
        connection.drain()
    }

    /// The stream keeps the session until it ends, so a stream outlives the
    /// engine and model it came from.
    func stream<Event: Sendable>(
        _ call: RemoteRequest.Call, _ event: @escaping @Sendable (RemoteReply.Result) -> Event?
    ) -> AsyncThrowingStream<Event, any Error> {
        connection.stream(call, keeping: self, event)
    }
}

/// The requests in flight on a pair of pipes. Its reader thread holds it
/// until the server's side of the pipe ends.
final class RemoteConnection: Sendable {
    private enum Waiter {
        case reply(CheckedContinuation<RemoteReply.Result, any Error>)
        /// Handed each answer, or the error that ends the request.
        case stream(@Sendable (Result<RemoteReply, any Error>) -> Void)
    }

    private struct State {
        var nextID: UInt64 = 1
        var waiters: [UInt64: Waiter] = [:]
        /// Stop admission atomically with checking for active requests.
        var draining = false
        /// Set once the server's side of the pipe has ended.
        var isClosed = false
        /// Nil until an agent acknowledges update notifications in hello.
        var updatePending: Bool?
        var endWaiters: [UInt64: (orUpdating: Bool, continuation: CheckedContinuation<Void, Never>)] = [:]
        var nextEndWaiter: UInt64 = 1
    }

    private let writer: FrameWriter
    private let state = Mutex(State())

    init(toServer: FileHandle, fromServer: FileHandle) {
        writer = FrameWriter(toServer)
        readFrames(from: fromServer, threadName: "enginerouter.remote.client") { [self] frame in
            if let reply = try? JSONDecoder().decode(RemoteReply.self, from: frame) {
                deliver(reply)
            } else if let message = try? JSONDecoder().decode(UnreadableMessage.self, from: frame) {
                // An answer this client can't read, perhaps from a server of
                // another version, still ends the request it answers.
                fail(message.id, with: Self.unreadable(contractVersion: message.contractVersion))
            }
        } ended: { [self] in
            end()
        }
    }

    /// Sends a request that has one answer and returns it.
    func call(
        _ call: RemoteRequest.Call, registration: RemoteRequest.Registration? = nil
    ) async throws -> RemoteReply.Result {
        let result = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<RemoteReply.Result, any Error>) in
            guard let id = register(.reply(continuation)) else {
                return continuation.resume(throwing: RemoteEngineError.disconnected)
            }
            var request = RemoteRequest(id: id, call: call, registration: registration)
            if case .hello = call, registration == nil {
                request.observeUpdates = true
                request.supportsLibraries = true
            }
            if !writer.send(request) { fail(id, with: RemoteEngineError.disconnected) }
        }
        if let error = Self.error(in: result) { throw error }
        return result
    }

    /// Starts a request that streams. `event` reads an answer as one of the
    /// stream's events, or returns `nil` for an answer that isn't one.
    /// Ending the stream early cancels the request. The stream holds `owner`
    /// until it ends.
    func stream<Event: Sendable>(
        _ call: RemoteRequest.Call, keeping owner: some AnyObject & Sendable,
        _ event: @escaping @Sendable (RemoteReply.Result) -> Event?
    ) -> AsyncThrowingStream<Event, any Error> {
        let (events, continuation) = AsyncThrowingStream<Event, any Error>.makeStream()
        let deliver: @Sendable (Result<RemoteReply, any Error>) -> Void = { answer in
            let reply: RemoteReply
            switch answer {
            case .success(let answer): reply = answer
            case .failure(let error): return continuation.finish(throwing: error)
            }
            if let error = Self.error(in: reply.result) { return continuation.finish(throwing: error) }
            if case .ended = reply.result { return continuation.finish() }
            guard let value = event(reply.result) else {
                return continuation.finish(throwing: RemoteEngineError.malformedReply)
            }
            continuation.yield(value)
            if reply.endsRequest { continuation.finish() }
        }
        guard let id = register(.stream(deliver)) else {
            continuation.finish(throwing: RemoteEngineError.disconnected)
            return events
        }
        // Runs once the stream ends, however it ends, and then lets go of `owner`.
        continuation.onTermination = { [weak self] termination in
            withExtendedLifetime(owner) {}
            if case .cancelled = termination { self?.cancel(id) }
        }
        if !writer.send(RemoteRequest(id: id, call: call)) { fail(id, with: RemoteEngineError.disconnected) }
        return events
    }

    /// A registered request owns its place even before its frame is sent.
    /// Leave the writer open for it and for cancellation frames until idle.
    func drain() {
        let idle = state.withLock { state in
            state.draining = true
            return state.waiters.isEmpty
        }
        if idle { writer.close() }
    }

    private func finishDrainIfIdle() {
        if state.withLock({ $0.draining && $0.waiters.isEmpty }) { writer.close() }
    }

    /// Ends the pipe to the server, which closes this client's models.
    func close() {
        writer.close()
    }

    /// The error an answer stands for, if it stands for one.
    private static func error(in result: RemoteReply.Result) -> (any Error)? {
        switch result {
        case .failure(let failure): failure.error
        case .unreadable(let version): unreadable(contractVersion: version)
        default: nil
        }
    }

    private static func unreadable(contractVersion: Int?) -> RemoteEngineError {
        guard let contractVersion, contractVersion != RemoteContract.contractVersion else {
            return .malformedReply
        }
        return .incompatible(serverVersion: contractVersion)
    }

    /// Stops waiting for request `id` and asks the server to end it.
    private func cancel(_ id: UInt64) {
        guard state.withLock({ $0.waiters.removeValue(forKey: id) }) != nil else { return }
        writer.send(RemoteRequest(id: 0, call: .cancel(request: id)))
        finishDrainIfIdle()
    }

    private func register(_ waiter: Waiter) -> UInt64? {
        state.withLock { state in
            guard !state.isClosed, !state.draining else { return nil }
            let id = state.nextID
            state.nextID += 1
            state.waiters[id] = waiter
            return id
        }
    }

    private func deliver(_ reply: RemoteReply) {
        if reply.id == 0, reply.updatePending == true {
            let waiting = state.withLock { state in
                state.updatePending = true
                let waiting = state.endWaiters.filter { $0.value.orUpdating }
                for id in waiting.keys { state.endWaiters[id] = nil }
                return waiting
            }
            for waiter in waiting.values { waiter.continuation.resume() }
            return
        }
        let waiter: Waiter? = state.withLock { state in
            guard let waiter = state.waiters[reply.id] else { return nil }
            // The update can race the greeting. Never forget a notification.
            if case .hello = reply.result, state.updatePending == nil {
                state.updatePending = reply.updatePending
            }
            if reply.endsRequest { state.waiters[reply.id] = nil }
            return waiter
        }
        switch waiter {
        case .reply(let continuation): continuation.resume(returning: reply.result)
        case .stream(let deliver): deliver(.success(reply))
        case nil: break
        }
        if reply.endsRequest { finishDrainIfIdle() }
    }

    private func fail(_ id: UInt64, with error: any Error) {
        finish(state.withLock { $0.waiters.removeValue(forKey: id) }.map { [$0] } ?? [], with: error)
        finishDrainIfIdle()
    }

    var isOpen: Bool { !state.withLock { $0.isClosed } }
    var isUpdating: Bool { state.withLock { !$0.isClosed && $0.updatePending == true } }

    /// Returns once the server's side of the pipe has ended, or once the
    /// calling task is cancelled.
    func ended(orUpdating: Bool = false) async {
        let id = state.withLock { state in
            defer { state.nextEndWaiter += 1 }
            return state.nextEndWaiter
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let waits = state.withLock { state in
                    guard !state.isClosed, !Task.isCancelled else { return false }
                    if orUpdating, state.updatePending != false { return false }
                    state.endWaiters[id] = (orUpdating, continuation)
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.endWaiters.removeValue(forKey: id) }?.continuation.resume()
        }
    }

    /// The server is gone: every request in flight fails, and so does every later one.
    fileprivate func end() {
        let (waiters, endWaiters) = state.withLock { state in
            state.isClosed = true
            defer {
                state.waiters = [:]
                state.endWaiters = [:]
            }
            return (Array(state.waiters.values), Array(state.endWaiters.values))
        }
        finish(waiters, with: RemoteEngineError.disconnected)
        for waiter in endWaiters { waiter.continuation.resume() }
    }

    private func finish(_ waiters: [Waiter], with error: any Error) {
        for waiter in waiters {
            switch waiter {
            case .reply(let continuation): continuation.resume(throwing: error)
            case .stream(let deliver): deliver(.failure(error))
            }
        }
    }
}

public enum RemoteEngineError: LocalizedError, Codable, Equatable, CustomStringConvertible {
    /// The engines' process couldn't be reached.
    case connection(String)
    /// The engines' process speaks another version of the messages.
    case incompatible(serverVersion: Int)
    /// Another app holds the engines' process, named here. It serves one app
    /// at a time, so it serves this one once that app has no connection left
    /// and every model it opened has closed.
    case heldByAnotherApp(String)
    /// The engine refused or failed the request, for this reason.
    case engine(String)
    /// The engines' process sent an answer this client can't read.
    case malformedReply
    /// The engines' process has ended, or its pipe has closed. The models
    /// this app opened there are closing.
    case disconnected
    /// The connection is still up, but the process behind it that ran this
    /// engine has ended, as when an engine app's agent serves each engine
    /// from a process of its own. The engine's models there are gone, and
    /// their memory is free.
    ///
    /// The server reports this when its own engine fails with
    /// ``disconnected``. An engine that stands for a process the server
    /// started, as a ``ProcessEngine`` does, reports that only once the
    /// process has exited, since its pipe can close first; the memory isn't
    /// free until then.
    case engineProcessEnded
    /// The engine's process ended three times in a row while this model, named
    /// by its ID, was in use, so the engine doesn't open it again. A
    /// ``ProcessEngine`` keeps this until an app resets the count
    /// (``RemoteEngine/resetCrashCount(of:)``) or the agent that serves it
    /// restarts.
    case stoppedAfterCrashes(String)

    public var description: String {
        switch self {
        case .connection(let message), .engine(let message): message
        case .incompatible(let version):
            "The engines' process speaks version \(version) of the engine messages; this app needs "
                + "\(RemoteContract.contractVersion). Update the one that is older."
        case .heldByAnotherApp(let app):
            "\(app) is using the engines. They can serve this app once \(app) has closed its models or quit."
        case .malformedReply: "The engines' process sent an answer this app can't read."
        case .disconnected: "The engines' process has ended."
        case .engineProcessEnded: "The engine's process has ended. Its models have closed."
        case .stoppedAfterCrashes(let model):
            "The engine's process ended three times in a row while it ran \(model), so the engine won't open "
                + "\(model) again until it's tried again or the engine app restarts."
        }
    }

    /// The description, so an app that shows `localizedDescription` shows
    /// the reason instead of the error's type and case number.
    public var errorDescription: String? { description }
}
#endif
