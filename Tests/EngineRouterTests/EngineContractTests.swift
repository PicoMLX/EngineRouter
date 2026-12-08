import EngineRouter
import Foundation
import Testing

struct EngineContractTests {
    private let model = EngineModel(id: "a-one", directory: URL(fileURLWithPath: "/models/a-one"))

    @Test
    func aConformingEngineHasNoViolations() async {
        #expect(await engineContractViolations(of: StubEngine(name: "a"), model: model, prompt: "hi") == [])
    }

    @Test
    func anEngineThatIgnoresTheTokenLimitIsCaught() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", ignoresMaxTokens: true), model: model, prompt: "hi")

        #expect(violations == ["3 tokens exceed maxTokens 2."])
    }

    @Test
    func anEngineThatServesAClosedModelIsCaught() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", servesAfterClose: true), model: model, prompt: "hi")

        #expect(violations == ["generate on a closed model does not throw."])
    }

    @Test
    func anEngineThatNamesAStopTokenForAReplyThatHitItsLimitIsCaught() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", namesAStopTokenAtTheLimit: true), model: model, prompt: "hi")

        #expect(violations == ["The completion names a stop token but its reason is not .stop."])
    }

    @Test
    func anEngineThatTakesStopTokensConforms() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", acceptsStopTokens: true), model: model, prompt: "hi")

        #expect(violations.isEmpty)
    }

    @Test
    func anEngineThatSaysItTakesStopTokensButIgnoresThemIsCaught() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", acceptsStopTokens: true, ignoresStopTokens: true), model: model, prompt: "hi")

        #expect(violations == [
            "A request that stops on its first token, 1, does not stop on it.",
            "A request with no stop tokens ends before its maxTokens, 5.",
            "A request with no stop tokens does not get 0, which ended the reply, as a token.",
        ])
    }

    @Test
    func anEngineThatReportsTheStopTokensItStopsOnConforms() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", reportedStopTokens: [0, 7]), model: model, prompt: "hi")

        #expect(violations.isEmpty)
    }

    @Test
    func anEngineThatStopsOnATokenItDoesntReportIsCaught() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", reportedStopTokens: [7]), model: model, prompt: "hi")

        #expect(violations == ["The reply stopped on 0, which stopTokens() leaves out."])
    }

    @Test
    func anEngineWhoseSamplingSettingsReachItsSamplerConforms() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", samplingSettings: [.topK, .seed]), model: model, prompt: "hi")

        #expect(violations.isEmpty)
    }

    @Test
    func anEngineThatListsSamplingSettingsItIgnoresIsCaught() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", samplingSettings: [.topK, .seed], samplesAtRandom: true), model: model,
            prompt: "hi")

        #expect(violations == [
            "A temperature-1 request with topK 1 differs from a greedy one.",
            "A temperature-1 request with a seed draws differently beside a sampling request than beside a greedy one.",
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    func anEngineWhoseSeededRequestsShareOneRandomStateIsCaught() async {
        let violations = await engineContractViolations(
            of: StubEngine(name: "a", samplingSettings: [.seed], sharesOneRandomState: true), model: model,
            prompt: "hi")

        #expect(violations == [
            "A temperature-1 request with a seed draws differently beside a sampling request than beside a greedy one.",
        ])
    }

    @Test
    func anEngineThatCannotServeTheModelIsCaught() async {
        let violations = await engineContractViolations(of: StubEngine(name: "b"), model: model, prompt: "hi")

        #expect(violations.first == "canServe refuses the model.")
    }

    @Test
    func aModelIsClosedWhenACheckThrows() async {
        let engine = StubEngine(name: "a", failsToTokenize: true)

        let violations = await engineContractViolations(of: engine, model: model, prompt: "hi")

        #expect(violations == ["Threw cannotTokenize."])
        #expect(engine.log.closed == ["a-one"])
    }

    @Test
    func theSameEngineAndModelCanBeCheckedTwice() async {
        let engine = StubEngine(name: "a")

        #expect(await engineContractViolations(of: engine, model: model, prompt: "hi") == [])
        #expect(await engineContractViolations(of: engine, model: model, prompt: "hi") == [])
    }
}
