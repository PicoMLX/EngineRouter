#if os(macOS)
import Darwin
import Dispatch
import EngineRouter
import Foundation
import Synchronization
import Testing
@testable import EngineRouterTensorFold

struct TensorFoldEngineTests {
    @Test
    func aMissingLibraryIsReportedWhenTheEngineIsCreated() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dylib")

        #expect {
            try TensorFoldEngine(libraryURL: missing)
        } throws: { error in
            guard case TensorFoldError.library = error else { return false }
            return true
        }
    }
}

/// A model over entry points that stand in for the library. C function
/// pointers capture nothing, so what they record lives in `FakeLibrary`.
@Suite(.serialized)
struct TensorFoldModelTests {
    private enum FakeLibrary {
        static let openStackSize = Mutex(0)
        static let submits = Mutex(0)
        static let stops = Mutex<[[Int32]?]>([])
        static let support = EngineModelSupport(architectures: ["qwen3_5"], weightFormats: ["affine"])
        static let submitWithStops: TensorFoldLibrary.SubmitWithStops = {
            _, _, _, _, _, _, _, ids, count, callback, context in
            let stops = count < 0 ? nil : Array(UnsafeBufferPointer(start: ids, count: Int(count)))
            FakeLibrary.stops.withLock { $0.append(stops) }
            FakeLibrary.usage.withUnsafeBufferPointer { callback?(context, nil, 0, 3, $0.baseAddress) }
            return 0
        }
        /// What the fake engine reports: 4 tokens generated, stopped by token 9.
        static let usage: [Int64] = [1, 0, 4, 10, 20, 9]
        static let closeMayFinish = DispatchSemaphore(value: 0)
        /// What the fake detokenizer writes: text with a NUL character inside it.
        static let text: [UInt8] = Array("a\u{0}b".utf8)
    }

    private func library(
        canServe: @escaping TensorFoldLibrary.CanServe = { _ in 1 },
        open: @escaping TensorFoldLibrary.Open = { _, _, _ in nil },
        close: @escaping TensorFoldLibrary.Close = { _ in },
        submitWithStops: TensorFoldLibrary.SubmitWithStops? = nil
    ) -> TensorFoldLibrary {
        TensorFoldLibrary(
            canServe: canServe, loadBytes: { _ in 1 }, open: open, close: close,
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
            // Stops at once, or at a limit of 2 runs to it; either way it names token 9.
            submit: { _, _, _, _, maxTokens, _, _, callback, context in
                FakeLibrary.submits.withLock { $0 += 1 }
                FakeLibrary.usage.withUnsafeBufferPointer { callback?(context, nil, 0, maxTokens == 2 ? 3 : 0, $0.baseAddress) }
                return 0
            },
            cancel: { _, _ in }, memory: { _, _ in 1 },
            submitWithStops: submitWithStops, modelSupport: FakeLibrary.support)
    }

    private func model(close: @escaping TensorFoldLibrary.Close = { _ in }) -> TensorFoldModel {
        let library = library(close: close)
        return TensorFoldModel(library: library, handle: ModelHandle(pointer: UnsafeMutableRawPointer(bitPattern: 1)!))
    }

    @Test
    func catalogRequiresStopTokenSupportAndGenerationPreservesEveryStopPolicy() async throws {
        #expect(TensorFoldEngine(library: library()).modelSupport == nil)
        #expect(!model().acceptsStopTokens)
        let library = library(submitWithStops: FakeLibrary.submitWithStops)
        #expect(TensorFoldEngine(library: library).modelSupport == FakeLibrary.support)
        let model = TensorFoldModel(library: library, handle: ModelHandle(pointer: UnsafeMutableRawPointer(bitPattern: 1)!))
        #expect(model.acceptsStopTokens)

        FakeLibrary.stops.withLock { $0 = [] }
        let policies: [Set<Int>?] = [nil, [], [13, 7]]
        for policy in policies {
            for try await _ in model.generate(EngineRequest(promptTokens: [1], stopTokens: policy)) {}
        }
        #expect(FakeLibrary.stops.withLock { $0 } == [nil, [], [7, 13]])
        await #expect(throws: TensorFoldError.generationFailed) {
            for try await _ in model.generate(EngineRequest(promptTokens: [1], stopTokens: [Int.max])) {}
        }
        #expect(FakeLibrary.stops.withLock { $0.count } == 3)
        await model.close()
    }

    @Test
    func nativeOpenGetsALargeStackAndPreservesErrors() async {
        let engine = TensorFoldEngine(library: library(open: { _, buffer, capacity in
            FakeLibrary.openStackSize.withLock { $0 = pthread_get_stacksize_np(pthread_self()) }
            if let buffer { strlcpy(buffer, "bad checkpoint", Int(capacity)) }
            return nil
        }))
        let model = EngineModel(id: "qwen", directory: URL(fileURLWithPath: "/qwen"))
        await #expect(throws: TensorFoldError.model("bad checkpoint")) { try await engine.open(model) }
        #expect(FakeLibrary.openStackSize.withLock { $0 } >= 8 * 1024 * 1024)
    }

    @Test
    func aDirectorySizeDoesNotMakeAnUnsupportedModelLoadable() async {
        let engine = TensorFoldEngine(library: library(canServe: { _ in 0 }))
        let model = EngineModel(id: "unsupported", directory: URL(fileURLWithPath: "/unsupported"))
        await #expect(throws: TensorFoldError.self) { try await engine.loadBytes(model) }
    }

    @Test
    func theWholeTextReachesTheTokenizerAcrossANULCharacter() async throws {
        #expect(try await model().tokenize("a\u{0}b") == [97, 0, 98])
    }

    @Test
    func detokenizedTextKeepsANULCharacterAndWhatFollowsIt() async throws {
        #expect(try await model().detokenize([1, 2, 3]) == "a\u{0}b")
    }

    @Test(arguments: [0, -1, Int.min])
    func aNonpositiveLimitFinishesWithoutReachingTheEngine(limit: Int) async throws {
        FakeLibrary.submits.withLock { $0 = 0 }
        let model = model()
        let request = EngineRequest(promptTokens: [1, 2], maxTokens: limit)
        var events: [EngineEvent] = []
        for try await event in model.generate(request) {
            events.append(event)
        }

        #expect(events == [
            .finished(EngineCompletion(
                reason: .length, promptTokenCount: 0, generatedTokenCount: 0, promptTime: 0, generationTime: 0))
        ])
        await model.close()
        await #expect(throws: TensorFoldError.closed) {
            for try await _ in model.generate(request) {}
        }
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

private enum LiveTensorFold {
    static var library: String? { ProcessInfo.processInfo.environment["ENGINEROUTER_TENSORFOLD_LIBRARY"] }
    static var modelDirectory: String? { ProcessInfo.processInfo.environment["ENGINEROUTER_TENSORFOLD_MODEL_DIR"] }
}

/// Runs against the real library and a model TensorFold serves. Set both
/// variables to enable it:
///
///     ENGINEROUTER_TENSORFOLD_LIBRARY=/path/to/libPicoTensorFold.dylib \
///     ENGINEROUTER_TENSORFOLD_MODEL_DIR=/path/to/model swift test --filter TensorFoldLiveTests
@Suite(.enabled(if: LiveTensorFold.library != nil && LiveTensorFold.modelDirectory != nil), .serialized)
struct TensorFoldLiveTests {
    private static let prompt = "The capital of France is"

    private var engine: TensorFoldEngine {
        get throws { try TensorFoldEngine(libraryURL: URL(fileURLWithPath: try #require(LiveTensorFold.library))) }
    }

    private var model: EngineModel {
        get throws {
            EngineModel(
                id: "tensorfold-live", directory: URL(fileURLWithPath: try #require(LiveTensorFold.modelDirectory)))
        }
    }

    @Test(.timeLimit(.minutes(10)))
    func tensorFoldMeetsTheEngineContract() async throws {
        let violations = await engineContractViolations(of: try engine, model: try model, prompt: Self.prompt)

        #expect(violations == [])
    }

    @Test(.timeLimit(.minutes(10)))
    func theRouterGeneratesThroughTensorFold() async throws {
        let router = Router(engines: [try engine], memoryBudget: Int(ProcessInfo.processInfo.physicalMemory))
        let loaded = try await router.open(try model, on: "tensorfold")
        #expect(await router.status().first?.engine == "tensorfold")

        // A special token written in the text becomes one ID.
        let marker = try await loaded.tokenize("<|im_start|>")
        #expect(marker.count == 1)
        let prompt = try await loaded.tokenize(Self.prompt)
        // A NUL character is text like any other.
        let withNUL = "a\u{0}b"
        #expect(try await loaded.detokenize(try await loaded.tokenize(withNUL)) == withNUL)

        // Two requests at once both finish, and greedy generation gives both the same tokens.
        let request = EngineRequest(promptTokens: prompt, maxTokens: 8, temperature: 0)
        async let first = run(loaded, request)
        async let second = run(loaded, request)
        let (one, two) = try await (first, second)
        print("TensorFold continued: \(try await loaded.detokenize(one.tokens))")
        #expect(one.tokens.count == 8)
        #expect(one.tokens == two.tokens)
        #expect(one.completion?.reason == .length)
        #expect(one.completion?.generatedTokenCount == 8)

        if try engine.modelSupport != nil {
            #expect(loaded.acceptsStopTokens)
            let firstToken = try #require(one.tokens.first)
            let stopped = try await run(
                loaded, EngineRequest(promptTokens: prompt, maxTokens: 8, temperature: 0, stopTokens: [firstToken]))
            #expect(stopped.tokens.isEmpty)
            #expect(stopped.completion?.reason == .stop)
            #expect(stopped.completion?.stopToken == firstToken)
            let unlimited = try await run(
                loaded, EngineRequest(promptTokens: prompt, maxTokens: 8, temperature: 0, stopTokens: []))
            #expect(unlimited.tokens == one.tokens)
            #expect(unlimited.completion?.reason == .length)
        }

        await router.close("tensorfold-live", on: "tensorfold")
        #expect(await router.status().isEmpty)
        await #expect(throws: TensorFoldError.closed) { try await loaded.tokenize("x") }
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
        print("TensorFold finished with \(finished.reason) after \(tokens.count) tokens, stop token \(String(describing: finished.stopToken))")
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
