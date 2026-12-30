import EngineRouter
@testable import EngineRouterChat
import Testing

struct TokenChatToolsTests {
    private let tools = [ChatTool(name: "weather"), ChatTool(name: "clock")]
    private let finished = ChatEvent.finished(.init(
        reason: .stop, promptTokenCount: 1, generatedTokenCount: 1, promptTime: 0, generationTime: 0))

    private func call(_ name: String) -> ChatEvent {
        .toolCall(.init(id: "1", name: name, arguments: "{}"))
    }

    private func prepare(_ choice: ChatToolChoice) throws -> TokenChatTools {
        try TokenChatTools(ChatRequest(messages: [], tools: tools, toolChoice: choice), dialect: nil)
    }

    @Test func validatesChoicesBeforeRendering() throws {
        #expect(try prepare(.none).specs.isEmpty)
        #expect(try prepare(.auto).specs.count == 2)
        #expect(try prepare(.required).specs.count == 2)
        let chosen = try prepare(.function("clock"))
        #expect(chosen.specs.count == 1)
        let function = chosen.specs.first?["function"] as? [String: any Sendable]
        #expect(function?["name"] as? String == "clock")
        #expect(throws: ChatError.self) { try prepare(.function("unknown")) }
        #expect(throws: ChatError.self) {
            try TokenChatTools(ChatRequest(messages: [], toolChoice: .required), dialect: nil)
        }
    }

    @Test(arguments: [ChatToolChoice.required, .function("clock")])
    func plainTextCannotSatisfyForcedChoice(_ choice: ChatToolChoice) async throws {
        var policy = try prepare(choice)
        let (events, output) = AsyncThrowingStream<ChatEvent, any Error>.makeStream()
        try policy.send(.text("It is noon"), to: output)
        #expect(throws: ChatError.self) { try policy.send(finished, to: output) }
        output.finish()
        for try await _ in events { Issue.record("A plain-text answer escaped validation") }
    }

    @Test func wrongCallCannotReachHostEvenAfterAnAllowedCall() async throws {
        var policy = try prepare(.function("clock"))
        let (events, output) = AsyncThrowingStream<ChatEvent, any Error>.makeStream()
        try policy.send(call("clock"), to: output)
        #expect(throws: ChatError.self) { try policy.send(call("weather"), to: output) }
        output.finish()
        for try await _ in events { Issue.record("A call escaped validation") }
    }

    @Test func selectionUsesQualifiedNamesFromTheRenderedSchema() throws {
        var clock = ChatTool(name: "clock")
        clock.schema = #"{"namespace":"time","function":{"name":"clock"},"type":"function"}"#
        let request = ChatRequest(messages: [], tools: [clock], toolChoice: .function("time::clock"))
        var policy = try TokenChatTools(request, dialect: .dsmlV41)
        let (_, output) = AsyncThrowingStream<ChatEvent, any Error>.makeStream()
        defer { output.finish() }
        #expect(throws: ChatError.self) { try policy.send(call("clock"), to: output) }
        try policy.send(call("time::clock"), to: output)
        #expect(policy.called)
    }

    @Test func automaticSelectionForwardsTextBeforeCompletion() async throws {
        var policy = try prepare(.auto)
        let (events, output) = AsyncThrowingStream<ChatEvent, any Error>.makeStream()
        try policy.send(.text("now"), to: output)
        output.finish()
        var iterator = events.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first == .text("now"))
    }

    @Test func rejectsUnlistedAndDisabledCalls() throws {
        let (_, output) = AsyncThrowingStream<ChatEvent, any Error>.makeStream()
        defer { output.finish() }
        var required = try prepare(.required)
        var disabled = try prepare(.none)
        #expect(throws: ChatError.self) { try required.send(call("unknown"), to: output) }
        #expect(throws: ChatError.self) { try disabled.send(call("clock"), to: output) }
    }

    @Test(arguments: [ChatToolChoice.required, .function("clock"), .auto])
    func validCallPreservesOrder(_ choice: ChatToolChoice) async throws {
        var policy = try prepare(choice)
        let (events, output) = AsyncThrowingStream<ChatEvent, any Error>.makeStream()
        let expected = [ChatEvent.reasoning("checking"), call("clock"), finished]
        for event in expected { try policy.send(event, to: output) }
        output.finish()
        var received = [ChatEvent]()
        for try await event in events { received.append(event) }
        #expect(received == expected)
    }
}
