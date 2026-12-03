import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationRevisionGraphPropertyTests: XCTestCase {
    func testCanonicalGoldenBytesAndHashAreStable() throws {
        let event = try makeSnapshotEvent(
            operationID: uuid("10000000-0000-4000-8000-000000000001"),
            title: "Golden",
            body: "Exact body\n第二行"
        )

        XCTAssertEqual(
            event.selfHash,
            "f51d8eba3fee13e662252b6bc65f39f0ebb42bc7968eeb5fc7f4674d4b585407"
        )
        XCTAssertEqual(
            try event.canonicalJSONData().base64EncodedString(),
            "eyJlbnRyeUlEIjoiMDAwMDAwMDAtMDAwMC00MDAwLTgwMDAtMDAwMDAwMDAwMDAxIiwiam91cm5hbE5hbWVzcGFjZUlEIjoiYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYSIsIm9wZXJhdGlvbklEIjoiMTAwMDAwMDAtMDAwMC00MDAwLTgwMDAtMDAwMDAwMDAwMDAxIiwicGFyZW50RXZlbnRIYXNoZXMiOltdLCJwYXlsb2FkIjp7ImtpbmQiOiJzbmFwc2hvdCIsInNuYXBzaG90Ijp7ImJvZHkiOiJFeGFjdCBib2R5XG7nrKzkuozooYwiLCJjcmVhdGVkQXRNaWxsaXNlY29uZHMiOjE3MDAwMDAwMDAwMDAsImNyZWF0ZWRBdFByb3ZlbmFuY2UiOiJuYXRpdmVNYW5hZ2VkQ3JlYXRlIiwiaGlkZGVuUG9ydGFibGVNZWRpYUlEcyI6W10sImlzU3RhcnJlZCI6ZmFsc2UsImlzVHJhc2hlZCI6ZmFsc2UsImpvdXJuYWxEYXkiOiIyMDI2LTA3LTIyIiwicGlubmVkUG9ydGFibGVNZWRpYUlEcyI6W10sInBvcnRhYmxlTWVkaWFSZWZlcmVuY2VzIjpbXSwic2NoZW1hVmVyc2lvbiI6MSwidGl0bGUiOiJHb2xkZW4iLCJ1cGRhdGVkQXRNaWxsaXNlY29uZHMiOjE3MDAwMDAwMDEwMDB9fSwic2NoZW1hVmVyc2lvbiI6MSwic2VsZkhhc2giOiJmNTFkOGViYTNmZWUxM2U2NjIyNTJiNmJjNjVmMzlmMGViYjQyYmM3OTY4ZWViNWZjN2Y0Njc0ZDRiNTg1NDA3Iiwic2VtYW50aWNDb21tYW5kRGlnZXN0IjoiZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZGRkZCIsIndyaXRlckV2aWRlbmNlIjp7ImtpbmQiOiJtYW5hZ2VkV3JpdGVyIiwibWFuYWdlZFdyaXRlciI6eyJhcHBCdWlsZCI6NzYsImluc3RhbGxhdGlvbklkZW50aXR5RGlnZXN0IjoiY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjYyIsIm1hbmFnZWRMaW5lYWdlR2VuZXJhdGlvbiI6MSwibWFuYWdlZExpbmVhZ2VJRCI6ImJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmIiLCJtYW5hZ2VkUHJvdG9jb2xWZXJzaW9uIjoxfX19"
        )
    }

    func testConstructionNormalizesParentsAndOperationMembership() throws {
        let high = String(repeating: "f", count: 64)
        let low = String(repeating: "1", count: 64)
        let first = entryID("00000000-0000-4000-8000-000000000001")
        let second = entryID("00000000-0000-4000-8000-000000000002")

        let event = try makeSnapshotEvent(
            entryID: first,
            parentEventHashes: [high, low, high],
            operationEntryIDs: [second, first, second]
        )

        XCTAssertEqual(event.parentEventHashes, [low, high])
        XCTAssertEqual(event.operationEntryIDs, [first, second])
        XCTAssertNoThrow(try event.validate())
    }

    func testCanonicalTextPreservesExactUnicodeWithoutNormalization() throws {
        let decomposed = "Cafe\u{301}"
        let precomposed = "Caf\u{e9}"
        let first = try makeSnapshotEvent(
            operationID: uuid("10000000-0000-4000-8000-000000000002"),
            body: decomposed
        )
        let second = try makeSnapshotEvent(
            operationID: uuid("10000000-0000-4000-8000-000000000003"),
            body: precomposed
        )

        XCTAssertNotEqual(first.selfHash, second.selfHash)
        let decoded = try JournalManagedEventV1.decodeCanonicalJSONData(
            first.canonicalJSONData()
        )
        guard case .snapshot(let snapshot) = decoded.payload else {
            return XCTFail("Expected snapshot")
        }
        XCTAssertEqual(snapshot.body, decomposed)
        XCTAssertNotEqual(snapshot.body.utf8.count, precomposed.utf8.count)
    }

    func testTamperedCanonicalEventFailsClosed() throws {
        let event = try makeSnapshotEvent(body: "untampered payload")
        let bytes = try event.canonicalJSONData()
        let text = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        let tampered = text.replacingOccurrences(
            of: "untampered payload",
            with: "tampered payload"
        )

        XCTAssertThrowsError(
            try JournalManagedEventV1.decodeCanonicalJSONData(Data(tampered.utf8))
        ) { error in
            XCTAssertEqual(error as? JournalManagedEventError, .selfHashMismatch)
        }
    }

    func testPortableMediaCanonicalEncodingContainsOnlyAllowlistedMetadata() throws {
        let reference = try JournalPortableMediaReference(
            id: JournalPortableMediaID(rawValue: String(repeating: "9", count: 64)),
            kind: .image,
            captureDateMilliseconds: 1_700_000_000_000,
            durationMilliseconds: nil,
            pixelWidth: 4_032,
            pixelHeight: 3_024,
            location: JournalPortableMediaLocation(latitude: 47.6, longitude: -122.3),
            managedBlobContentHash: String(repeating: "8", count: 64)
        )
        let encoded = try reference.canonicalJSONData()
        let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))

        XCTAssertTrue(text.contains("portableMediaID"))
        for forbidden in [
            "localIdentifier", "originDevice", "deviceIdentifier", "filename",
            "externalPath", "bookmark", "availability", "/Users/private/photo.jpg",
        ] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains(forbidden))
        }
    }

    func testPortableMediaRejectsInvalidNumericMetadata() throws {
        let id = try JournalPortableMediaID(rawValue: String(repeating: "9", count: 64))

        XCTAssertThrowsError(
            try JournalPortableMediaReference(
                id: id,
                kind: .video,
                durationMilliseconds: -1
            )
        )
        XCTAssertThrowsError(
            try JournalPortableMediaReference(
                id: id,
                kind: .image,
                location: JournalPortableMediaLocation(
                    latitude: .infinity,
                    longitude: 0
                )
            )
        )
    }

    func testReducerConvergesForArbitraryArrivalOrders() throws {
        let root = try makeSnapshotEvent(
            operationID: uuid("20000000-0000-4000-8000-000000000001"),
            title: "root"
        )
        let child = try makeSnapshotEvent(
            operationID: uuid("20000000-0000-4000-8000-000000000002"),
            parentEventHashes: [root.selfHash],
            title: "child"
        )
        let leaf = try makeSnapshotEvent(
            operationID: uuid("20000000-0000-4000-8000-000000000003"),
            parentEventHashes: [child.selfHash],
            title: "leaf"
        )

        let expected = try JournalManagedEventGraph.reduce([root, child, leaf])
        for order in [
            [root, child, leaf],
            [root, leaf, child],
            [child, root, leaf],
            [child, leaf, root],
            [leaf, root, child],
            [leaf, child, root],
        ] {
            XCTAssertEqual(try JournalManagedEventGraph.reduce(order), expected)
        }
        XCTAssertEqual(expected.heads.map(\.eventHash), [leaf.selfHash])
        XCTAssertTrue(expected.conflicts.isEmpty)
    }

    func testReducerPreservesIncomparableHeadsAsConflict() throws {
        let root = try makeSnapshotEvent(
            operationID: uuid("30000000-0000-4000-8000-000000000001"),
            title: "root"
        )
        let left = try makeSnapshotEvent(
            operationID: uuid("30000000-0000-4000-8000-000000000002"),
            parentEventHashes: [root.selfHash],
            title: "left"
        )
        let right = try makeSnapshotEvent(
            operationID: uuid("30000000-0000-4000-8000-000000000003"),
            parentEventHashes: [root.selfHash],
            title: "right"
        )

        let result = try JournalManagedEventGraph.reduce([right, root, left])

        XCTAssertEqual(Set(result.heads.map(\.eventHash)), [left.selfHash, right.selfHash])
        XCTAssertEqual(result.conflicts.count, 1)
        XCTAssertEqual(
            Set(result.conflicts[0].headEventHashes),
            [left.selfHash, right.selfHash]
        )
    }

    func testReducerSuppressesIncompleteMultiEntryOperation() throws {
        let operationID = uuid("40000000-0000-4000-8000-000000000001")
        let first = entryID("00000000-0000-4000-8000-000000000001")
        let second = entryID("00000000-0000-4000-8000-000000000002")
        let partial = try makeSnapshotEvent(
            operationID: operationID,
            entryID: first,
            operationEntryIDs: [first, second],
            title: "partial"
        )

        let result = try JournalManagedEventGraph.reduce([partial])

        XCTAssertEqual(result.incompleteOperationIDs, [operationID])
        XCTAssertTrue(result.heads.isEmpty)
        XCTAssertTrue(result.conflicts.isEmpty)
    }

    func testReducerRejectsSameOperationIDDifferentSemanticDigest() throws {
        let operationID = uuid("41000000-0000-4000-8000-000000000001")
        let firstID = entryID("00000000-0000-4000-8000-000000000001")
        let secondID = entryID("00000000-0000-4000-8000-000000000002")
        let membership = [firstID, secondID]
        let first = try makeSnapshotEvent(
            operationID: operationID,
            entryID: firstID,
            operationEntryIDs: membership,
            semanticCommandDigest: String(repeating: "d", count: 64)
        )
        let second = try makeSnapshotEvent(
            operationID: operationID,
            entryID: secondID,
            operationEntryIDs: membership,
            semanticCommandDigest: String(repeating: "e", count: 64)
        )

        XCTAssertThrowsError(try JournalManagedEventGraph.reduce([first, second])) { error in
            XCTAssertEqual(
                error as? JournalManagedEventError,
                .operationPayloadMismatch
            )
        }
    }

    func testReducerTreatsExactDuplicateAsIdempotent() throws {
        let event = try makeSnapshotEvent(
            operationID: uuid("42000000-0000-4000-8000-000000000001")
        )

        XCTAssertEqual(
            try JournalManagedEventGraph.reduce([event, event]),
            try JournalManagedEventGraph.reduce([event])
        )
    }

    func testBareDraftBaseAnchorIsNeverAVisibleHead() throws {
        let snapshot = try makeSnapshot(title: "historical draft base")
        let anchor = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespace,
            entryID: entry,
            operationID: uuid("50000000-0000-4000-8000-000000000001"),
            semanticCommandDigest: String(repeating: "d", count: 64),
            parentEventHashes: [],
            writerEvidence: migrationWriter,
            legacySourceDigest: String(repeating: "7", count: 64),
            migrationRole: .draftBaseAnchor,
            snapshot: snapshot
        )

        let result = try JournalManagedEventGraph.reduce([anchor])

        XCTAssertTrue(result.heads.isEmpty)
        XCTAssertTrue(result.conflicts.isEmpty)
        XCTAssertEqual(result.events, [anchor])
    }

    func testReducerRejectsParentFromAnotherEntry() throws {
        let first = try makeSnapshotEvent(
            operationID: uuid("60000000-0000-4000-8000-000000000001"),
            entryID: entryID("00000000-0000-4000-8000-000000000001")
        )
        let second = try makeSnapshotEvent(
            operationID: uuid("60000000-0000-4000-8000-000000000002"),
            entryID: entryID("00000000-0000-4000-8000-000000000002"),
            parentEventHashes: [first.selfHash]
        )

        XCTAssertThrowsError(try JournalManagedEventGraph.reduce([first, second])) { error in
            XCTAssertEqual(error as? JournalManagedEventError, .crossEntryParent)
        }
    }

    func testReducerRejectsMissingParentBeforePublishingAnyHead() throws {
        let child = try makeSnapshotEvent(
            operationID: uuid("60500000-0000-4000-8000-000000000001"),
            parentEventHashes: [String(repeating: "9", count: 64)],
            title: "orphan"
        )

        XCTAssertThrowsError(try JournalManagedEventGraph.reduce([child])) { error in
            XCTAssertEqual(error as? JournalManagedEventError, .missingParent)
        }
    }

    func testReducerRejectsMixedJournalNamespaces() throws {
        let first = try makeSnapshotEvent(
            operationID: uuid("61000000-0000-4000-8000-000000000001")
        )
        let second = try makeSnapshotEvent(
            operationID: uuid("61000000-0000-4000-8000-000000000002"),
            journalNamespaceID: String(repeating: "6", count: 64)
        )

        XCTAssertThrowsError(
            try JournalManagedEventGraph.reduce([first, second])
        ) { error in
            XCTAssertEqual(error as? JournalManagedEventError, .invalidNamespace)
        }
    }

    func testManagedWriterRejectsMigrationOnlyEvidence() throws {
        XCTAssertThrowsError(
            try JournalManagedEventV1.snapshot(
                journalNamespaceID: namespace,
                entryID: entry,
                operationID: uuid("70000000-0000-4000-8000-000000000001"),
                semanticCommandDigest: String(repeating: "d", count: 64),
                parentEventHashes: [],
                writerEvidence: managedWriter,
                legacySourceDigest: String(repeating: "7", count: 64),
                migrationRole: .visibleRoot,
                snapshot: makeSnapshot()
            )
        ) { error in
            XCTAssertEqual(error as? JournalManagedEventError, .invalidMigrationEvidence)
        }
    }

    private let namespace = String(repeating: "a", count: 64)
    private let entry = EntryID(
        rawValue: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    )

    private var managedWriter: JournalManagedWriterEvidence {
        .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "c", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    private var migrationWriter: JournalManagedWriterEvidence {
        .deterministicMigration(
            JournalManagedMigrationWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                migrationEpochDigest: String(repeating: "e", count: 64),
                migrationManifestDigest: String(repeating: "f", count: 64),
                sourceProtocolVersion: 4
            )
        )
    }

    private func makeSnapshotEvent(
        operationID: UUID = UUID(
            uuidString: "10000000-0000-4000-8000-000000000000"
        )!,
        entryID: EntryID? = nil,
        journalNamespaceID: String? = nil,
        parentEventHashes: [String] = [],
        operationEntryIDs: [EntryID]? = nil,
        semanticCommandDigest: String = String(repeating: "d", count: 64),
        title: String = "Title",
        body: String = "Body"
    ) throws -> JournalManagedEventV1 {
        let eventEntryID = entryID ?? entry
        return try JournalManagedEventV1.snapshot(
            journalNamespaceID: journalNamespaceID ?? namespace,
            entryID: eventEntryID,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            parentEventHashes: parentEventHashes,
            operationEntryIDs: operationEntryIDs,
            writerEvidence: managedWriter,
            snapshot: makeSnapshot(title: title, body: body)
        )
    }

    private func makeSnapshot(
        title: String = "Title",
        body: String = "Body"
    ) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: title,
            body: body,
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1_700_000_000_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1_700_000_001_000,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
    }

    private func entryID(_ value: String) -> EntryID {
        EntryID(rawValue: UUID(uuidString: value)!)
    }

    private func uuid(_ value: String) -> UUID {
        UUID(uuidString: value)!
    }
}
