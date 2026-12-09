// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Session/SessionForkManager.swift`: duplicating a chat. The title
// rule (`SessionDuplicateTitle`) is upstream's code unchanged: "Foo (Copy)",
// then "Foo (Copy 2)", never "Foo (Copy) (Copy)". The copy is upstream's deep
// copy: every message gets a new id and the compaction marker is remapped
// onto the copied message, so the summary divider survives. Adapted for
// Daypost: one JSON conversation instead of rows; the copy keeps the chat's
// model, folder, category and MCP switches, but not what the user allowed it
// to read (asked again) and not its pin. "Fork a remote session" is not
// needed: synced chats are the same chat on every device.
import Foundation

public enum AssistantChatDuplicate {
    /// The copy word; English only until Daypost's chat screens are localized.
    public static let suffixWord = "Copy"

    public static func duplicate(_ source: AssistantConversation, existingTitles: [String], now: Date = Date()) -> AssistantConversation {
        var idMap: [UUID: UUID] = [:]
        let messages = source.messages.map { message -> AssistantMessage in
            var copy = message
            copy.id = UUID()
            idMap[message.id] = copy.id
            return copy
        }
        var copy = AssistantConversation(
            title: SessionDuplicateTitle.make(
                sourceTitle: source.title, existingTitles: existingTitles, suffixWord: suffixWord,
                knownSuffixWords: [], untitledTitle: "Untitled"
            ),
            createdAt: now, messages: messages, context: source.context
        )
        copy.titleSource = "user"
        copy.category = source.category
        copy.model = source.model
        copy.folderID = source.folderID
        copy.mcpOverrides = source.mcpOverrides
        if var compaction = source.compaction, let kept = idMap[compaction.firstKeptMessageID] {
            // A marker whose message is gone is dangling already: not copied.
            compaction.firstKeptMessageID = kept
            copy.compaction = compaction
        }
        return copy
    }
}

// BEGIN SessionDuplicateTitle (upstream, unchanged)
enum SessionDuplicateTitle {
    static func make(sourceTitle: String?, existingTitles: [String], suffixWord: String,
                     knownSuffixWords: [String], untitledTitle: String) -> String {
        let words = recognizedWords(suffixWord: suffixWord, known: knownSuffixWords)
        let trimmed = (sourceTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? untitledTitle : (parse(trimmed, words: words)?.base ?? trimmed)
        var taken = Set<Int>()
        for title in existingTitles {
            guard let p = parse(title, words: words), p.base == base else { continue }
            taken.insert(p.number)
        }
        var number = 1
        while taken.contains(number) { number += 1 }
        return format(base: base, word: suffixWord, number: number)
    }

    static func format(base: String, word: String, number: Int) -> String {
        number <= 1 ? "\(base) (\(word))" : "\(base) (\(word) \(number))"
    }

    static func recognizedWords(suffixWord: String, known: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for w in [suffixWord, "Copy"] + known {
            let t = w.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
        }
        return out
    }

    /// (base, number) when `title` ends with a copy suffix; number 1 for a
    /// suffix without a number. nil otherwise.
    static func parse(_ title: String, words: [String]) -> (base: String, number: Int)? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = t.last, last == ")" || last == "）" else { return nil }
        guard let open = t.lastIndex(where: { $0 == "(" || $0 == "（" }) else { return nil }
        let inner = t[t.index(after: open)..<t.index(before: t.endIndex)]
            .trimmingCharacters(in: .whitespaces)
        let base = t[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        for word in words {
            if inner.compare(word, options: [.caseInsensitive]) == .orderedSame {
                return (base, 1)
            }
            guard inner.count > word.count,
                  inner.prefix(word.count).compare(word, options: [.caseInsensitive]) == .orderedSame else { continue }
            let rest = inner.dropFirst(word.count)
            guard let space = rest.first, space == " " || space == "\u{3000}" else { continue }
            let digits = rest.dropFirst().trimmingCharacters(in: .whitespaces)
            guard !digits.isEmpty, digits.count <= 9, !digits.hasPrefix("0"),
                  digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let n = Int(digits), n >= 2 else { continue }
            return (base, n)
        }
        return nil
    }
}
// END SessionDuplicateTitle
