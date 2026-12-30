import EngineRouter
import Foundation
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import MLXNN
import MLXVLM
import Synchronization
import Tokenizers

/// A worker that speaks token IDs gains a chat interface without loading any
/// checkpoint weights in the agent. Counting and generation share one processor.
public final class TokenChatModel: ChatModel {
    let engine: any LoadedModel
    let format: ModelContainer
    private let disableThinking: Bool

    public init(engine: any LoadedModel, model: EngineModel, tokenizerDirectory: URL? = nil) async throws {
        self.engine = engine
        let names = [model.id, model.directory.path].map { $0.lowercased() }
        disableThinking = names.contains { $0.contains("qwen3.5-0.8b") || $0.contains("qwen3.5-2b") }
        format = try await Self.load(model.directory, tokenizerDirectory ?? model.directory)
        try await Self.checkRoutedTokenizer(of: engine, against: format)
        try await Self.checkRoutedStopTokens(of: engine, against: format)
    }

    private static func load(_ directory: URL, _ tokenizer: URL) async throws -> ModelContainer {
        struct Config: Decodable { let model_type: String }
        let type = try JSONDecoder().decode(Config.self, from: Data(contentsOf: directory.appending(path: "config.json"))).model_type
        guard type != "gpt_oss" else { throw ChatError.engine("Harmony requires a native chat backend.") }
        var configuration = ModelConfiguration(directory: directory)
            .resolved(modelDirectory: directory, tokenizerDirectory: tokenizer)
        configuration.weightFileSelection = .none
        let factories: [any ModelFactory] = [LLMModelFactory.shared, VLMModelFactory.shared]
        for factory in factories {
            do {
                var context = try await factory._load(
                    configuration: configuration, tokenizerLoader: #huggingFaceTokenizerLoader())
                context.model = WeightlessModel()
                if type.hasPrefix("qwen4_") {
                    context.processor = Qwen4InputProcessor(base: context.processor)
                }
                return ModelContainer(context: context)
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        throw ChatError.engine("Unable to load the chat format. Check the configuration and tokenizer files.")
    }

    public func tokenize(_ text: String) async throws -> [Int] { try await engine.tokenize(text) }
    public func detokenize(_ tokens: [Int]) async throws -> String { try await engine.detokenize(tokens) }
    public var acceptsStopTokens: Bool { engine.acceptsStopTokens }
    public func stopTokens() async throws -> Set<Int>? { try await engine.stopTokens() }
    public func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error> {
        engine.generate(request)
    }
    public func memory() async -> EngineMemory { await engine.memory() }
    public func trim(toFree bytes: Int) async -> Int { await engine.trim(toFree: bytes) }
    public func close() async { await engine.close() }

    static func routedStopTokens(configuration: ModelConfiguration, tokenizer: any MLXLMCommon.Tokenizer) -> Set<Int> {
        var tokens = configuration.eosTokenIds
        if let eos = tokenizer.eosTokenId { tokens.insert(eos) }
        if let unknown = tokenizer.unknownTokenId { tokens.insert(unknown) }
        for token in configuration.extraEOSTokens {
            if let id = tokenizer.convertTokenToId(token) { tokens.insert(id) }
        }
        return tokens
    }

    /// Refuses an engine that can't take the tokens a reply stops on, unless
    /// it stops on the same tokens the model's files do.
    static func checkRoutedStopTokens(
        of engine: any LoadedModel, against format: ModelContainer
    ) async throws {
        guard !engine.acceptsStopTokens else { return }
        let expected = routedStopTokens(configuration: await format.configuration, tokenizer: await format.tokenizer)
        let reported = try await engine.stopTokens()
        guard reported == expected else {
            throw ChatError.engine("The worker and checkpoint stop tokens differ.")
        }
    }

    /// Refuses an engine whose tokenizer differs from the model's own.
    /// The companion sends the engine token IDs and reads token IDs back, so both
    /// have to mean the same text by them, special tokens included.
    static func checkRoutedTokenizer(
        of engine: any LoadedModel, against format: ModelContainer
    ) async throws {
        let tokenizer = await format.tokenizer
        let configuration = await format.configuration
        let reasoning = configuration.reasoningConfig
        // The tool-call markers of the model's own format, as the MLX path reads them.
        let toolCall = (configuration.toolCallFormat ?? .json).createParser()
        // A short chat as the chat template lays it out holds the template's own
        // tokens. It has no system message: some templates refuse one.
        let chat = try await format.prepare(input: UserInput(chat: [
            .user("Hi"), .assistant("Hello"), .user("Thanks"),
        ])).text.tokens.flattened().asArray(Int.self)
        let chatText = tokenizer.decode(tokenIds: chat, skipSpecialTokens: false)
        guard try await engine.detokenize(chat) == chatText else {
            throw ChatError.engine("The worker and checkpoint tokenizers differ.")
        }
        let samples = [
            chatText,
            (reasoning?.startDelimiter ?? "<think>") + "Hmm." + (reasoning?.endDelimiter ?? "</think>"),
            (toolCall.startTag ?? "") + #"{"name":"weather","arguments":{"city":"Zürich"}}"# + (toolCall.endTag ?? ""),
            "Grüße aus Zürich, こんにちは東京, Привет",
            "👋🏽 🇳🇱 👩‍💻",
            "a\u{0}b",
        ]
        for sample in samples {
            let tokens = try await engine.tokenize(sample)
            let expected = tokenizer.encode(text: sample, addSpecialTokens: false)
            let text = try await engine.detokenize(tokens)
            // A tokenizer that normalizes its input doesn't give every sample back
            // as written; the engine has to decode it as the model's own does.
            guard tokens == expected, text == tokenizer.decode(tokenIds: expected, skipSpecialTokens: false) else {
                throw ChatError.engine("The worker and checkpoint tokenizers differ.")
            }
        }
    }
}

/// Stands in for a routed model's module in its chat format, whose weights
/// only the engine holds. Nothing on the token path runs a model, and this
/// one refuses to.
private final class WeightlessModel: Module, LanguageModel {
    func prepare(
        _ input: LMInput, cache: [any KVCache], state: LMOutput.State?, prefill: PrefillParameters
    ) throws -> PrepareResult {
        throw ChatError.incomplete
    }

    func newCache(parameters: GenerateParameters?) throws -> [any KVCache] {
        throw ChatError.incomplete
    }

    func callAsFunction(_ inputs: MLXArray, cache: [any KVCache]?) -> MLXArray {
        preconditionFailure("A routed model runs in its engine, never in the companion.")
    }
}

/// Hands an engine's reply to mlx-swift-lm's token loop, which reads it as it
/// reads an MLX model's. The loop runs on a thread of its own and waits in
/// `next()` for each token.
final class EngineTokenIterator: TokenIteratorProtocol, @unchecked Sendable {
    private let reply: EngineReply
    private let requestedMaxTokens: Int?
    private var receiver: Task<Void, Never>?
    /// Tokens handed to the loop. Only the loop's thread touches it.
    private(set) var tokenCount = 0

    init(model: any LoadedModel, request: EngineRequest) {
        reply = EngineReply()
        requestedMaxTokens = request.maxTokens
        let stops = request.stopTokens
        receiver = Task { [reply] in
            do {
                for try await event in model.generate(request) {
                    switch event {
                    case .tokens(let tokens): reply.append(tokens)
                    case .finished(let completion):
                        // The loop ends the reply on its stop token, as in the MLX token loop, and
                        // some formats tell a tool call from an answer by it. It isn't guessed,
                        // and it has to be one the request stops on.
                        if completion.reason == .stop {
                            guard let token = completion.stopToken, stops?.contains(token) ?? true else {
                                reply.end(failure: ChatError.incomplete)
                                return
                            }
                        }
                        reply.finish(completion)
                    }
                }
                // A reply that runs to its end reports its completion.
                reply.end(failure: Task.isCancelled || reply.completion != nil ? nil : ChatError.incomplete)
            } catch {
                reply.end(failure: Task.isCancelled ? nil : error)
            }
        }
    }

    deinit { receiver?.cancel() }

    /// An engine that stops at its context limit stops at a token limit too.
    var maxTokens: Int? { reply.completion?.reason == .length ? tokenCount : requestedMaxTokens }
    /// The loop times the first token, which includes the engine's prefill.
    var promptPrefillTime: TimeInterval { 0 }
    var failure: (any Error)? { reply.failure }
    /// How the engine finished the reply, once it has.
    var completion: EngineCompletion? { reply.completion }

    func next() -> Int? {
        guard let token = reply.next() else { return nil }
        tokenCount += 1
        return token
    }

    /// The loop is done with the reply: stop a request it ended early.
    func synchronizeGeneration() {
        receiver?.cancel()
    }
}

/// The engine's reply as it arrives, for the loop's thread to wait on.
private final class EngineReply: @unchecked Sendable {
    private let condition = NSCondition()
    private var tokens: [Int] = []
    private var handedOut = 0
    private var ended = false
    private var _completion: EngineCompletion?
    private var _failure: (any Error)?

    var completion: EngineCompletion? { condition.withLock { _completion } }
    var failure: (any Error)? { condition.withLock { _failure } }

    func append(_ received: [Int]) {
        condition.withLock { tokens += received }
        condition.broadcast()
    }

    func finish(_ completion: EngineCompletion) {
        condition.withLock {
            _completion = completion
            if let stopToken = completion.stopToken { tokens.append(stopToken) }
        }
        condition.broadcast()
    }

    func end(failure: (any Error)?) {
        condition.withLock {
            ended = true
            if _failure == nil { _failure = failure }
        }
        condition.broadcast()
    }

    /// The next token, or nil once the reply has ended or the loop's task is
    /// cancelled.
    func next() -> Int? {
        condition.lock()
        defer { condition.unlock() }
        while handedOut == tokens.count, !ended {
            if Task.isCancelled { return nil }
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        guard handedOut < tokens.count else { return nil }
        defer { handedOut += 1 }
        return tokens[handedOut]
    }
}


private func fallbackReasoningParser(
    model: ModelContainer, input: LMInput, enableReasoningTags: Bool
) async -> ReasoningTagParser? {
    let configuration = await model.configuration
    guard enableReasoningTags, configuration.reasoningConfig == nil,
        configuration.toolCallFormat != .gptOSS, configuration.toolCallFormat != .atem,
        configuration.toolCallFormat != .inkling
    else { return nil }
    let tokenizer = await model.tokenizer
    let closeTag = ReasoningTagParser.defaultTagPairs.first { pair in
        var fallback = configuration
        fallback.reasoningConfig = ReasoningConfig(
            startDelimiter: pair.open, endDelimiter: pair.close, promptStrategy: .alwaysOn)
        return MLXLMCommon.promptPrimesReasoning(
            input: input, modelConfiguration: fallback, tokenizer: tokenizer)
    }?.close
    return ReasoningTagParser(initialCloseTag: closeTag)
}

/// Token workers cannot constrain sampling to a tool grammar. For a forced
/// choice, validate the whole turn before handing any part of it to the host.
struct TokenChatTools {
    let specs: [ToolSpec]
    private let requiredNames: Set<String>?
    private let disabled: Bool
    private var pending: [ChatEvent] = []
    private(set) var called = false

    init(_ request: ChatRequest, dialect: ToolCallFormat?) throws {
        disabled = request.toolChoice == .none
        var tools = try disabled ? [] : request.tools.map { try $0.spec() }
        if dialect == .dsmlV41 { tools = tools.map(DeepseekV41Turn.qualified) }
        func name(_ spec: ToolSpec) -> String? {
            (spec["function"] as? ToolSpec)?["name"] as? String
        }
        switch request.toolChoice {
        case .none, .auto:
            requiredNames = nil
        case .required, .function:
            if case .function(let selected) = request.toolChoice {
                tools = tools.filter { name($0) == selected }
            }
            let names = tools.compactMap(name)
            guard !names.isEmpty, names.count == tools.count, !names.contains("") else {
                throw ChatError.engine("The required tool is unavailable.")
            }
            requiredNames = Set(names)
        }
        specs = tools
    }

    mutating func send(_ event: ChatEvent, to output: AsyncThrowingStream<ChatEvent, any Error>.Continuation) throws {
        if case .toolCall(let call) = event {
            guard !disabled, requiredNames?.contains(call.name) ?? true else {
                throw ChatError.engine("The model called a tool disallowed by tool_choice.")
            }
            called = true
        }
        if requiredNames != nil {
            guard case .finished = event else {
                pending.append(event)
                return
            }
            guard called else { throw ChatError.engine("The model did not call a required tool.") }
            for item in pending { output.yield(item) }
            pending.removeAll()
        }
        output.yield(event)
    }
}

extension TokenChatModel {
    private func prepare(_ request: ChatRequest) async throws -> sending (LMInput, TokenChatTools) {
        let dialect = await format.configuration.toolCallFormat
        var messages = try request.messages.map { try $0.message() }
        if dialect != .dsmlV41 {
            let system = messages.filter { $0.role == .system }
                .map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            messages.removeAll { $0.role == .system }
            if !system.isEmpty { messages.insert(.system(system), at: 0) }
        }
        let tools = try TokenChatTools(request, dialect: dialect)
        let context = Self.templateContext(
            enableReasoning: disableThinking ? false : request.reasoning,
            reasoningEffort: request.reasoningEffort, toolCallFormat: dialect)
        let prompt = try await format.prepare(input: UserInput(
            chat: messages, tools: tools.specs.isEmpty ? nil : tools.specs, additionalContext: context))
        return (prompt, tools)
    }

    public func countPromptTokens(_ request: ChatRequest) async throws -> Int {
        try await prepare(request).0.text.tokens.size
    }

    public func chat(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.run(request, into: continuation)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(_ request: ChatRequest, into output: AsyncThrowingStream<ChatEvent, any Error>.Continuation) async throws {
        let (prompt, prepared) = try await prepare(request)
        var tools = prepared
        let configuration = await format.configuration
        let tokenizer = await format.tokenizer
        var parser = await fallbackReasoningParser(model: format, input: prompt, enableReasoningTags: true)
        let primed = promptPrimesReasoning(input: prompt, modelConfiguration: configuration, tokenizer: tokenizer)
        let ids = prompt.text.tokens.flattened().asArray(Int.self)
        var limit = request.maxTokens
        if configuration.toolCallFormat == .atem,
           MuseGlimmerTurn.isOff(enabled: request.reasoning, effort: request.reasoningEffort), let maxTokens = limit {
            let (sum, overflow) = maxTokens.addingReportingOverflow(max(0, request.unavoidableReasoningTokens ?? 0))
            limit = overflow ? .max : sum
        }
        try Task.checkCancellation()
        let iterator = EngineTokenIterator(model: engine, request: EngineRequest(
            promptTokens: ids, maxTokens: limit, temperature: request.temperature, topP: request.topP,
            topK: request.topK, minP: request.minP, repetitionPenalty: request.repetitionPenalty,
            repetitionContextSize: request.repetitionContextSize ?? 20, presencePenalty: request.presencePenalty,
            presenceContextSize: request.presenceContextSize ?? 20, frequencyPenalty: request.frequencyPenalty,
            frequencyContextSize: request.frequencyContextSize ?? 20, seed: request.seed,
            stopTokens: Self.routedStopTokens(configuration: configuration, tokenizer: tokenizer)))
        let (events, task) = generateTask(
            promptTokenCount: ids.count, modelConfiguration: configuration, tokenizer: tokenizer,
            iterator: iterator, tools: tools.specs, reasoningPrimedInside: primed)
        defer { task.cancel() }
        func send(_ event: ChatEvent) throws { try tools.send(event, to: output) }
        func emit(_ segments: [ReasoningTagParser.Segment]) throws {
            for segment in segments {
                switch segment {
                case .text(let text): try send(.text(text))
                case .reasoning(let thought): try send(.reasoning(thought))
                }
            }
        }
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .chunk(let text):
                if !tools.called { try emit(parser?.process(text) ?? [.text(text)]) }
            case .reasoning(let thought):
                if !tools.called { try send(.reasoning(thought)) }
            case .toolCall(let tool):
                if !tools.called { try emit(parser?.finish() ?? []) }
                let json = try JSONEncoder().encode(tool.function.arguments)
                try send(.toolCall(.init(id: tool.id ?? UUID().uuidString, name: tool.function.name,
                                         arguments: String(decoding: json, as: UTF8.self))))
            case .rejectedToolCall(let rejection):
                try send(.rejectedToolCall(text: rejection.rawTextPreview, toolName: rejection.toolName,
                                           detail: rejection.detail ?? rejection.reason.rawValue))
            case .steering: break
            case .info(let info):
                if info.stopReason == .failed { throw info.failure ?? ChatError.incomplete }
                if let failure = iterator.failure { throw failure }
                if !tools.called { try emit(parser?.finish() ?? []) }
                let end = iterator.completion
                let cached = end?.cachedPromptTokenCount ?? 0
                let reason: ChatCompletion.Reason = info.stopReason == .length ? .length : (tools.called ? .toolCalls : .stop)
                try send(.finished(.init(
                    reason: reason, promptTokenCount: end.map { $0.promptTokenCount + cached } ?? ids.count,
                    cachedPromptTokenCount: cached, generatedTokenCount: info.generationTokenCount,
                    reasoningTokenCount: info.reasoningTokenCount, promptTime: end?.promptTime ?? info.promptTime,
                    generationTime: end?.generationTime ?? info.generateTime)))
                return
            }
        }
        try Task.checkCancellation()
        throw ChatError.incomplete
    }
}

private extension ChatMessage {
    func message() throws -> Chat.Message {
        switch role {
        case .system: return .system(content)
        case .user: return .user(content)
        case .tool: return .tool(content, id: toolCallID, name: toolName)
        case .assistant:
            let calls = try toolCalls.map { call in
                let arguments = try JSONDecoder().decode([String: JSONValue].self, from: Data(call.arguments.utf8))
                return ToolCall(function: .init(name: call.name, arguments: arguments), id: call.id)
            }
            var message = Chat.Message.assistant(content, toolCalls: calls.isEmpty ? nil : calls)
            message.reasoning = reasoning
            return message
        }
    }
}

private extension ChatTool {
    func spec() throws -> ToolSpec {
        func object(_ json: String) throws -> ToolSpec {
            let fields = try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
            return fields.mapValues(\.field)
        }
        if let schema { return try object(schema) }
        var function: ToolSpec = ["name": name]
        function["description"] = description
        if let parameters { function["parameters"] = try object(parameters) }
        return ["type": "function", "function": function]
    }
}

private extension JSONValue {
    var field: any Sendable {
        switch self {
        case .null: (any Sendable)?.none
        case .int(let v): v
        case .double(let v): v
        case .bool(let v): v
        case .string(let v): v
        case .array(let v): v.map(\.field)
        case .object(let v): v.mapValues(\.field)
        }
    }
}
