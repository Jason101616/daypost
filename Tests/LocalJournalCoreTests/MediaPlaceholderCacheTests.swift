import XCTest
@testable import LocalJournalCore

final class MediaPlaceholderCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPlaceholderCacheTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var fileURL: URL { directory.appendingPathComponent("cache.json") }
    private let sampleHash = Data([1, 2, 3, 4, 5, 6])

    func testKeyIsStableOpaqueAndRejectsEmptyIdentifier() throws {
        let a = try XCTUnwrap(MediaPlaceholderKey(cloudIdentifier: "ABC:001:XYZ"))
        let b = try XCTUnwrap(MediaPlaceholderKey(cloudIdentifier: "ABC:001:XYZ"))
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.rawValue.count, 64)
        XCTAssertFalse(a.rawValue.contains("ABC"))
        XCTAssertNil(MediaPlaceholderKey(cloudIdentifier: ""))
        XCTAssertNil(MediaPlaceholderKey(cloudIdentifier: nil))
        XCTAssertNil(MediaPlaceholderKey(rawValue: "not-a-digest"))
        XCTAssertEqual(MediaPlaceholderKey(rawValue: a.rawValue), a)
    }

    func testKeyComesFromRefCloudIdentifierOnly() {
        XCTAssertNil(MediaPlaceholderKey(ref: MediaRef(localIdentifier: "local-only")))
        XCTAssertNotNil(MediaPlaceholderKey(ref: MediaRef(cloudIdentifier: "cloud-1")))
    }

    func testLocalHashIsPendingUntilUploadedAndPersists() async throws {
        let key = try XCTUnwrap(MediaPlaceholderKey(cloudIdentifier: "cloud-1"))
        let cache = MediaPlaceholderCache(fileURL: fileURL)
        let needsUpload = await cache.storeLocal(sampleHash, for: key)
        XCTAssertTrue(needsUpload)
        var pending = await cache.pendingUploads(limit: 10)
        XCTAssertEqual(pending, [key: sampleHash])

        await cache.markUploaded([key])
        pending = await cache.pendingUploads(limit: 10)
        XCTAssertTrue(pending.isEmpty)
        let again = await cache.storeLocal(sampleHash, for: key)
        XCTAssertFalse(again)
        await cache.flush()

        let reloaded = MediaPlaceholderCache(fileURL: fileURL)
        let reloadedHash = await reloaded.hash(for: key)
        XCTAssertEqual(reloadedHash, sampleHash)
        let reloadedPending = await reloaded.pendingUploads(limit: 10)
        XCTAssertTrue(reloadedPending.isEmpty)
    }

    func testRemoteMissIsRetriedOnlyAfterInterval() async throws {
        let key = try XCTUnwrap(MediaPlaceholderKey(cloudIdentifier: "cloud-2"))
        let cache = MediaPlaceholderCache(fileURL: nil)
        let now = Date()
        var shouldFetch = await cache.shouldFetchRemotely(key, now: now)
        XCTAssertTrue(shouldFetch)
        await cache.recordRemote(found: [:], missing: [key], now: now)
        shouldFetch = await cache.shouldFetchRemotely(key, now: now.addingTimeInterval(60))
        XCTAssertFalse(shouldFetch)
        shouldFetch = await cache.shouldFetchRemotely(
            key,
            now: now.addingTimeInterval(MediaPlaceholderCache.missRetryInterval + 1)
        )
        XCTAssertTrue(shouldFetch)
    }

    func testRemoteHitIsCachedAndNeverReuploaded() async throws {
        let key = try XCTUnwrap(MediaPlaceholderKey(cloudIdentifier: "cloud-3"))
        let cache = MediaPlaceholderCache(fileURL: nil)
        await cache.recordRemote(found: [key: sampleHash], missing: [])
        let cached = await cache.hash(for: key)
        XCTAssertEqual(cached, sampleHash)
        let shouldFetch = await cache.shouldFetchRemotely(key)
        XCTAssertFalse(shouldFetch)
        let pending = await cache.pendingUploads(limit: 10)
        XCTAssertTrue(pending.isEmpty)
    }

    func testOversizedOrEmptyHashesAreIgnored() async throws {
        let key = try XCTUnwrap(MediaPlaceholderKey(cloudIdentifier: "cloud-4"))
        let cache = MediaPlaceholderCache(fileURL: nil)
        let stored = await cache.storeLocal(
            Data(repeating: 1, count: MediaPlaceholderCache.maximumHashBytes + 1),
            for: key
        )
        XCTAssertFalse(stored)
        await cache.recordRemote(found: [key: Data()], missing: [])
        let cached = await cache.hash(for: key)
        XCTAssertNil(cached)
    }
}
