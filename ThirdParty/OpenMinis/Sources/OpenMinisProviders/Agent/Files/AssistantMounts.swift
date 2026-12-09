// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Views/Settings/MountedFoldersManager.swift`: folders the user picks in
// Files (on the device, iCloud Drive or another app's provider), kept as
// bookmarks and reopened on launch, with upstream's entry shape (name, source
// name, bookmark, OS-level writability and the user's "allow changes" lock),
// name rules, ten-folder limit, write probe and iCloud source names.
// Adapted for Daypost: there is no iSH kernel, symlink or File Provider
// extension; the folders appear to the file tools at /mounts/<name>, reads
// from them ask once per conversation (scope `folders`), since what is read
// goes to the AI provider, and every change asks.
import Foundation

/// A folder the Assistant can reach, as the file tools see it.
public struct AssistantMount: Sendable, Equatable {
    public let name: String
    public let url: URL
    public let writable: Bool

    public init(name: String, url: URL, writable: Bool) {
        self.name = name
        self.url = url
        self.writable = writable
    }
}

/// One folder the user added (upstream's `MountedFolderEntry`).
public struct AssistantMountEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The folder's name under /mounts.
    public var name: String
    /// The picked folder's own name, for display.
    public let sourceDisplayName: String
    public var bookmark: Data
    public let createdAt: Date
    /// Whether the system lets Daypost write there (probed when added).
    public var isWritable: Bool
    /// Whether the user lets the Assistant change files there.
    public var userAllowWrite: Bool

    public var effectiveWritable: Bool { isWritable && userAllowWrite }

    public init(id: UUID = UUID(), name: String, sourceDisplayName: String, bookmark: Data,
                createdAt: Date = Date(), isWritable: Bool, userAllowWrite: Bool) {
        self.id = id
        self.name = name
        self.sourceDisplayName = sourceDisplayName
        self.bookmark = bookmark
        self.createdAt = createdAt
        self.isWritable = isWritable
        self.userAllowWrite = userAllowWrite
    }

    /// Upstream's rule: not empty, not "." or "..", no "/" or NUL.
    public static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." { return false }
        return !trimmed.contains("/") && !trimmed.contains("\0")
    }

    /// "…/Mobile Documents/iCloud~md~obsidian/Documents/Vault" → "obsidian › Documents › Vault".
    public static func sourceName(for url: URL) -> String {
        let components = url.pathComponents
        if let index = components.lastIndex(where: { $0.hasPrefix("iCloud~") }) {
            let container = components[index]
            let app = container.split(separator: "~").last.map(String.init) ?? container
            let tail = components.dropFirst(index + 1).joined(separator: " › ")
            return tail.isEmpty ? app : "\(app) › \(tail)"
        }
        return url.lastPathComponent
    }
}

/// The folders the user added, saved as a list of bookmarks.
public final class AssistantMountStore: @unchecked Sendable {
    public static let maxCount = 10

    public enum AddError: Error, Equatable {
        case invalidName, nameTaken, scopeDenied, bookmarkFailed, limitReached
    }

    private let file: URL
    private let lock = NSLock()
    private var stored: [AssistantMountEntry] = []
    /// Resolved folders this launch, with their security scope held open.
    private var open: [UUID: URL] = [:]

    public init(file: URL) {
        self.file = file
        if let data = try? Data(contentsOf: file),
           let entries = try? JSONDecoder().decode([AssistantMountEntry].self, from: data) {
            stored = entries
        }
    }

    public var entries: [AssistantMountEntry] { lock.withLock { stored } }

    public func isNameAvailable(_ name: String, excluding id: UUID? = nil) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !entries.contains { $0.name == trimmed && $0.id != id }
    }

    /// Adds a folder from the system picker.
    @discardableResult
    public func add(_ picked: URL, name rawName: String, allowWrite: Bool) throws -> AssistantMountEntry {
        let name = rawName.trimmingCharacters(in: .whitespaces)
        guard AssistantMountEntry.isValidName(name) else { throw AddError.invalidName }
        guard isNameAvailable(name) else { throw AddError.nameTaken }
        guard entries.count < Self.maxCount else { throw AddError.limitReached }
        let started = picked.startAccessingSecurityScopedResource()
        defer { if started { picked.stopAccessingSecurityScopedResource() } }
        guard let bookmark = try? picked.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            throw AddError.bookmarkFailed
        }
        let entry = AssistantMountEntry(name: name, sourceDisplayName: AssistantMountEntry.sourceName(for: picked), bookmark: bookmark,
                                        isWritable: Self.probeWritable(picked), userAllowWrite: allowWrite)
        lock.withLock { stored.append(entry) }
        save()
        return entry
    }

    public func remove(_ id: UUID) {
        lock.withLock {
            stored.removeAll { $0.id == id }
            if let url = open.removeValue(forKey: id) { url.stopAccessingSecurityScopedResource() }
        }
        save()
    }

    public func setAllowWrite(_ id: UUID, _ allow: Bool) {
        lock.withLock {
            if let index = stored.firstIndex(where: { $0.id == id }) { stored[index].userAllowWrite = allow }
        }
        save()
    }

    public func rename(_ id: UUID, to rawName: String) throws {
        let name = rawName.trimmingCharacters(in: .whitespaces)
        guard AssistantMountEntry.isValidName(name) else { throw AddError.invalidName }
        guard isNameAvailable(name, excluding: id) else { throw AddError.nameTaken }
        lock.withLock {
            if let index = stored.firstIndex(where: { $0.id == id }) { stored[index].name = name }
        }
        save()
    }

    /// The folders that open, for the file tools. A folder whose bookmark no
    /// longer resolves is left out (the Files screen says so).
    public func mounts() -> [AssistantMount] {
        entries.compactMap { entry in
            resolve(entry).map { AssistantMount(name: entry.name, url: $0, writable: entry.effectiveWritable) }
        }
    }

    /// Opens a folder's bookmark (once per launch), refreshing a stale one.
    public func resolve(_ entry: AssistantMountEntry) -> URL? {
        if let url = lock.withLock({ open[entry.id] }) { return url }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: entry.bookmark, options: Self.resolveOptions, relativeTo: nil, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource() else { return nil }
        lock.withLock {
            open[entry.id] = url
            if stale, let index = stored.firstIndex(where: { $0.id == entry.id }),
               let fresh = try? url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
                stored[index].bookmark = fresh
            }
        }
        if stale { save() }
        return url
    }

    private func save() {
        let entries = entries
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }

    #if os(macOS)
    private static let bookmarkOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
    private static let resolveOptions: URL.BookmarkResolutionOptions = [.withSecurityScope]
    #else
    private static let bookmarkOptions: URL.BookmarkCreationOptions = []
    private static let resolveOptions: URL.BookmarkResolutionOptions = []
    #endif

    /// Upstream's probe: a coordinated write of an empty hidden file, removed again.
    static func probeWritable(_ url: URL) -> Bool {
        let probe = url.appendingPathComponent(".daypost-probe-\(UUID().uuidString)")
        var coordinationError: NSError?
        var succeeded = false
        NSFileCoordinator().coordinate(writingItemAt: probe, options: .forReplacing, error: &coordinationError) { target in
            succeeded = (try? Data().write(to: target, options: .atomic)) != nil
            try? FileManager.default.removeItem(at: target)
        }
        return coordinationError == nil && succeeded
    }
}
