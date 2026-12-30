#if os(macOS)
import EngineRouter
@testable import EngineRouterRemote
import Foundation
import Security
import Synchronization
import Testing

private enum LiveEngineApp {
    static var app: String? { ProcessInfo.processInfo.environment["ENGINEROUTER_ENGINE_APP"] }
    static var modelDirectory: String? { ProcessInfo.processInfo.environment["ENGINEROUTER_ENGINE_APP_MODEL_DIR"] }
    static var name: String { ProcessInfo.processInfo.environment["ENGINEROUTER_ENGINE_APP_ENGINE"] ?? "mlx-serve" }
}

/// Runs a packaged worker as the agent does, without installing the agent.
/// Set ENGINEROUTER_ENGINE_APP_ENGINE for tensorfold, magnitude, layr, splash, vmlx or local-code.
///
///     ENGINEROUTER_ENGINE_APP=/path/to/EngineRouter.app \
///     ENGINEROUTER_ENGINE_APP_MODEL_DIR=/path/to/model swift test --filter EngineAppLiveTests
@Suite(.enabled(if: LiveEngineApp.app != nil && LiveEngineApp.modelDirectory != nil), .serialized)
struct EngineAppLiveTests {
    private var app: URL {
        get throws { URL(fileURLWithPath: try #require(LiveEngineApp.app)) }
    }

    private var model: EngineModel {
        get throws {
            EngineModel(id: "engine-app-live", directory: URL(fileURLWithPath: try #require(LiveEngineApp.modelDirectory)))
        }
    }

    /// The processes an engine started, in order.
    private final class Started: Sendable {
        let processes = Mutex<[EngineProcess]>([])
    }

    /// The selected engine, from the record its build wrote, started
    /// as the agent starts it. `started` gets each process it starts.
    private func engine(started: Started? = nil) throws -> ProcessEngine {
        let app = try app
        let record = try JSONDecoder().decode(
            [RemoteEngineDescription].self, from: Data(contentsOf: app.appending(path: "Contents/Resources/engines.json")))
        let description = try #require(record.first { $0.name == LiveEngineApp.name })
        return ProcessEngine(description) {
            let process = try EngineProcess.start(
                executable: app.appending(path: "Contents/MacOS/EngineRouter"), arguments: ["--engine", description.name])
            started?.processes.withLock { $0.append(process) }
            return process
        }
    }

    /// macOS keeps Pico's group container from an agent outside the sandbox,
    /// so an unsandboxed build's engines can't read Pico's models.
    @Test("The app is sandboxed in Pico's app group")
    func theAppIsSandboxedInPicosGroup() throws {
        var code: SecStaticCode?
        #expect(SecStaticCodeCreateWithPath(try app as CFURL, [], &code) == errSecSuccess)
        var information: CFDictionary?
        #expect(
            SecCodeCopySigningInformation(try #require(code), SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess)
        let signing = try #require(information as? [String: Any])
        let entitlements = try #require(signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any])
        #expect(entitlements["com.apple.security.app-sandbox"] as? Bool == true)
        #expect(entitlements["com.apple.security.application-groups"] as? [String] == ["group.com.starlingprotocol.pico"])
    }

    @Test("The build's record describes the worker it launches", .timeLimit(.minutes(1)))
    func theWorkerMatchesTheRecord() async throws {
        let engine = try engine()
        let process = try EngineProcess.start(
            executable: app.appending(path: "Contents/MacOS/EngineRouter"), arguments: ["--engine", engine.name])
        let connection = try await RemoteEngines.connect(
            app: "live", toServer: process.toProcess, fromServer: process.fromProcess)
        #expect(connection.engines.map { RemoteEngineDescription($0) } == [RemoteEngineDescription(engine)])
        try process.toProcess.close()
        await process.exited()
    }

    @Test("The selected engine has build information and catalog support")
    func theRecordDescribesTheEngine() throws {
        let engine = try engine()
        #expect(engine.buildInfo != nil)
        #expect(engine.modelSupport?.architectures.isEmpty == false)
        #expect(engine.acceptsMemoryLimit == (engine.name == "mlx-serve"))
        if engine.name == "magnitude" { #expect(engine.modelSupport?.weightFormats == ["gguf"]) }
    }

    @Test("Local Code accepts native chat over the companion connection",
          .enabled(if: LiveEngineApp.name == "local-code"), .timeLimit(.minutes(5)))
    func localCodeChat() async throws {
        let engine = try engine()
        let model = try model
        #expect(engine.modelSupport?.weightFormats == ["local-code"])
        try #require(await engine.canServe(model))
        #expect(try await engine.loadBytes(model) > 0)
        let handle = try await engine.open(model)
        do {
            let chat = try #require(handle as? any ChatModel)
            let request = ChatRequest(messages: [.init(role: .user, content: "What is 2 + 2?")], reasoning: false)
            #expect(try await chat.countPromptTokens(request) > 0)
        } catch {
            await handle.close()
            throw error
        }
        await handle.close()
    }

    @Test("The packaged engine meets the engine contract",
          .enabled(if: LiveEngineApp.name != "local-code"), .timeLimit(.minutes(10)))
    func theAppsEngineMeetsTheContract() async throws {
        #expect(await engineContractViolations(of: try engine(), model: try model, prompt: "The capital of France is") == [])
    }

    @Test("Closing Magnitude retires the native allocator and a fresh process serves the next turn",
          .enabled(if: LiveEngineApp.name == "magnitude"), .timeLimit(.minutes(5)))
    func magnitudeReopensInANewProcess() async throws {
        let started = Started()
        let engine = try engine(started: started)
        let model = try model
        for expected in 1...2 {
            let loaded = try await engine.open(model)
            do {
                let prompt = try await loaded.tokenize("The capital of France is")
                let reply = try await ProcessEngineTests.collect(loaded.generate(
                    EngineRequest(promptTokens: prompt, maxTokens: 5, temperature: 0)))
                #expect(reply.last.map(ProcessEngineTests.isFinished) == true)
            } catch {
                await loaded.close()
                throw error
            }
            await loaded.close()
            let workers = started.processes.withLock { $0 }
            try #require(workers.count == expected)
            await workers[expected - 1].exited()
        }
    }

    @Test("A request whose process ends before its first token runs again in a new process, with the same reply",
          .enabled(if: LiveEngineApp.name == "mlx-serve"), .timeLimit(.minutes(10)))
    func aRequestRunsAgainAfterACrash() async throws {
        let started = Started()
        let engine = try engine(started: started)
        let model = try model
        #expect(await engine.canServe(model))
        let loaded = try await engine.open(model, memoryLimit: try await engine.minimumMemoryLimit(model) + (4 << 30))
        let prompt = try await loaded.tokenize(String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 150))
        let request = EngineRequest(promptTokens: prompt, maxTokens: 8, temperature: 0)
        let first = try await ProcessEngineTests.collect(loaded.generate(request))
        #expect(first.last.map(ProcessEngineTests.isFinished) == true)

        // Drops the prompt prefix mlx-serve kept from that request, so the
        // next one reads the whole prompt again. From the prefix, a fast
        // model's first token can come before the kill below, and a request
        // that has produced tokens fails instead of running again.
        _ = await loaded.trim(toFree: .max)
        // Ends the process while it reads the prompt, before any token.
        let reply = Task { try await ProcessEngineTests.collect(loaded.generate(request)) }
        try await Task.sleep(for: .milliseconds(50))
        started.processes.withLock { $0[0] }.kill()
        let again = try await reply.value
        #expect(again.filter { !ProcessEngineTests.isFinished($0) } == first.filter { !ProcessEngineTests.isFinished($0) })
        #expect(started.processes.withLock { $0.count } == 2)
        await loaded.close()
    }
}
#endif
