import EngineRouter
import Foundation

@main
enum CodecTest {
    static func main() async throws {
        let request = EngineRequest(promptTokens: [22, 12, 3], maxTokens: 8, temperature: 0.6,
                                    topP: 0.9, topK: 20, minP: 0.1, seed: 42)
        if CommandLine.arguments.last == "write" {
            let limit = try request.checkedLimit(context: 4096, vocabulary: 500)
            try FileHandle.standardOutput.write(contentsOf: Frame.request(request, id: 41, limit: limit).bytes)
            try FileHandle.standardOutput.write(contentsOf: Frame.cancel(41).bytes)
            return
        }
        precondition((try? request.checkedLimit(context: 3, vocabulary: 500)) == nil)
        precondition((try? request.checkedLimit(context: 40, vocabulary: 22)) == nil)
        let ready = try Ready.read(.standardInput)
        precondition(ready.context == 4096 && ready.vocabulary == 500 && ready.stops == [200, 201])
        let (stream, continuation) = Events.makeStream()
        try ready.receive(.standardInput, id: 41, prompt: 3, stream: continuation)
        var events: [EngineEvent] = []
        for try await event in stream { events.append(event) }
        precondition(events.count == 3 && events[0] == .tokens([30]) && events[1] == .tokens([12]))
        guard case .finished(let result) = events.last else { fatalError("Missing completion") }
        precondition(result.reason == .stop && result.stopToken == 200)
        precondition(result.cachedPromptTokenCount == 2 && result.promptTokenCount == 1)
        precondition(result.generatedTokenCount == 2)
        let (failure, errors) = Events.makeStream()
        try ready.receive(.standardInput, id: 42, prompt: 3, stream: errors)
        do {
            for try await _ in failure { fatalError("Rejected request generated output") }
            fatalError("Missing error")
        } catch let error as WorkerError {
            precondition(error.errorDescription == "invalid prompt")
        }
    }
}
