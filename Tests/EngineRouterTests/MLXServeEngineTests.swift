#if os(macOS)
import Dispatch
import EngineRouter
import Foundation
import Synchronization
import Testing
@testable import EngineRouterMLXServe

struct MLXServeEngineTests {
    @Test
    func aMissingLibraryIsReportedWhenTheEngineIsCreated() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dylib")

        #expect {
            try MLXServeEngine(libraryURL: missing)
        } throws: { error in
            guard case MLXServeError.library = error else { return false }
            return true
        }
    }

    @Test
    func theEngineSaysWhatItsLibraryRuns() {
        let support = EngineModelSupport(architectures: ["qwen3_5"], weightFormats: ["affine"])
        let library = MLXServeLibrary(
            canServe: { _ in 0 }, loadBytes: { _ in -1 }, minMemoryLimit: { _ in -1 }, open: { _, _, _, _ in nil },
            close: { _ in }, tokenize: { _, _, _, _, _ in -1 }, detokenize: { _, _, _, _, _ in -1 },
            submit: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in 1 }, cancel: { _, _ in },
            memory: { _, _ in -1 }, trim: { _, _ in 0 }, modelSupport: support)

        #expect(MLXServeEngine(library: library).modelSupport == support)
    }

    @Test
    func theEngineListsEverySamplingSetting() {
        let library = MLXServeLibrary(
            canServe: { _ in 0 }, loadBytes: { _ in -1 }, minMemoryLimit: { _ in -1 }, open: { _, _, _, _ in nil },
            close: { _ in }, tokenize: { _, _, _, _, _ in -1 }, detokenize: { _, _, _, _, _ in -1 },
            submit: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in 1 }, cancel: { _, _ in },
            memory: { _, _ in -1 }, trim: { _, _ in 0 })

        #expect(MLXServeEngine(library: library).samplingSettings == Set(SamplingSetting.allCases))
    }
}

/// An engine over entry points that stand in for the library: its model's
/// weights take 100 bytes and open with a limit of at least 150, and an open
/// records the limit it is handed and fails.
@Suite(.serialized)
struct MLXServeMemoryLimitTests {
    private static let openedWithLimit = Mutex<Int64?>(nil)

    private let model = EngineModel(id: "fake", directory: URL(fileURLWithPath: "/models/fake"))

    private let engine = MLXServeEngine(library: MLXServeLibrary(
        canServe: { _ in 1 }, loadBytes: { _ in 100 }, minMemoryLimit: { _ in 150 },
        open: { _, limit, _, _ in
            MLXServeMemoryLimitTests.openedWithLimit.withLock { $0 = limit }
            return nil
        },
        close: { _ in }, tokenize: { _, _, _, _, _ in -1 }, detokenize: { _, _, _, _, _ in -1 },
        submit: { _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ in 1 }, cancel: { _, _ in },
        memory: { _, _ in -1 }, trim: { _, _ in 0 }))

    @Test
    func theEngineReportsTheWeightsAndTakesALimit() async throws {
        #expect(try await engine.loadBytes(model) == 100)
        #expect(try await engine.minimumMemoryLimit(model) == 150)
        #expect(engine.acceptsMemoryLimit)
    }

    @Test
    func theLibraryOpensTheModelWithTheLimitItIsHanded() async {
        for (limit, handed): (Int?, Int64) in [(1_000, 1_000), (nil, 0)] {
            await #expect(throws: MLXServeError.self) { try await engine.open(model, memoryLimit: limit) }
            #expect(Self.openedWithLimit.withLock { $0 } == handed)
        }
        await #expect(throws: MLXServeError.self) { try await engine.open(model) }
        #expect(Self.openedWithLimit.withLock { $0 } == 0)
    }

    @Test
    func theRouterChargesTheLimitAndRefusesOneBelowTheEnginesMinimum() async {
        let router = Router(engines: [engine], memoryBudget: 500)

        await #expect(throws: RouterError.insufficientMemory(needed: 1_000, available: 500)) {
            try await router.open(model, on: "mlx-serve", memoryLimit: 1_000)
        }
        // Above the weights, but below what mlx-serve needs to load them.
        Self.openedWithLimit.withLock { $0 = nil }
        await #expect(
            throws: RouterError.memoryLimitBelowMinimum(model: "fake", memoryLimit: 149, minimum: 150)
        ) {
            try await router.open(model, on: "mlx-serve", memoryLimit: 149)
        }
        #expect(Self.openedWithLimit.withLock { $0 } == nil)
    }
}

/// A model over entry points that stand in for the library. C function
/// pointers capture nothing, so what they record lives in `FakeLibrary`.
@Suite(.serialized)
struct MLXServeModelTests {
    private enum FakeLibrary {
        static let submits = Mutex(0)
        /// The stop tokens each submission was handed, `nil` for the model's own.
        static let stops = Mutex<[[Int32]?]>([])
        /// What the fake engine reports: 4 tokens generated, stopped by token 9.
        static let usage: [Int64] = [1, 0, 4, 10, 20, 9]
        static let closeMayFinish = DispatchSemaphore(value: 0)
        /// What the fake detokenizer writes: text with a NUL character inside it.
        static let text: [UInt8] = Array("a\u{0}b".utf8)
        /// A request a fake left running: its id, and its final callback's arguments.
        static let running = Mutex<(id: UInt64, callback: MLXServeLibrary.EventCallback?, context: UInt)?>(nil)
        /// The ids of the requests the library was asked to cancel.
        static let cancelled = Mutex<[UInt64]>([])
        /// The sampling arguments each submission was handed.
        static let sampling = Mutex<[Sampling]>([])
    }

    private struct Sampling: Equatable {
        var temperature: Float, topP: Float, topK: Int32, minP: Float
        var repetitionPenalty: Float, repetitionWindow: Int32, presencePenalty: Float, presenceWindow: Int32
        var frequencyPenalty: Float, frequencyWindow: Int32, seed: UInt64?
    }

    private func model(
        close: @escaping MLXServeLibrary.Close = { _ in },
        // Stops at once, or at a limit of 2 runs to it; either way it names token 9.
        submit: @escaping MLXServeLibrary.Submit = {
            _, _, _, _, maxTokens, temperature, topP, topK, minP, repetition, repetitionWindow, presence,
            presenceWindow, frequency, frequencyWindow, seed, stops, stopCount, callback, context in
            FakeLibrary.submits.withLock { $0 += 1 }
            let handed = stopCount < 0 ? nil : Array(UnsafeBufferPointer(start: stops, count: Int(stopCount)))
            FakeLibrary.stops.withLock { $0.append(handed) }
            FakeLibrary.sampling.withLock {
                $0.append(Sampling(
                    temperature: temperature, topP: topP, topK: topK, minP: minP, repetitionPenalty: repetition,
                    repetitionWindow: repetitionWindow, presencePenalty: presence, presenceWindow: presenceWindow,
                    frequencyPenalty: frequency, frequencyWindow: frequencyWindow, seed: seed?.pointee))
            }
            FakeLibrary.usage.withUnsafeBufferPointer { callback?(context, nil, 0, maxTokens == 2 ? 3 : 0, $0.baseAddress) }
            return 0
        },
        cancel: @escaping MLXServeLibrary.Cancel = { _, _ in }
    ) -> MLXServeModel {
        let library = MLXServeLibrary(
            canServe: { _ in 1 }, loadBytes: { _ in 1 }, minMemoryLimit: { _ in 1 }, open: { _, _, _, _ in nil },
            close: close,
            // One token per byte of the text it is handed.
            tokenize: { _, text, length, out, capacity in
                if let text, let out {
                    for index in 0..<Int(min(length, capacity)) { out[index] = Int32(text[index]) }
                }
                return length
            },
            detokenize: { _, _, _, out, capacity in
                let text = FakeLibrary.text
                if let out, capacity > 0 {
                    let written = min(text.count, Int(capacity) - 1)
                    for index in 0..<written { out[index] = CChar(bitPattern: text[index]) }
                    out[written] = 0
                }
                return Int32(text.count)
            },
            submit: submit, cancel: cancel, memory: { _, _ in 1 }, trim: { _, _ in 0 })
        return MLXServeModel(library: library, handle: ModelHandle(pointer: UnsafeMutableRawPointer(bitPattern: 1)!))
    }

    @Test
    func theWholeTextReachesTheTokenizerAcrossANULCharacter() async throws {
        #expect(try await model().tokenize("a\u{0}b") == [97, 0, 98])
    }

    @Test
    func detokenizedTextKeepsANULCharacterAndWhatFollowsIt() async throws {
        #expect(try await model().detokenize([1, 2, 3]) == "a\u{0}b")
    }

    @Test
    func aLimitOfNoTokensFinishesWithoutReachingTheEngine() async throws {
        FakeLibrary.submits.withLock { $0 = 0 }
        var events: [EngineEvent] = []
        for try await event in model().generate(EngineRequest(promptTokens: [1, 2], maxTokens: 0)) {
            events.append(event)
        }

        #expect(events == [
            .finished(EngineCompletion(
                reason: .length, promptTokenCount: 0, generatedTokenCount: 0, promptTime: 0, generationTime: 0))
        ])
        #expect(FakeLibrary.submits.withLock { $0 } == 0)
    }

    @Test
    func aReplyThatStoppedNamesItsStopTokenAndOneThatHitTheLimitNamesNone() async throws {
        let model = model()
        var completions: [EngineCompletion] = []
        for limit in [nil, 2] {
            for try await event in model.generate(EngineRequest(promptTokens: [1], maxTokens: limit)) {
                if case .finished(let completion) = event { completions.append(completion) }
            }
        }

        #expect(completions.map(\.reason) == [.stop, .length])
        #expect(completions.map(\.stopToken) == [9, nil])
    }

    @Test
    func aRequestsStopTokensReachTheLibrary() async throws {
        let model = model()
        #expect(model.acceptsStopTokens)
        FakeLibrary.stops.withLock { $0 = [] }
        for stops: Set<Int>? in [nil, [], [7, 3]] {
            for try await _ in model.generate(EngineRequest(promptTokens: [1], stopTokens: stops)) {}
        }

        #expect(FakeLibrary.stops.withLock { $0 } == [nil, [], [3, 7]])
    }

    @Test
    func aRequestsSamplingSettingsReachTheLibraryAndThoseItLeavesOutAreOff() async throws {
        let model = model()
        FakeLibrary.sampling.withLock { $0 = [] }
        let requests = [
            EngineRequest(promptTokens: [1]),
            EngineRequest(
                promptTokens: [1], temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, repetitionPenalty: 1.1,
                repetitionContextSize: 64, presencePenalty: 0.5, presenceContextSize: 32, frequencyPenalty: 0.25,
                frequencyContextSize: 16, seed: 42),
        ]
        for request in requests {
            for try await _ in model.generate(request) {}
        }

        #expect(FakeLibrary.sampling.withLock { $0 } == [
            Sampling(
                temperature: -1, topP: -1, topK: 0, minP: 0, repetitionPenalty: 0, repetitionWindow: 20,
                presencePenalty: 0, presenceWindow: 20, frequencyPenalty: 0, frequencyWindow: 20, seed: nil),
            Sampling(
                temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, repetitionPenalty: 1.1, repetitionWindow: 64,
                presencePenalty: 0.5, presenceWindow: 32, frequencyPenalty: 0.25, frequencyWindow: 16, seed: 42),
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    func aConsumerThatStopsReadingCancelsItsRequestByID() async throws {
        FakeLibrary.running.withLock { $0 = nil }
        FakeLibrary.cancelled.withLock { $0 = [] }
        let model = model(
            // Sends one token and leaves the request running, as a long reply would.
            submit: { _, id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, callback, context in
                FakeLibrary.running.withLock { $0 = (id, callback, UInt(bitPattern: context)) }
                var token: Int32 = 5
                callback?(context, &token, 1, -1, nil)
                return 0
            },
            cancel: { _, id in FakeLibrary.cancelled.withLock { $0.append(id) } })

        for try await _ in model.generate(EngineRequest(promptTokens: [1])) { break }
        while FakeLibrary.cancelled.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }

        let running = try #require(FakeLibrary.running.withLock { $0 })
        #expect(FakeLibrary.cancelled.withLock { $0 } == [running.id])
        // The library ends a cancelled request with its final callback, which releases it.
        running.callback?(UnsafeMutableRawPointer(bitPattern: running.context), nil, 0, 1, nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func everyCloseReturnsOnlyOnceTheModelHasLetGo() async throws {
        let model = model(close: { _ in FakeLibrary.closeMayFinish.wait() })
        let first = Task { await model.close() }
        // The second close starts once the first has marked the model closed.
        while (try? await model.tokenize("x")) != nil { await Task.yield() }
        let secondReturned = Mutex(false)
        let second = Task {
            await model.close()
            secondReturned.withLock { $0 = true }
        }

        try await Task.sleep(for: .milliseconds(100))
        #expect(!secondReturned.withLock { $0 }, "The library is still closing the model.")
        FakeLibrary.closeMayFinish.signal()
        await first.value
        await second.value
        #expect(secondReturned.withLock { $0 })
    }
}

private enum LiveMLXServe {
    static var library: String? { ProcessInfo.processInfo.environment["ENGINEROUTER_MLXSERVE_LIBRARY"] }
    static var modelDirectory: String? { ProcessInfo.processInfo.environment["ENGINEROUTER_MLXSERVE_MODEL_DIR"] }
}

/// Reads what the real library says it runs, which opens no model. Set
/// `ENGINEROUTER_MLXSERVE_LIBRARY` to enable it.
@Suite(.enabled(if: LiveMLXServe.library != nil))
struct MLXServeLibraryLiveTests {
    @Test
    func theLibrarySaysWhatItRuns() throws {
        let engine = try MLXServeEngine(libraryURL: URL(fileURLWithPath: try #require(LiveMLXServe.library)))
        let support = try #require(engine.modelSupport)

        #expect(support.architectures.isSuperset(of: ["qwen3_5_moe", "inkling2_loop", "llama", "gemma4"]))
        #expect(support.weightFormats == ["affine", "mxfp4", "mxfp8", "nvfp4", "unquantized"])
    }
}

/// Runs against the real library and a model mlx-serve runs. Set both
/// variables to enable it:
///
///     ENGINEROUTER_MLXSERVE_LIBRARY=/path/to/libPicoMlxServe.dylib \
///     ENGINEROUTER_MLXSERVE_MODEL_DIR=/path/to/model swift test --filter MLXServeLiveTests
@Suite(.enabled(if: LiveMLXServe.library != nil && LiveMLXServe.modelDirectory != nil), .serialized)
struct MLXServeLiveTests {
    private static let prompt = "The capital of France is"

    private var engine: MLXServeEngine {
        get throws { try MLXServeEngine(libraryURL: URL(fileURLWithPath: try #require(LiveMLXServe.library))) }
    }

    private var model: EngineModel {
        get throws {
            EngineModel(
                id: "mlx-serve-live", directory: URL(fileURLWithPath: try #require(LiveMLXServe.modelDirectory)))
        }
    }

    @Test(.timeLimit(.minutes(10)))
    func mlxServeMeetsTheEngineContract() async throws {
        let violations = await engineContractViolations(of: try engine, model: try model, prompt: Self.prompt)

        #expect(violations == [])
    }

    @Test(.timeLimit(.minutes(10)))
    func theRouterGeneratesThroughMLXServe() async throws {
        let router = Router(engines: [try engine], memoryBudget: Int(ProcessInfo.processInfo.physicalMemory))
        let loaded = try await router.open(try model, on: "mlx-serve")
        #expect(await router.status().first?.engine == "mlx-serve")

        // A special token written in the text becomes one ID.
        let marker = try await loaded.tokenize("<|im_start|>")
        #expect(marker.count == 1)
        // MiMo 4-bit can pick either a newline or " The" after " Paris." as
        // batch width changes. Use a predictable sequence for exact token parity.
        let prompt = try await loaded.tokenize("Counting up from one: 1, 2, 3, 4, 5,")
        // A NUL character is text like any other.
        let withNUL = "a\u{0}b"
        #expect(try await loaded.detokenize(try await loaded.tokenize(withNUL)) == withNUL)

        // Two requests at once both finish, and greedy generation gives both the same tokens.
        let request = EngineRequest(promptTokens: prompt, maxTokens: 8, temperature: 0)
        async let first = run(loaded, request)
        async let second = run(loaded, request)
        let (one, two) = try await (first, second)
        print("mlx-serve continued: \(try await loaded.detokenize(one.tokens))")
        #expect(one.tokens.count == 8)
        #expect(one.tokens == two.tokens)
        #expect(one.completion?.reason == .length)
        #expect(one.completion?.generatedTokenCount == 8)
        #expect(two.completion?.reason == .length)
        #expect(two.completion?.generatedTokenCount == 8)

        // A chat turn runs to the model's end token, which the completion names.
        // The ChatML markers are the ones Qwen models use.
        let endOfTurn = try await loaded.tokenize("<|im_end|>")
        #expect(endOfTurn.count == 1)
        let chat = try await loaded.tokenize(
            "<|im_start|>user\nReply with one word: what is the capital of France?<|im_end|>\n"
                + "<|im_start|>assistant\n<think>\n\n</think>\n\n")
        let turn = try await run(loaded, EngineRequest(promptTokens: chat, maxTokens: 64, temperature: 0))
        print("mlx-serve answered: \(try await loaded.detokenize(turn.tokens))")
        #expect(turn.completion?.reason == .stop)
        #expect(turn.completion?.stopToken == endOfTurn.first)
        #expect(!turn.tokens.contains(endOfTurn[0]))

        // Dropping kept prompt prefixes frees memory.
        #expect(await loaded.trim(toFree: 1) >= 0)

        await router.close("mlx-serve-live", on: "mlx-serve")
        #expect(await router.status().isEmpty)
        await #expect(throws: MLXServeError.closed) { try await loaded.tokenize("x") }
    }

    @Test(.timeLimit(.minutes(10)))
    func aModelWithAMemoryLimitGeneratesWithinIt() async throws {
        let model = try model
        let engine = try engine
        // The weights, the load's own room for warmup and a first KV cache
        // (an eighth of the weights plus 1 GiB), and the rest for requests.
        // Under a limit mlx-serve keeps no reserve of its own for the system.
        let weights = try await engine.loadBytes(model)
        let limit = weights + (4 << 30)
        let router = Router(engines: [engine], memoryBudget: limit)
        let loaded = try await router.open(model, on: "mlx-serve", memoryLimit: limit)
        let status = await router.status().first
        #expect(status?.loadBytes == weights)
        #expect(status?.memoryLimit == limit)

        let prompt = try await loaded.tokenize(Self.prompt)
        let (tokens, _) = try await run(loaded, EngineRequest(promptTokens: prompt, maxTokens: 8, temperature: 0))
        #expect(tokens.count == 8)
        let memory = await loaded.memory()
        print("mlx-serve held \(memory.active + memory.cache) of its \(limit) byte limit")
        #expect(memory.active + memory.cache <= limit)

        await router.close(model.id, on: "mlx-serve")
    }

    /// Holds for any model: one whose reply stops within the limit shows the stop token.
    @Test(.timeLimit(.minutes(10)))
    func onlyAReplyThatStopsNamesAStopToken() async throws {
        let loaded = try await engine.open(try model)
        let prompt = try await loaded.tokenize(Self.prompt)
        let (tokens, completion) = try await run(
            loaded, EngineRequest(promptTokens: prompt, maxTokens: 32, temperature: 0))
        await loaded.close()

        let finished = try #require(completion)
        print("mlx-serve finished with \(finished.reason) after \(tokens.count) tokens, stop token \(String(describing: finished.stopToken))")
        if finished.reason == .stop {
            let stopToken = try #require(finished.stopToken)
            #expect(!tokens.contains(stopToken))
        } else {
            #expect(finished.stopToken == nil)
        }
    }

    private func run(
        _ loaded: any LoadedModel, _ request: EngineRequest
    ) async throws -> (tokens: [Int], completion: EngineCompletion?) {
        var tokens: [Int] = []
        var completion: EngineCompletion?
        for try await event in loaded.generate(request) {
            switch event {
            case .tokens(let ids): tokens += ids
            case .finished(let finished): completion = finished
            }
        }
        return (tokens, completion)
    }
}
#endif
