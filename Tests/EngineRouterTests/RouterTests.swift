import EngineRouter
import Foundation
import Synchronization
import Testing

struct RouterTests {
    private func model(_ id: String) -> EngineModel {
        EngineModel(id: id, directory: URL(fileURLWithPath: "/models/\(id)"))
    }

    /// An app lists the engines a person can pick from this, so one that
    /// reports nothing about itself is still listed.
    @Test
    func listsEachEngineOnceInTheOrderItWasRegistered() {
        let router = Router(
            engines: [
                StubEngine(name: "b"), StubEngine(name: "a"), StubEngine(name: "b", loadBytes: 1),
                StubEngine(name: "unknown"),
            ],
            memoryBudget: 1000)

        #expect(router.engineNames == ["b", "a", "unknown"])
        #expect(Router(engines: [], memoryBudget: 1000).engineNames.isEmpty)
    }

    @Test
    func reportsRegisteredEngineBuildsWithoutOpeningAModel() {
        let first = EngineBuildInfo(revision: String(repeating: "a", count: 40), tag: "v1.2.3", dirty: false)
        let second = EngineBuildInfo(revision: String(repeating: "b", count: 40), dirty: true)
        let router = Router(
            engines: [
                StubEngine(name: "a", buildInfo: first), StubEngine(name: "a", buildInfo: second),
                StubEngine(name: "b", buildInfo: second), StubEngine(name: "unknown"),
            ],
            memoryBudget: 1000)

        #expect(router.engineBuildInfos() == ["a": first, "b": second])
    }

    @Test
    func reportsWhatEachEngineRunsWithoutOpeningAModel() {
        let text = EngineModelSupport(architectures: ["qwen3_5"], weightFormats: ["affine", "unquantized"])
        let gguf = EngineModelSupport(architectures: ["llama"], weightFormats: ["gguf"])
        let router = Router(
            engines: [
                StubEngine(name: "a", modelSupport: text), StubEngine(name: "a", modelSupport: gguf),
                StubEngine(name: "b", modelSupport: gguf), StubEngine(name: "unknown"),
            ],
            memoryBudget: 1000)

        #expect(router.engineModelSupport() == ["a": text, "b": gguf])
    }

    @Test
    func reportsTheSamplingSettingsEachEngineHonoursWithoutOpeningAModel() {
        let router = Router(
            engines: [
                StubEngine(name: "a", samplingSettings: [.topK, .seed]), StubEngine(name: "a", samplingSettings: [.minP]),
                StubEngine(name: "b"),
            ],
            memoryBudget: 1000)

        #expect(router.engineSamplingSettings() == ["a": [.topK, .seed], "b": []])
    }

    /// The router doesn't choose an engine, and doesn't ask the named one
    /// whether it can serve the model: whether it can open it is the engine's
    /// to say. Engine "a" would serve "a-small"; it opens on "b" anyway. A
    /// name registered twice uses its first registration.
    @Test
    func aModelOpensOnTheEngineItNames() async throws {
        let first = StubEngine(name: "a")
        let router = Router(
            engines: [first, StubEngine(name: "b"), StubEngine(name: "b", loadBytes: 1)],
            memoryBudget: 1000)

        _ = try await router.open(model("a-small"), on: "b")

        #expect(first.log.openedWithLimit.isEmpty)
        #expect(await router.status() == [
            ModelStatus(
                model: "a-small", engine: "b", loadBytes: 100,
                memory: EngineMemory(active: 100, cache: 10, peak: 100))
        ])
    }

    @Test
    func anEngineThatIsntRegisteredIsRefused() async {
        let router = Router(engines: [StubEngine(name: "a")], memoryBudget: 1000)

        await #expect(throws: RouterError.unknownEngine("z")) {
            try await router.open(model("a-model"), on: "z")
        }
        #expect(await router.status().isEmpty)
    }

    /// A model the named engine can't open isn't handed to another engine
    /// that could.
    @Test
    func anEngineThatCantOpenTheModelFailsAndNoOtherIsTried() async {
        let other = StubEngine(name: "a")
        let router = Router(
            engines: [StubEngine(name: "broken", failsToOpen: true), other], memoryBudget: 1000)

        await #expect(throws: StubError.cannotOpen) { try await router.open(model("a-one"), on: "broken") }

        #expect(other.log.openedWithLimit.isEmpty)
        #expect(await router.status().isEmpty)
    }

    /// Moving a model to another engine: a request running on the first
    /// finishes there while the model opens on the second. The budget is
    /// charged for both, and closing one leaves the other open.
    @Test(.timeLimit(.minutes(1)))
    func aModelMovesToAnotherEngineWhileARequestRunsOnTheFirst() async throws {
        let first = StubEngine(name: "a", tokens: [7, 8, 9])
        let second = StubEngine(name: "b", tokens: [4, 5])
        let router = Router(engines: [first, second], memoryBudget: 250)
        let old = try await router.open(model("shared"), on: "a")
        var running = old.generate(EngineRequest(promptTokens: [1], maxTokens: 3)).makeAsyncIterator()
        let firstToken = try await running.next()
        #expect(firstToken == .tokens([7]))

        let new = try await router.open(model("shared"), on: "b")
        // Both are charged: 50 of 250 are left.
        await #expect(throws: RouterError.insufficientMemory(needed: 100, available: 50)) {
            try await router.open(model("a-other"), on: "a")
        }
        var moved: [EngineEvent] = []
        for try await event in new.generate(EngineRequest(promptTokens: [1], maxTokens: 2)) { moved.append(event) }
        #expect(Array(moved.prefix(2)) == [.tokens([4]), .tokens([5])])
        let rest = [try await running.next(), try await running.next()]
        #expect(rest == [.tokens([8]), .tokens([9])])

        await router.close("shared", on: "a")
        #expect(first.log.closed == ["shared"])
        #expect(second.log.closed.isEmpty)
        #expect(await router.status().map(\.engine) == ["b"])
    }

    /// An exclusive engine needs the memory to itself, the same model on
    /// another engine included: the caller closes it there first.
    @Test
    func aModelMovesToAnExclusiveEngineOnlyOnceItHasClosedElsewhere() async throws {
        let router = Router(
            engines: [StubEngine(name: "a"), StubEngine(name: "solo", isExclusive: true)],
            memoryBudget: 1000)
        _ = try await router.open(model("shared"), on: "a")

        await #expect(throws: RouterError.exclusiveConflict(openModels: ["shared"])) {
            try await router.open(model("shared"), on: "solo")
        }

        await router.close("shared", on: "a")
        _ = try await router.open(model("shared"), on: "solo")
        #expect(await router.status().map(\.engine) == ["solo"])
    }

    @Test
    func openingAnOpenModelChargesTheBudgetOnce() async throws {
        let router = Router(engines: [StubEngine(name: "a")], memoryBudget: 250)

        _ = try await router.open(model("a-one"), on: "a")
        _ = try await router.open(model("a-one"), on: "a")
        // 250 holds two models of 100 bytes, so this fits only if "a-one" was charged once.
        _ = try await router.open(model("a-two"), on: "a")

        #expect(await router.status().map(\.model) == ["a-one", "a-two"])
    }

    @Test
    func aModelOpenedWithALimitIsChargedItAndReportsItApartFromItsLoadBytes() async throws {
        let engine = StubEngine(name: "a", acceptsMemoryLimit: true)
        let router = Router(engines: [engine], memoryBudget: 1000)

        _ = try await router.open(model("a-one"), on: "a", memoryLimit: 400)

        #expect(engine.log.openedWithLimit == ["a-one": 400])
        #expect(await router.status() == [
            ModelStatus(
                model: "a-one", engine: "a", loadBytes: 100, memoryLimit: 400,
                memory: EngineMemory(active: 100, cache: 10, peak: 100))
        ])
        // The budget has 600 left, not the 900 the weights would leave.
        await #expect(throws: RouterError.insufficientMemory(needed: 700, available: 600)) {
            try await router.open(model("a-two"), on: "a", memoryLimit: 700)
        }
    }

    @Test
    func anEngineThatTakesNoLimitOpensTheModelWithoutOne() async throws {
        let engine = StubEngine(name: "a")
        let router = Router(engines: [engine], memoryBudget: 1000)

        _ = try await router.open(model("a-one"), on: "a", memoryLimit: 400)
        // Charged its 100 bytes, so 900 are left.
        _ = try await router.open(model("a-two"), on: "a", memoryLimit: 900)

        let openedWithoutLimits: [String: Int?] = ["a-one": nil, "a-two": nil]
        #expect(engine.log.openedWithLimit == openedWithoutLimits)
        #expect(await router.status().map(\.memoryLimit) == [nil, nil])
    }

    @Test
    func aLimitBelowTheLoadBytesIsRefusedBeforeTheModelOpens() async {
        let engine = StubEngine(name: "a", acceptsMemoryLimit: true)
        let router = Router(engines: [engine], memoryBudget: 1000)

        await #expect(
            throws: RouterError.memoryLimitBelowMinimum(model: "a-one", memoryLimit: 99, minimum: 100)
        ) {
            try await router.open(model("a-one"), on: "a", memoryLimit: 99)
        }
        #expect(engine.log.openedWithLimit.isEmpty)
        #expect(await router.status().isEmpty)
    }

    /// An engine that needs room beyond the weights to load them says so.
    @Test
    func aLimitBelowTheEnginesMinimumIsRefusedBeforeTheModelOpens() async throws {
        let engine = StubEngine(name: "a", acceptsMemoryLimit: true, minimumMemoryLimit: 300)
        let router = Router(engines: [engine], memoryBudget: 1000)

        await #expect(
            throws: RouterError.memoryLimitBelowMinimum(model: "a-one", memoryLimit: 299, minimum: 300)
        ) {
            try await router.open(model("a-one"), on: "a", memoryLimit: 299)
        }
        #expect(engine.log.openedWithLimit.isEmpty)

        _ = try await router.open(model("a-one"), on: "a", memoryLimit: 300)
        #expect(await router.status().map(\.memoryLimit) == [300])
    }

    @Test
    func concurrentOpenersCannotOverfillTheBudget() async {
        let router = Router(engines: [StubEngine(name: "a")], memoryBudget: 250)

        let opened = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<8 {
                group.addTask { (try? await router.open(self.model("a-\(index)"), on: "a")) != nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }

        #expect(opened == 2)
        #expect(await router.status().count == 2)
    }

    @Test
    func aModelThatDoesNotFitIsRefusedUntilAnotherCloses() async throws {
        let engine = StubEngine(name: "a")
        let router = Router(engines: [engine], memoryBudget: 150)
        _ = try await router.open(model("a-one"), on: "a")

        await #expect(throws: RouterError.insufficientMemory(needed: 100, available: 50)) {
            try await router.open(model("a-two"), on: "a")
        }

        await router.close("a-one", on: "a")
        _ = try await router.open(model("a-two"), on: "a")
        #expect(engine.log.closed == ["a-one"])
        #expect(await router.status().map(\.model) == ["a-two"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aClosingModelKeepsItsBytesUntilItHasClosed() async throws {
        let engine = StubEngine(name: "a", closeGate: StubEngine.Gate())
        let router = Router(engines: [engine], memoryBudget: 150)
        _ = try await router.open(model("a-one"), on: "a")
        let closing = Task { await router.close("a-one", on: "a") }
        await engine.log.waitForCloseStart()

        await #expect(throws: RouterError.insufficientMemory(needed: 100, available: 50)) {
            try await router.open(model("a-two"), on: "a")
        }

        engine.closeGate?.open()
        await closing.value
        _ = try await router.open(model("a-two"), on: "a")
        #expect(await router.status().map(\.model) == ["a-two"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aClosingExclusiveModelStillKeepsOthersOut() async throws {
        let solo = StubEngine(name: "solo", isExclusive: true, closeGate: StubEngine.Gate())
        let router = Router(engines: [StubEngine(name: "a"), solo], memoryBudget: 1000)
        _ = try await router.open(model("solo-one"), on: "solo")
        let closing = Task { await router.close("solo-one", on: "solo") }
        await solo.log.waitForCloseStart()

        await #expect(throws: RouterError.exclusiveConflict(openModels: ["solo-one"])) {
            try await router.open(model("a-one"), on: "a")
        }

        solo.closeGate?.open()
        await closing.value
        _ = try await router.open(model("a-one"), on: "a")
    }

    @Test(.timeLimit(.minutes(1)))
    func reopeningAClosingModelWaitsForTheCloseThenOpensAfresh() async throws {
        let engine = StubEngine(name: "a", closeGate: StubEngine.Gate())
        let router = Router(engines: [engine], memoryBudget: 100)
        _ = try await router.open(model("a-one"), on: "a")
        let closing = Task { await router.close("a-one", on: "a") }
        await engine.log.waitForCloseStart()

        let reopened = Mutex(false)
        let reopening = Task {
            _ = try await router.open(self.model("a-one"), on: "a")
            reopened.withLock { $0 = true }
        }
        // The reopen cannot finish while the close is held.
        try await Task.sleep(for: .milliseconds(50))
        #expect(!reopened.withLock { $0 })
        engine.closeGate?.open()
        try await reopening.value
        await closing.value

        #expect(engine.log.closed == ["a-one"])
        #expect(await router.status() == [
            ModelStatus(
                model: "a-one", engine: "a", loadBytes: 100,
                memory: EngineMemory(active: 100, cache: 10, peak: 100))
        ])
    }

    @Test
    func aFailedOpenReturnsItsBytes() async throws {
        let router = Router(
            engines: [StubEngine(name: "broken", failsToOpen: true), StubEngine(name: "a")],
            memoryBudget: 100)

        await #expect(throws: StubError.cannotOpen) { try await router.open(model("broken-one"), on: "broken") }

        _ = try await router.open(model("a-one"), on: "a")
        #expect(await router.status().map(\.model) == ["a-one"])
    }

    @Test
    func anExclusiveEngineOpensOnlyIntoAnEmptyRouter() async throws {
        let router = Router(
            engines: [StubEngine(name: "a"), StubEngine(name: "solo", isExclusive: true)],
            memoryBudget: 1000)
        _ = try await router.open(model("a-one"), on: "a")

        await #expect(throws: RouterError.exclusiveConflict(openModels: ["a-one"])) {
            try await router.open(model("solo-one"), on: "solo")
        }

        await router.close("a-one", on: "a")
        _ = try await router.open(model("solo-one"), on: "solo")
        #expect(await router.status().map(\.engine) == ["solo"])
    }

    @Test
    func nothingOpensBesideAnExclusiveModel() async throws {
        let router = Router(
            engines: [StubEngine(name: "a"), StubEngine(name: "solo", isExclusive: true)],
            memoryBudget: 1000)
        _ = try await router.open(model("solo-one"), on: "solo")

        await #expect(throws: RouterError.exclusiveConflict(openModels: ["solo-one"])) {
            try await router.open(model("a-one"), on: "a")
        }
    }

    @Test
    func trimStopsOnceEnoughIsFreed() async throws {
        let engine = StubEngine(name: "a")
        let router = Router(engines: [engine], memoryBudget: 1000)
        for id in ["a-one", "a-two", "a-three"] { _ = try await router.open(model(id), on: "a") }

        // Each stub model can free 10 bytes.
        #expect(await router.trim(toFree: 15) == 15)
        #expect(engine.log.trimmed == 15)
        #expect(await router.trim(toFree: 100) == 30)
    }

    @Test
    func aRequestStreamsItsTokensThenItsCompletion() async throws {
        let router = Router(engines: [StubEngine(name: "a", tokens: [7, 8, 9])], memoryBudget: 1000)
        let loaded = try await router.open(model("a-one"), on: "a")
        let prompt = try await loaded.tokenize("hi")

        var events: [EngineEvent] = []
        for try await event in loaded.generate(EngineRequest(promptTokens: prompt, maxTokens: 2)) {
            events.append(event)
        }

        #expect(events == [
            .tokens([7]), .tokens([8]),
            .finished(EngineCompletion(
                reason: .length, promptTokenCount: 2, generatedTokenCount: 2, promptTime: 0, generationTime: 0)),
        ])
        #expect(try await loaded.detokenize(prompt) == "hi")
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingTheConsumerCancelsTheRequest() async throws {
        let engine = StubEngine(name: "a", stallsAfterFirstToken: true)
        let router = Router(engines: [engine], memoryBudget: 1000)
        let loaded = try await router.open(model("a-one"), on: "a")

        let consumer = Task {
            var received = 0
            for try await _ in loaded.generate(EngineRequest(promptTokens: [1])) { received += 1 }
            return received
        }
        consumer.cancel()
        await engine.log.waitForCancellation()

        // The stalled request never finishes on its own, so returning at all
        // shows the cancellation reached the engine.
        #expect(try await consumer.value <= 1)
    }
}
