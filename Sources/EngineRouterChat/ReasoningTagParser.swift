import Foundation

/// Streaming parser that splits model output into reasoning vs non-reasoning segments.
///
/// This is intended for models that wrap chain-of-thought in tags like `<think>...</think>`
/// or `[think]...[/think]`.
public struct ReasoningTagParser: Sendable {

    public enum Segment: Sendable, Hashable {
        case text(String)
        case reasoning(String)
    }

    public struct TagPair: Sendable, Hashable {
        public let open: String
        public let close: String

        public init(open: String, close: String) {
            self.open = open
            self.close = close
        }
    }

    public static let defaultTagPairs: [TagPair] = [
        .init(open: "<think>", close: "</think>"),
        .init(open: "[think]", close: "[/think]"),
        .init(open: "<reasoning>", close: "</reasoning>"),
        .init(open: "<|thinking|>", close: "<|/thinking|>"),
    ]

    private let tagPairs: [TagPair]

    private var buffer = ""
    private var inReasoning = false
    private var activeCloseTag: String?

    public init(
        tagPairs: [TagPair] = Self.defaultTagPairs,
        initialCloseTag: String? = nil
    ) {
        self.tagPairs = tagPairs
        if let initialCloseTag {
            self.inReasoning = true
            self.activeCloseTag = initialCloseTag
        }
    }

    /// Process a streaming text chunk and return zero or more segments.
    ///
    /// Note: this may return no segments if the chunk ends in a partial tag prefix.
    public mutating func process(_ chunk: String) -> [Segment] {
        buffer += chunk
        var out: [Segment] = []

        while !buffer.isEmpty {
            if inReasoning {
                guard let closeTag = activeCloseTag else {
                    // Should never happen, but fail safe.
                    inReasoning = false
                    continue
                }

                if let range = buffer.range(of: closeTag, options: .caseInsensitive) {
                    let reasoningPart = String(buffer[..<range.lowerBound])
                    if !reasoningPart.isEmpty { out.append(.reasoning(reasoningPart)) }
                    buffer = String(buffer[range.upperBound...])
                    inReasoning = false
                    activeCloseTag = nil
                    continue
                }

                // No close tag yet; emit all but a possible partial close-tag prefix.
                let keep = suffixPrefixLength(buffer, prefixOf: closeTag, caseInsensitive: true)
                guard keep < buffer.count else {
                    // Entire buffer could be a close tag prefix; wait for more input.
                    break
                }
                let emitEnd = buffer.index(buffer.endIndex, offsetBy: -keep)
                let emit = String(buffer[..<emitEnd])
                if !emit.isEmpty { out.append(.reasoning(emit)) }
                buffer = String(buffer[emitEnd...])
                if keep > 0 { break }
            } else {
                // Find the earliest opening tag among all pairs.
                var best: (range: Range<String.Index>, pair: TagPair)?
                for pair in tagPairs {
                    if let range = buffer.range(of: pair.open, options: .caseInsensitive) {
                        if best == nil || range.lowerBound < best!.range.lowerBound {
                            best = (range, pair)
                        }
                    }
                }

                guard let best else {
                    // No open tag; emit all but a possible partial open-tag prefix.
                    let keep = suffixPrefixLength(
                        buffer,
                        prefixOfAnyOf: tagPairs.map(\.open),
                        caseInsensitive: true
                    )
                    guard keep < buffer.count else {
                        // Entire buffer could be an open tag prefix; wait for more input.
                        break
                    }
                    let emitEnd = buffer.index(buffer.endIndex, offsetBy: -keep)
                    let emit = String(buffer[..<emitEnd])
                    if !emit.isEmpty { out.append(.text(emit)) }
                    buffer = String(buffer[emitEnd...])
                    if keep > 0 { break }
                    continue
                }

                // Emit text preceding the open tag.
                let prefix = String(buffer[..<best.range.lowerBound])
                if !prefix.isEmpty { out.append(.text(prefix)) }

                // Consume the open tag and switch to reasoning mode.
                buffer = String(buffer[best.range.upperBound...])
                inReasoning = true
                activeCloseTag = best.pair.close
            }
        }

        return out
    }

    /// Flush remaining buffered content (e.g. at end of stream).
    public mutating func finish() -> [Segment] {
        defer { buffer = "" }
        guard !buffer.isEmpty else { return [] }
        if inReasoning {
            return [.reasoning(buffer)]
        } else {
            return [.text(buffer)]
        }
    }
}

// MARK: - Prefix/Suffix Utilities

private func suffixPrefixLength(
    _ text: String,
    prefixOf pattern: String,
    caseInsensitive: Bool = false
) -> Int {
    suffixPrefixLength(text, prefixOfAnyOf: [pattern], caseInsensitive: caseInsensitive)
}

private func suffixPrefixLength(
    _ text: String,
    prefixOfAnyOf patterns: [String],
    caseInsensitive: Bool = false
) -> Int {
    guard !text.isEmpty else { return 0 }

    let maxPatternLen = patterns.map(\.count).max() ?? 0
    let maxCandidate = min(text.count, maxPatternLen)

    // Find the longest suffix of `text` that could be the start of any `pattern`.
    for len in stride(from: maxCandidate, through: 1, by: -1) {
        let start = text.index(text.endIndex, offsetBy: -len)
        let suffix = String(text[start...])

        for pattern in patterns {
            if hasPrefix(pattern, suffix, caseInsensitive: caseInsensitive) { return len }
        }
    }

    return 0
}

private func hasPrefix(_ text: String, _ prefix: String, caseInsensitive: Bool) -> Bool {
    guard caseInsensitive else { return text.hasPrefix(prefix) }
    return text.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
}
