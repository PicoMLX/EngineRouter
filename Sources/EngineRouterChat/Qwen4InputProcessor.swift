import Foundation
import MLXLMCommon

/// Qwen4 shares its XML tool format with other models, but its chat template
/// rejects reasoning efforts outside low, high, xhigh and off. Adapt the
/// loaded processor so counting, generation and tool follow-ups agree.
struct Qwen4InputProcessor: UserInputProcessor {
    let base: any UserInputProcessor

    func prepare(input: UserInput) async throws -> LMInput {
        var input = input
        if var context = input.additionalContext {
            Self.normalize(&context)
            input.additionalContext = context
        }
        return try await base.prepare(input: input)
    }

    static func normalize(_ context: inout [String: any Sendable]) {
        let effort = (context["reasoning_effort"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if context["enable_thinking"] as? Bool == false || effort == "none" || effort == "off" {
            context["enable_thinking"] = false
            context["reasoning_effort"] = nil
            return
        }

        switch effort {
        case "low", "minimal": context["reasoning_effort"] = "low"
        case "high": context["reasoning_effort"] = "high"
        case "xhigh", "max": context["reasoning_effort"] = "xhigh"
        default:
            // The WebUI sends "medium" by default. Let Qwen4 use its own
            // default (high) for that and for unsupported numeric budgets.
            context["reasoning_effort"] = nil
        }
    }
}
