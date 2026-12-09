// Written for Daypost, after OpenMinis's slash commands
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0,
// `AIChatViewModel+SlashCommands`): typing "/" in the composer lists the
// built-in commands (clear, compact, memory, thinking), then the chat's
// skills and MCP servers, most recently used first; a built-in typed in full
// runs instead of being sent, while a skill or server row only fills
// "/<name> " for the model to act on, as upstream.
import Foundation

public struct AssistantSlashCommand: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case builtIn, skill, mcp }

    public var id: String
    public var icon: String
    public var title: String
    public var subtitle: String
    public var kind: Kind

    public init(id: String, icon: String, title: String, subtitle: String, kind: Kind = .builtIn) {
        self.id = id
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.kind = kind
    }
}

public enum AssistantSlashCommands {
    /// Upstream's built-ins, in upstream's order.
    public static let builtIns: [AssistantSlashCommand] = [
        AssistantSlashCommand(id: "clear", icon: "trash", title: "Clear", subtitle: "Clear all messages in this chat"),
        AssistantSlashCommand(id: "compact", icon: "arrow.down.right.and.arrow.up.left", title: "Compact", subtitle: "Compress the conversation history into a summary"),
        AssistantSlashCommand(id: "memory", icon: "brain.head.profile", title: "Memory", subtitle: "Turn memory writes on or off for this chat (reads unaffected)"),
        AssistantSlashCommand(id: "thinking", icon: "lightbulb", title: "Thinking", subtitle: "Turn deep thinking on or off for this chat"),
    ]

    /// The filter while the composer reads "/<filter>" (upstream: one line,
    /// under 30 characters); nil when the menu is closed.
    public static func filter(for text: String) -> String? {
        guard text.hasPrefix("/"), !text.contains("\n"), text.count < 30 else { return nil }
        return String(text.dropFirst())
    }

    /// The menu rows: built-ins first, then skills, then servers, each block
    /// by last use (then name) when nothing is typed; otherwise every row
    /// whose title contains the filter. At most 100, as upstream.
    public static func rows(
        filter: String, memoryWritesOn: Bool, thinkingOn: Bool,
        skills: [(name: String, description: String)], servers: [(name: String, note: String)],
        usage: [String: Double]
    ) -> [AssistantSlashCommand] {
        let builtIns = Self.builtIns.map { command -> AssistantSlashCommand in
            var command = command
            switch command.id {
            case "memory": command.subtitle = "Writes \(memoryWritesOn ? "on" : "off") — tap to switch"
            case "thinking": command.subtitle = "Thinking \(thinkingOn ? "on" : "off") — tap to switch"
            default: break
            }
            return command
        }
        let skillRows = skills.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }.map {
            AssistantSlashCommand(
                id: "skill:\($0.name)", icon: "puzzlepiece.extension", title: $0.name,
                subtitle: $0.description.isEmpty ? "Skill" : $0.description, kind: .skill
            )
        }
        let serverRows = servers.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }.map {
            AssistantSlashCommand(
                id: "mcp:\($0.name)", icon: "wrench.and.screwdriver", title: $0.name,
                subtitle: $0.note.isEmpty ? "MCP server" : $0.note, kind: .mcp
            )
        }
        let needle = filter.lowercased()
        if !needle.isEmpty {
            return Array((builtIns + skillRows + serverRows).filter { $0.title.lowercased().contains(needle) }.prefix(100))
        }
        func byUse(_ rows: [AssistantSlashCommand]) -> [AssistantSlashCommand] {
            rows.enumerated().sorted { a, b in
                let ta = usage[a.element.id] ?? 0, tb = usage[b.element.id] ?? 0
                return ta != tb ? ta > tb : a.offset < b.offset
            }.map(\.element)
        }
        return Array((builtIns + byUse(skillRows) + byUse(serverRows)).prefix(100))
    }

    /// The built-in the whole composer names ("/compact"), run instead of sent.
    public static func builtIn(typed text: String) -> AssistantSlashCommand? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let name = trimmed.dropFirst().lowercased()
        return builtIns.first { $0.title.lowercased() == name }
    }

    /// What tapping a skill or server row leaves in the composer.
    public static func filled(_ command: AssistantSlashCommand) -> String { "/\(command.title) " }

    /// Upstream's last-use record: [id: seconds], newest 200 kept.
    public static func recordingUse(of id: String, in usage: [String: Double], at now: Date) -> [String: Double] {
        var usage = usage
        usage[id] = now.timeIntervalSince1970
        if usage.count > 200 {
            usage = Dictionary(uniqueKeysWithValues: usage.sorted { $0.value > $1.value }.prefix(200).map { ($0.key, $0.value) })
        }
        return usage
    }
}

@MainActor
extension AssistantChat {
    /// Runs a built-in command on this chat. `clear` is left to the caller,
    /// which asks first (upstream's confirmation).
    public func run(_ command: AssistantSlashCommand) {
        switch command.id {
        case "compact": compactNow()
        case "memory": organize { $0.memoryWritesOff = $0.memoryWritesOff == true ? nil : true }
        case "thinking": setThinking(thinkingLevel == .off ? .high : .off)
        case "clear": clear()
        default: break
        }
    }

    public var memoryWritesOn: Bool { conversation.memoryWritesOff != true }

    /// Upstream's /clear: every message goes, the chat itself stays.
    public func clear() {
        guard !isRunning else { return }
        organize {
            $0.messages = []
            $0.compaction = nil
        }
    }
}
