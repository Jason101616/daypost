import XCTest
@testable import LocalJournalCore

final class Phase1MediaRefMergeTests: XCTestCase {
    func testSameCountDiscoveryEnrichesMatchingReference() {
        let original = MediaRef(
            globalKey: "cloud:one",
            mediaType: .photo
        )
        let enriched = MediaRef(
            globalKey: "cloud:one",
            mediaType: .photo,
            filename: "IMG_0001.HEIC",
            pixelWidth: 4_032,
            pixelHeight: 3_024,
            latitude: 47.61,
            longitude: -122.33
        )

        let merged = JournalMediaRefMerge.merge([original, enriched])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.filename, "IMG_0001.HEIC")
        XCTAssertEqual(merged.first?.pixelWidth, 4_032)
        XCTAssertEqual(merged.first?.latitude, 47.61)
        XCTAssertNotEqual(merged, [original])
    }

    func testIdenticalRefreshProducesIdenticalCanonicalArray() {
        let ref = MediaRef(
            globalKey: "cloud:stable",
            mediaType: .video,
            filename: "clip.mov",
            pixelWidth: 1_920,
            pixelHeight: 1_080
        )
        XCTAssertEqual(JournalMediaRefMerge.merge([ref, ref]), [ref])
    }

    /// The refresh guard commits nothing when merging what Photos reports
    /// into the stored refs changes nothing, so a rediscovery in a different
    /// order, or a partial one, must not look like new metadata.
    func testRediscoveryInAnyOrderOrSubsetLeavesStoredRefsUnchanged() {
        let first = MediaRef(globalKey: "cloud:a", mediaType: .photo, filename: "a.heic")
        let second = MediaRef(globalKey: "cloud:b", mediaType: .video, filename: "b.mov")
        let third = MediaRef(globalKey: "cloud:c", mediaType: .photo, filename: "c.heic")
        let stored = [first, second, third]
        for discovered in [
            [third, second, first],
            [second],
            [first, third],
            [],
        ] {
            XCTAssertEqual(
                JournalMediaRefMerge.merge(stored + discovered),
                stored,
                "rediscovering \(discovered.map(\.filename)) changed the stored refs"
            )
        }
    }
}
