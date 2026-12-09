// Written for Daypost, following OpenMinis's chat sync
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): Agent/Sync/CloudSyncEngine.swift,
// Agent/Chat/ChatStore+SyncDirty.swift, +SyncRemoteRecords, +SyncRemoteSessions
// and +Tombstones. Upstream syncs its SQLite rows (Session, Message,
// CompactMarker, SessionFile) through CKSyncEngine; Daypost keeps a
// conversation as one file, so a conversation is one record here, and the
// rules are upstream's:
//
// - a local change marks the conversation dirty and is sent on the next push;
// - a remote record is merged, never blindly overwritten: messages are the
//   union by id in time order (upstream merges Message records the same way),
//   and the newer side wins the title;
// - a deletion leaves a tombstone, so a remote copy that arrives later, or a
//   device that was offline, cannot bring the conversation back;
// - after an account change or a reset the remote side asks for everything.
//
// The transport (CloudKit) lives in the app's isolated CloudKit module and
// talks to this class only through `AssistantChatRemote`.
import Foundation

/// The transport: a CloudKit sync engine in the app, a fake in tests.
public protocol AssistantChatRemote: AnyObject, Sendable {
    /// Begins syncing for `sync`, which answers payloads and takes remote changes.
    func start(_ sync: AssistantChatSync) async
    /// Queue these conversations to be sent.
    func enqueueSaves(_ ids: [UUID]) async
    /// Queue these deletions to be sent.
    func enqueueDeletions(_ ids: [UUID]) async
    /// Send what is queued and fetch what changed.
    func syncNow() async
    func stop() async
    /// Queue the settings record (the MCP server list) to be sent.
    func enqueueSettings() async
}

public extension AssistantChatRemote {
    func enqueueSettings() async {}
}

/// Watches every `AssistantStore` write in the process, so the sync can mark
/// conversations dirty without the chat engine knowing about it.
public enum AssistantStoreObserver {
    public enum Change: Equatable, Sendable {
        case saved(UUID)
        case deleted(UUID)
        case deletedAll([UUID])
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (Change) -> Void)?
    nonisolated(unsafe) private static var muted = 0

    public static func install(_ handler: (@Sendable (Change) -> Void)?) {
        lock.withLock { Self.handler = handler }
    }

    static func notify(_ change: Change) {
        let handler = lock.withLock { muted > 0 ? nil : Self.handler }
        handler?(change)
    }

    /// Writes that come from the remote side are not echoed back to it.
    static func muting<T>(_ body: () throws -> T) rethrows -> T {
        lock.withLock { muted += 1 }
        defer { lock.withLock { muted -= 1 } }
        return try body()
    }
}

public final class AssistantChatSync: @unchecked Sendable {
    public let store: AssistantStore
    private let remote: any AssistantChatRemote
    private let lock = NSLock()
    private var tombstones: [UUID: Date]

    /// How long a deletion is remembered. Upstream keeps tombstones for 30 days.
    public static let tombstoneLifetime: TimeInterval = 30 * 24 * 3600

    public init(store: AssistantStore, remote: any AssistantChatRemote, now: Date = Date()) {
        self.store = store
        self.remote = remote
        let loaded = (try? Data(contentsOf: Self.tombstoneURL(store)))
            .flatMap { try? JSONDecoder().decode([UUID: Date].self, from: $0) } ?? [:]
        tombstones = loaded.filter { now.timeIntervalSince($0.value) < Self.tombstoneLifetime }
    }

    /// Starts the remote and installs the store observer.
    public func start() async {
        AssistantStoreObserver.install { [weak self] change in
            guard let self else { return }
            Task { await self.localChange(change) }
        }
        await remote.start(self)
        await remote.syncNow()
    }

    public func stop() async {
        AssistantStoreObserver.install(nil)
        await remote.stop()
    }

    /// Settings that travel with the chats as one extra record (the MCP
    /// server list); set before `start`.
    public var settings: (any AssistantSyncedSettings)? {
        get { lock.withLock { _settings } }
        set { lock.withLock { _settings = newValue } }
    }
    private var _settings: (any AssistantSyncedSettings)?

    /// The settings changed on this device.
    public func settingsChanged() async {
        await remote.enqueueSettings()
    }

    /// Sends what is waiting and fetches what changed, now.
    public func syncNow() async {
        await remote.syncNow()
    }

    // MARK: Local side

    public func localChange(_ change: AssistantStoreObserver.Change) async {
        switch change {
        case let .saved(id):
            await remote.enqueueSaves([id])
        case let .deleted(id):
            remember([id])
            await remote.enqueueDeletions([id])
        case let .deletedAll(ids):
            remember(ids)
            await remote.enqueueDeletions(ids)
        }
    }

    /// Everything, for the first sync and after the remote side was reset.
    public func everything() -> (saves: [UUID], deletions: [UUID]) {
        (store.list().map(\.id), lock.withLock { Array(tombstones.keys) })
    }

    // MARK: What the remote side asks

    /// The conversation to send, or nil when it is gone (then nothing is sent).
    public func payload(for id: UUID) -> Data? {
        guard !isTombstoned(id), let conversation = try? store.load(id) else { return nil }
        return try? Self.encoder.encode(conversation)
    }

    /// A conversation from another device. Returns false when it was refused
    /// (unreadable, or deleted here) so the remote side can delete it there.
    @discardableResult
    public func applyRemote(_ payload: Data) -> Bool {
        guard let incoming = try? JSONDecoder().decode(AssistantConversation.self, from: payload) else { return false }
        guard !isTombstoned(incoming.id) else { return false }
        let merged = (try? store.load(incoming.id)).map { Self.merge($0, incoming) } ?? incoming
        AssistantStoreObserver.muting { try? store.save(merged) }
        return true
    }

    /// Deleted on another device.
    public func applyRemoteDeletion(_ id: UUID) {
        remember([id])
        AssistantStoreObserver.muting { try? store.delete(id) }
    }

    /// Whether the local copy differs from what came in, so it must go back up
    /// (after a merge that kept messages the other side lacked).
    public func needsUpload(after payload: Data) -> Bool {
        guard let incoming = try? JSONDecoder().decode(AssistantConversation.self, from: payload),
              let local = try? store.load(incoming.id)
        else { return false }
        return local != incoming
    }

    // MARK: Merge

    /// Upstream merges Message records by id; a conversation here is merged
    /// the same way. Messages present on either side are kept, in time
    /// order; for a message on both sides the later edit (more parts, or the
    /// newer side's copy) wins. The newer side keeps its title and context.
    public static func merge(_ local: AssistantConversation, _ remote: AssistantConversation) -> AssistantConversation {
        let newer = remote.updatedAt > local.updatedAt ? remote : local
        let older = newer == remote ? local : remote
        var byID: [UUID: AssistantMessage] = [:]
        for message in older.messages { byID[message.id] = message }
        for message in newer.messages { byID[message.id] = message }
        var merged = newer
        merged.messages = byID.values.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        merged.createdAt = min(local.createdAt, remote.createdAt)
        merged.updatedAt = max(local.updatedAt, remote.updatedAt)
        merged.grantedScopes = local.grantedScopes.union(remote.grantedScopes)
        if merged.title.isEmpty { merged.title = older.title }
        if merged.titleSource == nil, older.titleSource != nil {
            merged.title = older.title
            merged.titleSource = older.titleSource
            merged.category = older.category
        }
        merged.compaction = [local.compaction, remote.compaction].compactMap { $0 }.max { $0.createdAt < $1.createdAt }
        return merged
    }

    // MARK: Tombstones

    public func isTombstoned(_ id: UUID) -> Bool {
        lock.withLock { tombstones[id] != nil }
    }

    private func remember(_ ids: [UUID], now: Date = Date()) {
        let snapshot: [UUID: Date] = lock.withLock {
            for id in ids { tombstones[id] = now }
            return tombstones
        }
        try? FileManager.default.createDirectory(
            at: Self.tombstoneURL(store).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? JSONEncoder().encode(snapshot).write(to: Self.tombstoneURL(store), options: .atomic)
    }

    /// Next to the conversations, outside the folder the store lists and clears.
    static func tombstoneURL(_ store: AssistantStore) -> URL {
        store.directory.deletingLastPathComponent()
            .appendingPathComponent("\(store.directory.lastPathComponent)-sync", isDirectory: true)
            .appendingPathComponent("tombstones.json")
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}
