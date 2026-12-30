import Foundation
import MLXLMCommon

extension TokenChatModel {
    /// The chat template's reasoning variables: `enable_thinking`, and `reasoning_effort`.
    ///
    /// Inkling 2's template ignores `enable_thinking`; reasoning off is its effort `"none"`.
    static func templateContext(
        enableReasoning: Bool?, reasoningEffort: String?, toolCallFormat: ToolCallFormat?
    ) -> [String: any Sendable]? {
        if toolCallFormat == .dsmlV41 {
            return DeepseekV41Turn.context(enabled: enableReasoning, effort: reasoningEffort)
        }
        if toolCallFormat == .atem {
            return MuseGlimmerTurn.context(enabled: enableReasoning, effort: reasoningEffort)
        }
        if toolCallFormat == .hyV4 {
            return HyV4FlashTurn.context(enabled: enableReasoning, effort: reasoningEffort)
        }
        var context = [String: any Sendable]()
        if let enableReasoning {
            context["enable_thinking"] = enableReasoning
        }
        let effort =
            reasoningEffort
            ?? (enableReasoning == false && toolCallFormat == .inkling ? "none" : nil)
        if let effort {
            context["reasoning_effort"] = effort
        }
        return context.isEmpty ? nil : context
    }
}

enum DeepseekV41Turn {
    /// Map the app's string effort to the model's named or integer budget.
    /// An explicit off switch wins over any effort left by a client.
    static func context(enabled: Bool?, effort: String?) -> [String: any Sendable]? {
        let level = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if enabled == false || level == "off" || level == "none" {
            return ["enable_thinking": false]
        }

        var context: [String: any Sendable] = [:]
        if enabled == true || level == "on" { context["enable_thinking"] = true }
        switch level {
        case nil, "", "on": break
        case "minimal": context["reasoning_effort"] = 1
        // Halfway between V4.1 low (50) and high (75), rounded up.
        case "medium": context["reasoning_effort"] = 63
        case "xhigh": context["reasoning_effort"] = "max"
        case .some(let value):
            // The native processor validates the 1...100 range and named efforts.
            if let budget = Int(value) { context["reasoning_effort"] = budget }
            else { context["reasoning_effort"] = value }
        }
        return context.isEmpty ? nil : context
    }

    /// DSML dispatches "namespace::name". Use that identity for selection,
    /// host access and caller-owned tools, retaining the namespace description
    /// for the native renderer. It validates conflicting and malformed names.
    static func qualified(_ tool: ToolSpec) -> ToolSpec {
        guard var function = tool["function"] as? MLXLMCommon.Message,
              let name = function["name"] as? String, !name.contains("::"),
              let namespace = tool["namespace"] ?? function["namespace"],
              let prefix = (namespace as? MLXLMCommon.Message)?["name"] as? String ?? namespace as? String
        else { return tool }
        var tool = tool
        function["name"] = prefix + "::" + name
        tool["function"] = function
        return tool
    }
}

enum MuseGlimmerTurn {
    /// Whether the caller asked for no reasoning. An explicit off switch wins over any effort.
    static func isOff(enabled: Bool?, effort: String?) -> Bool {
        enabled == false || ["none", "off"].contains(normalized(effort))
    }

    /// Off becomes low, the least this model can do.
    static func context(enabled: Bool?, effort: String?) -> [String: any Sendable]? {
        if isOff(enabled: enabled, effort: effort) { return ["reasoning_effort": "low"] }
        switch normalized(effort) {
        case "minimal", "low": return ["reasoning_effort": "low"]
        case "medium": return ["reasoning_effort": "medium"]
        case "high": return ["reasoning_effort": "high"]
        case "xhigh", "max": return ["reasoning_effort": "xhigh"]
        // The template picks its own default for no effort and for numeric budgets.
        default: return nil
        }
    }

    private static func normalized(_ effort: String?) -> String {
        effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }
}

private enum HyV4FlashTurn {
    /// An explicit off switch wins over any effort. Every other effort becomes the template's
    /// default, `high`, because the model has no level in between.
    static func context(enabled: Bool?, effort: String?) -> [String: any Sendable] {
        let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isOff = enabled == false || ["none", "off", "no_think"].contains(effort)
        return ["reasoning_effort": isOff ? "no_think" : "high"]
    }
}
