#if os(macOS)
import EngineRouter
@testable import EngineRouterRemote
import Foundation
import Security
import Synchronization
import Testing

/// Engines in another process, reached as `RemoteEngine`s. The server runs in
/// the test's own process, over pipes or an anonymous XPC listener, so the
/// messages travel as they do between two processes.
@Suite("Remote engines", .timeLimit(.minutes(1)))
struct RemoteEngineTests {
    private let model = EngineModel(id: "a-one", directory: URL(fileURLWithPath: "/models/a-one"))

    @Test("A remote engine reports what the engine in the other process does, in the server's order, with the server's version")
    func aRemoteEngineReportsTheEngine() async throws {
        let build = EngineBuildInfo(revision: String(repeating: "a", count: 40), tag: "v1", dirty: false)
        let support = EngineModelSupport(architectures: ["qwen3"], weightFormats: ["affine"])
        let first = StubEngine(
            name: "a", buildInfo: build, modelSupport: support, isExclusive: true, acceptsMemoryLimit: true,
            samplingSettings: [.topK, .seed])
        let remote = try await Self.connect(to: EngineServer(engines: [first, StubEngine(name: "b")], version: "2.1"))
        let engines = remote.engines

        #expect(remote.version == "2.1")
        #expect(remote.closingModels.isEmpty)
        #expect(engines.map(\.name) == ["a", "b"])
        #expect(engines[0].buildInfo == build)
        #expect(engines[0].modelSupport == support)
        #expect(engines[0].samplingSettings == [.topK, .seed])
        #expect(engines[0].isExclusive)
        #expect(engines[0].acceptsMemoryLimit)
        #expect(engines[1].buildInfo == nil && engines[1].modelSupport == nil)
        #expect(engines[1].samplingSettings.isEmpty && !engines[1].isExclusive && !engines[1].acceptsMemoryLimit)
    }

    @Test("Of engines with the same name, the first is the one announced, and the one that serves")
    func theFirstEngineOfANameIsAnnounced() async throws {
        let first = StubEngine(name: "a", isExclusive: true)
        let second = StubEngine(name: "a", acceptsMemoryLimit: true)
        let engines = try await Self.served([first, second, StubEngine(name: "b")])

        #expect(engines.map(\.name) == ["a", "b"])
        #expect(engines[0].isExclusive)
        #expect(!engines[0].acceptsMemoryLimit)
        let loaded = try await engines[0].open(model, memoryLimit: 500)
        #expect(first.log.openedWithLimit == ["a-one": 500])
        #expect(second.log.openedWithLimit.isEmpty)
        await loaded.close()
    }

    /// The contract tests' engines, each with what it does wrong, if anything.
    static let contractEngines: [StubEngine] = [
        StubEngine(name: "a"),
        StubEngine(name: "a", ignoresMaxTokens: true),
        StubEngine(name: "a", namesAStopTokenAtTheLimit: true),
        StubEngine(name: "a", acceptsStopTokens: true),
        StubEngine(name: "a", acceptsStopTokens: true, ignoresStopTokens: true),
        StubEngine(name: "a", reportedStopTokens: [0, 7]),
        StubEngine(name: "a", reportedStopTokens: [7]),
        StubEngine(name: "a", samplingSettings: [.topK, .seed]),
        StubEngine(name: "a", samplingSettings: [.topK, .seed], samplesAtRandom: true),
        StubEngine(name: "a", samplingSettings: [.seed], sharesOneRandomState: true),
        StubEngine(name: "a", failsToTokenize: true),
        StubEngine(name: "b"),
    ]

    @Test("An engine passes the contract checks through a remote engine as it does in the app's process, and fails the same ones")
    func theContractHoldsAcrossTheProcesses() async throws {
        for engine in Self.contractEngines {
            let local = await engineContractViolations(of: engine, model: model, prompt: "hi")
            let remote = try await Self.served([engine])[0]
            #expect(await engineContractViolations(of: remote, model: model, prompt: "hi") == local)
        }
    }

    @Test("Engines served on through a second process, as the engine app's agent serves its engines' processes, keep the contract and their errors")
    func engineServedThroughTwoProcesses() async throws {
        for engine in Self.contractEngines {
            let local = await engineContractViolations(of: engine, model: model, prompt: "hi")
            let process = try await Self.connect(to: EngineServer(engines: [engine], version: "engine"), app: "agent")
            let agent = EngineServer(engines: process.engines, version: "app")
            let remote = try await Self.connect(to: agent)
            #expect(remote.version == "app")
            #expect(await engineContractViolations(of: remote.engines[0], model: model, prompt: "hi") == local)
        }

        let error = RouterError.insufficientMemory(needed: 10, available: 5)
        let process = try await Self.connect(
            to: EngineServer(engines: [RefusingEngine(error: error), StubEngine(name: "a", failsToOpen: true)], version: "engine"),
            app: "agent")
        let remote = try await Self.connect(to: EngineServer(engines: process.engines, version: "app")).engines
        await #expect(throws: error) { _ = try await remote[0].open(model) }
        await #expect(throws: RemoteEngineError.engine(String(describing: StubError.cannotOpen))) {
            _ = try await remote[1].open(model)
        }
    }

    @Test("A router over remote engines opens and refuses as it does over the same engines in the app's process")
    func aRouterActsTheSameOverRemoteEngines() async throws {
        let local: [any InferenceEngine] = [
            StubEngine(name: "a", isExclusive: true),
            StubEngine(name: "b", acceptsMemoryLimit: true, loadBytes: 100, minimumMemoryLimit: 300),
        ]
        let remote: [any InferenceEngine] = try await Self.served(local)
        let small = EngineModel(id: "b-one", directory: model.directory)
        for engines in [local, remote] {
            await #expect(throws: RouterError.insufficientMemory(needed: 100, available: 50)) {
                _ = try await Router(engines: engines, memoryBudget: 50).open(small, on: "b")
            }
            let router = Router(engines: engines, memoryBudget: 1000)
            await #expect(throws: RouterError.memoryLimitBelowMinimum(model: "b-one", memoryLimit: 200, minimum: 300)) {
                _ = try await router.open(small, on: "b", memoryLimit: 200)
            }
            _ = try await router.open(small, on: "b", memoryLimit: 400)
            #expect(await router.status().map(\.memoryLimit) == [400])
            await #expect(throws: RouterError.exclusiveConflict(openModels: ["b-one"])) {
                _ = try await router.open(model, on: "a")
            }
            await router.close("b-one", on: "b")
        }
    }

    @Test("An error the engine throws that callers match on reaches the app as itself")
    func errorsCrossAsThemselves() async throws {
        let errors: [RouterError] = [
            .insufficientMemory(needed: 10, available: 5), .exclusiveConflict(openModels: ["x"]),
            .memoryLimitBelowMinimum(model: "a-one", memoryLimit: 1, minimum: 2), .unknownEngine("z"),
        ]
        for error in errors {
            let remote = try await Self.served([RefusingEngine(error: error)])[0]
            await #expect(throws: error) { _ = try await remote.open(model) }
            await #expect(throws: error) { _ = try await remote.loadBytes(model) }
        }
        let remote = try await Self.served([StubEngine(name: "a", failsToOpen: true)])[0]
        await #expect(throws: RemoteEngineError.engine(String(describing: StubError.cannotOpen))) {
            _ = try await remote.open(model)
        }
        #expect(!(await remote.canServe(EngineModel(id: "b-one", directory: model.directory))))
    }

    @Test("An app that shows an error's localized description shows the engine's reason")
    func errorsReadAsTheirReason() async throws {
        let remote = try await Self.served([StubEngine(name: "a", failsToOpen: true)])[0]
        do {
            _ = try await remote.open(model)
            Issue.record("The engine opened a model it fails to open")
        } catch {
            #expect(error.localizedDescription == String(describing: StubError.cannotOpen))
        }
        let errors: [any Error & CustomStringConvertible] = [
            RemoteEngineError.disconnected, RemoteEngineError.engineProcessEnded,
            RemoteEngineError.stoppedAfterCrashes("a-one"), RemoteEngineError.heldByAnotherApp("com.example.other"),
            RouterError.exclusiveConflict(openModels: ["x"]), RouterError.insufficientMemory(needed: 10, available: 5),
        ]
        for error in errors {
            #expect(error.localizedDescription == error.description)
        }
    }

    @Test("A model closed through a remote engine takes no more requests, even from an engine that would still serve it")
    func aClosedModelTakesNoMoreRequests() async throws {
        let engine = StubEngine(name: "a", servesAfterClose: true)
        #expect(await engineContractViolations(of: engine, model: model, prompt: "hi") == [
            "generate on a closed model does not throw.",
        ])

        let remote = try await Self.served([engine])[0]
        #expect(await engineContractViolations(of: remote, model: model, prompt: "hi") == [])
        let loaded = try await remote.open(model)
        await loaded.close()
        await #expect(throws: RemoteEngineError.engine(ServerError.unknownModel(2).description)) {
            _ = try await loaded.tokenize("hi")
        }
    }

    @Test("Closing a remote model returns once the engine has closed it")
    func closingWaitsForTheEngine() async throws {
        let gate = StubEngine.Gate()
        let engine = StubEngine(name: "a", closeGate: gate)
        let loaded = try await Self.served([engine])[0].open(model)
        let returned = Mutex(false)
        let closing = Task {
            await loaded.close()
            returned.withLock { $0 = true }
            return engine.log.closed
        }
        await engine.log.waitForCloseStart()
        try await Self.giveTimeToReturnEarly()
        #expect(!returned.withLock { $0 })
        gate.open()
        #expect(await closing.value == ["a-one"])
    }

    @Test("A second close of a remote model returns once the engine has closed it, as the first does")
    func aSecondCloseWaitsForTheFirst() async throws {
        let gate = StubEngine.Gate()
        let engine = StubEngine(name: "a", closeGate: gate)
        let loaded = try await Self.served([engine])[0].open(model)
        let first = Task { await loaded.close() }
        await engine.log.waitForCloseStart()
        let returned = Mutex(false)
        let second = Task {
            await loaded.close()
            returned.withLock { $0 = true }
        }
        try await Self.giveTimeToReturnEarly()
        #expect(!returned.withLock { $0 })
        gate.open()
        await first.value
        await second.value
        #expect(engine.log.closed == ["a-one"])
    }

    @Test("A model opens in the other process with the memory limit the router gives, and the engine's sizes come back")
    func theMemoryLimitAndSizesCross() async throws {
        let engine = StubEngine(name: "a", acceptsMemoryLimit: true, loadBytes: 100, minimumMemoryLimit: 300)
        let remote = try await Self.served([engine])[0]

        #expect(try await remote.loadBytes(model) == 100)
        #expect(try await remote.minimumMemoryLimit(model) == 300)
        let loaded = try await remote.open(model, memoryLimit: 500)
        #expect(engine.log.openedWithLimit == ["a-one": 500])
        #expect(await loaded.memory() == EngineMemory(active: 100, cache: 10, peak: 100))
        #expect(await loaded.trim(toFree: 50) == 10)
        #expect(engine.log.trimmed == 10)
        await loaded.close()
    }

    @Test("Ending a remote generation early cancels it in the engine")
    func endingAGenerationCancelsItThere() async throws {
        let engine = StubEngine(name: "a", stallsAfterFirstToken: true)
        let loaded = try await Self.served([engine])[0].open(model)
        let consumer = Task {
            for try await event in loaded.generate(EngineRequest(promptTokens: [1])) {
                if case .tokens = event { return }
            }
        }
        try await consumer.value
        // The consumer stopped reading after the first token, which ends the stream early.
        await engine.log.waitForCancellation()
        await loaded.close()
    }

    @Test("Disconnect refuses new calls while a generation finishes normally")
    func disconnectDrainsGeneration() async throws {
        let hold = StubEngine.Gate()
        defer { hold.open() }
        let engine = StubEngine(name: "a", holdsAfterFirstToken: hold)
        let remote = try await Self.connect(to: EngineServer(engines: [engine], version: "1"))
        let loaded = try await remote.engines[0].open(model)
        var events = loaded.generate(EngineRequest(promptTokens: [1])).makeAsyncIterator()
        #expect(try await events.next() == .tokens([1]))
        remote.disconnect()
        await #expect(throws: RemoteEngineError.disconnected) { _ = try await loaded.tokenize("new") }
        #expect(engine.log.closed.isEmpty)
        hold.open()
        #expect(try await events.next() == .tokens([2]))
        #expect(try await events.next() == .tokens([3]))
        guard case .finished = try await events.next() else {
            Issue.record("Disconnect interrupted the generation")
            return
        }
        #expect(try await events.next() == nil)
        await remote.disconnected()
        #expect(engine.log.closed == [model.id])
    }

    @Test("Cancelling the last generation completes a pending disconnect")
    func cancelDuringDisconnect() async throws {
        let engine = StubEngine(name: "a", stallsAfterFirstToken: true)
        let remote = try await Self.connect(to: EngineServer(engines: [engine], version: "1"))
        let loaded = try await remote.engines[0].open(model)
        let consumer = Task {
            for try await event in loaded.generate(EngineRequest(promptTokens: [1])) {
                if case .tokens = event {
                    remote.disconnect()
                    return
                }
            }
        }
        try await consumer.value
        await remote.disconnected()
        #expect(engine.log.closed == [model.id])
    }

    @Test("A remote stream runs to its end after the app lets go of the engine and model it came from, and then the model closes")
    func aStreamOutlivesItsModel() async throws {
        let hold = StubEngine.Gate()
        let engine = StubEngine(name: "a", holdsAfterFirstToken: hold)
        let stream: AsyncThrowingStream<EngineEvent, any Error>
        do {
            let loaded = try await Self.served([engine])[0].open(model)
            stream = loaded.generate(EngineRequest(promptTokens: [1]))
        }
        var events = stream.makeAsyncIterator()
        #expect(try await events.next() == .tokens([1]))
        // The app holds nothing but the stream, long enough for its connection to end if it would.
        try await Self.giveTimeToReturnEarly()
        hold.open()
        var rest: [EngineEvent] = []
        while let event = try await events.next() { rest.append(event) }
        #expect(rest.map { if case .finished = $0 { true } else { false } }.last == true)
        await engine.log.waitForCloseStart()
    }

    @Test("When the app lets go of its remote engines and models, the other process closes the models")
    func lettingGoClosesTheModels() async throws {
        let engine = StubEngine(name: "a")
        do {
            let loaded = try await Self.served([engine])[0].open(model)
            #expect(try await loaded.tokenize("hi") == [104, 105])
        }
        await engine.log.waitForCloseStart()
    }

    @Test("The engines serve one app at a time, until the app that holds them has no connection and its models have closed")
    func oneAppAtATime() async throws {
        let gate = StubEngine.Gate()
        let engine = StubEngine(name: "a", acceptsMemoryLimit: true, closeGate: gate)
        let server = EngineServer(engines: [engine], version: "1")
        do {
            let first = try await Self.connect(to: server, app: "server")
            _ = try await first.engines[0].open(model, memoryLimit: 500)
            let second = try await Self.connect(to: server, app: "server")
            #expect(second.closingModels.isEmpty)
            await #expect(throws: RemoteEngineError.heldByAnotherApp("server")) {
                _ = try await Self.connect(to: server, app: "studio")
            }
        }

        // Both connections have gone, and the model is still closing.
        await engine.log.waitForCloseStart()
        await #expect(throws: RemoteEngineError.heldByAnotherApp("server")) {
            _ = try await Self.connect(to: server, app: "studio")
        }
        do {
            let again = try await Self.connect(to: server, app: "server")
            #expect(again.closingModels == [ClosingModel(engine: "a", model: model, memoryLimit: 500)])
            let returned = Mutex(false)
            let waiting = Task {
                try await again.waitForClosingModels()
                returned.withLock { $0 = true }
                return engine.log.closed
            }
            try await Self.giveTimeToReturnEarly()
            #expect(!returned.withLock { $0 })
            gate.open()
            #expect(try await waiting.value == ["a-one"])
        }

        // Once the server has seen the last connection go, another app gets in.
        var studio: RemoteEngines?
        while studio == nil {
            do {
                studio = try await Self.connect(to: server, app: "studio")
            } catch RemoteEngineError.heldByAnotherApp {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(studio?.closingModels == [])
    }

    @Test("A model still opening when its app's connection ends counts as one of the app's closing models until it has opened and closed")
    func aModelStillOpeningCountsAsClosing() async throws {
        let opening = StubEngine.Gate()
        let engine = StubEngine(name: "a", acceptsMemoryLimit: true, openGate: opening)
        let server = EngineServer(engines: [engine], version: "1")
        let client = HandDrivenClient(server)
        client.send(RemoteRequest(id: 1, call: .hello(contractVersion: RemoteContract.contractVersion, app: "server")))
        _ = await client.next()
        client.send(RemoteRequest(id: 2, call: .open(engine: "a", model: model, memoryLimit: 500)))
        await engine.log.waitForOpenStart()
        client.end()

        // Once the server has seen the first connection go, the app finds the model among its closing ones.
        let closing = [ClosingModel(engine: "a", model: model, memoryLimit: 500)]
        var again = try await Self.connect(to: server, app: "server")
        for _ in 0..<100 where again.closingModels != closing {
            try await Task.sleep(for: .milliseconds(20))
            again = try await Self.connect(to: server, app: "server")
        }
        #expect(again.closingModels == closing)
        let returned = Mutex(false)
        let waiting = Task { [again] in
            try await again.waitForClosingModels()
            returned.withLock { $0 = true }
            return engine.log.closed
        }
        try await Self.giveTimeToReturnEarly()
        #expect(!returned.withLock { $0 })
        opening.open()
        #expect(try await waiting.value == ["a-one"])
    }

    @Test("A model that lays out its own prompts stays one through a remote engine, and a token-level model stays token-level")
    func chatModelsStayChatModels() async throws {
        let engines = try await Self.served([ChatStubEngine(), StubEngine(name: "a")])
        let chat = try #require(try await engines[0].open(model) as? any ChatModel)
        #expect(try await engines[1].open(model) as? any ChatModel == nil)

        let request = ChatRequest(
            messages: [.init(role: .system, content: "Be brief."), .init(role: .user, content: "Hi")],
            tools: [ChatTool(name: "look", description: "Looks", parameters: #"{"type":"object"}"#)],
            toolChoice: .function("look"), reasoning: true, reasoningEffort: "low", maxTokens: 64, temperature: 0.7,
            topP: 0.9)
        var events: [ChatEvent] = []
        for try await event in chat.chat(request) { events.append(event) }
        #expect(events == ChatStubModel.events)
        #expect(try await chat.countPromptTokens(request) == 21)
    }

    @Test("Every field of a request and an answer crosses unchanged")
    func messagesKeepEveryField() throws {
        let generate = EngineRequest(
            promptTokens: [1, 2], maxTokens: 9, temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05,
            repetitionPenalty: 1.1, repetitionContextSize: 64, presencePenalty: 0.5, presenceContextSize: 32,
            frequencyPenalty: 0.25, frequencyContextSize: 16, seed: 42, stopTokens: [0, 7])
        let chat = ChatRequest(
            messages: [
                .init(role: .assistant, content: "", reasoning: "Hmm", toolCalls: [.init(id: "c1", name: "f", arguments: "{}")]),
                .init(role: .tool, content: "42", toolCallID: "c1"),
            ],
            tools: [ChatTool(name: "f")], toolChoice: .required, reasoning: false, maxTokens: 5)
        for call in [
            RemoteRequest.Call.generate(model: 3, request: generate), .chat(model: 3, request: chat),
            .open(engine: "a", model: model, memoryLimit: nil), .hello(contractVersion: 1, app: "server"),
            .resetCrashCount(engine: "a", model: model),
        ] {
            let request = RemoteRequest(id: 7, call: call)
            #expect(try JSONDecoder().decode(RemoteRequest.self, from: JSONEncoder().encode(request)) == request)
        }
        let completion = EngineCompletion(
            reason: .stop, promptTokenCount: 5, cachedPromptTokenCount: 2, generatedTokenCount: 3, promptTime: 0.5,
            generationTime: 0.25, stopToken: 7)
        for result in [
            RemoteReply.Result.engineEvent(.finished(completion)), .chatEvent(ChatStubModel.events[4]),
            .stopTokens([0, 7]),
            .hello(
                contractVersion: 1, version: "2.1",
                engines: [RemoteEngineDescription(StubEngine(
                    name: "a", modelSupport: EngineModelSupport(architectures: ["qwen3"], weightFormats: ["affine"]),
                    samplingSettings: [.seed]))],
                closingModels: [ClosingModel(engine: "a", model: model, memoryLimit: 500)]),
            .failure(.router(.exclusiveConflict(openModels: ["a-one"]))), .failure(.remote(.heldByAnotherApp("x"))),
            .unreadable(contractVersion: 1),
        ] {
            let reply = RemoteReply(id: 7, result: result)
            #expect(try JSONDecoder().decode(RemoteReply.self, from: JSONEncoder().encode(reply)) == reply)
        }
    }

    @Test("An app refuses a process that speaks another version of the messages, even one whose answer it can't read")
    func anotherVersionIsRefused() async throws {
        let answers: [(HandDrivenServer, UInt64) -> Void] = [
            { server, id in
                server.answer(id, .hello(contractVersion: 99, version: "9", engines: [], closingModels: []))
            },
            { server, id in server.answer(id, .unreadable(contractVersion: 99)) },
            // A greeting whose engines this version can't read.
            { server, id in server.write(#"{"id":\#(id),"result":{"hello":{"contractVersion":99,"engines":{"new":1}}}}"#) },
        ]
        for answer in answers {
            let server = HandDrivenServer()
            let connecting = Task {
                try await RemoteEngines.connect(app: "server", toServer: server.toServer, fromServer: server.fromServer)
            }
            let hello = try #require(await server.next())
            answer(server, hello.id)
            await #expect(throws: RemoteEngineError.incompatible(serverVersion: 99)) { _ = try await connecting.value }
        }
    }

    @Test("A process tells a client it can't read which version it speaks, and takes nothing before hello")
    func aProcessAnswersAnotherVersion() async throws {
        let client = HandDrivenClient(EngineServer(engines: [StubEngine(name: "a")], version: "1"))
        client.send(RemoteRequest(id: 1, call: .loadBytes(engine: "a", model: model)))
        #expect(await client.next() == RemoteReply(id: 1, result: .failure(.message(ServerError.noHello.description))))
        client.write(#"{"id":2,"call":{"embed":{"text":"hi"}}}"#)
        #expect(await client.next() == RemoteReply(id: 2, result: .unreadable(contractVersion: 1)))
        client.send(RemoteRequest(id: 3, call: .hello(contractVersion: 2, app: "server")))
        #expect(await client.next() == RemoteReply(id: 3, result: .unreadable(contractVersion: 1)))
    }

    @Test("Magnitude receives signed limits and can finish a request without a token")
    func magnitudeEmptyGeneration() async throws {
        let worker = HandDrivenServer()
        defer { worker.end() }
        let connecting = Task {
            try await RemoteEngines.connect(app: "server", toServer: worker.toServer, fromServer: worker.fromServer)
        }
        let hello = try #require(await worker.next())
        worker.answer(hello.id, .hello(
            contractVersion: RemoteContract.contractVersion, version: "1",
            engines: [RemoteEngineDescription(StubEngine(name: "magnitude"))], closingModels: []))
        let engine = try await connecting.value.engines[0]
        let opening = Task { try await engine.open(model) }
        let open = try #require(await worker.next())
        worker.answer(open.id, .opened(model: 1, acceptsStopTokens: true, isChat: false))
        let loaded = try await opening.value

        for limit in [0, -1, Int.min] {
            let request = EngineRequest(promptTokens: [1], maxTokens: limit, stopTokens: [])
            let generation = Task {
                var events: [EngineEvent] = []
                for try await event in loaded.generate(request) { events.append(event) }
                return events
            }
            let message = try #require(await worker.next())
            #expect(message.call == .generate(model: 1, request: request))
            // Use the Rust worker's wire format, independent of Swift's encoder.
            worker.write(#"""
                {"id":\#(message.id),"result":{"engineEvent":{"_0":{"finished":{"_0":{
                    "reason":{"length":{}},"stopToken":null,"generatedTokenCount":0,
                    "promptTokenCount":0,"cachedPromptTokenCount":0,"promptTime":0,"generationTime":0
                }}}}}}
                """#)
            let events = try await generation.value
            #expect(events == [.finished(EngineCompletion(
                reason: .length, promptTokenCount: 0, generatedTokenCount: 0, promptTime: 0, generationTime: 0))])
        }
    }

    @Test("When the other process ends, its running requests fail, and so do later ones")
    func requestsFailWhenTheProcessEnds() async throws {
        let server = HandDrivenServer()
        let connecting = Task {
            try await RemoteEngines.connect(app: "server", toServer: server.toServer, fromServer: server.fromServer)
        }
        let hello = try #require(await server.next())
        server.answer(hello.id, .hello(
            contractVersion: RemoteContract.contractVersion, version: "1",
            engines: [RemoteEngineDescription(StubEngine(name: "a"))], closingModels: []))
        let remote = try await connecting.value.engines[0]
        let opening = Task { try await remote.open(model) }
        let open = try #require(await server.next())
        server.answer(open.id, .opened(model: 1, acceptsStopTokens: false, isChat: false))
        let loaded = try await opening.value

        let generation = Task {
            for try await _ in loaded.generate(EngineRequest(promptTokens: [1])) {}
        }
        _ = try #require(await server.next())
        server.end()
        await #expect(throws: RemoteEngineError.disconnected) { try await generation.value }
        await #expect(throws: RemoteEngineError.disconnected) { _ = try await remote.loadBytes(model) }
    }

    @Test("An app hears that its connection is down when the other process ends, and not before")
    func anAppHearsTheConnectionGoDown() async throws {
        let server = HandDrivenServer()
        let connecting = Task {
            try await RemoteEngines.connect(app: "server", toServer: server.toServer, fromServer: server.fromServer)
        }
        let hello = try #require(await server.next())
        server.answer(hello.id, .hello(
            contractVersion: RemoteContract.contractVersion, version: "1", engines: [], closingModels: []))
        let remote = try await connecting.value
        #expect(remote.isConnected)
        let heard = Mutex(false)
        let waiting = Task {
            await remote.disconnected()
            heard.withLock { $0 = true }
        }
        try await Self.giveTimeToReturnEarly()
        #expect(!heard.withLock { $0 })

        server.end()
        await waiting.value
        #expect(!remote.isConnected)
        // Once down, a new wait returns at once.
        await remote.disconnected()
    }

    @Test("Cancelling the wait for the connection to go down returns, and the connection stays up")
    func cancellingTheWaitReturns() async throws {
        let server = HandDrivenServer()
        let connecting = Task {
            try await RemoteEngines.connect(app: "server", toServer: server.toServer, fromServer: server.fromServer)
        }
        let hello = try #require(await server.next())
        server.answer(hello.id, .hello(
            contractVersion: RemoteContract.contractVersion, version: "1", engines: [], closingModels: []))
        let remote = try await connecting.value
        let waiting = Task { await remote.disconnected() }
        try await Self.giveTimeToReturnEarly()
        waiting.cancel()
        await waiting.value
        #expect(remote.isConnected)
        server.end()
    }

    @Test("When an engine's own process ends behind the server, the app hears that the engine's process ended, and its connection stays up")
    func anEnginesProcessEndsBehindTheServer() async throws {
        // The engine's process, which the agent reaches over pipes.
        let process = HandDrivenServer()
        let reaching = Task {
            try await RemoteEngines.connect(app: "agent", toServer: process.toServer, fromServer: process.fromServer)
        }
        let hello = try #require(await process.next())
        process.answer(hello.id, .hello(
            contractVersion: RemoteContract.contractVersion, version: "engine",
            engines: [RemoteEngineDescription(StubEngine(name: "a"))], closingModels: []))
        let app = try await Self.connect(to: EngineServer(engines: try await reaching.value.engines, version: "app"))

        let opening = Task { try await app.engines[0].open(model) }
        let open = try #require(await process.next())
        process.answer(open.id, .opened(model: 1, acceptsStopTokens: false, isChat: false))
        let loaded = try await opening.value
        let generation = Task {
            for try await _ in loaded.generate(EngineRequest(promptTokens: [1])) {}
        }
        _ = try #require(await process.next())
        process.end()

        await #expect(throws: RemoteEngineError.engineProcessEnded) { try await generation.value }
        await #expect(throws: RemoteEngineError.engineProcessEnded) { _ = try await app.engines[0].loadBytes(model) }
        // The server still answers this app.
        try await app.waitForClosingModels()
        await loaded.close()
    }

    @Test("Only clients subscribing in hello receive update notifications")
    func optInToUpdateNotifications() async throws {
        let server = EngineServer(engines: [], version: "1")
        let older = HandDrivenClient(server)
        defer { older.end() }
        older.send(RemoteRequest(id: 1, call: .hello(contractVersion: 1, app: "server")))
        let hello = try #require(await older.next())
        #expect(hello.id == 1)
        #expect(hello.updatePending == nil)
        await server.announceUpdate()
        older.send(RemoteRequest(id: 2, call: .waitForClosingModels))
        #expect(await older.next() == RemoteReply(id: 2, result: .done))

        // A client admitted just before the replacement but not yet greeted.
        let current = try await Self.connect(to: server)
        #expect(current.isUpdating)
        #expect(await current.waitForUpdate())
        current.disconnect()
        await current.disconnected()
        #expect(await current.waitForUpdate() == false)
    }

    @Test("An agent draining for an update finishes existing sessions and refuses new ones")
    func drainWaitsForModelCleanup() async throws {
        let gate = StubEngine.Gate()
        defer { gate.open() }
        let engine = StubEngine(name: "a", closeGate: gate)
        let server = EngineServer(engines: [engine], version: "1")
        let listener = NSXPCListener.anonymous()
        let delegate = EngineListener(server: server, codeSigningRequirement: try Self.ownCodeSigningRequirement())
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }

        let drained = ExitSignal()
        do {
            let remote = try await RemoteEngines.connect(
                xpcConnection: NSXPCConnection(listenerEndpoint: listener.endpoint), app: "server")
            let loaded = try await remote.engines[0].open(model)
            let cancelled = Task { await remote.waitForUpdate() }
            cancelled.cancel()
            #expect(await cancelled.value == false)
            let pending = Task { await remote.waitForUpdate() }
            delegate.drain { drained.signal() }
            #expect(await pending.value)
            #expect(await remote.waitForUpdate())
            #expect(remote.isConnected)
            await #expect(throws: RemoteEngineError.self) {
                _ = try await RemoteEngines.connect(
                    xpcConnection: NSXPCConnection(listenerEndpoint: listener.endpoint), app: "server")
            }
            #expect(try await loaded.tokenize("hi") == [104, 105])
            remote.disconnect()
            await engine.log.waitForCloseStart()
            #expect(!drained.hasSignalled)
            gate.open()
            await remote.disconnected()
            #expect(!remote.isConnected)
        }
        await drained.wait()
        #expect(engine.log.closed == ["a-one"])
    }

    @Test("An old agent without update notifications keeps serving the new client")
    func legacyUpdateHandshake() async throws {
        let server = HandDrivenServer()
        defer { server.end() }
        let connecting = Task {
            try await RemoteEngines.connect(app: "client", toServer: server.toServer, fromServer: server.fromServer)
        }
        let hello = try #require(await server.next())
        #expect(hello.observeUpdates == true)
        server.answer(hello.id, .hello(
            contractVersion: 1, version: "1", engines: [RemoteEngineDescription(StubEngine(name: "vmlx"))],
            closingModels: []))
        let remote = try await connecting.value
        #expect(await remote.waitForUpdate() == false)
        #expect(remote.isConnected)
        #expect(remote.engines.first?.isExclusive == true)
    }

    @Test("A signed registration check compares build and location without occupying or interrupting Pico")
    func agentRegistrationOverXPC() async throws {
        let ours = try Self.ownCodeSigningRequirement()
        let version = "0.1.4 (13)"
        let server = EngineServer(engines: [], version: version)
        try await Self.listening(server, requirement: ours) { endpoint in
            func check(_ build: String, _ url: URL = Bundle.main.bundleURL) async throws -> Bool {
                let connection = NSXPCConnection(listenerEndpoint: endpoint)
                connection.setCodeSigningRequirement(ours)
                return try await RemoteEngines.checkAgent(connection, version: build, bundleURL: url)
            }
            #expect(try await check(version))
            #expect(try await !check("0.1.2 (10)"))
            #expect(try await !check(version, URL(filePath: "/some/other/EngineRouter.app")))
            let pico = try await RemoteEngines.connect(xpcConnection: NSXPCConnection(listenerEndpoint: endpoint), app: "Pico")
            defer { pico.disconnect() }
            #expect(try await check(version))
            await #expect(throws: RemoteEngineError.heldByAnotherApp("Pico")) {
                _ = try await check("different")
            }
            #expect(pico.isConnected)
        }
    }

    @Test("An older agent replies with a normal greeting and needs replacement")
    func legacyRegistration() async throws {
        let server = HandDrivenServer()
        defer { server.end() }
        let session = RemoteSession(toServer: server.toServer, fromServer: server.fromServer, xpcConnection: nil)
        let expected = RemoteRequest.Registration(version: "0.1.4 (13)", bundlePath: "/Applications/EngineRouter.app")
        let check = Task { try await session.checkRegistration(expected) }
        let hello = try #require(await server.next())
        #expect(hello.registration == expected)
        #expect(hello.observeUpdates == nil)
        server.answer(hello.id, .hello(contractVersion: 1, version: "0.1.2 (10)", engines: [], closingModels: []))
        #expect(try await !check.value)
    }

    @Test("A stalled pipe cannot leave the agent check spinning indefinitely")
    func agentRegistrationTimeout() async {
        let server = HandDrivenServer()
        defer { server.end() }
        let session = RemoteSession(toServer: server.toServer, fromServer: server.fromServer, xpcConnection: nil)
        await #expect(throws: RemoteEngineError.disconnected) {
            _ = try await session.checkRegistration(.init(version: "1", bundlePath: "/"), timeout: .milliseconds(20))
        }
    }

    @Test("An app reaches the engines over XPC, and each side refuses a peer without the signature it requires")
    func theEnginesAnswerOverXPC() async throws {
        let ours = try Self.ownCodeSigningRequirement()
        let anotherTeam = codeSigningRequirement(team: "0000000000")
        let server = EngineServer(engines: [StubEngine(name: "a")], version: "1")

        try await Self.listening(server, requirement: ours) { endpoint in
            let connection = NSXPCConnection(listenerEndpoint: endpoint)
            connection.setCodeSigningRequirement(ours)
            let remote = try await RemoteEngines.connect(xpcConnection: connection, app: "server")
            #expect(remote.engines.map(\.name) == ["a"])
            #expect(await engineContractViolations(of: remote.engines[0], model: model, prompt: "hi") == [])

            await #expect(throws: RemoteEngineError.self) {
                let refusing = NSXPCConnection(listenerEndpoint: endpoint)
                refusing.setCodeSigningRequirement(anotherTeam)
                _ = try await RemoteEngines.connect(xpcConnection: refusing, app: "server")
            }
        }
        try await Self.listening(server, requirement: anotherTeam) { endpoint in
            await #expect(throws: RemoteEngineError.self) {
                _ = try await RemoteEngines.connect(xpcConnection: NSXPCConnection(listenerEndpoint: endpoint), app: "server")
            }
        }
    }

    @Test("Only listed apps may use Apple distribution signatures, and TestFlight must match the team")
    func theTeamRequirement() throws {
        let plain = codeSigningRequirement(team: "ABCDE12345")
        let store = codeSigningRequirement(team: "ABCDE12345", appStoreIdentifiers: ["com.example.one", "com.example.two"])
        #expect(plain == #"anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345""#)
        #expect(store == #"anchor apple generic and (certificate leaf[subject.OU] = "ABCDE12345" or "#
            + #"((identifier "com.example.one" or identifier "com.example.two") and "#
            + #"(certificate leaf[field.1.2.840.113635.100.6.1.9] exists or "#
            + #"(certificate leaf[field.1.2.840.113635.100.6.1.25.1] exists and "#
            + #"entitlement["com.apple.developer.team-identifier"] = "ABCDE12345"))))"#)
        for text in [plain, store] {
            var requirement: SecRequirement?
            #expect(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
        }
    }

    /// Gives a call that should still be waiting time to return early, if it
    /// would. A slow machine can only make a test that uses this pass when it
    /// shouldn't, never fail when it shouldn't.
    static func giveTimeToReturnEarly() async throws {
        try await Task.sleep(for: .milliseconds(200))
    }

    /// Engines served by a new `EngineServer` in this process, over pipes.
    static func served(_ engines: [any InferenceEngine]) async throws -> [RemoteEngine] {
        try await connect(to: EngineServer(engines: engines, version: "1")).engines
    }

    /// Connects to `server` in this process, over pipes.
    static func connect(to server: EngineServer, app: String = "server") async throws -> RemoteEngines {
        let toServer = Pipe()
        let fromServer = Pipe()
        Task.detached {
            await server.serve(input: toServer.fileHandleForReading, output: fromServer.fileHandleForWriting)
            try? fromServer.fileHandleForWriting.close()
        }
        return try await RemoteEngines.connect(
            app: app, toServer: toServer.fileHandleForWriting, fromServer: fromServer.fileHandleForReading)
    }

    /// Runs `body` with an anonymous listener that serves `server` to clients
    /// that meet `requirement`.
    static func listening(
        _ server: EngineServer, requirement: String, _ body: (NSXPCListenerEndpoint) async throws -> Void
    ) async throws {
        let listener = NSXPCListener.anonymous()
        let delegate = EngineListener(server: server, codeSigningRequirement: requirement)
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }
        try await body(listener.endpoint)
        withExtendedLifetime(delegate) {}
    }

    /// The requirement this test process meets: its own designated requirement.
    static func ownCodeSigningRequirement() throws -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
            SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { throw StubError.cannotOpen }
        return text as String
    }
}

/// Writes `json` to `handle` as one frame, as a peer of any version might.
private func writeFrame(_ json: String, to handle: FileHandle) {
    let body = Data(json.utf8)
    var frame = Data()
    withUnsafeBytes(of: UInt32(body.count).bigEndian) { frame.append(contentsOf: $0) }
    frame.append(body)
    try? handle.write(contentsOf: frame)
}

/// The server's end of a client's pipes, which a test answers by hand.
actor HandDrivenServer {
    nonisolated let toServer: FileHandle
    nonisolated let fromServer: FileHandle
    private nonisolated let output: FileHandle
    private nonisolated let writer: FrameWriter
    /// One iterator for every read: dropping one would end the stream.
    private var requests: AsyncStream<RemoteRequest>.AsyncIterator

    init() {
        let toServer = Pipe()
        let fromServer = Pipe()
        self.toServer = toServer.fileHandleForWriting
        self.fromServer = fromServer.fileHandleForReading
        output = fromServer.fileHandleForWriting
        writer = FrameWriter(fromServer.fileHandleForWriting)
        let (requests, continuation) = AsyncStream<RemoteRequest>.makeStream()
        self.requests = requests.makeAsyncIterator()
        readFrames(from: toServer.fileHandleForReading, threadName: "test.server") { frame in
            if let request = try? JSONDecoder().decode(RemoteRequest.self, from: frame) { continuation.yield(request) }
        } ended: {
            continuation.finish()
        }
    }

    /// The next request the client sent.
    func next() async -> RemoteRequest? {
        var iterator = requests
        let request = await iterator.next(isolation: self)
        requests = iterator
        return request
    }

    nonisolated func answer(_ id: UInt64, _ result: RemoteReply.Result) {
        writer.send(RemoteReply(id: id, result: result))
    }

    nonisolated func write(_ json: String) {
        writeFrame(json, to: output)
    }

    /// Ends the pipe to the client, as a process that exits does.
    nonisolated func end() {
        writer.close()
    }
}

/// A client's end of a server's pipes, which a test writes by hand.
actor HandDrivenClient {
    private nonisolated let input: FileHandle
    private nonisolated let writer: FrameWriter
    private var replies: AsyncStream<RemoteReply>.AsyncIterator

    init(_ server: EngineServer) {
        let toServer = Pipe()
        let fromServer = Pipe()
        input = toServer.fileHandleForWriting
        writer = FrameWriter(toServer.fileHandleForWriting)
        let (replies, continuation) = AsyncStream<RemoteReply>.makeStream()
        self.replies = replies.makeAsyncIterator()
        readFrames(from: fromServer.fileHandleForReading, threadName: "test.client") { frame in
            if let reply = try? JSONDecoder().decode(RemoteReply.self, from: frame) { continuation.yield(reply) }
        } ended: {
            continuation.finish()
        }
        Task.detached {
            await server.serve(input: toServer.fileHandleForReading, output: fromServer.fileHandleForWriting)
            try? fromServer.fileHandleForWriting.close()
        }
    }

    /// The next answer the server sent.
    func next() async -> RemoteReply? {
        var iterator = replies
        let reply = await iterator.next(isolation: self)
        replies = iterator
        return reply
    }

    nonisolated func send(_ request: RemoteRequest) {
        writer.send(request)
    }

    nonisolated func write(_ json: String) {
        writeFrame(json, to: input)
    }

    /// Ends the pipe to the server, as a client that goes away does.
    nonisolated func end() {
        writer.close()
    }
}

/// An engine that refuses everything with one error.
struct RefusingEngine: InferenceEngine {
    let name = "refusing"
    let isExclusive = false
    let error: RouterError

    func canServe(_ model: EngineModel) async -> Bool { false }
    func loadBytes(_ model: EngineModel) async throws -> Int { throw error }
    func open(_ model: EngineModel) async throws -> any LoadedModel { throw error }
}

/// An engine whose models lay out their own prompts.
struct ChatStubEngine: InferenceEngine {
    let name = "chat"
    let isExclusive = false

    func canServe(_ model: EngineModel) async -> Bool { true }
    func loadBytes(_ model: EngineModel) async throws -> Int { 1 }
    func open(_ model: EngineModel) async throws -> any LoadedModel { ChatStubModel() }
}

struct ChatStubModel: ChatModel {
    static let events: [ChatEvent] = [
        .reasoning("Looking."),
        .text("Let me look."),
        .toolCall(ChatToolCall(id: "c1", name: "look", arguments: #"{"at":"sky"}"#)),
        .rejectedToolCall(text: "<call>look(", toolName: "look", detail: "The arguments aren't JSON."),
        .finished(ChatCompletion(
            reason: .toolCalls, promptTokenCount: 20, cachedPromptTokenCount: 4, generatedTokenCount: 9,
            reasoningTokenCount: 2, promptTime: 0.5, generationTime: 0.25)),
    ]

    func chat(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        AsyncThrowingStream { continuation in
            for event in Self.events { continuation.yield(event) }
            continuation.finish()
        }
    }

    /// Ten tokens a message and one a tool.
    func countPromptTokens(_ request: ChatRequest) async throws -> Int {
        request.messages.count * 10 + request.tools.count
    }

    func tokenize(_ text: String) async throws -> [Int] { text.utf8.map(Int.init) }
    func detokenize(_ tokens: [Int]) async throws -> String { String(decoding: tokens.map(UInt8.init), as: UTF8.self) }
    func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func memory() async -> EngineMemory { EngineMemory(active: 1, cache: 0, peak: 1) }
    func trim(toFree bytes: Int) async -> Int { 0 }
    func close() async {}
}
#endif
