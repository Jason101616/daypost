import Foundation

/// Platform-free placeholder sync: records hashes for photos this device can
/// show, batches uploads, and batches remote lookups for photos it cannot.
/// The app wraps it with PhotoKit and image conversion; tests drive it with
/// an in-memory store to simulate two devices.
public actor MediaPlaceholderSyncEngine {
    public typealias RemoteStoreProvider = @Sendable () -> (any MediaPlaceholderRemoteStore)?

    private let cache: MediaPlaceholderCache
    private let remoteStore: RemoteStoreProvider
    private let uploadDelayNanoseconds: UInt64
    private let fetchDelayNanoseconds: UInt64
    private let uploadBatchLimit: Int

    private var recordedThisSession: Set<MediaPlaceholderKey> = []
    private var uploadTask: Task<Void, Never>?
    private var fetchQueue: Set<MediaPlaceholderKey> = []
    private var fetchWaiters: [MediaPlaceholderKey: [CheckedContinuation<Data?, Never>]] = [:]
    private var fetchTask: Task<Void, Never>?

    public init(
        cache: MediaPlaceholderCache,
        remoteStore: @escaping RemoteStoreProvider = { MediaPlaceholderRemoteStoreRegistry.current },
        uploadDelayNanoseconds: UInt64 = 5_000_000_000,
        fetchDelayNanoseconds: UInt64 = 250_000_000,
        uploadBatchLimit: Int = 200
    ) {
        self.cache = cache
        self.remoteStore = remoteStore
        self.uploadDelayNanoseconds = uploadDelayNanoseconds
        self.fetchDelayNanoseconds = fetchDelayNanoseconds
        self.uploadBatchLimit = max(1, uploadBatchLimit)
    }

    /// True when this session has not yet recorded the photo. Photos with no
    /// known cloud identifier always answer true; `record` resolves them.
    public func needsRecording(cloudIdentifier: String?) -> Bool {
        guard let key = MediaPlaceholderKey(cloudIdentifier: cloudIdentifier) else { return true }
        return !recordedThisSession.contains(key)
    }

    /// Stores a hash for a photo this device displayed and schedules upload.
    /// Photos not yet in iCloud Photos (no cloud identifier) are skipped.
    public func record(hash: Data, cloudIdentifier: String?) async {
        guard let key = MediaPlaceholderKey(cloudIdentifier: cloudIdentifier),
              recordedThisSession.insert(key).inserted else { return }
        if await cache.storeLocal(hash, for: key) {
            scheduleUpload()
        }
    }

    /// Hash already on this device; never touches the network.
    public func cachedHash(cloudIdentifier: String?) async -> Data? {
        guard let key = MediaPlaceholderKey(cloudIdentifier: cloudIdentifier) else { return nil }
        return await cache.hash(for: key)
    }

    /// Hash from the local cache or, failing that, one batched remote lookup.
    public func hash(cloudIdentifier: String?) async -> Data? {
        guard let key = MediaPlaceholderKey(cloudIdentifier: cloudIdentifier) else { return nil }
        if let hash = await cache.hash(for: key) { return hash }
        guard remoteStore() != nil, await cache.shouldFetchRemotely(key) else { return nil }
        return await withCheckedContinuation { continuation in
            fetchWaiters[key, default: []].append(continuation)
            fetchQueue.insert(key)
            scheduleFetch()
        }
    }

    /// Uploads everything pending now (tests, and app backgrounding).
    public func flushUploads() async {
        uploadTask?.cancel()
        uploadTask = nil
        await runUpload(reschedule: false)
    }

    private func scheduleFetch() {
        guard fetchTask == nil else { return }
        let delay = fetchDelayNanoseconds
        fetchTask = Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            await runFetch()
        }
    }

    private func runFetch() async {
        let keys = Array(fetchQueue)
        fetchQueue.removeAll()
        fetchTask = nil
        guard !keys.isEmpty else { return }
        let found = await remoteStore()?.fetchPlaceholders(for: keys) ?? [:]
        await cache.recordRemote(found: found, missing: keys.filter { found[$0] == nil })
        for key in keys {
            let waiters = fetchWaiters.removeValue(forKey: key) ?? []
            waiters.forEach { $0.resume(returning: found[key]) }
        }
        if !fetchQueue.isEmpty { scheduleFetch() }
    }

    private func scheduleUpload() {
        guard uploadTask == nil, remoteStore() != nil else { return }
        let delay = uploadDelayNanoseconds
        uploadTask = Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return }
            await runUpload(reschedule: true)
        }
    }

    private func runUpload(reschedule: Bool) async {
        defer { if reschedule { uploadTask = nil } }
        guard let store = remoteStore() else { return }
        while true {
            let pending = await cache.pendingUploads(limit: uploadBatchLimit)
            guard !pending.isEmpty else { return }
            let stored = await store.savePlaceholders(pending)
            await cache.markUploaded(stored)
            // Stop on partial failure; the rest stay pending for next time.
            guard stored.count == pending.count else { return }
        }
    }
}
