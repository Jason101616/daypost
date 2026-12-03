import CoreGraphics
import XCTest
@testable import LocalJournalCore

/// In-memory stand-in for the CloudKit placeholder zone, shared by two
/// simulated devices.
private actor FakePlaceholderCloud: MediaPlaceholderRemoteStore {
    private(set) var records: [MediaPlaceholderKey: Data] = [:]
    private(set) var fetchCalls = 0
    private(set) var fetchedKeyCount = 0
    private(set) var saveCalls = 0
    var failSaves = false

    func setFailSaves(_ value: Bool) { failSaves = value }

    func fetchPlaceholders(for keys: [MediaPlaceholderKey]) async -> [MediaPlaceholderKey: Data] {
        fetchCalls += 1
        fetchedKeyCount += keys.count
        return records.filter { keys.contains($0.key) }
    }

    func savePlaceholders(_ placeholders: [MediaPlaceholderKey: Data]) async -> Set<MediaPlaceholderKey> {
        saveCalls += 1
        guard !failSaves else { return [] }
        for (key, hash) in placeholders where records[key] == nil {
            records[key] = hash
        }
        // Like CloudKit's serverRecordChanged: an existing record counts as stored.
        return Set(placeholders.keys)
    }
}

final class MediaPlaceholderSyncEngineTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPlaceholderSyncEngineTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func device(
        _ name: String,
        cloud: FakePlaceholderCloud?,
        fetchDelay: UInt64 = 0
    ) -> MediaPlaceholderSyncEngine {
        MediaPlaceholderSyncEngine(
            cache: MediaPlaceholderCache(fileURL: directory.appendingPathComponent("\(name).json")),
            remoteStore: { cloud },
            uploadDelayNanoseconds: 60_000_000_000, // tests flush explicitly
            fetchDelayNanoseconds: fetchDelay
        )
    }

    /// A 120×80 photo: red left half, blue right half.
    private func splitPhoto() throws -> CGImage {
        let width = 120, height = 80
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if x < width / 2 {
                    pixels[i] = 220; pixels[i + 1] = 30; pixels[i + 2] = 30
                } else {
                    pixels[i] = 30; pixels[i + 1] = 40; pixels[i + 2] = 220
                }
                pixels[i + 3] = 255
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        var out = [UInt8](repeating: 0, count: 4)
        let ok = out.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return true
        }
        XCTAssertTrue(ok)
        return (Int(out[0]), Int(out[1]), Int(out[2]))
    }

    // MARK: - Two-device flow

    func testDeviceAUploadsAndDeviceBPaintsRecognisableBlur() async throws {
        let cloud = FakePlaceholderCloud()
        let iPhone = device("iphone", cloud: cloud)
        let mac = device("mac", cloud: cloud)
        let photo = try splitPhoto()
        let hash = try XCTUnwrap(ThumbHashImage.hash(for: photo))
        XCTAssertLessThanOrEqual(hash.count, 25)

        // iPhone shows the photo in an entry, records and uploads its blur.
        let needs = await iPhone.needsRecording(cloudIdentifier: "cloud-split")
        XCTAssertTrue(needs)
        await iPhone.record(hash: hash, cloudIdentifier: "cloud-split")
        await iPhone.flushUploads()
        let stored = await cloud.records.count
        XCTAssertEqual(stored, 1)

        // Mac's Photos library does not have the photo yet: it asks the cloud.
        let fetched = await mac.hash(cloudIdentifier: "cloud-split")
        XCTAssertEqual(fetched, hash)
        let blur = try XCTUnwrap(ThumbHashImage.image(for: try XCTUnwrap(fetched)))
        XCTAssertGreaterThan(blur.width, blur.height, "landscape photo stays landscape")

        let left = try pixel(blur, x: 3, y: blur.height / 2)
        let right = try pixel(blur, x: blur.width - 4, y: blur.height / 2)
        XCTAssertGreaterThan(left.r, left.b + 60, "left of the blur reads red")
        XCTAssertGreaterThan(right.b, right.r + 60, "right of the blur reads blue")
    }

    func testDeviceBServesRepeatLookupsFromItsCache() async throws {
        let cloud = FakePlaceholderCloud()
        let iPhone = device("iphone", cloud: cloud)
        let mac = device("mac", cloud: cloud)
        await iPhone.record(hash: Data([1, 2, 3, 4, 5]), cloudIdentifier: "cloud-1")
        await iPhone.flushUploads()

        _ = await mac.hash(cloudIdentifier: "cloud-1")
        let second = await mac.hash(cloudIdentifier: "cloud-1")
        XCTAssertEqual(second, Data([1, 2, 3, 4, 5]))
        let calls = await cloud.fetchCalls
        XCTAssertEqual(calls, 1)
    }

    func testMissingPlaceholderIsNotRefetchedWhileScrolling() async {
        let cloud = FakePlaceholderCloud()
        let mac = device("mac", cloud: cloud)
        let first = await mac.hash(cloudIdentifier: "never-uploaded")
        let second = await mac.hash(cloudIdentifier: "never-uploaded")
        XCTAssertNil(first)
        XCTAssertNil(second)
        let calls = await cloud.fetchCalls
        XCTAssertEqual(calls, 1)
    }

    func testConcurrentTileLookupsShareOneRemoteRequest() async {
        let cloud = FakePlaceholderCloud()
        let iPhone = device("iphone", cloud: cloud)
        for i in 0..<6 {
            await iPhone.record(hash: Data([UInt8(i), 9, 9, 9, 9]), cloudIdentifier: "cloud-\(i)")
        }
        await iPhone.flushUploads()

        let mac = device("mac", cloud: cloud, fetchDelay: 50_000_000)
        let results = await withTaskGroup(of: Data?.self) { group in
            for i in 0..<6 {
                group.addTask { await mac.hash(cloudIdentifier: "cloud-\(i)") }
            }
            var collected: [Data?] = []
            for await result in group { collected.append(result) }
            return collected
        }
        XCTAssertEqual(results.compactMap { $0 }.count, 6)
        let calls = await cloud.fetchCalls
        XCTAssertEqual(calls, 1, "a screenful of tiles is one CloudKit request")
    }

    // MARK: - Upload behaviour

    func testRecordingIsOncePerSessionAndNotReuploadedAfterRelaunch() async throws {
        let cloud = FakePlaceholderCloud()
        let cacheURL = directory.appendingPathComponent("iphone.json")
        let first = MediaPlaceholderSyncEngine(
            cache: MediaPlaceholderCache(fileURL: cacheURL),
            remoteStore: { cloud },
            uploadDelayNanoseconds: 60_000_000_000,
            fetchDelayNanoseconds: 0
        )
        await first.record(hash: Data([7, 7, 7, 7, 7]), cloudIdentifier: "cloud-r")
        let needsAgain = await first.needsRecording(cloudIdentifier: "cloud-r")
        XCTAssertFalse(needsAgain)
        await first.flushUploads()
        var saves = await cloud.saveCalls
        XCTAssertEqual(saves, 1)

        // Relaunch: a fresh engine reads the same cache file.
        let cache = MediaPlaceholderCache(fileURL: cacheURL)
        _ = await cache.hash(for: try XCTUnwrap(MediaPlaceholderKey(cloudIdentifier: "cloud-r")))
        let relaunched = MediaPlaceholderSyncEngine(
            cache: MediaPlaceholderCache(fileURL: cacheURL),
            remoteStore: { cloud },
            uploadDelayNanoseconds: 60_000_000_000,
            fetchDelayNanoseconds: 0
        )
        // Give the first cache's debounced write a chance to land.
        try await Task.sleep(nanoseconds: 2_300_000_000)
        await relaunched.record(hash: Data([7, 7, 7, 7, 7]), cloudIdentifier: "cloud-r")
        await relaunched.flushUploads()
        saves = await cloud.saveCalls
        XCTAssertEqual(saves, 1, "an uploaded hash is not sent again after relaunch")
    }

    func testFailedUploadStaysPendingAndSucceedsLater() async {
        let cloud = FakePlaceholderCloud()
        await cloud.setFailSaves(true)
        let iPhone = device("iphone", cloud: cloud)
        await iPhone.record(hash: Data([5, 5, 5, 5, 5]), cloudIdentifier: "cloud-f")
        await iPhone.flushUploads()
        var stored = await cloud.records.count
        XCTAssertEqual(stored, 0)

        await cloud.setFailSaves(false)
        await iPhone.flushUploads()
        stored = await cloud.records.count
        XCTAssertEqual(stored, 1)
    }

    func testTwoDevicesUploadingTheSamePhotoKeepOneRecord() async {
        let cloud = FakePlaceholderCloud()
        let iPhone = device("iphone", cloud: cloud)
        let mac = device("mac", cloud: cloud)
        await iPhone.record(hash: Data([1, 1, 1, 1, 1]), cloudIdentifier: "cloud-both")
        await mac.record(hash: Data([1, 1, 1, 1, 2]), cloudIdentifier: "cloud-both")
        await iPhone.flushUploads()
        await mac.flushUploads()
        let records = await cloud.records
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.values.first, Data([1, 1, 1, 1, 1]), "first writer wins")
    }

    // MARK: - Degraded modes

    func testWithoutRemoteStoreEverythingStaysLocal() async {
        let offline = device("free", cloud: nil)
        await offline.record(hash: Data([3, 3, 3, 3, 3]), cloudIdentifier: "cloud-local")
        await offline.flushUploads()
        let cached = await offline.cachedHash(cloudIdentifier: "cloud-local")
        XCTAssertEqual(cached, Data([3, 3, 3, 3, 3]))
        let other = await offline.hash(cloudIdentifier: "cloud-elsewhere")
        XCTAssertNil(other)
    }

    func testPhotoNotYetInICloudIsSkipped() async {
        let cloud = FakePlaceholderCloud()
        let iPhone = device("iphone", cloud: cloud)
        await iPhone.record(hash: Data([4, 4, 4, 4, 4]), cloudIdentifier: nil)
        await iPhone.flushUploads()
        let stored = await cloud.records.count
        XCTAssertEqual(stored, 0)
        let needs = await iPhone.needsRecording(cloudIdentifier: nil)
        XCTAssertTrue(needs)
        let lookup = await iPhone.hash(cloudIdentifier: nil)
        XCTAssertNil(lookup)
    }

    func testCorruptRemoteHashDecodesToNoImage() {
        XCTAssertNil(ThumbHashImage.image(for: Data([0xFF, 0xFF, 0xFF, 0x07, 0x00])))
    }
}
