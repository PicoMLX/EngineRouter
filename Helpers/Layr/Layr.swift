import EngineRouter
import Foundation
import MLX
import MLXLMCommon
import MLXRunners
import Tokenizers

private let kvCapacity = 2 << 30
private let context = 32_768

struct NativeEngine: InferenceEngine {
    let name = "layr"
    let buildInfo: EngineBuildInfo? = .init(revision: revision, dirty: true)
    let modelSupport: EngineModelSupport? = .init(
        architectures: Set(Qwen4Runner.modelTypes), weightFormats: ["affine"])
    let samplingSettings: Set<SamplingSetting> = [.topK, .minP, .seed, .repetitionPenalty]

    func loadBytes(_ model: EngineModel) async throws -> Int {
        let url = model.directory
        guard url.isFileURL, url.hasTokenizer else {
            throw WorkerError("Layr needs local weights and Hugging Face tokenizer files")
        }
        let data = try Data(contentsOf: url.appending(path: "config.json"))
        guard let config = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = config["model_type"] as? String, Qwen4Runner.modelTypes.contains(type)
        else { throw WorkerError("Layr needs a Qwen4 MoE checkpoint") }
        let text = config["text_config"] as? [String: Any] ?? config
        let quantization = config["quantization"] as? [String: Any]
        guard text["hidden_size"] as? Int == 2048, text["num_hidden_layers"] as? Int == 40,
            text["vocab_size"] as? Int == Qwen4Runner.vocabSize, text["num_experts"] as? Int == 256,
            let quantization, (quantization["mode"] as? String ?? "affine") == "affine"
        else { throw WorkerError("Layr needs an affine Qwen4-35B-A3B checkpoint") }
        return try url.weightBytes() + kvCapacity
    }

    func open(_ model: EngineModel) async throws -> any LoadedModel {
        _ = try await loadBytes(model)
        let tokenizer = try await AutoTokenizer.from(modelFolder: model.directory, strict: false)
        let runner = try await Qwen4Runner.load(model.directory, options: RunnerLoadOptions(
            kvBytesCapacity: kvCapacity, maxSequenceLength: context))
        let mtp = runner.loadedDecoders.contains(.mtp)
        let engine = try runner.makeEngine(EngineBuild(
            kvBackend: .paged, kvBytesCapacity: kvCapacity,
            schedulerConfig: .init(maxConcurrentRequests: 1, prefillChunkSize: Qwen4Runner.defaultPrefillChunkSize),
            decoder: mtp ? .mtp : .serial,
            mtpConfig: .init(enabled: mtp, maxDraftTokens: Qwen4Runner.maximumDrafterTokens),
            pagedPool: .init(nominalMaxSequenceLength: context)))
        return LayrModel(tokenizer: tokenizer, engine: engine, eos: runner.eosTokenIDs)
    }
}

private struct LayrModel: TokenModel {
    let tokenizer: any Tokenizers.Tokenizer
    let engine: any CBv2Engine
    let eos: Set<Int>
    let acceptsStopTokens = true

    func generate(_ request: EngineRequest) -> Events {
        Events { stream in
            let id = CBv2RequestID(UInt64.random(in: 1 ... .max))
            do {
                let limit = try request.checkedLimit(context: context, vocabulary: Qwen4Runner.vocabSize)
                let stops = request.stopTokens ?? eos
                let penalty = request.repetitionPenalty ?? 1
                guard penalty.isFinite, penalty > 0, (0...context).contains(request.repetitionContextSize),
                    stops.allSatisfy((0..<Qwen4Runner.vocabSize).contains)
                else { throw WorkerError("Invalid repetition penalty, window or stop token") }
                let params = CBv2SamplingParams(
                    temperature: request.temperature ?? 1, topP: request.topP ?? 1,
                    topK: request.topK ?? 0, minP: request.minP ?? 0,
                    repetitionPenalty: penalty, repetitionContextSize: request.repetitionContextSize,
                    seed: request.seed)
                let events = try engine.submit(CBv2Request(
                    id: id, promptTokens: request.promptTokens, sampling: params, maxTokens: limit,
                    stopTokens: stops, prefixCacheEnabled: false))
                let task = Task {
                    var reply = Reply(stream: stream, stops: stops)
                    for await event in events {
                        switch event {
                        case .delta(_, let tokens, _): reply.send(tokens)
                        case .finished(let reason, _):
                            switch reason {
                            case .length, .stop:
                                reply.finish(stopped: reason == .stop, prompt: request.promptTokens.count)
                            case .cancelled: stream.finish(throwing: CancellationError())
                            case .error(let message), .terminal(_, let message):
                                stream.finish(throwing: WorkerError(message))
                            }
                            return
                        }
                    }
                    stream.finish(throwing: WorkerError("Layr ended without a completion"))
                }
                stream.onTermination = { state in
                    if case .cancelled = state {
                        engine.cancel(id)
                        task.cancel()
                    }
                }
            } catch { stream.finish(throwing: error) }
        }
    }

    func memory() async -> EngineMemory {
        .init(active: Memory.activeMemory, cache: Memory.cacheMemory, peak: Memory.peakMemory)
    }

    func trim(toFree bytes: Int) async -> Int {
        let before = Memory.cacheMemory
        if bytes > 0 { Memory.clearCache() }
        return max(0, before - Memory.cacheMemory)
    }

    func close() async { await engine.shutdown() }
}
