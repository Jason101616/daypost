// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Chat/ChatStore+Search.swift`: keyword splitting, hit ranges and the
// hit line a result shows, unchanged; the search itself (any keyword, in the
// title, the text, a tool's input or its output, newest matching message
// shown, 🔧 for a hit in a tool) runs over the saved conversations instead of
// SQLite.
import Foundation

public enum SearchKeywords {
    /// Keywords past this many are ignored: each one adds a LIKE per message.
    static let maxTerms = 10

    /// The keywords of `query`: split on any whitespace (runs of it, tabs,
    /// newlines, the full-width space), empties dropped, a keyword repeated
    /// in another letter case kept once. Empty for a blank query.
    public static func terms(_ query: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for piece in query.split(whereSeparator: \.isWhitespace) {
            let term = String(piece)
            guard seen.insert(term.lowercased()).inserted else { continue }
            out.append(term)
            if out.count == maxTerms { break }
        }
        return out
    }

    /// `%term%` for LIKE ... ESCAPE '\': `%` and `_` in the keyword are
    /// matched as themselves, not as wildcards ("100%" used to match
    /// "1000 items", "a_b" matched "axb").

    public static func firstHit(in text: String, terms: [String]) -> (range: Range<String.Index>, term: String)? {
        for term in terms where !term.isEmpty {
            if let range = text.range(of: term, options: .caseInsensitive) { return (range, term) }
        }
        return nil
    }

    /// Every occurrence of every keyword in `text`, in text order, with
    /// overlapping and touching occurrences joined ("gpt" and "gpt-5" in
    /// "GPT-5" are one range). What a row highlights.
    public static func hitRanges(in text: String, terms: [String]) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        for term in terms where !term.isEmpty {
            var from = text.startIndex
            while from < text.endIndex,
                  let range = text.range(of: term, options: .caseInsensitive, range: from..<text.endIndex) {
                found.append(range)
                from = range.upperBound > range.lowerBound ? range.upperBound : text.index(after: range.lowerBound)
            }
        }
        found.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in found {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}

public enum AssistantChatSearch {
    public struct Result: Identifiable, Equatable, Sendable {
        public var id: UUID
        public var title: String
        public var updatedAt: Date
        /// The line of the newest matching message, nil for a title-only hit.
        public var snippet: String?
        public var titleMatched: Bool
        public var terms: [String]
    }

    public static func searchHitLine(in text: String, terms: [String], maxLength: Int = 90, lead: Int = 18) -> String? {
        guard let found = SearchKeywords.firstHit(in: text, terms: terms) else { return nil }
        let hit = found.range
        let q = found.term
        let lineStart = text[..<hit.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) }
            ?? text.startIndex
        let lineEnd = text[hit.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex
        let line = Array(text[lineStart..<lineEnd])
        let hitStart = text.distance(from: lineStart, to: hit.lowerBound)
        let hitLength = text.distance(from: hit.lowerBound, to: hit.upperBound)
        var from = 0
        var to = line.count
        if line.count > maxLength {
            // Always `lead` characters before the hit, even near the line's
            // end: the row shows two lines, so a window that back-fills to
            // maxLength before a late hit pushes the keyword out of view.
            from = max(0, hitStart - lead)
            to = min(line.count, max(from + maxLength, hitStart + hitLength))
        }
        var window = String(line[from..<to])
        // Trim the window's own edge whitespace, but never into the hit.
        let body = window.trimmingCharacters(in: .whitespaces)
        if body.range(of: q, options: .caseInsensitive) != nil { window = body }
        return (from > 0 ? "…" : "") + window + (to < line.count ? "…" : "")
    }

    /// The display line for a message: its text, then its tools' inputs,
    /// then their outputs (marked 🔧 and the tool's name).
    static func hitLine(_ message: AssistantMessage, terms: [String]) -> String? {
        if let line = searchHitLine(in: message.text, terms: terms) { return line }
        for part in message.parts {
            switch part {
            case .toolCall(let call):
                if let line = searchHitLine(in: call.argumentsJSON, terms: terms) { return "🔧 \(call.name): \(line)" }
            case .toolResult(let result):
                if let line = searchHitLine(in: result.content, terms: terms) { return "🔧 \(result.name): \(line)" }
            default:
                continue
            }
        }
        return nil
    }

    public static func search(_ conversations: [AssistantConversation], query: String) -> [Result] {
        let terms = SearchKeywords.terms(query)
        guard !terms.isEmpty else { return [] }
        return conversations.compactMap { conversation in
            let titleMatched = SearchKeywords.firstHit(in: conversation.title, terms: terms) != nil
            let snippet = conversation.messages.reversed().lazy.compactMap { hitLine($0, terms: terms) }.first
            guard titleMatched || snippet != nil else { return nil }
            return Result(id: conversation.id, title: conversation.title, updatedAt: conversation.updatedAt,
                          snippet: snippet, titleMatched: titleMatched, terms: terms)
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }
}
