import Foundation
import XCTest
@testable import LocalJournalCloudKit

final class Phase6CloudKitAssetIntegrityTests: XCTestCase {
    private var fixtureRootURL: URL!

    override func setUpWithError() throws {
        fixtureRootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "LocalJournal-Phase6AssetIntegrity-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: fixtureRootURL,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        if let fixtureRootURL {
            try? FileManager.default.removeItem(at: fixtureRootURL)
        }
        fixtureRootURL = nil
    }

    func testManifestStreamsEmptyExactBoundaryBoundaryPlusOneAndMultipleChunks() throws {
        let verifier = makeVerifier(chunkByteCount: 4)
        let cases: [(bytes: Data, expectedChunkSizes: [Int])] = [
            (Data(), []),
            (Data("abcd".utf8), [4]),
            (Data("abcde".utf8), [4, 1]),
            (Data("abcdefghijkl".utf8), [4, 4, 4]),
        ]

        for (index, item) in cases.enumerated() {
            let fileURL = try write(item.bytes, named: "boundary-\(index).asset")
            let manifest = try verifier.makeManifest(for: fileURL)

            XCTAssertEqual(manifest.byteCount, Int64(item.bytes.count))
            XCTAssertEqual(manifest.chunkCount, item.expectedChunkSizes.count)
            XCTAssertEqual(
                manifest.chunks.map(\.byteCount),
                item.expectedChunkSizes
            )
            XCTAssertEqual(try verifier.verify(fileAt: fileURL, against: manifest), manifest)
        }
    }

    func testWholeFileAndOrderedPerChunkDigestsAreStableAndOrderSensitive() throws {
        let verifier = makeVerifier(chunkByteCount: 4)
        let firstURL = try write(Data("AAAABBBB".utf8), named: "first.asset")
        let secondURL = try write(Data("BBBBAAAA".utf8), named: "second.asset")

        let first = try verifier.makeManifest(for: firstURL)
        let repeated = try verifier.makeManifest(for: firstURL)
        let second = try verifier.makeManifest(for: secondURL)

        XCTAssertEqual(first, repeated)
        XCTAssertEqual(first.chunks.map(\.sha256), second.chunks.map(\.sha256).reversed())
        XCTAssertNotEqual(first.wholeFileSHA256, second.wholeFileSHA256)
        XCTAssertNotEqual(first.orderedChunkRootSHA256, second.orderedChunkRootSHA256)
        XCTAssertTrue(first.wholeFileSHA256.allSatisfy(\.isHexDigit))
        XCTAssertEqual(first.wholeFileSHA256.count, 64)
    }

    func testMissingChunkFailsClosed() throws {
        let (verifier, fileURL, manifest) = try makeThreeChunkFixture()
        let malformed = replacing(
            manifest,
            chunks: Array(manifest.chunks.dropLast())
        )

        assertAssetError(.missingChunk(ordinal: 2)) {
            _ = try verifier.verify(fileAt: fileURL, against: malformed)
        }
    }

    func testDuplicateChunkFailsClosed() throws {
        let (verifier, fileURL, manifest) = try makeThreeChunkFixture()
        let malformed = replacing(
            manifest,
            chunks: manifest.chunks + [try XCTUnwrap(manifest.chunks.last)]
        )

        assertAssetError(.duplicateChunk(ordinal: 2)) {
            _ = try verifier.verify(fileAt: fileURL, against: malformed)
        }
    }

    func testReorderedChunksFailClosed() throws {
        let (verifier, fileURL, manifest) = try makeThreeChunkFixture()
        var chunks = manifest.chunks
        chunks.swapAt(0, 1)

        assertAssetError(.chunkOrderMismatch(expected: 0, actual: 1)) {
            _ = try verifier.verify(
                fileAt: fileURL,
                against: replacing(manifest, chunks: chunks)
            )
        }
    }

    func testTamperedFileBytesFailClosed() throws {
        let verifier = makeVerifier(chunkByteCount: 4)
        let fileURL = try write(Data("AAAABBBB".utf8), named: "tampered.asset")
        let manifest = try verifier.makeManifest(for: fileURL)
        try Data("AAAACBBB".utf8).write(to: fileURL)

        assertAssetError(.chunkDigestMismatch(ordinal: 1)) {
            _ = try verifier.verify(fileAt: fileURL, against: manifest)
        }
    }

    func testWrongChunkSizeFailsClosed() throws {
        let (verifier, fileURL, manifest) = try makeThreeChunkFixture()
        let original = try XCTUnwrap(manifest.chunks.first)
        let malformedChunk = CloudKitAssetChunkDigest(
            ordinal: original.ordinal,
            byteCount: original.byteCount - 1,
            sha256: original.sha256
        )

        assertAssetError(
            .chunkByteCountMismatch(
                ordinal: 0,
                advertised: original.byteCount - 1,
                actual: original.byteCount
            )
        ) {
            _ = try verifier.verify(
                fileAt: fileURL,
                against: replacingFirstChunk(manifest, with: malformedChunk)
            )
        }
    }

    func testWrongChunkHashFailsClosed() throws {
        let (verifier, fileURL, manifest) = try makeThreeChunkFixture()
        let original = try XCTUnwrap(manifest.chunks.first)
        let malformedChunk = CloudKitAssetChunkDigest(
            ordinal: original.ordinal,
            byteCount: original.byteCount,
            sha256: String(repeating: "f", count: 64)
        )

        assertAssetError(.chunkDigestMismatch(ordinal: 0)) {
            _ = try verifier.verify(
                fileAt: fileURL,
                against: replacingFirstChunk(manifest, with: malformedChunk)
            )
        }
    }

    func testWrongWholeFileHashFailsClosed() throws {
        let (verifier, fileURL, manifest) = try makeThreeChunkFixture()
        let malformed = replacing(
            manifest,
            wholeFileSHA256: String(repeating: "f", count: 64)
        )

        assertAssetError(.wholeFileDigestMismatch) {
            _ = try verifier.verify(fileAt: fileURL, against: malformed)
        }
    }

    func testWrongOrderedChunkRootFailsClosed() throws {
        let (verifier, fileURL, manifest) = try makeThreeChunkFixture()
        let malformed = replacing(
            manifest,
            orderedChunkRootSHA256: String(repeating: "e", count: 64)
        )

        assertAssetError(.orderedChunkRootDigestMismatch) {
            _ = try verifier.verify(fileAt: fileURL, against: malformed)
        }
    }

    func testAdvertisedByteBoundRejectsBeforeAnyFilesystemRead() throws {
        let verifier = makeVerifier(
            maximumFileByteCount: 8,
            maximumChunkCount: 2,
            chunkByteCount: 4
        )
        let missingURL = fixtureRootURL.appendingPathComponent("missing-secret.asset")
        let manifest = syntheticManifest(byteCount: 9, chunkCount: 1)

        assertAssetError(.fileByteCountExceedsLimit(advertised: 9, limit: 8)) {
            _ = try verifier.verify(fileAt: missingURL, against: manifest)
        }
    }

    func testAdvertisedChunkCountBoundRejectsBeforeAnyFilesystemRead() throws {
        let verifier = makeVerifier(
            maximumFileByteCount: 20,
            maximumChunkCount: 2,
            chunkByteCount: 4
        )
        let missingURL = fixtureRootURL.appendingPathComponent("missing-secret.asset")
        let manifest = syntheticManifest(byteCount: 12, chunkCount: 3)

        assertAssetError(.chunkCountExceedsLimit(advertised: 3, limit: 2)) {
            _ = try verifier.verify(fileAt: missingURL, against: manifest)
        }
    }

    func testSymlinkNonregularAndHardlinkInputsFailClosed() throws {
        let verifier = makeVerifier(chunkByteCount: 4)
        let sourceURL = try write(Data("asset".utf8), named: "source.asset")
        let manifest = try verifier.makeManifest(for: sourceURL)

        let symlinkURL = fixtureRootURL.appendingPathComponent("alias.asset")
        try FileManager.default.createSymbolicLink(
            at: symlinkURL,
            withDestinationURL: sourceURL
        )
        assertAssetError(.symbolicLinkRejected) {
            _ = try verifier.verify(fileAt: symlinkURL, against: manifest)
        }

        let directoryURL = fixtureRootURL.appendingPathComponent(
            "directory.asset",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: false
        )
        assertAssetError(.nonRegularFileRejected) {
            _ = try verifier.verify(fileAt: directoryURL, against: manifest)
        }

        let hardlinkURL = fixtureRootURL.appendingPathComponent("hardlink.asset")
        try FileManager.default.linkItem(at: sourceURL, to: hardlinkURL)
        assertAssetError(.hardLinkRejected(linkCount: 2)) {
            _ = try verifier.verify(fileAt: sourceURL, against: manifest)
        }
        assertAssetError(.hardLinkRejected(linkCount: 2)) {
            _ = try verifier.verify(fileAt: hardlinkURL, against: manifest)
        }
    }

    func testPathReplacementAfterOpenFailsClosed() throws {
        let fileURL = try write(Data("AAAABBBB".utf8), named: "replace.asset")
        let baseline = try makeVerifier(chunkByteCount: 4).makeManifest(for: fileURL)
        let movedURL = fixtureRootURL.appendingPathComponent("opened-original.asset")
        var hookCallCount = 0
        let verifier = CloudKitAssetIntegrityVerifier(
            bounds: makeBounds(chunkByteCount: 4),
            afterFileOpenBeforeRead: {
                hookCallCount += 1
                try FileManager.default.moveItem(at: fileURL, to: movedURL)
                try Data("CCCCDDDD".utf8).write(to: fileURL)
            }
        )

        assertAssetError(.fileIdentityChanged) {
            _ = try verifier.verify(fileAt: fileURL, against: baseline)
        }
        XCTAssertEqual(hookCallCount, 1)
    }

    func testVerifiedStagedPromotionLeavesDestinationUntouchedOnFailureThenAtomicallyReplacesIt() throws {
        let verifier = makeVerifier(chunkByteCount: 4)
        let expectedBytes = Data("AAAABBBB".utf8)
        let stagedURL = try write(expectedBytes, named: "download.staged")
        let destinationURL = try write(Data("OLD".utf8), named: "managed.asset")
        let manifest = try verifier.makeManifest(for: stagedURL)

        try Data("AAAACBBB".utf8).write(to: stagedURL)
        assertAssetError(.chunkDigestMismatch(ordinal: 1)) {
            try verifier.verifyAndPromote(
                stagedURL: stagedURL,
                destinationURL: destinationURL,
                against: manifest
            )
        }
        XCTAssertEqual(try Data(contentsOf: destinationURL), Data("OLD".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))

        try expectedBytes.write(to: stagedURL)
        try verifier.verifyAndPromote(
            stagedURL: stagedURL,
            destinationURL: destinationURL,
            against: manifest
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertEqual(try Data(contentsOf: destinationURL), expectedBytes)
        XCTAssertEqual(
            try verifier.verify(fileAt: destinationURL, against: manifest),
            manifest
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: fixtureRootURL.path)
                .filter { $0.contains("verified-candidate") },
            []
        )
    }

    func testDescriptionsNeverExposeAssetPathContentOrDigests() throws {
        let secret = "PHASE6-ASSET-CONTENT-DO-NOT-LOG"
        let fileURL = try write(Data(secret.utf8), named: "path-secret.asset")
        let verifier = makeVerifier(chunkByteCount: 8)
        let manifest = try verifier.makeManifest(for: fileURL)
        let bounds = makeBounds(chunkByteCount: 8)
        let errors: [CloudKitAssetIntegrityError] = [
            .invalidManifest(field: secret),
            .fileByteCountExceedsLimit(advertised: 10, limit: 8),
            .chunkCountExceedsLimit(advertised: 3, limit: 2),
            .chunkByteCountConfigurationMismatch(advertised: 9, expected: 8),
            .fileByteCountMismatch(advertised: 9, actual: 8),
            .chunkCountMismatch(advertised: 2, actual: 1),
            .missingChunk(ordinal: 1),
            .duplicateChunk(ordinal: 1),
            .chunkOrdinalOutOfRange(ordinal: 2, chunkCount: 2),
            .chunkOrderMismatch(expected: 0, actual: 1),
            .chunkByteCountMismatch(ordinal: 0, advertised: 7, actual: 8),
            .chunkDigestMismatch(ordinal: 0),
            .wholeFileDigestMismatch,
            .orderedChunkRootDigestMismatch,
            .symbolicLinkRejected,
            .nonRegularFileRejected,
            .hardLinkRejected(linkCount: 2),
            .fileIdentityChanged,
            .fileUnavailable,
            .fileReadFailed,
            .promotionParentRejected,
            .promotionFailed,
        ]

        let chunk = try XCTUnwrap(manifest.chunks.first)
        var descriptions = [
            String(describing: bounds),
            String(reflecting: bounds),
            String(describing: verifier),
            String(reflecting: verifier),
            String(describing: manifest),
            String(reflecting: manifest),
            String(describing: chunk),
            String(reflecting: chunk),
        ]
        for error in errors {
            descriptions.append(String(describing: error))
            descriptions.append(String(reflecting: error))
        }
        for description in descriptions {
            XCTAssertFalse(description.contains(secret))
            XCTAssertFalse(description.contains("path-secret.asset"))
            XCTAssertFalse(description.contains(fileURL.path))
            XCTAssertFalse(description.contains(manifest.wholeFileSHA256))
            XCTAssertFalse(description.contains(manifest.orderedChunkRootSHA256))
            for chunk in manifest.chunks {
                XCTAssertFalse(description.contains(chunk.sha256))
            }
        }
    }

    private func makeThreeChunkFixture() throws -> (
        CloudKitAssetIntegrityVerifier,
        URL,
        CloudKitAssetIntegrityManifest
    ) {
        let verifier = makeVerifier(chunkByteCount: 4)
        let fileURL = try write(Data("AAAABBBBCCCC".utf8), named: "three.asset")
        return (verifier, fileURL, try verifier.makeManifest(for: fileURL))
    }

    private func makeVerifier(
        maximumFileByteCount: Int64 = 1_024,
        maximumChunkCount: Int = 256,
        chunkByteCount: Int
    ) -> CloudKitAssetIntegrityVerifier {
        CloudKitAssetIntegrityVerifier(
            bounds: makeBounds(
                maximumFileByteCount: maximumFileByteCount,
                maximumChunkCount: maximumChunkCount,
                chunkByteCount: chunkByteCount
            )
        )
    }

    private func makeBounds(
        maximumFileByteCount: Int64 = 1_024,
        maximumChunkCount: Int = 256,
        chunkByteCount: Int
    ) -> CloudKitAssetIntegrityBounds {
        CloudKitAssetIntegrityBounds(
            maximumFileByteCount: maximumFileByteCount,
            maximumChunkCount: maximumChunkCount,
            chunkByteCount: chunkByteCount
        )
    }

    private func write(_ bytes: Data, named name: String) throws -> URL {
        let url = fixtureRootURL.appendingPathComponent(name)
        try bytes.write(to: url, options: .atomic)
        return url
    }

    private func syntheticManifest(
        byteCount: Int64,
        chunkCount: Int
    ) -> CloudKitAssetIntegrityManifest {
        CloudKitAssetIntegrityManifest(
            byteCount: byteCount,
            chunkByteCount: 4,
            chunkCount: chunkCount,
            wholeFileSHA256: String(repeating: "a", count: 64),
            orderedChunkRootSHA256: String(repeating: "b", count: 64),
            chunks: []
        )
    }

    private func replacing(
        _ manifest: CloudKitAssetIntegrityManifest,
        chunks: [CloudKitAssetChunkDigest]? = nil,
        wholeFileSHA256: String? = nil,
        orderedChunkRootSHA256: String? = nil
    ) -> CloudKitAssetIntegrityManifest {
        CloudKitAssetIntegrityManifest(
            byteCount: manifest.byteCount,
            chunkByteCount: manifest.chunkByteCount,
            chunkCount: manifest.chunkCount,
            wholeFileSHA256: wholeFileSHA256 ?? manifest.wholeFileSHA256,
            orderedChunkRootSHA256: orderedChunkRootSHA256
                ?? manifest.orderedChunkRootSHA256,
            chunks: chunks ?? manifest.chunks
        )
    }

    private func replacingFirstChunk(
        _ manifest: CloudKitAssetIntegrityManifest,
        with replacement: CloudKitAssetChunkDigest
    ) -> CloudKitAssetIntegrityManifest {
        replacing(
            manifest,
            chunks: [replacement] + manifest.chunks.dropFirst()
        )
    }

    private func assertAssetError(
        _ expected: CloudKitAssetIntegrityError,
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: () throws -> Void
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(
                error as? CloudKitAssetIntegrityError,
                expected,
                file: file,
                line: line
            )
        }
    }
}
