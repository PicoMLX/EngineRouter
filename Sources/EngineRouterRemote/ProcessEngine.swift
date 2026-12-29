#if os(macOS)
import EngineRouter
import Foundation

/// An engine whose models run in a process of its own, which it starts when
/// it needs one.
///
/// An engine app's agent serves its engines through these, so that each
/// engine runs apart from the agent and from the other engines: one that
/// crashes, or that sets limits for its whole process, leaves them alone. The
/// agent describes the engine from the record its build wrote, so listing it
/// starts nothing. The process starts when a model opens, or when the engine
/// is first asked about one.
///
/// When the process ends, or its pipe does:
/// - A request that hadn't produced anything yet runs once more, on the
///   model reopened in a new process.
/// - A request that had produced something fails with
///   ``RemoteEngineError/disconnected``, which an ``EngineServer`` passes on
///   as ``RemoteEngineError/engineProcessEnded``. It fails only once the
///   process has exited: a process still running a few seconds after its
///   pipe ended is ended.
/// - The next request for a model it had open starts a new process and
///   opens the model there again, with the same memory limit. A new process
///   starts only once the old one has exited, so a model never holds memory
///   in two.
/// - Once processes have ended three times in a row while a model was in
///   use, the engine doesn't open that model again
///   (``RemoteEngineError/stoppedAfterCrashes(_:)``) until an app resets the
///   count (``RemoteEngine/resetCrashCount(of:)``). A request on the model
///   that runs to its end starts the count again too.
public struct ProcessEngine: InferenceEngine {
    private let description: RemoteEngineDescription
    private let runner: ProcessRunner

    public var name: String { description.name }
    public var buildInfo: EngineBuildInfo? { description.buildInfo }
    public var modelSupport: EngineModelSupport? { description.modelSupport }
    public var samplingSettings: Set<SamplingSetting> { description.samplingSettings }
    public var isExclusive: Bool { description.requiresExclusiveUse }
    public var acceptsMemoryLimit: Bool { description.acceptsMemoryLimit }

    /// - Parameters:
    ///   - description: The engine as its process would describe it, from the
    ///     record the app's build wrote.
    ///   - start: Starts a process that serves this engine over its standard
    ///     input and output, as ``EngineProcess/start(executable:arguments:record:)`` does.
    public init(_ description: RemoteEngineDescription, start: @escaping @Sendable () throws -> EngineProcess) {
        self.init(description, exitGrace: .seconds(5), start: start)
    }

    /// - Parameter exitGrace: How long a process may run on after its pipe
    ///   ended before it is ended.
    init(
        _ description: RemoteEngineDescription, exitGrace: Duration,
        start: @escaping @Sendable () throws -> EngineProcess
    ) {
        self.description = description
        runner = ProcessRunner(
            engine: description.name, isExclusive: description.requiresExclusiveUse, exitGrace: exitGrace, start: start)
    }

    /// Lets the engine open `model` again after it stopped with
    /// ``RemoteEngineError/stoppedAfterCrashes(_:)``. Its next open, or the
    /// next request on it, opens it in a new process.
    public func resetCrashCount(of model: EngineModel) async {
        await runner.resetCrashCount(of: model)
    }

    public func canServe(_ model: EngineModel) async -> Bool {
        (try? await runner.onEngine { try await $0.canServeRemote(model) }) ?? false
    }

    public func loadBytes(_ model: EngineModel) async throws -> Int {
        try await runner.onEngine { try await $0.loadBytes(model) }
    }

    public func minimumMemoryLimit(_ model: EngineModel) async throws -> Int {
        try await runner.onEngine { try await $0.minimumMemoryLimit(model) }
    }

    public func open(_ model: EngineModel) async throws -> any LoadedModel {
        try await open(model, memoryLimit: nil)
    }

    public func open(_ model: EngineModel, memoryLimit: Int?) async throws -> any LoadedModel {
        let opened = try await runner.open(model, memoryLimit: memoryLimit)
        let loaded = ProcessModel(runner: runner, key: opened.key, acceptsStopTokens: opened.acceptsStopTokens)
        return opened.isChat ? ProcessChatModel(loaded: loaded) : loaded
    }
}

/// A model open in an engine's process, reopened in a new process after
/// that one ends.
struct ProcessModel: LoadedModel {
    let runner: ProcessRunner
    let key: Int
    let acceptsStopTokens: Bool

    func tokenize(_ text: String) async throws -> [Int] {
        try await runner.onModel(key) { try await $0.tokenize(text) }
    }

    func detokenize(_ tokens: [Int]) async throws -> String {
        try await runner.onModel(key) { try await $0.detokenize(tokens) }
    }

    func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error> {
        runner.stream(key) { $0.generate(request) } producesSomething: { event in
            if case .tokens(let tokens) = event { !tokens.isEmpty } else { true }
        } finishes: { event in
            if case .finished = event { true } else { false }
        }
    }

    func stopTokens() async throws -> Set<Int>? {
        try await runner.onModel(key) { try await $0.stopTokens() }
    }

    func memory() async -> EngineMemory {
        await runner.memory(key)
    }

    func trim(toFree bytes: Int) async -> Int {
        await runner.trim(key, toFree: bytes)
    }

    func close() async {
        await runner.close(key)
    }
}

/// A model open in an engine's process that lays out its own prompts.
struct ProcessChatModel: ChatModel {
    let loaded: ProcessModel

    func chat(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        loaded.runner.stream(loaded.key) { RemoteChatModel(loaded: $0).chat(request) } producesSomething: { _ in
            true
        } finishes: { event in
            if case .finished = event { true } else { false }
        }
    }

    func countPromptTokens(_ request: ChatRequest) async throws -> Int {
        try await loaded.runner.onModel(loaded.key) { try await RemoteChatModel(loaded: $0).countPromptTokens(request) }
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

/// The processes one engine runs in, one at a time, and the models open there.
///
/// Every call that meets an ended process waits for it to exit, ending it
/// after the grace period, before it tries again or fails.
actor ProcessRunner {
    private struct Running {
        let generation: Int
        let engine: RemoteEngine
        /// Holds the pipes to the process.
        let served: RemoteEngines
    }

    private struct OpenModel {
        let model: EngineModel
        let memoryLimit: Int?
        /// `nil` once its process has ended, until it opens in a new one.
        var loaded: RemoteModel?
        /// The process it is, or was last, open in.
        var generation: Int
        var reopening: Task<(RemoteModel, Int), any Error>?
        var isClosed = false
        /// Set once the model has begun to close; every close waits for it.
        var closing: Task<Void, Never>?
    }

    /// Processes that end in a row while a model is in use before the engine
    /// stops opening it.
    static let crashLimit = 3
    private static let closedModel = RemoteEngineError.engine("The model is closed.")

    private let engine: String
    private let isExclusive: Bool
    /// Native allocators can retain buffers after model close.
    /// End that process before returning its memory to the host's ledger.
    private var retireOnClose: Bool { ["magnitude", "layr", "splash"].contains(engine) }
    private var exclusiveOpening: String?
    private var inspections = 0
    private var inspectionsFinished: ExitSignal?
    private let exitGrace: Duration
    private let start: @Sendable () throws -> EngineProcess
    private var running: Running?
    private var starting: Task<Running, any Error>?
    /// Each process started, numbered in order, until it has exited.
    private var processes: [Int: EngineProcess] = [:]
    private var nextGeneration = 1
    /// The wait for each process known to have ended to exit.
    private var ends: [Int: Task<Void, Never>] = [:]
    private var models: [Int: OpenModel] = [:]
    private var nextKey = 1
    /// Requests running on each model, opens included.
    private var inUse: [EngineModel: Int] = [:]
    /// How many processes in a row ended while each model was in use.
    private var crashes: [EngineModel: Int] = [:]

    init(engine: String, isExclusive: Bool, exitGrace: Duration, start: @escaping @Sendable () throws -> EngineProcess) {
        self.engine = engine
        self.isExclusive = isExclusive
        self.exitGrace = exitGrace
        self.start = start
    }

    /// Runs `work` on the engine in its process. When the process ends
    /// first, runs it once more in a new one.
    func onEngine<T: Sendable>(_ work: @Sendable (RemoteEngine) async throws -> T) async throws -> T {
        // Do not strand an inspection in a process being retired. Earlier
        // inspections are allowed to finish before sending the worker EOF.
        if retireOnClose {
            while let closing = models.values.first?.closing { await closing.value }
            inspections += 1
        }
        defer {
            if retireOnClose {
                inspections -= 1
                if inspections == 0 { inspectionsFinished?.signal() }
            }
        }
        var retried = false
        while true {
            do {
                let running = try await current()
                do {
                    return try await work(running.engine)
                } catch RemoteEngineError.disconnected {
                    await ended(running.generation)
                    throw RemoteEngineError.disconnected
                }
            } catch RemoteEngineError.disconnected where !retried {
                retried = true
            }
        }
    }

    func open(_ model: EngineModel, memoryLimit: Int?) async throws -> (key: Int, acceptsStopTokens: Bool, isChat: Bool) {
        if isExclusive {
            while let closing = models.values.first?.closing { await closing.value }
            if let current = exclusiveOpening ?? models.values.first?.model.id {
                throw RouterError.exclusiveConflict(openModels: [current])
            }
            exclusiveOpening = model.id
        }
        defer { if isExclusive { exclusiveOpening = nil } }
        beginUse(model)
        defer { endUse(model) }
        var retried = false
        while true {
            do {
                let (loaded, isChat, generation) = try await openInProcess(model, memoryLimit: memoryLimit)
                let key = nextKey
                nextKey += 1
                models[key] = OpenModel(
                    model: model, memoryLimit: memoryLimit, loaded: running?.generation == generation ? loaded : nil,
                    generation: generation)
                return (key, loaded.acceptsStopTokens, isChat)
            } catch RemoteEngineError.disconnected where !retried {
                retried = true
            }
        }
    }

    /// Runs `work` on model `key`. When the process ends first, runs it once
    /// more on the model reopened in a new one.
    func onModel<T: Sendable>(_ key: Int, _ work: @Sendable (RemoteModel) async throws -> T) async throws -> T {
        guard let model = models[key]?.model else { throw Self.closedModel }
        beginUse(model)
        defer { endUse(model) }
        var retried = false
        while true {
            do {
                let (loaded, generation) = try await live(key)
                do {
                    return try await work(loaded)
                } catch RemoteEngineError.disconnected {
                    await ended(generation)
                    throw RemoteEngineError.disconnected
                }
            } catch RemoteEngineError.disconnected where !retried {
                retried = true
            }
        }
    }

    /// Streams a request on model `key`. When the process ends before the
    /// request has produced anything, runs it once more on the model
    /// reopened in a new process.
    nonisolated func stream<Event: Sendable>(
        _ key: Int, _ events: @escaping @Sendable (RemoteModel) -> AsyncThrowingStream<Event, any Error>,
        producesSomething: @escaping @Sendable (Event) -> Bool, finishes: @escaping @Sendable (Event) -> Bool
    ) -> AsyncThrowingStream<Event, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Event, any Error>.makeStream()
        let task = Task {
            await relay(key, events, producesSomething: producesSomething, finishes: finishes, to: continuation)
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func relay<Event: Sendable>(
        _ key: Int, _ events: @Sendable (RemoteModel) -> AsyncThrowingStream<Event, any Error>,
        producesSomething: @Sendable (Event) -> Bool, finishes: @Sendable (Event) -> Bool,
        to continuation: AsyncThrowingStream<Event, any Error>.Continuation
    ) async {
        guard let model = models[key]?.model else { return continuation.finish(throwing: Self.closedModel) }
        beginUse(model)
        defer { endUse(model) }
        var retried = false
        while true {
            var produced = false
            do {
                let (loaded, generation) = try await live(key)
                do {
                    var iterator = events(loaded).makeAsyncIterator()
                    while let event = try await iterator.next(isolation: self) {
                        produced = produced || producesSomething(event)
                        if finishes(event) { crashes[model] = nil }
                        continuation.yield(event)
                    }
                    return continuation.finish()
                } catch RemoteEngineError.disconnected {
                    await ended(generation)
                    throw RemoteEngineError.disconnected
                }
            } catch RemoteEngineError.disconnected where !produced && !retried && !Task.isCancelled {
                retried = true
            } catch {
                return continuation.finish(throwing: error)
            }
        }
    }

    /// Nothing held while the model's process has ended.
    func memory(_ key: Int) async -> EngineMemory {
        guard let loaded = models[key]?.loaded else { return EngineMemory(active: 0, cache: 0, peak: 0) }
        return await loaded.memory()
    }

    func trim(_ key: Int, toFree bytes: Int) async -> Int {
        guard let loaded = models[key]?.loaded else { return 0 }
        return await loaded.trim(toFree: bytes)
    }

    /// Returns once the model's process has closed it, or has exited,
    /// however many callers close it.
    func close(_ key: Int) async {
        guard let open = models[key] else { return }
        if let closing = open.closing { return await closing.value }
        models[key]?.isClosed = true
        let closing = Task { await tearDown(key) }
        models[key]?.closing = closing
        await closing.value
    }

    /// Closes model `key` in its process, or waits for that process to exit,
    /// and then forgets the model.
    private func tearDown(_ key: Int) async {
        if let reopening = models[key]?.reopening { _ = try? await reopening.value }
        guard let open = models[key] else { return }
        if let loaded = open.loaded {
            await close(loaded, generation: open.generation)
        } else {
            await ends[open.generation]?.value
        }
        if retireOnClose {
            if inspections > 0 {
                let finished = ExitSignal()
                inspectionsFinished = finished
                await finished.wait()
                inspectionsFinished = nil
            }
            if let running {
                running.served.disconnect()
                await ended(running.generation, planned: true)
            } else {
                // The process may have exited during a concurrent close.
                for end in ends.values { await end.value }
            }
        }
        models[key] = nil
    }

    /// The engine in a running process, started now if none runs.
    private func current() async throws -> Running {
        if let running { return running }
        if let starting { return try await starting.value }
        let task = Task { try await launch() }
        starting = task
        return try await task.value
    }

    private func launch() async throws -> Running {
        defer { starting = nil }
        for end in ends.values { await end.value }
        let generation = nextGeneration
        nextGeneration += 1
        let process = try start()
        processes[generation] = process
        // Holds the runner weakly: once nothing else holds it, it lets go of
        // the pipe, and the process exits.
        Task { [weak self] in
            await process.exited()
            await self?.ended(generation)
        }
        do {
            let served = try await RemoteEngines.connect(
                app: "engine-agent", toServer: process.toProcess, fromServer: process.fromProcess)
            guard let remote = served.engines.first(where: { $0.name == engine }) else {
                throw RemoteEngineError.engine("The process started for \(engine) serves no engine of that name.")
            }
            let running = Running(generation: generation, engine: remote, served: served)
            if processes[generation] != nil, ends[generation] == nil { self.running = running }
            return running
        } catch {
            process.kill()
            await ended(generation)
            throw error
        }
    }

    /// Opens `model` in the engine's process, starting one if none runs.
    private func openInProcess(
        _ model: EngineModel, memoryLimit: Int?
    ) async throws -> (loaded: RemoteModel, isChat: Bool, generation: Int) {
        if crashes[model, default: 0] >= Self.crashLimit { throw RemoteEngineError.stoppedAfterCrashes(model.id) }
        let running = try await current()
        do {
            let (loaded, isChat) = try await running.engine.openRemote(model, memoryLimit: memoryLimit)
            return (loaded, isChat, running.generation)
        } catch RemoteEngineError.disconnected {
            await ended(running.generation)
            throw RemoteEngineError.disconnected
        }
    }

    /// Model `key` in a running process: opened in a new one, with the same
    /// limit, when its process has ended.
    private func live(_ key: Int) async throws -> (RemoteModel, Int) {
        guard let open = models[key], !open.isClosed else { throw Self.closedModel }
        if let loaded = open.loaded { return (loaded, open.generation) }
        if let reopening = open.reopening { return try await reopening.value }
        let task = Task { try await reopen(key, open.model, memoryLimit: open.memoryLimit) }
        models[key]?.reopening = task
        defer { models[key]?.reopening = nil }
        return try await task.value
    }

    private func reopen(_ key: Int, _ model: EngineModel, memoryLimit: Int?) async throws -> (RemoteModel, Int) {
        let (loaded, _, generation) = try await openInProcess(model, memoryLimit: memoryLimit)
        guard models[key]?.isClosed == false else {
            await close(loaded, generation: generation)
            throw Self.closedModel
        }
        // Its process, even one whose pipe ended meanwhile: a close then
        // waits for that process to exit, as `open` has it.
        models[key]?.generation = generation
        if running?.generation == generation { models[key]?.loaded = loaded }
        return (loaded, generation)
    }

    private func close(_ loaded: RemoteModel, generation: Int) async {
        do {
            try await loaded.closeInProcess()
        } catch RemoteEngineError.disconnected {
            await ended(generation)
        } catch {}
    }

    /// Process `generation` has ended, or its pipe has: its models need a new
    /// one, and each model in use counts a crash. Returns once the process
    /// has exited, ending it if it still runs after the grace period.
    private func ended(_ generation: Int, planned: Bool = false) async {
        if let end = ends[generation] { return await end.value }
        guard let process = processes[generation] else { return }
        let grace = exitGrace
        let end = Task<Void, Never> {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await process.exited()
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: grace)
                    return false
                }
                if await group.next() == false { process.kill() }
                group.cancelAll()
            }
        }
        ends[generation] = end
        if !planned {
            for (model, count) in inUse where count > 0 { crashes[model, default: 0] += 1 }
        }
        for key in models.keys where models[key]?.generation == generation { models[key]?.loaded = nil }
        if running?.generation == generation { running = nil }
        await end.value
        processes[generation] = nil
        ends[generation] = nil
    }

    private func beginUse(_ model: EngineModel) {
        inUse[model, default: 0] += 1
    }

    private func endUse(_ model: EngineModel) {
        inUse[model, default: 1] -= 1
        if inUse[model] == 0 { inUse[model] = nil }
    }

    func resetCrashCount(of model: EngineModel) {
        crashes[model] = nil
    }
}
#endif
