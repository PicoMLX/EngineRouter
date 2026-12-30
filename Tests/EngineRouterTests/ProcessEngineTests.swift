#if os(macOS)
import Darwin
import EngineRouter
@testable import EngineRouterRemote
import Foundation
import Synchronization
import Testing

@Suite("Engines in processes of their own", .timeLimit(.minutes(1)))
struct ProcessEngineTests {
    private let model = EngineModel(id: "a-one", directory: URL(fileURLWithPath: "/models/a-one"))
    private let request = EngineRequest(promptTokens: [1])
    /// A request the pausing engine never finishes.
    private let pausingRequest = EngineRequest(promptTokens: [1], maxTokens: 1)

    @Test("Listing the engine starts no process; opening a model starts one, which the engine's other models share")
    func aModelOpensInAProcessStartedForIt() async throws {
        let launcher = Launcher { _ in PausingEngine(tokens: [7]) }
        let engine = Self.engine(launcher)
        #expect(engine.name == "pausing")
        #expect(engine.acceptsMemoryLimit)
        #expect(engine.samplingSettings == [.seed])
        #expect(launcher.count == 0)

        let first = try await engine.open(model, memoryLimit: 100)
        let second = try await engine.open(EngineModel(id: "b", directory: model.directory))
        #expect(launcher.count == 1)
        #expect(try await Self.collect(first.generate(request)).first == .tokens([7]))
        #expect(try await second.tokenize("x") == [1, 2])
        #expect(await first.memory().active == 5)
        #expect(try await engine.loadBytes(model) == 10)
        #expect(launcher.count == 1)
    }

    @Test("A request whose process ends before it produced anything runs again on the model reopened in a new process, with its limit")
    func aRequestWithNothingYetRunsAgain() async throws {
        let (started, starting) = AsyncStream<Int>.makeStream()
        let limits = Mutex<[Int?]>([])
        let launcher = Launcher { number in
            PausingEngine(tokens: number == 1 ? [] : [5, 6], pauses: number == 1, started: { starting.yield(number) }) {
                limit in limits.withLock { $0.append(limit) }
            }
        }
        let loaded = try await Self.engine(launcher).open(model, memoryLimit: 100)
        let reply = Task { [request] in try await Self.collect(loaded.generate(request)) }
        var starts = started.makeAsyncIterator()
        #expect(await starts.next() == 1)
        launcher.process(1).crash()

        let events = try await reply.value
        #expect(events.first == .tokens([5, 6]))
        #expect(await starts.next() == 2)
        #expect(launcher.count == 2)
        #expect(limits.withLock { $0 } == [100, 100])
    }

    @Test("Native workers retire after close and a new open waits for actual process exit",
          arguments: ["magnitude", "layr", "splash"])
    func nativeWorkerExitsOnClose(name: String) async throws {
        let launcher = Launcher { n in PausingEngine(name: name, isExclusive: true, tokens: [n]) }
        let engine = Self.engine(launcher, exitGrace: .seconds(20),
                                 description: PausingEngine(name: name, isExclusive: true, tokens: []))
        var loaded = try await engine.open(model)
        // No successful generation to reset the crash count between closes.
        for n in 1...4 {
            let worker = launcher.process(n)
            let closed = ExitSignal()
            let closing = Task { [loaded] in
                await loaded.close()
                closed.signal()
            }
            try #require(try await worker.inputEnds(within: .seconds(3)))
            let next = Task { try await engine.open(model) }
            try await RemoteEngineTests.giveTimeToReturnEarly()
            #expect(!closed.hasSignalled)
            #expect(launcher.count == n)
            worker.crash()
            await closing.value
            #expect(!worker.wasKilled)
            loaded = try await next.value
            #expect(launcher.count == n + 1)
        }
        #expect(try await Self.collect(loaded.generate(request)).first == .tokens([5]))
        launcher.process(5).crash()
        await loaded.close()
    }

    @Test("A Magnitude worker finishes an in-flight inspection, then gets killed if it ignores EOF")
    func magnitudeWorkerDrainsBeforeExit() async throws {
        let gate = StubEngine.Gate()
        defer { gate.open() }
        let asked = ExitSignal()
        let closing = ExitSignal()
        let worker = PausingEngine(name: "magnitude", isExclusive: true, tokens: [1],
                                   canServeGate: gate, asked: { asked.signal() }, closing: { closing.signal() })
        let launcher = Launcher { _ in worker }
        let engine = Self.engine(launcher, exitGrace: .milliseconds(100), description: worker)
        let loaded = try await engine.open(model)
        let inspecting = Task { await engine.canServe(model) }
        await asked.wait()
        let close = Task { await loaded.close() }
        await closing.wait()
        try await RemoteEngineTests.giveTimeToReturnEarly()
        #expect(!launcher.process(1).wasKilled)
        gate.open()
        #expect(await inspecting.value)
        await close.value
        #expect(launcher.process(1).wasKilled)
        #expect(launcher.count == 1)
    }

    @Test("Old vMLX records still allow just one open model across the agent")
    func oldVMLXRecordIsExclusive() async throws {
        let worker = PausingEngine(name: "vmlx", tokens: [1])
        let launcher = Launcher { _ in worker }
        let engine = Self.engine(launcher, description: worker)
        #expect(engine.isExclusive)
        let loaded = try await engine.open(model)
        await #expect(throws: RouterError.exclusiveConflict(openModels: [model.id])) {
            _ = try await engine.open(EngineModel(id: "other", directory: model.directory))
        }
        await loaded.close()
        let another = try await engine.open(model)
        #expect(launcher.count == 1)
        await another.close()
        launcher.process(1).crash()
    }

    @Test("A request that had produced tokens fails once its process has exited, and the app hears that the engine's process ended")
    func aRequestWithTokensFailsOnceTheProcessHasExited() async throws {
        let launcher = Launcher { _ in PausingEngine(tokens: [1]) }
        let app = try await RemoteEngineTests.connect(
            to: EngineServer(engines: [Self.engine(launcher)], version: "agent"))
        let loaded = try await app.engines[0].open(model)
        let firstTokens = ExitSignal()
        let ended = Mutex(false)
        let reply = Task { [pausingRequest] () -> (any Error)? in
            defer { ended.withLock { $0 = true } }
            var events = loaded.generate(pausingRequest).makeAsyncIterator()
            _ = try? await events.next()
            firstTokens.signal()
            do {
                while try await events.next() != nil {}
                return nil
            } catch {
                return error
            }
        }
        await firstTokens.wait()
        launcher.process(1).crash(exits: false)
        try await RemoteEngineTests.giveTimeToReturnEarly()
        #expect(!ended.withLock { $0 })

        launcher.process(1).exit()
        #expect(await reply.value as? RemoteEngineError == .engineProcessEnded)
        #expect(launcher.count == 1)
    }

    @Test("A process that still runs after its pipe ended is ended, and its request then fails")
    func aProcessThatOutlivesItsPipeIsEnded() async throws {
        let launcher = Launcher { _ in PausingEngine(tokens: [1]) }
        let loaded = try await Self.engine(launcher, exitGrace: .milliseconds(100)).open(model)
        var events = loaded.generate(pausingRequest).makeAsyncIterator()
        #expect(try await events.next() == .tokens([1]))
        launcher.process(1).crash(exits: false)

        await #expect(throws: RemoteEngineError.disconnected) { _ = try await events.next() }
        #expect(launcher.process(1).wasKilled)
    }

    @Test("A model whose process ended while it was idle holds nothing, and its next request opens it in a new process")
    func anIdleModelReopensOnItsNextRequest() async throws {
        let launcher = Launcher { number in PausingEngine(tokens: [number]) }
        let loaded = try await Self.engine(launcher).open(model, memoryLimit: 64)
        launcher.process(1).crash()
        while await loaded.memory().active != 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(launcher.count == 1)

        #expect(try await Self.collect(loaded.generate(request)).first == .tokens([2]))
        #expect(launcher.count == 2)
        #expect(await loaded.memory().active == 5)
    }

    @Test("A new process starts only once the one that ended has exited, so a model never holds memory in two")
    func aNewProcessWaitsForTheOldOneToExit() async throws {
        let launcher = Launcher { number in PausingEngine(tokens: [number]) }
        let engine = Self.engine(launcher, exitGrace: .seconds(30))
        let loaded = try await engine.open(model)
        launcher.process(1).crash(exits: false)
        let reply = Task { [request] in try await Self.collect(loaded.generate(request)) }
        try await RemoteEngineTests.giveTimeToReturnEarly()
        let sizing = Task { try await engine.loadBytes(model) }
        try await RemoteEngineTests.giveTimeToReturnEarly()
        #expect(launcher.count == 1)

        launcher.process(1).exit()
        #expect(try await sizing.value == 10)
        #expect(try await reply.value.first == .tokens([2]))
        #expect(launcher.count == 2)
    }

    @Test("Closing a model whose process's pipe ended returns once the process has exited, and starts nothing")
    func closingWaitsForTheProcessToExit() async throws {
        let launcher = Launcher { _ in PausingEngine(tokens: [1]) }
        let loaded = try await Self.engine(launcher, exitGrace: .seconds(30)).open(model)
        launcher.process(1).crash(exits: false)
        let closed = Mutex(false)
        let closing = Task {
            await loaded.close()
            closed.withLock { $0 = true }
        }
        try await RemoteEngineTests.giveTimeToReturnEarly()
        #expect(!closed.withLock { $0 })

        launcher.process(1).exit()
        await closing.value
        #expect(launcher.count == 1)
    }

    @Test("A model reopened in a process whose pipe ended as it opened closes only once that process has exited")
    func aModelReopenedAsItsPipeEndsClosesOnceTheProcessExits() async throws {
        let (opened, opening) = AsyncStream<Void>.makeStream()
        let gate = StubEngine.Gate()
        let launcher = Launcher { number in
            number == 1 ? PausingEngine(tokens: []) : PausingEngine(tokens: [], opened: { _ in opening.yield() }, openGate: gate)
        }
        let engine = Self.engine(launcher, exitGrace: .seconds(30))
        let loaded = try await engine.open(model, memoryLimit: 100)
        launcher.process(1).crash()

        // Reopens the model in a second process, which waits before it answers.
        let reply = Task { try await loaded.tokenize("x") }
        var opens = opened.makeAsyncIterator()
        await opens.next()
        // Another request finds the second process's pipe ended, and the
        // engine starts waiting for it to exit, before the open's answer comes.
        var exitWaits = launcher.process(2).exitWaits.makeAsyncIterator()
        await exitWaits.next()
        launcher.process(2).stopReading()
        let sizing = Task { try await engine.loadBytes(model) }
        await exitWaits.next()
        gate.open()
        try await RemoteEngineTests.giveTimeToReturnEarly()

        let closed = Mutex(false)
        let closing = Task {
            await loaded.close()
            closed.withLock { $0 = true }
        }
        try await RemoteEngineTests.giveTimeToReturnEarly()
        #expect(!closed.withLock { $0 })

        launcher.process(2).exit()
        await closing.value
        _ = try? await reply.value
        _ = try? await sizing.value
    }

    @Test("After processes end three times in a row while a model is in use the engine stops opening it, and a finished request starts the count again")
    func threeCrashesInARowStopTheModel() async throws {
        let (started, starting) = AsyncStream<Int>.makeStream()
        let launcher = Launcher { number in PausingEngine(tokens: [], started: { starting.yield(number) }) }
        let engine = Self.engine(launcher)
        let loaded = try await engine.open(model)
        var starts = started.makeAsyncIterator()

        // Ends every process the request starts on: the first and its retry.
        let first = Task { [pausingRequest] in try await Self.collect(loaded.generate(pausingRequest)) }
        launcher.process(try #require(await starts.next())).crash()
        launcher.process(try #require(await starts.next())).crash()
        await #expect(throws: RemoteEngineError.disconnected) { try await first.value }

        // Runs to its end in a third process.
        #expect(try await Self.collect(loaded.generate(request)).last.map(Self.isFinished) == true)
        #expect(await starts.next() == 3)

        let second = Task { [pausingRequest] in try await Self.collect(loaded.generate(pausingRequest)) }
        launcher.process(try #require(await starts.next())).crash()
        launcher.process(try #require(await starts.next())).crash()
        await #expect(throws: RemoteEngineError.disconnected) { try await second.value }

        let third = Task { [pausingRequest] in try await Self.collect(loaded.generate(pausingRequest)) }
        launcher.process(try #require(await starts.next())).crash()
        await #expect(throws: RemoteEngineError.stoppedAfterCrashes(model.id)) { try await third.value }
        await #expect(throws: RemoteEngineError.stoppedAfterCrashes(model.id)) { try await engine.open(model) }
        #expect(launcher.count == 5)
    }

    @Test("An app can reset the count for a model the engine stopped after crashes: the model then reopens in a new process, and three more crashes stop it again")
    func anAppCanResetTheCrashCount() async throws {
        let (started, starting) = AsyncStream<Int>.makeStream()
        let launcher = Launcher { number in PausingEngine(tokens: [], started: { starting.yield(number) }) }
        let app = try await RemoteEngineTests.connect(
            to: EngineServer(engines: [Self.engine(launcher)], version: "agent"))
        let engine = app.engines[0]
        let loaded = try await engine.open(model)
        var starts = started.makeAsyncIterator()

        // Three processes end while it runs: the first request's and its
        // retry's, then the second request's.
        let first = Task { [pausingRequest] in try await Self.collect(loaded.generate(pausingRequest)) }
        launcher.process(try #require(await starts.next())).crash()
        launcher.process(try #require(await starts.next())).crash()
        await #expect(throws: RemoteEngineError.engineProcessEnded) { try await first.value }
        let second = Task { [pausingRequest] in try await Self.collect(loaded.generate(pausingRequest)) }
        launcher.process(try #require(await starts.next())).crash()
        await #expect(throws: RemoteEngineError.stoppedAfterCrashes(model.id)) { try await second.value }
        await #expect(throws: RemoteEngineError.stoppedAfterCrashes(model.id)) { try await engine.open(model) }
        #expect(launcher.count == 3)

        // It opens again, in a new process.
        try await engine.resetCrashCount(of: model)
        _ = try await engine.open(model)
        #expect(launcher.count == 4)

        // The count starts from zero: the model open before the stop runs
        // there, and stops again after three more crashes.
        let third = Task { [pausingRequest] in try await Self.collect(loaded.generate(pausingRequest)) }
        launcher.process(try #require(await starts.next())).crash()
        launcher.process(try #require(await starts.next())).crash()
        await #expect(throws: RemoteEngineError.engineProcessEnded) { try await third.value }
        let fourth = Task { [pausingRequest] in try await Self.collect(loaded.generate(pausingRequest)) }
        launcher.process(try #require(await starts.next())).crash()
        await #expect(throws: RemoteEngineError.stoppedAfterCrashes(model.id)) { try await fourth.value }
        #expect(launcher.count == 6)
    }

    @Test("A model that lays out its own prompts reopens after its process ends, as a token model does")
    func aChatModelReopens() async throws {
        let launcher = Launcher { _ in ChatStubEngine() }
        let loaded = try await Self.engine(launcher, description: ChatStubEngine()).open(model)
        let chat = try #require(loaded as? any ChatModel)
        launcher.process(1).crash()
        let chatRequest = ChatRequest(messages: [ChatMessage(role: .user, content: "Look.")])

        var events: [ChatEvent] = []
        for try await event in chat.chat(chatRequest) { events.append(event) }
        #expect(events == ChatStubModel.events)
        #expect(try await chat.countPromptTokens(chatRequest) == 10)
        #expect(launcher.count == 2)
    }

    @Test("A started process gets its pipes as standard input and output, and its exit ends what it wrote")
    func aStartedProcessUsesItsPipes() async throws {
        let process = try EngineProcess.start(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [])
        try process.toProcess.write(contentsOf: Data("hi".utf8))
        #expect(try process.fromProcess.read(upToCount: 2) == Data("hi".utf8))
        try process.toProcess.close()
        await process.exited()
        #expect(try process.fromProcess.readToEnd() ?? Data() == Data())

        let sleeping = try EngineProcess.start(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"])
        sleeping.kill()
        await sleeping.exited()
    }

    @Test("A process started later doesn't hold an earlier one's pipes open, so the earlier one still ends with its input")
    func aLaterProcessDoesNotHoldEarlierPipes() async throws {
        let cat = URL(fileURLWithPath: "/bin/cat")
        let earlier = try EngineProcess.start(executable: cat, arguments: [])
        let later = try EngineProcess.start(executable: cat, arguments: [])
        try earlier.toProcess.close()
        await earlier.exited()
        #expect(try earlier.fromProcess.readToEnd() ?? Data() == Data())
        try later.toProcess.close()
        await later.exited()
    }

    @Test("An agent that starts after another crashed waits for the processes that one started, and ends those that outlive the grace period")
    func aNewAgentWaitsForTheEarlierProcesses() async throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "ProcessEngineTests-\(UUID().uuidString)/processes.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let earlier = ProcessRecord(url: url)
        #expect(!earlier.hasRunningProcesses)
        let sleep = URL(fileURLWithPath: "/bin/sleep")
        let short = try EngineProcess.start(executable: sleep, arguments: ["0.5"], record: earlier)
        let long = try EngineProcess.start(executable: sleep, arguments: ["30"], record: earlier)
        #expect(ProcessRecord(url: url).hasRunningProcesses)

        let clock = ContinuousClock()
        let waited = await clock.measure {
            await ProcessRecord(url: url).waitForEarlierProcesses(grace: .seconds(2))
        }
        #expect(waited >= .seconds(2))
        #expect(waited < .seconds(20))
        await short.exited()
        await long.exited()
        #expect(!ProcessRecord(url: url).hasRunningProcesses)

        let again = await clock.measure {
            await ProcessRecord(url: url).waitForEarlierProcesses(grace: .seconds(20))
        }
        #expect(again < .seconds(2))
    }

    @Test("Asking whether the engine runs a model, when its process ends first, asks again in a new process")
    func askingAboutAModelRunsAgain() async throws {
        let (asked, asking) = AsyncStream<Int>.makeStream()
        let launcher = Launcher { number in
            PausingEngine(tokens: [], canServeGate: number == 1 ? StubEngine.Gate() : nil, asked: { asking.yield(number) })
        }
        let engine = Self.engine(launcher)
        let answer = Task { [model] in await engine.canServe(model) }
        var asks = asked.makeAsyncIterator()
        #expect(await asks.next() == 1)
        launcher.process(1).crash()

        #expect(await answer.value)
        #expect(launcher.count == 2)
    }

    @Test("A second close of a model returns once its process has closed it, as the first does")
    func aSecondCloseWaitsForTheFirst() async throws {
        let gate = StubEngine.Gate()
        let (closing, closes) = AsyncStream<Void>.makeStream()
        let launcher = Launcher { _ in PausingEngine(tokens: [], closeGate: gate, closing: { closes.yield() }) }
        let loaded = try await Self.engine(launcher).open(model)
        let first = Task { await loaded.close() }
        var started = closing.makeAsyncIterator()
        await started.next()
        let returned = Mutex(false)
        let second = Task {
            await loaded.close()
            returned.withLock { $0 = true }
        }
        try await RemoteEngineTests.giveTimeToReturnEarly()
        #expect(!returned.withLock { $0 })
        gate.open()
        await first.value
        await second.value
        #expect(returned.withLock { $0 })
    }

    @Test("Letting go of the engine and its models ends the pipe to its process, so the process exits")
    func lettingGoEndsTheProcess() async throws {
        let launcher = Launcher { _ in PausingEngine(tokens: [7]) }
        do {
            let loaded = try await Self.engine(launcher).open(model)
            #expect(try await loaded.tokenize("x") == [1, 2])
            await loaded.close()
        }
        #expect(try await launcher.process(1).inputEnds(within: .seconds(5)))
    }

    static func engine(
        _ launcher: Launcher, exitGrace: Duration = .seconds(5),
        description engine: any InferenceEngine = PausingEngine(tokens: [])
    ) -> ProcessEngine {
        ProcessEngine(RemoteEngineDescription(engine), exitGrace: exitGrace) { try launcher.start() }
    }

    static func collect<Event: Sendable>(_ events: AsyncThrowingStream<Event, any Error>) async throws -> [Event] {
        var collected: [Event] = []
        for try await event in events { collected.append(event) }
        return collected
    }

    static func isFinished(_ event: EngineEvent) -> Bool {
        if case .finished = event { true } else { false }
    }
}

/// Starts stand-ins for an engine's processes: the first serves the engine
/// `engine(1)` gives, the second `engine(2)`'s, and so on.
final class Launcher: Sendable {
    private let made = Mutex<[FakeProcess]>([])
    private let engine: @Sendable (Int) -> any InferenceEngine

    init(_ engine: @escaping @Sendable (Int) -> any InferenceEngine) {
        self.engine = engine
    }

    var count: Int { made.withLock { $0.count } }

    func start() throws -> EngineProcess {
        made.withLock { made in
            let fake = FakeProcess(engine: engine(made.count + 1))
            made.append(fake)
            return fake.process
        }
    }

    /// The `number`th process started, counting from 1.
    func process(_ number: Int) -> FakeProcess {
        made.withLock { $0[number - 1] }
    }
}

/// An engine's process, played by a server in the test's own process over
/// two socket pairs. The test ends its pipe, and says when it exits.
final class FakeProcess: Sendable {
    let process: EngineProcess
    private let sockets: ServerSockets
    private let exited = ExitSignal()
    private let killed = ExitSignal()
    /// Set once the server's side of the pipe has ended.
    private let inputEnded = ExitSignal()
    /// Says each time something starts to wait for the process to exit: the
    /// engine does once it starts the process, and again once it learns that
    /// the process's pipe ended.
    let exitWaits: AsyncStream<Void>

    var wasKilled: Bool { killed.hasSignalled }

    init(engine: any InferenceEngine) {
        let requests = Self.socketPair()
        let answers = Self.socketPair()
        let sockets = ServerSockets(
            input: FileHandle(fileDescriptor: requests[1], closeOnDealloc: true),
            output: FileHandle(fileDescriptor: answers[0], closeOnDealloc: true))
        self.sockets = sockets
        let (exitWaits, waiting) = AsyncStream<Void>.makeStream()
        self.exitWaits = exitWaits
        process = EngineProcess(
            toProcess: FileHandle(fileDescriptor: requests[0], closeOnDealloc: true),
            fromProcess: FileHandle(fileDescriptor: answers[1], closeOnDealloc: true),
            exited: { [exited] in
                waiting.yield()
                await exited.wait()
            },
            kill: { [exited, killed] in
                killed.signal()
                sockets.end()
                exited.signal()
            })
        Task.detached { [inputEnded] in
            await EngineServer(engines: [engine], version: "process").serve(input: sockets.input, output: sockets.output)
            inputEnded.signal()
        }
    }

    /// Whether the process's input ends within `limit`, as it does when the
    /// engine lets go of the process. A real process then exits.
    func inputEnds(within limit: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while !inputEnded.hasSignalled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return inputEnded.hasSignalled
    }

    /// The process crashes: its pipe ends, and it exits unless `exits` is false.
    func crash(exits: Bool = true) {
        sockets.end()
        if exits { exit() }
    }

    func exit() {
        exited.signal()
    }

    /// The process stops reading: the pipe to it ends, so the next request
    /// to it fails, while what it writes still arrives.
    func stopReading() {
        shutdown(process.toProcess.fileDescriptor, SHUT_WR)
    }

    private static func socketPair() -> [Int32] {
        var pair: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        return pair
    }
}

/// The server's ends of a fake process's sockets.
final class ServerSockets: Sendable {
    let input: FileHandle
    let output: FileHandle
    private let isEnded = Mutex(false)

    init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
    }

    /// Ends the pipe both ways. Shutting the sockets down, rather than
    /// closing them, keeps their numbers from being reused while the
    /// server's threads still read. The output goes first, as a crashed
    /// process writes nothing more: once its input ends, the server answers
    /// each stream it was running with `.ended`, which the engine would take
    /// as a stream that finished.
    func end() {
        guard !isEnded.withLock({ ended in
            defer { ended = true }
            return ended
        }) else { return }
        shutdown(output.fileDescriptor, SHUT_RDWR)
        shutdown(input.fileDescriptor, SHUT_RDWR)
    }
}

/// An engine whose replies yield `tokens` at once, then wait until their
/// process ends when `pauses` says so, or else finish. Unless `pauses` is
/// given, a request with `maxTokens` 1 waits.
struct PausingEngine: InferenceEngine {
    var name = "pausing"
    var isExclusive = false
    let acceptsMemoryLimit = true
    let samplingSettings: Set<SamplingSetting> = [.seed]
    let tokens: [Int]
    var pauses: Bool?
    /// Told when a request starts.
    var started: @Sendable () -> Void = {}
    /// Told each open's memory limit.
    var opened: @Sendable (Int?) -> Void = { _ in }
    /// When set, `open` waits here, after telling `opened`.
    var openGate: StubEngine.Gate?
    /// When set, `canServe` waits here, after telling `asked`.
    var canServeGate: StubEngine.Gate?
    var asked: @Sendable () -> Void = {}
    /// When set, a model's `close` waits here, after telling `closing`.
    var closeGate: StubEngine.Gate?
    var closing: @Sendable () -> Void = {}

    func canServe(_ model: EngineModel) async -> Bool {
        asked()
        await canServeGate?.wait()
        return true
    }
    func loadBytes(_ model: EngineModel) async throws -> Int { 10 }
    func open(_ model: EngineModel) async throws -> any LoadedModel { try await open(model, memoryLimit: nil) }

    func open(_ model: EngineModel, memoryLimit: Int?) async throws -> any LoadedModel {
        opened(memoryLimit)
        await openGate?.wait()
        return PausingModel(engine: self)
    }
}

struct PausingModel: LoadedModel {
    let engine: PausingEngine

    func tokenize(_ text: String) async throws -> [Int] { [1, 2] }
    func detokenize(_ tokens: [Int]) async throws -> String { "x" }

    func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { continuation in
            engine.started()
            if !engine.tokens.isEmpty { continuation.yield(.tokens(engine.tokens)) }
            guard !(engine.pauses ?? (request.maxTokens == 1)) else { return }
            continuation.yield(.finished(EngineCompletion(
                reason: .stop, promptTokenCount: request.promptTokens.count,
                generatedTokenCount: engine.tokens.count, promptTime: 0, generationTime: 0)))
            continuation.finish()
        }
    }

    func memory() async -> EngineMemory { EngineMemory(active: 5, cache: 0, peak: 5) }
    func trim(toFree bytes: Int) async -> Int { 0 }

    func close() async {
        engine.closing()
        await engine.closeGate?.wait()
    }
}
#endif
