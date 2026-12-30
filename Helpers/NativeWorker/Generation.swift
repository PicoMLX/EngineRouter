import EngineRouter
import Foundation

struct WorkerError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

extension EngineRequest {
    func checkedLimit(context: Int, vocabulary: Int) throws -> Int {
        guard !promptTokens.isEmpty, promptTokens.count < context,
            promptTokens.allSatisfy((0..<vocabulary).contains),
            (maxTokens ?? 1) > 0, (0...vocabulary).contains(topK ?? 0),
            (0...1).contains(topP ?? 1), (0...1).contains(minP ?? 0),
            (temperature ?? 0).isFinite, (temperature ?? 0) >= 0
        else { throw WorkerError("Invalid sampling parameters, prompt token or context length") }
        return min(maxTokens ?? context, context - promptTokens.count)
    }
}

typealias Events = AsyncThrowingStream<EngineEvent, any Error>

/// Both native engines include the stop ID in their output. Keep it out of
/// visible tokens and count only those we actually forwarded.
struct Reply {
    let stream: Events.Continuation
    let stops: Set<Int>
    let start = ProcessInfo.processInfo.systemUptime
    var first: TimeInterval?
    var stop: Int?
    var count = 0

    mutating func send(_ batch: [Int]) {
        guard stop == nil, !batch.isEmpty else { return }
        if first == nil { first = ProcessInfo.processInfo.systemUptime }
        let visible = batch.prefix { !stops.contains($0) }
        if visible.count < batch.count { stop = batch[visible.count] }
        if !visible.isEmpty {
            count += visible.count
            stream.yield(.tokens(Array(visible)))
        }
    }

    func finish(stopped: Bool, prompt: Int, cached: Int = 0) {
        let now = ProcessInfo.processInfo.systemUptime
        stream.yield(.finished(EngineCompletion(
            reason: stopped || stop != nil ? .stop : .length,
            promptTokenCount: prompt - cached, cachedPromptTokenCount: cached,
            generatedTokenCount: count, promptTime: (first ?? now) - start,
            generationTime: now - (first ?? now), stopToken: stop)))
        stream.finish()
    }
}
