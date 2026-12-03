import Foundation
import XCTest
@testable import LocalJournalCloudKit

final class Phase6CloudKitPagingCodecTests: XCTestCase {
    private let operationDigest = String(repeating: "a", count: 64)
    private let purgeDigest = String(repeating: "b", count: 64)

    func testOperationManifestUsesInjectedCanonicalByteBoundsAndOnePagedPath() throws {
        let codec = makePagingCodec(pageBytes: 170)
        let members = ["member-03", "member-01", "member-02"].map {
            Data($0.utf8)
        }

        let first = try codec.makeManifest(
            kind: .operation,
            semanticDigest: operationDigest,
            members: members
        )
        let second = try codec.makeManifest(
            kind: .operation,
            semanticDigest: operationDigest,
            members: members.reversed()
        )

        XCTAssertEqual(first, second)
        XCTAssertFalse(first.pages.isEmpty)
        XCTAssertEqual(first.root.pageCount, first.pages.count)
        XCTAssertTrue(first.pages.allSatisfy { $0.encodedByteCount <= 170 })
        XCTAssertEqual(
            try codec.assemble(root: first.root, pages: first.pages.reversed()),
            members.sorted(by: dataLessThan)
        )

        let small = try codec.makeManifest(
            kind: .operation,
            semanticDigest: operationDigest,
            members: [Data("one".utf8)]
        )
        XCTAssertEqual(small.pages.count, 1)
    }

    func testDescriptionsAreContentFreeForEveryPagingValue() throws {
        let codec = makePagingCodec(pageBytes: 170)
        let secretMember = Data("private-journal-member".utf8)
        let secretField = "private-payload-field"
        let paged = try codec.makeManifest(
            kind: .operation,
            semanticDigest: operationDigest,
            members: [secretMember]
        )
        let chunked = try codec.makeEventChunks(
            canonicalBytes: Data("private-event-payload".utf8)
        )
        let values: [Any] = [
            paged.root,
            try XCTUnwrap(paged.pages.first),
            paged,
            chunked.manifest,
            try XCTUnwrap(chunked.chunks.first),
            chunked,
            CloudKitPagingCodecError.invalidDigest(field: secretField),
        ]

        for value in values {
            for rendered in [
                String(describing: value),
                String(reflecting: value),
            ] {
                XCTAssertFalse(rendered.contains("private-journal-member"))
                XCTAssertFalse(rendered.contains("private-event-payload"))
                XCTAssertFalse(rendered.contains(secretField))
                XCTAssertFalse(rendered.contains(operationDigest))
                XCTAssertFalse(rendered.contains(paged.root.logicalDigest))
                XCTAssertFalse(rendered.contains(chunked.manifest.eventDigest))
                XCTAssertFalse(rendered.contains(chunked.manifest.logicalDigest))
            }
        }
    }

    func testPurgeManifestSupportsVeryLongHistoryWithinExplicitBounds() throws {
        let codec = makePagingCodec(
            pageBytes: 185,
            maximumPages: 128,
            maximumMembers: 1_000
        )
        let members = (0..<300).map {
            Data(String(format: "event-%04d", $0).utf8)
        }

        let manifest = try codec.makeManifest(
            kind: .purge,
            semanticDigest: purgeDigest,
            members: members
        )

        XCTAssertGreaterThan(manifest.pages.count, 10)
        XCTAssertEqual(
            try codec.assemble(root: manifest.root, pages: manifest.pages),
            members
        )
    }

    func testMissingOperationPageFailsClosed() throws {
        let (codec, manifest) = try makeMultiPageManifest(kind: .operation)
        let missingOrdinal = try XCTUnwrap(manifest.pages.last?.ordinal)

        assertPagingError(.missingPage(ordinal: missingOrdinal)) {
            _ = try codec.assemble(
                root: manifest.root,
                pages: manifest.pages.dropLast()
            )
        }
    }

    func testDuplicatePurgePageFailsClosed() throws {
        let (codec, manifest) = try makeMultiPageManifest(kind: .purge)
        let duplicate = try XCTUnwrap(manifest.pages.first)

        assertPagingError(.duplicatePage(ordinal: duplicate.ordinal)) {
            _ = try codec.assemble(
                root: manifest.root,
                pages: manifest.pages + [duplicate]
            )
        }
    }

    func testWrongDeclaredPageTotalFailsClosed() throws {
        let (codec, manifest) = try makeMultiPageManifest(kind: .operation)
        let original = try XCTUnwrap(manifest.pages.first)
        let wrong = CloudKitManifestPage(
            kind: original.kind,
            semanticDigest: original.semanticDigest,
            ordinal: original.ordinal,
            pageCount: original.pageCount + 1,
            members: original.members,
            contentDigest: original.contentDigest,
            addressLogicalDigest: original.addressLogicalDigest,
            encodedByteCount: original.encodedByteCount
        )

        assertPagingError(
            .wrongPageTotal(
                ordinal: original.ordinal,
                advertised: original.pageCount + 1,
                expected: original.pageCount
            )
        ) {
            _ = try codec.assemble(
                root: manifest.root,
                pages: replacingFirst(manifest.pages, with: wrong)
            )
        }
    }

    func testTamperedPageContentDigestFailsClosed() throws {
        let (codec, manifest) = try makeMultiPageManifest(kind: .purge)
        let original = try XCTUnwrap(manifest.pages.first)
        let wrong = CloudKitManifestPage(
            kind: original.kind,
            semanticDigest: original.semanticDigest,
            ordinal: original.ordinal,
            pageCount: original.pageCount,
            members: original.members,
            contentDigest: String(repeating: "f", count: 64),
            addressLogicalDigest: original.addressLogicalDigest,
            encodedByteCount: original.encodedByteCount
        )

        assertPagingError(.pageDigestMismatch(ordinal: original.ordinal)) {
            _ = try codec.assemble(
                root: manifest.root,
                pages: replacingFirst(manifest.pages, with: wrong)
            )
        }
    }

    func testWrongRootDigestFailsClosedAfterEveryPageValidates() throws {
        let (codec, manifest) = try makeMultiPageManifest(kind: .operation)
        let wrongRoot = CloudKitManifestRoot(
            kind: manifest.root.kind,
            semanticDigest: manifest.root.semanticDigest,
            totalMemberCount: manifest.root.totalMemberCount,
            pageCount: manifest.root.pageCount,
            pageContentRootDigest: String(repeating: "e", count: 64),
            logicalDigest: manifest.root.logicalDigest
        )

        assertPagingError(.pageContentRootDigestMismatch) {
            _ = try codec.assemble(root: wrongRoot, pages: manifest.pages)
        }
    }

    func testManifestAdvertisedBoundsAreRejectedBeforePagesAreInspected() throws {
        let codec = makePagingCodec(
            pageBytes: 180,
            maximumPages: 4,
            maximumMembers: 8
        )
        let root = CloudKitManifestRoot(
            kind: .purge,
            semanticDigest: purgeDigest,
            totalMemberCount: 9,
            pageCount: 1,
            pageContentRootDigest: String(repeating: "c", count: 64),
            logicalDigest: String(repeating: "d", count: 64)
        )

        assertPagingError(.memberCountExceedsLimit(advertised: 9, limit: 8)) {
            _ = try codec.assemble(root: root, pages: [])
        }
    }

    func testActualPageFanoutBoundIsRejectedBeforeDigestOrReencoding() throws {
        let codec = makePagingCodec(
            pageBytes: 180,
            maximumPages: 4,
            maximumMembers: 8
        )
        let root = CloudKitManifestRoot(
            kind: .operation,
            semanticDigest: operationDigest,
            totalMemberCount: 1,
            pageCount: 1,
            pageContentRootDigest: String(repeating: "c", count: 64),
            logicalDigest: String(repeating: "d", count: 64)
        )
        let page = CloudKitManifestPage(
            kind: .operation,
            semanticDigest: operationDigest,
            ordinal: 0,
            pageCount: 1,
            members: (0..<9).map { Data("member-\($0)".utf8) },
            contentDigest: "not-a-digest",
            addressLogicalDigest: "not-a-digest",
            encodedByteCount: 1
        )

        assertPagingError(.memberCountExceedsLimit(advertised: 9, limit: 8)) {
            _ = try codec.assemble(root: root, pages: [page])
        }
    }

    func testEventChunkEmptyExactBoundaryAndBoundaryPlusOneUseBoundedChunks() throws {
        let codec = makeChunkCodec(chunkBytes: 8, eventBytes: 17)

        let empty = try codec.makeEventChunks(canonicalBytes: Data())
        XCTAssertEqual(empty.chunks.count, 1)
        XCTAssertEqual(try codec.assembleEvent(manifest: empty.manifest, chunks: empty.chunks), Data())

        let exact = Data(repeating: 0x41, count: 8)
        XCTAssertEqual(try codec.makeEventChunks(canonicalBytes: exact).chunks.count, 1)

        let plusOne = Data(repeating: 0x42, count: 9)
        let split = try codec.makeEventChunks(canonicalBytes: plusOne)
        XCTAssertEqual(split.chunks.map(\.bytes.count), [8, 1])
        XCTAssertEqual(try codec.assembleEvent(manifest: split.manifest, chunks: split.chunks), plusOne)
    }

    func testEventChunksReassembleInOrdinalOrderRegardlessOfArrivalOrder() throws {
        let codec = makeChunkCodec(chunkBytes: 4, eventBytes: 32)
        let bytes = Data("arbitrary-order-event".utf8)
        let split = try codec.makeEventChunks(canonicalBytes: bytes)

        XCTAssertGreaterThan(split.chunks.count, 2)
        XCTAssertEqual(
            try codec.assembleEvent(
                manifest: split.manifest,
                chunks: split.chunks.reversed()
            ),
            bytes
        )
    }

    func testMissingAndDuplicateEventChunksFailClosed() throws {
        let codec = makeChunkCodec(chunkBytes: 4, eventBytes: 32)
        let split = try codec.makeEventChunks(canonicalBytes: Data("twelve-bytes".utf8))
        let first = try XCTUnwrap(split.chunks.first)
        let missing = try XCTUnwrap(split.chunks.last?.ordinal)

        assertPagingError(.missingChunk(ordinal: missing)) {
            _ = try codec.assembleEvent(
                manifest: split.manifest,
                chunks: split.chunks.dropLast()
            )
        }
        assertPagingError(.duplicateChunk(ordinal: first.ordinal)) {
            _ = try codec.assembleEvent(
                manifest: split.manifest,
                chunks: split.chunks + [first]
            )
        }
    }

    func testWrongChunkTotalFailsClosed() throws {
        let codec = makeChunkCodec(chunkBytes: 4, eventBytes: 32)
        let split = try codec.makeEventChunks(canonicalBytes: Data("chunked-event".utf8))
        let first = try XCTUnwrap(split.chunks.first)
        let wrong = CloudKitEventChunk(
            ordinal: first.ordinal,
            chunkCount: first.chunkCount + 1,
            bytes: first.bytes,
            contentDigest: first.contentDigest,
            addressLogicalDigest: first.addressLogicalDigest
        )

        assertPagingError(
            .wrongChunkTotal(
                ordinal: first.ordinal,
                advertised: first.chunkCount + 1,
                expected: first.chunkCount
            )
        ) {
            _ = try codec.assembleEvent(
                manifest: split.manifest,
                chunks: replacingFirst(split.chunks, with: wrong)
            )
        }
    }

    func testTamperedChunkAndEventDigestsFailClosed() throws {
        let codec = makeChunkCodec(chunkBytes: 4, eventBytes: 32)
        let split = try codec.makeEventChunks(canonicalBytes: Data("chunked-event".utf8))
        let first = try XCTUnwrap(split.chunks.first)
        let tampered = CloudKitEventChunk(
            ordinal: first.ordinal,
            chunkCount: first.chunkCount,
            bytes: Data(repeating: 0x7f, count: first.bytes.count),
            contentDigest: first.contentDigest,
            addressLogicalDigest: first.addressLogicalDigest
        )
        assertPagingError(.chunkDigestMismatch(ordinal: first.ordinal)) {
            _ = try codec.assembleEvent(
                manifest: split.manifest,
                chunks: replacingFirst(split.chunks, with: tampered)
            )
        }

        let wrongManifest = CloudKitEventChunkManifest(
            canonicalByteCount: split.manifest.canonicalByteCount,
            chunkCount: split.manifest.chunkCount,
            eventDigest: String(repeating: "0", count: 64),
            chunkContentRootDigest: split.manifest.chunkContentRootDigest,
            logicalDigest: split.manifest.logicalDigest
        )
        assertPagingError(.eventDigestMismatch) {
            _ = try codec.assembleEvent(
                manifest: wrongManifest,
                chunks: split.chunks
            )
        }
    }

    func testEventAdvertisedBoundsAreRejectedBeforeChunksAreInspected() throws {
        let codec = makeChunkCodec(chunkBytes: 4, eventBytes: 8)
        let manifest = CloudKitEventChunkManifest(
            canonicalByteCount: 9,
            chunkCount: 1,
            eventDigest: String(repeating: "1", count: 64),
            chunkContentRootDigest: String(repeating: "2", count: 64),
            logicalDigest: String(repeating: "3", count: 64)
        )

        assertPagingError(.eventByteCountExceedsLimit(advertised: 9, limit: 8)) {
            _ = try codec.assembleEvent(manifest: manifest, chunks: [])
        }
    }

    private func makePagingCodec(
        pageBytes: Int,
        maximumPages: Int = 32,
        maximumMembers: Int = 512
    ) -> CloudKitPagingCodec {
        CloudKitPagingCodec(
            manifestBounds: CloudKitManifestBounds(
                maximumPageEncodedByteCount: pageBytes,
                maximumPageCount: maximumPages,
                maximumTotalMemberCount: maximumMembers,
                maximumMemberByteCount: 64
            ),
            eventBounds: CloudKitEventChunkBounds(
                maximumChunkByteCount: 8,
                maximumChunkCount: 16,
                maximumEventByteCount: 128
            )
        )
    }

    private func makeChunkCodec(
        chunkBytes: Int,
        eventBytes: Int
    ) -> CloudKitPagingCodec {
        CloudKitPagingCodec(
            manifestBounds: CloudKitManifestBounds(
                maximumPageEncodedByteCount: 256,
                maximumPageCount: 8,
                maximumTotalMemberCount: 32,
                maximumMemberByteCount: 64
            ),
            eventBounds: CloudKitEventChunkBounds(
                maximumChunkByteCount: chunkBytes,
                maximumChunkCount: 16,
                maximumEventByteCount: eventBytes
            )
        )
    }

    private func makeMultiPageManifest(
        kind: CloudKitManifestKind
    ) throws -> (CloudKitPagingCodec, CloudKitPagedManifest) {
        let codec = makePagingCodec(pageBytes: 170)
        let digest = kind == .operation ? operationDigest : purgeDigest
        let members = (0..<12).map { Data("member-\($0)".utf8) }
        let manifest = try codec.makeManifest(
            kind: kind,
            semanticDigest: digest,
            members: members
        )
        XCTAssertGreaterThan(manifest.pages.count, 1)
        return (codec, manifest)
    }

    private func replacingFirst<T>(_ values: [T], with replacement: T) -> [T] {
        [replacement] + values.dropFirst()
    }

    private func dataLessThan(_ lhs: Data, _ rhs: Data) -> Bool {
        lhs.lexicographicallyPrecedes(rhs)
    }

    private func assertPagingError(
        _ expected: CloudKitPagingCodecError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(
                error as? CloudKitPagingCodecError,
                expected,
                file: file,
                line: line
            )
        }
    }
}
