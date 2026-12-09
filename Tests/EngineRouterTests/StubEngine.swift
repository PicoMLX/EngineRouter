import EngineRouter
import Foundation
import Synchronization

/// An engine with no model behind it. It serves model IDs that start with its
/// name and "generates" a fixed token sequence, then 0, its end-of-sequence
/// token, over and over.
struct StubEngine: InferenceEngine {
    let name: String
    var buildInfo: EngineBuildInfo?
    var modelSupport: EngineModelSupport?
    var isExclusive = false
    var acceptsMemoryLimit = false
    var loadBytes = 100
    /// The smallest memory limit a model opens with; `loadBytes` when nil.
    var minimumMemoryLimit: Int?
    var failsToOpen = false
    /// Tokens every request yields, one event per token.
    var tokens: [Int] = [1, 2, 3]
    /// When set, a request waits here after its first token until cancelled.
    var stallsAfterFirstToken = false
    /// When set, a request waits here after its first token, then goes on.
    var holdsAfterFirstToken: Gate?
    /// When set, `open` waits here before it returns the model.
    var openGate: Gate?
    /// When set, `close` waits here before the model lets go.
    var closeGate: Gate?
    /// Faults for the contract tests to catch.
    var ignoresMaxTokens = false
    var servesAfterClose = false
    var failsToTokenize = false
    var namesAStopTokenAtTheLimit = false
    /// Stops on a request's `stopTokens`; otherwise on 0.
    var acceptsStopTokens = false
    /// What a model that doesn't accept a request's stop tokens reports.
    var reportedStopTokens: Set<Int>?
    /// Says it accepts a request's stop tokens, and stops on 0 anyway.
    var ignoresStopTokens = false
    var samplingSettings: Set<SamplingSetting> = []
    /// Above temperature 0, starts each reply with a random token, whatever
    /// sampling settings it lists.
    var samplesAtRandom = false
    /// Above temperature 0, gives a seeded request a random first token while
    /// an unseeded one runs, as one random state for every request would. An
    /// unseeded request runs until the next request starts.
    var sharesOneRandomState = false
    let log = Log()

    func canServe(_ model: EngineModel) async -> Bool { model.id.hasPrefix(name) }

    func loadBytes(_ model: EngineModel) async throws -> Int { loadBytes }

    func minimumMemoryLimit(_ model: EngineModel) async throws -> Int { minimumMemoryLimit ?? loadBytes }

    func open(_ model: EngineModel) async throws -> any LoadedModel {
        if failsToOpen { throw StubError.cannotOpen }
        return StubModel(engine: self, id: model.id)
    }

    func open(_ model: EngineModel, memoryLimit: Int?) async throws -> any LoadedModel {
        log.opened(model.id, memoryLimit: memoryLimit)
        await openGate?.wait()
        return try await open(model)
    }

    /// What happened to the engine's models, for tests to observe.
    final class Log: Sendable {
        private let state = Mutex<(closed: [String], cancelled: Int, trimmed: Int)>(([], 0, 0))
        private let limits = Mutex<[String: Int?]>([:])
        private let cancellations: AsyncStream<Void>
        private let cancellationSignal: AsyncStream<Void>.Continuation
        private let closeStarts: AsyncStream<Void>
        private let closeStartSignal: AsyncStream<Void>.Continuation
        private let openStarts: AsyncStream<Void>
        private let openStartSignal: AsyncStream<Void>.Continuation

        init() {
            (cancellations, cancellationSignal) = AsyncStream.makeStream()
            (closeStarts, closeStartSignal) = AsyncStream.makeStream()
            (openStarts, openStartSignal) = AsyncStream.makeStream()
        }

        /// The unseeded requests running on an engine that `sharesOneRandomState`.
        private let running = Mutex<[Gate]>([])

        /// Registers a request that runs until the next one starts.
        func runUntilTheNextRequest() -> Gate {
            let gate = Gate()
            running.withLock { $0.append(gate) }
            return gate
        }

        /// Called as a request starts: lets the running ones finish, and says whether there were any.
        func requestStarts() -> Bool {
            let gates = running.withLock { running in
                defer { running = [] }
                return running
            }
            for gate in gates { gate.open() }
            return !gates.isEmpty
        }

        var closed: [String] { state.withLock { $0.closed } }
        var trimmed: Int { state.withLock { $0.trimmed } }
        /// The limit each model was last opened with, by model ID.
        var openedWithLimit: [String: Int?] { limits.withLock { $0 } }

        func opened(_ id: String, memoryLimit: Int?) {
            limits.withLock { $0[id] = memoryLimit }
            openStartSignal.yield()
        }

        /// Returns once a model has entered `open`.
        func waitForOpenStart() async {
            for await _ in openStarts { return }
        }

        func close(_ id: String) { state.withLock { $0.closed.append(id) } }
        func trim(_ bytes: Int) { state.withLock { $0.trimmed += bytes } }
        func cancel() {
            state.withLock { $0.cancelled += 1 }
            cancellationSignal.yield()
        }

        /// Returns once a request has been cancelled.
        func waitForCancellation() async {
            for await _ in cancellations { return }
        }

        func closeStarted() { closeStartSignal.yield() }

        /// Returns once a model has entered `close`.
        func waitForCloseStart() async {
            for await _ in closeStarts { return }
        }
    }

    /// Holds callers of `wait` until `open` is called.
    final class Gate: Sendable {
        private let state = Mutex<(isOpen: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

        func wait() async {
            await withCheckedContinuation { continuation in
                let isOpen = state.withLock { state in
                    if !state.isOpen { state.waiters.append(continuation) }
                    return state.isOpen
                }
                if isOpen { continuation.resume() }
            }
        }

        func open() {
            let waiters = state.withLock { state in
                state.isOpen = true
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters { waiter.resume() }
        }
    }
}

enum StubError: Error { case cannotOpen, cannotTokenize, closed }

final class StubModel: LoadedModel {
    let engine: StubEngine
    let id: String
    /// This instance's own state: the same ID can be opened again after a close.
    private let isClosed = Mutex(false)

    init(engine: StubEngine, id: String) {
        self.engine = engine
        self.id = id
    }

    func tokenize(_ text: String) async throws -> [Int] {
        if engine.failsToTokenize { throw StubError.cannotTokenize }
        return text.utf8.map(Int.init)
    }

    func detokenize(_ tokens: [Int]) async throws -> String {
        String(decoding: tokens.map(UInt8.init), as: UTF8.self)
    }

    func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<EngineEvent, any Error>.makeStream()
        if isClosed.withLock({ $0 }), !engine.servesAfterClose {
            continuation.finish(throwing: StubError.closed)
            return stream
        }
        var besideAnother = false
        var runsUntilTheNextRequest: StubEngine.Gate?
        if engine.sharesOneRandomState, (request.temperature ?? 1) > 0 {
            besideAnother = engine.log.requestStarts()
            if request.seed == nil { runsUntilTheNextRequest = engine.log.runUntilTheNextRequest() }
        }
        let (produced, stopToken) = reply(to: request, randomFirst: besideAnother && request.seed != nil)
        let stalls = engine.stallsAfterFirstToken
        let holds = engine.holdsAfterFirstToken
        let log = engine.log
        let task = Task {
            for (index, token) in produced.enumerated() {
                continuation.yield(.tokens([token]))
                if index == 0, let runsUntilTheNextRequest { await runsUntilTheNextRequest.wait() }
                if index == 0, let holds { await holds.wait() }
                if stalls, index == 0 {
                    // Sleeps until the consumer goes away.
                    try? await Task.sleep(for: .seconds(3600))
                    return
                }
            }
            continuation.yield(.finished(EngineCompletion(
                reason: stopToken == nil ? .length : .stop,
                promptTokenCount: request.promptTokens.count, generatedTokenCount: produced.count,
                promptTime: 0, generationTime: 0,
                stopToken: stopToken ?? (engine.namesAStopTokenAtTheLimit ? 0 : nil))))
            continuation.finish()
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination {
                task.cancel()
                log.cancel()
            }
        }
        return stream
    }

    var acceptsStopTokens: Bool { engine.acceptsStopTokens }

    func stopTokens() async throws -> Set<Int>? { engine.reportedStopTokens }

    /// The tokens `request` gets, and the token that stopped them when one did.
    private func reply(to request: EngineRequest, randomFirst: Bool) -> (tokens: [Int], stop: Int?) {
        var written = engine.tokens + [0]
        if randomFirst || (engine.samplesAtRandom && (request.temperature ?? 1) > 0) {
            written[0] = Int.random(in: 1...1_000_000)
        }
        let stops = engine.acceptsStopTokens && !engine.ignoresStopTokens ? request.stopTokens ?? [0] : [0]
        let limit = min(engine.ignoresMaxTokens ? .max : request.maxTokens ?? .max, 1000)
        var tokens: [Int] = []
        while true {
            let token = written[tokens.count % written.count]
            if stops.contains(token) { return (tokens, token) }
            if tokens.count >= limit { return (tokens, nil) }
            tokens.append(token)
        }
    }

    func memory() async -> EngineMemory {
        EngineMemory(active: engine.loadBytes, cache: 10, peak: engine.loadBytes)
    }

    func trim(toFree bytes: Int) async -> Int {
        let freed = min(bytes, 10)
        engine.log.trim(freed)
        return freed
    }

    func close() async {
        engine.log.closeStarted()
        await engine.closeGate?.wait()
        isClosed.withLock { $0 = true }
        engine.log.close(id)
    }
}
