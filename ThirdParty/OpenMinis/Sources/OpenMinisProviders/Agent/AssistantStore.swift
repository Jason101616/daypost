// Written for Daypost. Conversations as one protected JSON file each, in a
// folder the app chooses (Application Support), excluded from device backups
// like the journal's drafts, readable only after first unlock. Every write is
// reported to `AssistantStoreObserver`, which the iCloud chat sync uses.
import Foundation

public struct AssistantStore: Sendable {
    public struct Summary: Equatable, Sendable, Identifiable {
        public var id: UUID
        public var title: String
        public var updatedAt: Date
        public var folderID: UUID? = nil
        public var pinnedAt: Date? = nil
        public var category: String? = nil
        /// The last thing said, one line, for the list row.
        public var preview: String = ""
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func save(_ conversation: AssistantConversation) throws {
        try prepareDirectory()
        let encoder = JSONEncoder()
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try encoder.encode(conversation).write(to: url(for: conversation.id), options: options)
        AssistantStoreObserver.notify(.saved(conversation.id))
    }

    public func load(_ id: UUID) throws -> AssistantConversation {
        let decoder = JSONDecoder()
        return try decoder.decode(AssistantConversation.self, from: Data(contentsOf: url(for: id)))
    }

    /// Newest first. Unreadable files are skipped, not deleted.
    public func list() -> [Summary] {
        loadAll().map { conversation in
            Summary(
                id: conversation.id, title: conversation.title, updatedAt: conversation.updatedAt,
                folderID: conversation.folderID, pinnedAt: conversation.pinnedAt, category: conversation.category,
                preview: Self.preview(conversation)
            )
        }
    }

    /// Every saved chat, newest first, for the list and search.
    public func loadAll() -> [AssistantConversation] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
            .compactMap { try? load($0) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    static func preview(_ conversation: AssistantConversation) -> String {
        let said = conversation.messages.last { message in
            message.role != .tool && !message.text.isEmpty && !AgentCallback.isCallbackText(message.text)
        }?.text ?? ""
        let line = said.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return String(line.trimmingCharacters(in: .whitespaces).prefix(120))
    }

    public func delete(_ id: UUID) throws {
        let target = url(for: id)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        AssistantStoreObserver.notify(.deleted(id))
    }

    public func deleteAll() throws {
        let ids = list().map(\.id)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        AssistantStoreObserver.notify(.deletedAll(ids))
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    private func prepareDirectory() throws {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }
}
