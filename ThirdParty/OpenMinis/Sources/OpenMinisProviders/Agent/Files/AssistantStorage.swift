// What the Assistant keeps on this device, after OpenMinis's
// StorageManagementView (GPL-3.0, commit 1a71df0): space by kind, each chat
// with the files it left (its offloaded tool output), upstream's orphan
// cleanup for files whose chat no longer exists, and clearing the model-list
// caches. The journal's own storage is not counted here.
import Foundation

public enum AssistantStorage {
    public struct Usage: Sendable, Equatable {
        public var categories: [AssistantBackup.Category: Int64]
        public var caches: Int64
        public var total: Int64 { categories.values.reduce(caches, +) }
    }

    public struct ChatUsage: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var title: String
        public var chatBytes: Int64
        public var fileBytes: Int64
        public var total: Int64 { chatBytes + fileBytes }
    }

    public struct Orphans: Sendable, Equatable {
        public var folders: [URL]
        public var bytes: Int64
        public static let none = Orphans(folders: [], bytes: 0)
    }

    /// Upstream's model-list caches live in Caches under this prefix.
    static let cachePrefix = "com.openminis.app."

    public static func usage(root: URL, caches: URL) -> Usage {
        var categories: [AssistantBackup.Category: Int64] = [:]
        for (category, count) in AssistantBackup.counts(root: root) { categories[category] = count.bytes }
        return Usage(categories: categories, caches: cacheEntries(caches).reduce(0) { $0 + size(of: $1) })
    }

    /// Every saved chat, largest first.
    public static func chats(store: AssistantStore, workspace: AssistantWorkspace) -> [ChatUsage] {
        store.list().map { summary in
            ChatUsage(id: summary.id, title: summary.title,
                      chatBytes: size(of: store.directory.appendingPathComponent(summary.id.uuidString).appendingPathExtension("json")),
                      fileBytes: offloads(of: summary.id, workspace: workspace).map(size(of:)) ?? 0)
        }
        .sorted { $0.total == $1.total ? $0.title < $1.title : $0.total > $1.total }
    }

    /// The chat's offloaded tool output, which `file_read` can still reach.
    public static func clearFiles(of chat: UUID, workspace: AssistantWorkspace) {
        AssistantOffloadStore(workspace: workspace).removeAll(chat: chat)
    }

    /// Offload folders whose chat is gone.
    public static func orphans(store: AssistantStore, workspace: AssistantWorkspace) -> Orphans {
        guard let base = workspace.resolve("/\(AssistantOffloadStore.folder)"),
              let folders = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else {
            return Orphans(folders: [], bytes: 0)
        }
        let known = Set(store.list().map { $0.id.uuidString.lowercased() })
        let lost = folders.filter { !known.contains($0.lastPathComponent.lowercased()) }.sorted { $0.path < $1.path }
        return Orphans(folders: lost, bytes: lost.reduce(0) { $0 + size(of: $1) })
    }

    public static func remove(_ orphans: Orphans) {
        for folder in orphans.folders { try? FileManager.default.removeItem(at: folder) }
    }

    /// Clears upstream's model-list caches; they are fetched again when needed.
    @discardableResult
    public static func clearCaches(_ caches: URL) -> Int64 {
        var freed: Int64 = 0
        for entry in cacheEntries(caches) {
            let bytes = size(of: entry)
            if (try? FileManager.default.removeItem(at: entry)) != nil { freed += bytes }
        }
        return freed
    }

    // MARK: - Sizes

    private static func cacheEntries(_ caches: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(cachePrefix) }
    }

    private static func offloads(of chat: UUID, workspace: AssistantWorkspace) -> URL? {
        workspace.resolve("/\(AssistantOffloadStore.folder)/\(chat.uuidString.lowercased())")
    }

    /// Bytes in a file or everything under a folder.
    static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        if let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true {
            return Int64(values.fileSize ?? 0)
        }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            if let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }
}
