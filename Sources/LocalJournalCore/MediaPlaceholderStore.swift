import CryptoKit
import Foundation

/// Opaque per-photo key for a synced placeholder. It is a one-way digest of
/// the iCloud Photos cloud identifier, so the identifier itself never leaves
/// the device in a record name or field.
public struct MediaPlaceholderKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init?(rawValue: String) {
        guard rawValue.count == 64,
              rawValue.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            return nil
        }
        self.rawValue = rawValue
    }

    public init?(cloudIdentifier: String?) {
        guard let cloudIdentifier, !cloudIdentifier.isEmpty else { return nil }
        let digest = SHA256.hash(
            data: Data("LocalJournal.MediaPlaceholder.v1\u{0}\(cloudIdentifier)".utf8)
        )
        rawValue = digest.map { String(format: "%02x", $0) }.joined()
    }

    public init?(ref: MediaRef) {
        self.init(cloudIdentifier: ref.cloudIdentifier)
    }

    public var description: String { rawValue }
}

/// Remote, non-authoritative placeholder storage. Losing every record only
/// means other devices show an empty tile until Photos syncs; nothing here
/// may block or fail a journal read or write.
public protocol MediaPlaceholderRemoteStore: Sendable {
    /// Returns hashes for the keys that exist remotely. Missing keys are
    /// simply absent; transport failures return an empty result.
    func fetchPlaceholders(for keys: [MediaPlaceholderKey]) async -> [MediaPlaceholderKey: Data]
    /// Returns the keys that are now stored remotely (saved, or already
    /// written by another device).
    func savePlaceholders(_ placeholders: [MediaPlaceholderKey: Data]) async -> Set<MediaPlaceholderKey>
}

/// Process-wide slot for the remote store. Only the official app targets
/// install one, so Free, Local and UI-test hosts stay network-free.
public enum MediaPlaceholderRemoteStoreRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed: (any MediaPlaceholderRemoteStore)?

    public static func install(_ store: any MediaPlaceholderRemoteStore) {
        lock.withLock { installed = store }
    }

    public static var current: (any MediaPlaceholderRemoteStore)? {
        lock.withLock { installed }
    }
}

/// Device-local placeholder cache backed by one small JSON file in Caches.
/// It remembers which hashes were uploaded and briefly remembers remote
/// misses so scrolling does not refetch the same absent keys.
public actor MediaPlaceholderCache {
    public static let maximumHashBytes = 64
    static let missRetryInterval: TimeInterval = 10 * 60
    static let maximumEntries = 20_000

    struct Entry: Codable, Equatable {
        var hash: Data?
        var uploaded: Bool
        var missCheckedAt: Date?
    }

    struct Snapshot: Codable {
        var schemaVersion: Int
        var entries: [String: Entry]
    }

    private let fileURL: URL?
    private var entries: [String: Entry] = [:]
    private var didLoad = false
    private var saveTask: Task<Void, Never>?

    public init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    public static func defaultFileURL() -> URL? {
        FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("media-placeholders-v1.json", isDirectory: false)
    }

    public func hash(for key: MediaPlaceholderKey) -> Data? {
        loadIfNeeded()
        return entries[key.rawValue]?.hash
    }

    /// True when a remote lookup for this key is worth trying now.
    public func shouldFetchRemotely(_ key: MediaPlaceholderKey, now: Date = Date()) -> Bool {
        loadIfNeeded()
        guard let entry = entries[key.rawValue] else { return true }
        if entry.hash != nil { return false }
        guard let checked = entry.missCheckedAt else { return true }
        return now.timeIntervalSince(checked) >= Self.missRetryInterval
    }

    /// Records a hash generated on this device; returns true when it still
    /// needs uploading.
    @discardableResult
    public func storeLocal(_ hash: Data, for key: MediaPlaceholderKey) -> Bool {
        guard !hash.isEmpty, hash.count <= Self.maximumHashBytes else { return false }
        loadIfNeeded()
        var entry = entries[key.rawValue] ?? Entry(hash: nil, uploaded: false, missCheckedAt: nil)
        if entry.hash == hash, entry.uploaded { return false }
        if entry.hash != hash { entry.uploaded = false }
        entry.hash = hash
        entry.missCheckedAt = nil
        entries[key.rawValue] = entry
        scheduleSave()
        return !entry.uploaded
    }

    public func recordRemote(found: [MediaPlaceholderKey: Data], missing: [MediaPlaceholderKey], now: Date = Date()) {
        loadIfNeeded()
        for (key, hash) in found where !hash.isEmpty && hash.count <= Self.maximumHashBytes {
            entries[key.rawValue] = Entry(hash: hash, uploaded: true, missCheckedAt: nil)
        }
        for key in missing where entries[key.rawValue]?.hash == nil {
            entries[key.rawValue] = Entry(hash: nil, uploaded: false, missCheckedAt: now)
        }
        scheduleSave()
    }

    public func markUploaded(_ keys: Set<MediaPlaceholderKey>) {
        loadIfNeeded()
        for key in keys {
            entries[key.rawValue]?.uploaded = true
        }
        scheduleSave()
    }

    public func pendingUploads(limit: Int) -> [MediaPlaceholderKey: Data] {
        loadIfNeeded()
        var result: [MediaPlaceholderKey: Data] = [:]
        for (raw, entry) in entries where !entry.uploaded {
            guard let hash = entry.hash, let key = MediaPlaceholderKey(rawValue: raw) else { continue }
            result[key] = hash
            if result.count >= limit { break }
        }
        return result
    }

    public func flush() {
        saveTask?.cancel()
        saveTask = nil
        writeSnapshot()
    }

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.schemaVersion == 1 else { return }
        entries = snapshot.entries.filter { MediaPlaceholderKey(rawValue: $0.key) != nil }
    }

    private func scheduleSave() {
        guard fileURL != nil, saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.finishScheduledSave()
        }
    }

    private func finishScheduledSave() {
        saveTask = nil
        writeSnapshot()
    }

    private func writeSnapshot() {
        guard let fileURL else { return }
        if entries.count > Self.maximumEntries {
            // Misses are the cheapest to forget; hashes regenerate on demand.
            let misses = entries.filter { $0.value.hash == nil }.map(\.key)
            for key in misses.prefix(entries.count - Self.maximumEntries) {
                entries.removeValue(forKey: key)
            }
        }
        guard let data = try? JSONEncoder().encode(Snapshot(schemaVersion: 1, entries: entries)) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: [.atomic])
    }
}
