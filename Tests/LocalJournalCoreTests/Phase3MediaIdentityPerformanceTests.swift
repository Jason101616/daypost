import XCTest
@testable import LocalJournalCore

final class Phase3MediaIdentityPerformanceTests: XCTestCase {
    func testDeviceScopedLocalIdentifiersNeverCollideAcrossDevices() {
        let deviceA = "device-a"
        let deviceB = "device-b"
        let first = MediaRef(
            localIdentifier: "same-local-id",
            originDeviceID: deviceA,
            mediaType: .photo,
            deviceIdentifiers: [
                deviceA: MediaDeviceIdentifier(
                    localIdentifier: "same-local-id",
                    displayName: "A"
                ),
            ]
        )
        let second = MediaRef(
            localIdentifier: "same-local-id",
            originDeviceID: deviceB,
            mediaType: .photo,
            deviceIdentifiers: [
                deviceB: MediaDeviceIdentifier(
                    localIdentifier: "same-local-id",
                    displayName: "B"
                ),
            ]
        )

        XCTAssertFalse(first.representsSameMedia(as: second))
        XCTAssertEqual(MediaPreviewSelector.previewRefs(from: [first, second]).count, 2)
        XCTAssertEqual(JournalMediaRefMerge.merge([first, second]).count, 2)
    }

    func testIdentityIndexMergesTransitiveBridgeWithoutQuadraticScan() {
        let globalOnly = MediaRef(
            globalKey: "cloud:shared-cloud-id",
            mediaType: .photo,
            filename: "first.heic"
        )
        let bridge = MediaRef(
            globalKey: "cloud:shared-cloud-id",
            cloudIdentifier: "shared-cloud-id",
            mediaType: .photo,
            pixelWidth: 4_032
        )
        let cloudOnly = MediaRef(
            cloudIdentifier: "shared-cloud-id",
            mediaType: .photo,
            pixelHeight: 3_024
        )

        let merged = JournalMediaRefMerge.merge([globalOnly, cloudOnly, bridge])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.cloudIdentifier, "shared-cloud-id")
        XCTAssertEqual(merged.first?.pixelWidth, 4_032)
        XCTAssertEqual(merged.first?.pixelHeight, 3_024)
    }

    func testPreviewSequenceDeduplicatesTransitiveAliasesAndIndexesEveryStableKey() {
        let globalOnly = MediaRef(
            globalKey: "cloud:preview-bridge",
            mediaType: .photo,
            filename: "global.heic"
        )
        let cloudOnly = MediaRef(
            cloudIdentifier: "preview-bridge",
            mediaType: .photo,
            filename: "cloud.heic"
        )
        let bridge = MediaRef(
            globalKey: "cloud:preview-bridge",
            cloudIdentifier: "preview-bridge",
            mediaType: .photo,
            filename: "bridge.heic"
        )

        let sequence = MediaPreviewSequence(refs: [globalOnly, cloudOnly, bridge])

        XCTAssertEqual(sequence.count, 1)
        XCTAssertEqual(sequence.index(of: globalOnly), 0)
        XCTAssertEqual(sequence.index(of: cloudOnly), 0)
        XCTAssertEqual(sequence.index(of: bridge), 0)
    }

    func testChronologicalPreviewSequencePreservesBridgeAliasesAndRicherRef() {
        let later = MediaRef(
            globalKey: "cloud:later",
            creationDate: Date(timeIntervalSince1970: 200),
            mediaType: .photo
        )
        let globalOnly = MediaRef(
            globalKey: "legacy-sorted-bridge",
            creationDate: Date(timeIntervalSince1970: 100),
            mediaType: .photo,
            filename: "global.heic"
        )
        let cloudOnly = MediaRef(
            cloudIdentifier: "current-cloud-identifier",
            creationDate: Date(timeIntervalSince1970: 100),
            mediaType: .photo,
            pixelHeight: 3_024
        )
        let bridge = MediaRef(
            globalKey: "legacy-sorted-bridge",
            cloudIdentifier: "current-cloud-identifier",
            creationDate: Date(timeIntervalSince1970: 100),
            mediaType: .photo,
            pixelWidth: 4_032
        )

        let sequence = MediaPreviewSequence.chronologicallySorted(
            refs: [later, globalOnly, cloudOnly, bridge]
        )

        XCTAssertEqual(sequence.count, 2)
        XCTAssertEqual(sequence.index(of: globalOnly), 0)
        XCTAssertEqual(sequence.index(of: cloudOnly), 0)
        XCTAssertEqual(sequence.index(of: bridge), 0)
        XCTAssertEqual(sequence.index(of: later), 1)
        XCTAssertEqual(
            sequence.ref(at: 0)?.cloudIdentifier,
            "current-cloud-identifier"
        )
        XCTAssertEqual(sequence.ref(at: 0)?.pixelWidth, 4_032)
        XCTAssertEqual(sequence.ref(at: 0)?.pixelHeight, 3_024)
    }

    func testPreviewSequenceSupportsRapidReverseNavigationWithoutRescanning() throws {
        let refs = (0..<500).map { index in
            MediaRef(globalKey: "cloud:rapid-reverse-\(index)", mediaType: .photo)
        }
        let sequence = MediaPreviewSequence(refs: refs)
        var index = 250

        for offset in [1, -1, 1, 1, -1, -1, 1, -1] {
            index += offset
            let ref = try XCTUnwrap(sequence.ref(at: index))
            XCTAssertEqual(sequence.index(of: ref), index)
        }

        XCTAssertEqual(index, 250)
    }

    func testPreviewGenerationFenceRejectsOutOfOrderCompletion() {
        let first = MediaRef(globalKey: "cloud:fence-first", mediaType: .photo)
        let second = MediaRef(globalKey: "cloud:fence-second", mediaType: .photo)
        var fence = MediaPreviewGenerationFence(initialStableKey: first.stableKey)
        let firstToken = fence.currentToken
        let secondToken = fence.advance(to: second.stableKey)

        XCTAssertFalse(fence.accepts(firstToken))
        XCTAssertTrue(fence.accepts(secondToken))

        let returnedToFirstToken = fence.advance(to: first.stableKey)
        XCTAssertFalse(fence.accepts(firstToken), "An older request for the same ref must remain stale.")
        XCTAssertFalse(fence.accepts(secondToken))
        XCTAssertTrue(fence.accepts(returnedToFirstToken))
    }

    func testPreviewSequence2500And10000RefBuildBudgets() {
        let refs = (0..<10_000).map { index in
            MediaRef(
                globalKey: "cloud:preview-sequence-performance-\(index)",
                cloudIdentifier: "preview-sequence-performance-\(index)",
                creationDate: Date(timeIntervalSince1970: Double(index)),
                mediaType: index.isMultiple(of: 9) ? .video : .photo
            )
        }

        _ = MediaPreviewSequence.chronologicallySorted(
            refs: Array(refs.prefix(2_500))
        )
        _ = MediaPreviewSequence.chronologicallySorted(refs: refs)
        var smallDurations: [Duration] = []
        var largeDurations: [Duration] = []
        for _ in 0..<20 {
            var started = ContinuousClock.now
            let small = MediaPreviewSequence.chronologicallySorted(
                refs: Array(refs.prefix(2_500))
            )
            XCTAssertEqual(small.count, 2_500)
            XCTAssertEqual(small.index(of: refs[2_499]), 2_499)
            smallDurations.append(started.duration(to: .now))

            started = .now
            let large = MediaPreviewSequence.chronologicallySorted(refs: refs)
            XCTAssertEqual(large.count, 10_000)
            XCTAssertEqual(large.index(of: refs[9_999]), 9_999)
            largeDurations.append(started.duration(to: .now))
        }

        XCTAssertLessThan(
            percentile95(smallDurations),
            .milliseconds(30),
            "Chronological MediaPreviewSequence exceeded the 2,500-ref p95 budget."
        )
        XCTAssertLessThan(
            percentile95(largeDurations),
            .milliseconds(120),
            "Chronological MediaPreviewSequence exceeded the 10,000-ref p95 budget."
        )
    }

    func test2500RefSelectionAndMergeMeetTwentyMillisecondBudget() {
        let refs = (0..<2_500).map { index in
            MediaRef(
                globalKey: "cloud:performance-\(index)",
                creationDate: Date(timeIntervalSince1970: Double(index)),
                mediaType: index.isMultiple(of: 9) ? .video : .photo,
                duration: index.isMultiple(of: 9) ? 5 : nil,
                filename: "IMG_\(index).HEIC",
                pixelWidth: index.isMultiple(of: 3) ? 4_032 : 3_024,
                pixelHeight: index.isMultiple(of: 3) ? 3_024 : 4_032
            )
        }

        _ = MediaPreviewSelector.previewRefs(from: refs, maxCount: 5)
        _ = JournalMediaRefMerge.merge(refs)
        var selectionDurations: [Duration] = []
        var mergeDurations: [Duration] = []
        for _ in 0..<40 {
            var started = ContinuousClock.now
            XCTAssertEqual(
                MediaPreviewSelector.previewRefs(from: refs, maxCount: 5).count,
                5
            )
            selectionDurations.append(started.duration(to: .now))

            started = .now
            XCTAssertEqual(JournalMediaRefMerge.merge(refs).count, 2_500)
            mergeDurations.append(started.duration(to: .now))
        }

        XCTAssertLessThan(
            percentile95(selectionDurations),
            .milliseconds(20),
            "MediaPreviewSelector exceeded the 2,500-ref p95 budget."
        )
        XCTAssertLessThan(
            percentile95(mergeDurations),
            .milliseconds(20),
            "JournalMediaRefMerge exceeded the 2,500-ref p95 budget."
        )
    }

    func test2500VisibleRefsMeetTwentyMillisecondBudget() throws {
        let refs = (0..<2_500).map { index in
            MediaRef(
                globalKey: "cloud:visible-performance-\(index)",
                creationDate: Date(timeIntervalSince1970: Double(index)),
                mediaType: index.isMultiple(of: 9) ? .video : .photo,
                filename: "IMG_\(index).HEIC",
                pixelWidth: 4_032,
                pixelHeight: 3_024
            )
        }
        let hiddenRefs = stride(from: 0, to: refs.count, by: 10).map { refs[$0] }
        let entry = JournalEntry(
            date: Date(timeIntervalSince1970: 1_700_000_000),
            sidecar: JournalSidecar(
                date: "2023-11-14",
                pinnedMedia: Array(refs.prefix(25)),
                hiddenMedia: hiddenRefs,
                mediaRefs: refs
            )
        )

        XCTAssertEqual(entry.visibleMediaRefs.count, 2_250)
        var durations: [Duration] = []
        for _ in 0..<40 {
            let started = ContinuousClock.now
            XCTAssertEqual(entry.visibleMediaRefs.count, 2_250)
            durations.append(started.duration(to: .now))
        }

        XCTAssertLessThan(
            percentile95(durations),
            .milliseconds(20),
            "JournalEntry.visibleMediaRefs exceeded the 2,500-ref p95 budget."
        )
    }

    private func percentile95(_ durations: [Duration]) -> Duration {
        let ordered = durations.sorted()
        guard !ordered.isEmpty else {
            XCTFail("A performance sample set cannot be empty.")
            return .zero
        }
        let nearestRank = (ordered.count * 95 + 99) / 100
        return ordered[nearestRank - 1]
    }
}
