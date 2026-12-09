// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Chat/ChatStore+Folders.swift` and `ChatExportRenderer`: chat folders
// (create with a unique name, rename, pin, dissolve: its chats go back to
// the list, never deleted) and a chat written out as Markdown to share.
// Adapted for Daypost: folders in a JSON file instead of SQLite and not yet
// synced (a chat's folder is, with the chat); the export is Markdown only
// (no HTML, PDF, print or turn screenshot).
import Foundation
import Observation

public struct AssistantFolder: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var isPinned: Bool
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, isPinned: Bool = false, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.isPinned = isPinned
        self.createdAt = createdAt
    }
}

@MainActor
@Observable
public final class AssistantFolderStore {
    public private(set) var folders: [AssistantFolder] = []
    @ObservationIgnored let directory: URL

    public static let maxNameLength = 40

    public init(directory: URL) {
        self.directory = directory
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([AssistantFolder].self, from: data) {
            folders = saved
        }
    }

    private var fileURL: URL { directory.appendingPathComponent("folders.json") }

    /// Reads the saved file again (after a backup is restored).
    public func reload() {
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([AssistantFolder].self, from: data) {
            folders = saved
        }
    }

    /// Pinned first, then by name, as upstream's list.
    public var sorted: [AssistantFolder] {
        folders.sorted { ($0.isPinned ? 0 : 1, $0.name.lowercased()) < ($1.isPinned ? 0 : 1, $1.name.lowercased()) }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(folders) { try? data.write(to: fileURL, options: .atomic) }
    }

    private func clean(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNameLength))
    }

    /// Upstream's findFolderByName: names are unique ignoring case.
    public func find(_ name: String) -> AssistantFolder? {
        let key = clean(name).lowercased()
        return folders.first { $0.name.lowercased() == key }
    }

    /// The folder with this name, made if there is none; nil for a blank name.
    @discardableResult
    public func create(_ name: String) -> AssistantFolder? {
        let name = clean(name)
        guard !name.isEmpty else { return nil }
        if let existing = find(name) { return existing }
        let folder = AssistantFolder(name: name)
        folders.append(folder)
        save()
        return folder
    }

    @discardableResult
    public func rename(_ id: UUID, to name: String) -> Bool {
        let name = clean(name)
        guard !name.isEmpty, let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        if let other = find(name), other.id != id { return false }
        folders[index].name = name
        save()
        return true
    }

    public func togglePin(_ id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].isPinned.toggle()
        save()
    }

    /// Removes the folder; the caller moves its chats back to the list.
    public func dissolve(_ id: UUID) {
        folders.removeAll { $0.id == id }
        save()
    }
}

extension AssistantStore {
    /// Changes one saved chat (folder, pin, title) without opening it.
    public func update(_ id: UUID, _ change: (inout AssistantConversation) -> Void) throws {
        var conversation = try load(id)
        change(&conversation)
        conversation.updatedAt = max(conversation.updatedAt, Date())
        try save(conversation)
    }
}

public enum AssistantChatExport {
    /// The chat as Markdown: what was said, the tools used, no tool output.
    public static func markdown(_ conversation: AssistantConversation, locale: Locale = .current) -> String {
        let date = conversation.createdAt.formatted(Date.FormatStyle(date: .long, time: .shortened).locale(locale))
        var lines = ["# \(conversation.title.isEmpty ? "Assistant chat" : conversation.title)", "", "_\(date)\(conversation.model.map { " · \($0)" } ?? "")_", ""]
        for message in conversation.messages {
            switch message.role {
            case .user:
                if AgentCallback.isCallbackText(message.text) { continue }
                var said = message.text
                if !message.images.isEmpty { said = (said.isEmpty ? "" : said + "\n\n") + "_[\(message.images.count) photo(s)]_" }
                lines += ["**You:**", "", said, ""]
            case .assistant:
                for call in message.toolCalls {
                    lines.append("> 🔧 \(call.title.isEmpty ? call.name : call.title)")
                }
                if !message.toolCalls.isEmpty { lines.append("") }
                if !message.text.isEmpty { lines += ["**Assistant:**", "", message.text, ""] }
            case .tool:
                continue
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    /// A file name for the export: the title, safe for any file system.
    public static func fileName(_ conversation: AssistantConversation) -> String {
        let base = conversation.title.isEmpty ? "Assistant chat" : conversation.title
        let safe = base.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r")).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return String(safe.prefix(60)) + ".md"
    }
}
