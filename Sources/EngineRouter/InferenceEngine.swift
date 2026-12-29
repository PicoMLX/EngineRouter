import Foundation

/// A model on disk, as the router and its engines name it.
public struct EngineModel: Codable, Sendable, Hashable {
    /// The name requests use for this model. Unique within a router.
    public var id: String
    /// The directory holding the model's files, in whatever format its engine reads.
    public var directory: URL

    private enum CodingKeys: CodingKey { case id, directory }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        directory = try fields.decodeIfPresent(URL.self, forKey: .directory) ?? LibraryModel.location
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        if directory != LibraryModel.location { try fields.encode(directory, forKey: .directory) }
    }

    public init(id: String, directory: URL) {
        self.id = id
        self.directory = directory
    }
}

/// One inference runtime: MLX, Local Code, mlx-serve.
///
/// An engine keeps its own batching, scheduling and KV caches. The router only
/// decides which engine serves a model and whether the model fits in memory.
///
/// Loading weights and running forward passes block. An engine does that work
/// off its caller's executor, so an `await` on it never stalls the router.
public protocol InferenceEngine: Sendable {
    /// A short stable name, such as `"mlx"`, for logs and status.
    var name: String { get }

    /// Source identity for this engine build, if available without opening a model.
    var buildInfo: EngineBuildInfo? { get }

    /// The architectures and weight formats this engine runs, if it can say
    /// without opening a model. `nil` when it can't, as for an engine whose
    /// models aren't in the Hugging Face layout.
    var modelSupport: EngineModelSupport? { get }

    /// The sampling settings beyond temperature and top-p that this engine
    /// honours. It ignores a request's other settings, so a caller that
    /// can't do without one refuses the request before it opens the model.
    /// The default is none.
    var samplingSettings: Set<SamplingSetting> { get }

    /// Whether this engine sizes itself to the machine's free memory. A model of
    /// an exclusive engine opens only when no other model is open, and no other
    /// model opens beside it.
    var isExclusive: Bool { get }

    /// Whether this engine can run the model in `model.directory`. Reads
    /// metadata only; loads nothing.
    func canServe(_ model: EngineModel) async -> Bool

    /// Whether this engine keeps an open model within the memory limit it
    /// opens with: weights, caches and buffers together. The router hands a
    /// limit only to an engine that does.
    var acceptsMemoryLimit: Bool { get }

    /// The bytes `model` holds once open, before any request. The router
    /// charges this against its budget before anything is loaded, unless the
    /// model opens with a memory limit, which it charges instead.
    func loadBytes(_ model: EngineModel) async throws -> Int

    /// The smallest memory limit `model` opens with: its weights and the room
    /// the engine needs to load them. The router refuses a smaller limit
    /// before anything loads. Asked only of an engine that
    /// `acceptsMemoryLimit`; the default is `loadBytes`.
    func minimumMemoryLimit(_ model: EngineModel) async throws -> Int

    func open(_ model: EngineModel) async throws -> any LoadedModel

    /// Opens `model` held to `memoryLimit` bytes, or as `open(_:)` does when
    /// the limit is `nil`. Only an engine that `acceptsMemoryLimit` is handed
    /// a limit.
    func open(_ model: EngineModel, memoryLimit: Int?) async throws -> any LoadedModel
}

public extension InferenceEngine {
    var buildInfo: EngineBuildInfo? { nil }

    var modelSupport: EngineModelSupport? { nil }

    var samplingSettings: Set<SamplingSetting> { [] }

    var acceptsMemoryLimit: Bool { false }

    func minimumMemoryLimit(_ model: EngineModel) async throws -> Int {
        try await loadBytes(model)
    }

    /// An engine that takes no limit opens the model as it always does.
    func open(_ model: EngineModel, memoryLimit: Int?) async throws -> any LoadedModel {
        try await open(model)
    }
}

/// A model an engine has loaded and can generate with.
public protocol LoadedModel: Sendable {
    /// Token IDs for `text`. Special tokens written out in `text` become their
    /// IDs; nothing is added at either end.
    func tokenize(_ text: String) async throws -> [Int]

    func detokenize(_ tokens: [Int]) async throws -> String

    /// Runs one request. A request that runs to its end yields `.finished`
    /// last. Ending the stream early, by cancelling the consuming task or
    /// dropping the stream, cancels the request.
    func generate(_ request: EngineRequest) -> AsyncThrowingStream<EngineEvent, any Error>

    /// Whether a reply stops on its request's `stopTokens`, and on no other
    /// token. The default is `false`.
    var acceptsStopTokens: Bool { get }

    /// The tokens every reply stops on, for a model that doesn't accept a
    /// request's `stopTokens`, or `nil` when the engine can't say. The
    /// default is `nil`.
    func stopTokens() async throws -> Set<Int>?

    func memory() async -> EngineMemory

    /// Drops caches to free about `bytes`. Returns the bytes freed.
    func trim(toFree bytes: Int) async -> Int

    /// Cancels every running request and releases the model. Afterwards
    /// `generate` finishes by throwing.
    func close() async
}

public extension LoadedModel {
    var acceptsStopTokens: Bool { false }

    func stopTokens() async throws -> Set<Int>? { nil }
}

/// A sampling setting beyond temperature and top-p, which an engine honours
/// only when its `samplingSettings` list it.
public enum SamplingSetting: String, Codable, Sendable, CaseIterable {
    case topK, minP, repetitionPenalty, presencePenalty, frequencyPenalty, seed
}

public struct EngineRequest: Codable, Sendable, Equatable {
    public var promptTokens: [Int]
    /// The most tokens to generate; `nil` leaves the limit to the engine.
    public var maxTokens: Int?
    /// `0` is greedy; `nil` is the engine's default.
    public var temperature: Float?
    /// `nil` is the engine's default.
    public var topP: Float?
    /// Samples from the `topK` likeliest tokens; `nil` or `0` doesn't limit them.
    public var topK: Int?
    /// Leaves out tokens less likely than `minP` times the likeliest; `nil` or `0` leaves none out.
    public var minP: Float?
    /// Divides the likelihood of the tokens among the latest `repetitionContextSize` of the prompt and the reply;
    /// `nil` or `1` leaves it.
    public var repetitionPenalty: Float?
    /// How many of the latest tokens the repetition penalty reads, as mlx-lm's `repetition_context_size`.
    public var repetitionContextSize: Int
    /// Subtracted once from each token among the latest `presenceContextSize`; `nil` or `0` subtracts nothing.
    public var presencePenalty: Float?
    /// How many of the latest tokens the presence penalty reads.
    public var presenceContextSize: Int
    /// Subtracted from a token once for each time it is among the latest `frequencyContextSize`; `nil` or `0`
    /// subtracts nothing.
    public var frequencyPenalty: Float?
    /// How many of the latest tokens the frequency penalty reads.
    public var frequencyContextSize: Int
    /// A sample with the same seed and request repeats; `nil` samples afresh.
    public var seed: UInt64?
    /// The tokens the reply stops on, and no others: the one that stops it
    /// is the completion's `stopToken`. An empty set runs the reply to
    /// `maxTokens`. `nil` leaves them to the engine, which stops on the
    /// model's own end-of-sequence tokens. A model that doesn't
    /// `acceptsStopTokens` stops on its own `stopTokens()` whatever this says.
    public var stopTokens: Set<Int>?

    public init(
        promptTokens: [Int], maxTokens: Int? = nil, temperature: Float? = nil, topP: Float? = nil, topK: Int? = nil,
        minP: Float? = nil, repetitionPenalty: Float? = nil, repetitionContextSize: Int = 20,
        presencePenalty: Float? = nil, presenceContextSize: Int = 20, frequencyPenalty: Float? = nil,
        frequencyContextSize: Int = 20, seed: UInt64? = nil, stopTokens: Set<Int>? = nil
    ) {
        self.promptTokens = promptTokens
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.repetitionPenalty = repetitionPenalty
        self.repetitionContextSize = repetitionContextSize
        self.presencePenalty = presencePenalty
        self.presenceContextSize = presenceContextSize
        self.frequencyPenalty = frequencyPenalty
        self.frequencyContextSize = frequencyContextSize
        self.seed = seed
        self.stopTokens = stopTokens
    }
}

public enum EngineEvent: Codable, Sendable, Equatable {
    /// Generated tokens, in order. The token that stopped generation is not among them.
    case tokens([Int])
    case finished(EngineCompletion)
}

public struct EngineCompletion: Codable, Sendable, Equatable {
    public enum Reason: Codable, Sendable, Equatable {
        /// The model produced a stop token.
        case stop
        /// The request's or the context's token limit was reached.
        case length
    }

    public var reason: Reason
    /// Prompt tokens the engine evaluated for this request.
    public var promptTokenCount: Int
    /// Prompt tokens the engine reused from a cache instead of evaluating.
    public var cachedPromptTokenCount: Int
    public var generatedTokenCount: Int
    /// Seconds from submission to the first generated token.
    public var promptTime: TimeInterval
    /// Seconds from the first generated token to the last.
    public var generationTime: TimeInterval
    /// The token that stopped the reply, when `reason` is `.stop` and the
    /// engine knows which it was. It is not among the generated tokens. Some
    /// chat formats end a reply with different tokens for different outcomes,
    /// a finished answer or a tool call for example, so the app may need it.
    public var stopToken: Int?

    public init(
        reason: Reason, promptTokenCount: Int, cachedPromptTokenCount: Int = 0, generatedTokenCount: Int,
        promptTime: TimeInterval, generationTime: TimeInterval, stopToken: Int? = nil
    ) {
        self.reason = reason
        self.promptTokenCount = promptTokenCount
        self.cachedPromptTokenCount = cachedPromptTokenCount
        self.generatedTokenCount = generatedTokenCount
        self.promptTime = promptTime
        self.generationTime = generationTime
        self.stopToken = stopToken
    }
}

/// Device memory one loaded model holds, in bytes.
public struct EngineMemory: Codable, Sendable, Equatable {
    /// Weights and live request state.
    public var active: Int
    /// Buffers kept for reuse, which `trim(toFree:)` can drop.
    public var cache: Int
    /// The highest `active` since the model opened.
    public var peak: Int

    public init(active: Int, cache: Int, peak: Int) {
        self.active = active
        self.cache = cache
        self.peak = peak
    }
}
