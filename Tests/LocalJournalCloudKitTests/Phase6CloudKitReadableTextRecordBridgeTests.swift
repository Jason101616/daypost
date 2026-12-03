import CloudKit
import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit

final class Phase6CloudKitReadableTextRecordBridgeTests: XCTestCase {
    func testSourceACompleteTextClosureRoundTripsThroughOpaqueRecordsIntoExactReadableTitleAndBody() throws {
        let parent = try makeEvent(
            operationID: uuid("71000000-0000-4000-8000-000000000001"),
            parentEventHashes: [],
            title: "Source A parent title",
            body: "Source A parent body"
        )
        let childTitle = "Source A exact title"
        let childBody = String(repeating: "Source A exact body ", count: 80)
        let child = try makeEvent(
            operationID: uuid("71000000-0000-4000-8000-000000000002"),
            parentEventHashes: [parent.selfHash],
            title: childTitle,
            body: childBody
        )
        let sourceA = try JournalManagedTextClosureV1(
            operationID: child.operationID,
            events: [child, parent],
            headEventHashes: [child.selfHash]
        )
        let bridge = try makeBridge()

        let records = try bridge.makeRecords(for: sourceA)

        XCTAssertGreaterThan(records.count, 4)
        XCTAssertEqual(records.filter { $0.recordType == "LJOperationV1" }.count, 1)
        XCTAssertEqual(records.filter { $0.recordType == "LJEventEnvelopeV1" }.count, 2)
        XCTAssertGreaterThan(records.filter { $0.recordType == "LJEventChunkV1" }.count, 1)
        for record in records {
            XCTAssertTrue(record.recordID.recordName.hasPrefix("lj1_"))
            XCTAssertFalse(record.recordID.recordName.contains(childTitle))
            XCTAssertFalse(record.recordID.recordName.contains(child.selfHash))
            XCTAssertEqual(record.recordID.zoneID.zoneName, CloudKitRecordCodec.managedZoneName)
            XCTAssertEqual(record.recordID.zoneID.ownerName, CKCurrentUserDefaultName)
        }

        let targetB = try bridge.decodeRecords(Array(records.reversed()))

        XCTAssertEqual(targetB, sourceA)
        let readableHead = try XCTUnwrap(
            targetB.events.first { $0.selfHash == child.selfHash }
        )
        guard case .snapshot(let snapshot) = readableHead.payload else {
            return XCTFail("The readable head must retain its canonical snapshot")
        }
        XCTAssertEqual(snapshot.title, childTitle)
        XCTAssertEqual(snapshot.body, childBody)
        XCTAssertTrue(snapshot.portableMediaReferences.isEmpty)
        XCTAssertTrue(snapshot.pinnedPortableMediaIDs.isEmpty)
        XCTAssertTrue(snapshot.hiddenPortableMediaIDs.isEmpty)
    }

    func testRecordNameMustMatchAddressingKeyAndExactComponentDigest() throws {
        let event = try makeEvent(
            operationID: uuid("71000000-0000-4000-8000-000000000003"),
            parentEventHashes: [],
            title: "Bound title",
            body: "Bound body"
        )
        let sourceA = try JournalManagedTextClosureV1(
            operationID: event.operationID,
            events: [event],
            headEventHashes: [event.selfHash]
        )
        let bridge = try makeBridge()
        var materials = try bridge.makeRecordMaterials(for: sourceA)
        let first = materials.removeFirst()
        materials.insert(
            try CloudKitRecordMaterial(
                component: first.component,
                opaqueRecordName: "lj1_wrong_but_well_formed",
                payload: first.payload
            ),
            at: 0
        )

        XCTAssertThrowsError(try bridge.decodeRecordMaterials(materials)) { error in
            XCTAssertEqual(
                error as? CloudKitReadableTextRecordBridgeError,
                .recordNameMismatch
            )
        }
    }

    func testTextOnlyClosureRejectsPortableMediaBeforePublishingAnyRecord() throws {
        let mediaID = try JournalPortableMediaID(
            rawValue: String(repeating: "9", count: 64)
        )
        let reference = try JournalPortableMediaReference(
            id: mediaID,
            kind: .image,
            captureDateMilliseconds: 1_700_000_000_000,
            pixelWidth: 4_032,
            pixelHeight: 3_024
        )
        let event = try makeEvent(
            operationID: uuid("71000000-0000-4000-8000-000000000004"),
            parentEventHashes: [],
            title: "Media title",
            body: "Media body",
            mediaReferences: [reference]
        )

        XCTAssertThrowsError(
            try JournalManagedTextClosureV1(
                operationID: event.operationID,
                events: [event],
                headEventHashes: [event.selfHash]
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedTextWireError,
                .mediaNotSupported
            )
        }
    }

    private func makeBridge() throws -> CloudKitReadableTextRecordBridge {
        try CloudKitReadableTextRecordBridge(
            addressingKey: Data(repeating: 0x42, count: 32),
            maximumRecordPayloadByteCount: 2_048,
            maximumOperationPageMemberCount: 1,
            maximumOperationPageCount: 16,
            maximumInlineEventByteCount: 64,
            maximumEventChunkByteCount: 256,
            maximumEventChunkCount: 64
        )
    }

    private func makeEvent(
        operationID: UUID,
        parentEventHashes: [String],
        title: String,
        body: String,
        mediaReferences: [JournalPortableMediaReference] = []
    ) throws -> JournalManagedEventV1 {
        try JournalManagedEventV1.snapshot(
            journalNamespaceID: String(repeating: "a", count: 64),
            entryID: try EntryID("71000000-0000-4000-8000-000000000010"),
            operationID: operationID,
            semanticCommandDigest: String(repeating: "d", count: 64),
            parentEventHashes: parentEventHashes,
            writerEvidence: .managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "b", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(repeating: "c", count: 64),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: JournalManagedSnapshotV1(
                journalDay: "2026-07-24",
                title: title,
                body: body,
                isStarred: true,
                isTrashed: false,
                createdAtMilliseconds: 1_700_000_000_000,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: 1_700_000_001_000,
                portableMediaReferences: mediaReferences,
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        )
    }

    private func uuid(_ value: String) -> UUID {
        UUID(uuidString: value)!
    }
}
