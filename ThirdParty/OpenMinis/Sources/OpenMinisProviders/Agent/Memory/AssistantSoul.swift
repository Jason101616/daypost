// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Session/SoulStore.swift`: SOUL.md's front matter (name, icon, style,
// lang) and personality body, the parser and serializer, the 2000-token body
// limit (CJK glyphs one each, other text one per word), the identity section
// the system prompt starts with, and the filter that drops "ignore previous
// instructions" lines. Adapted for Daypost: the identity sentence names
// Daypost instead of the iSH shell, the file lives in the Assistant's memory
// folder, the icon is a text glyph (upstream also takes an image), and the
// edit hint points at Me › AI › Assistant › Soul (there is no minis-config).
import Foundation

public struct SoulMetadata: Equatable, Sendable {
    public var name: String
    /// Kept only so an old `emoji:` line parses; never written.
    public var emoji: String
    public var style: String
    public var lang: String
    public var icon: String

    public init(name: String, emoji: String = "", style: String, lang: String, icon: String) {
        self.name = name
        self.emoji = emoji
        self.style = style
        self.lang = lang
        self.icon = icon
    }

    public var displayIcon: String { icon.isEmpty ? "✨" : icon }

    public static let `default` = SoulMetadata(name: "Assistant", style: "", lang: "auto", icon: "")
}

public struct SoulFile: Equatable, Sendable {
    public var metadata: SoulMetadata
    public var body: String

    public init(metadata: SoulMetadata, body: String) {
        self.metadata = metadata
        self.body = body
    }
}

public enum SoulBodyLimitCheck: Equatable, Sendable {
    case ok
    case overLimit(count: Int, cap: Int)

    public var isOverLimit: Bool {
        if case .ok = self { return false }
        return true
    }
}

public enum SoulMDParser {
    /// Front matter between `---` lines; without it the whole text is body.
    public static func parse(_ source: String) -> SoulFile {
        let trimmedLeading = source.drop(while: { $0 == "\n" || $0 == "\r" })
        guard trimmedLeading.hasPrefix("---") else { return SoulFile(metadata: .default, body: source) }
        let lines = String(trimmedLeading).components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let closeIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else { return SoulFile(metadata: .default, body: source) }
        let body = lines[(closeIdx + 1)...].joined(separator: "\n").drop(while: { $0 == "\n" || $0 == "\r" })
        var meta = SoulMetadata.default
        for raw in lines[1..<closeIdx] {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = unescape(String(value.dropFirst().dropLast()))
            }
            switch key {
            case "name": if !value.isEmpty { meta.name = value }
            case "emoji": if !value.isEmpty { meta.emoji = value }
            case "icon": meta.icon = value
            case "style": meta.style = value
            case "lang": if !value.isEmpty { meta.lang = value }
            default: break
            }
        }
        return SoulFile(metadata: meta, body: String(body))
    }

    /// name, icon (when set), style, lang, a blank line, then the body.
    public static func serialize(_ file: SoulFile) -> String {
        var out = "---\n"
        out += "name: \"\(escape(file.metadata.name))\"\n"
        if !file.metadata.icon.isEmpty { out += "icon: \"\(escape(file.metadata.icon))\"\n" }
        out += "style: \"\(escape(file.metadata.style))\"\n"
        out += "lang: \"\(escape(file.metadata.lang))\"\n"
        out += "---\n\n"
        out += file.body
        if !out.hasSuffix("\n") { out += "\n" }
        return out
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    // Upstream writes escapes but reads them back verbatim; reading them back
    // keeps a quote in a style line from growing a backslash on every save.
    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
    }
}

public struct AssistantSoul: Sendable {
    public static let fileName = "SOUL.md"
    public static let bodyTokenLimit = 2000

    public static let defaultContent = """
    ---
    name: "Assistant"
    style: ""
    lang: "auto"
    ---

    """

    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    public func load() -> SoulFile? {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        return SoulMDParser.parse(text)
    }

    /// Refuses a body over the limit, as upstream's Save does.
    public func save(_ file: SoulFile) throws {
        if case let .overLimit(count, cap) = Self.isOverLimit(file.body) {
            throw NSError(domain: "AssistantSoul", code: 1, userInfo: [NSLocalizedDescriptionKey: "The personality is \(count) words long; the limit is \(cap)."])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(SoulMDParser.serialize(file).utf8).write(to: fileURL, options: .atomic)
    }

    public func restoreDefault() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(Self.defaultContent.utf8).write(to: fileURL, options: .atomic)
    }

    // MARK: - Length

    /// CJK glyphs and CJK punctuation count one each; other text one per word.
    public static func tokenCount(_ body: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in body.unicodeScalars {
            if isCJKScalar(scalar) || isCJKPunctuationScalar(scalar) {
                if inWord { count += 1; inWord = false }
                count += 1
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if inWord { count += 1; inWord = false }
            } else {
                inWord = true
            }
        }
        if inWord { count += 1 }
        return count
    }

    public static func isOverLimit(_ body: String) -> SoulBodyLimitCheck {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ok }
        let count = tokenCount(trimmed)
        return count > bodyTokenLimit ? .overLimit(count: count, cap: bodyTokenLimit) : .ok
    }

    private static func isCJKPunctuationScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        return (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v)
    }

    private static func isCJKScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        let ranges: [ClosedRange<UInt32>] = [
            0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2A6DF, 0x2A700...0x2EBEF, 0x30000...0x323AF,
            0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF, 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F,
        ]
        return ranges.contains { $0.contains(v) }
    }

    // MARK: - System prompt

    static let identityTemplate =
        "You are {name}, the Assistant inside Daypost, a private journal, location footprint and trip planner. Everything stays on the user's device; you reach the user's data only through your tools."

    static let editHint =
        "---\n"
        + "SOUL.md fields (name / icon / style / lang / body) are edited by the user in Me › AI › Assistant › Soul. "
        + "If they want to change your name, voice or personality, point them there. Do not say you cannot change your personality."

    /// The identity sentence, then the personality body, the style line and
    /// the edit hint. A body over the limit is left out rather than cut.
    public func identitySection() -> String {
        Self.identitySection(load())
    }

    public static func identitySection(_ file: SoulFile?) -> String {
        let name: String = {
            let n = (file?.metadata.name ?? SoulMetadata.default.name).trimmingCharacters(in: .whitespacesAndNewlines)
            return n.isEmpty ? SoulMetadata.default.name : n
        }()
        let style = (file?.metadata.style ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = identityTemplate.replacingOccurrences(of: "{name}", with: name)

        func styleBlock(_ s: String) -> String {
            guard !s.isEmpty else { return "" }
            return "\n\nResponse style (from SOUL.md `style` — apply to every reply unless the user explicitly asks otherwise; if it prescribes a reply language, it overrides the default match-the-user's-language rule):\n\(s)"
        }

        let body = (file?.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !isOverLimit(body).isOverLimit else {
            return identity + styleBlock(style) + "\n\n" + editHint
        }
        return identity
            + "\n\nPersonality (from SOUL.md — your character and voice; defer to the user's latest message when it conflicts with anything here):\n"
            + scrubInjections(body)
            + styleBlock(style)
            + "\n\n"
            + editHint
    }

    static func scrubInjections(_ s: String) -> String {
        let patterns = [
            #"(?i)ignore.{0,30}previous.{0,30}instructions?"#,
            #"(?i)disregard.{0,30}(previous|prior).{0,30}instructions?"#,
            #"(?i)forget.{0,30}(previous|prior).{0,30}instructions?"#,
        ]
        return s.components(separatedBy: "\n")
            .filter { line in !patterns.contains { line.range(of: $0, options: .regularExpression) != nil } }
            .joined(separator: "\n")
    }
}
