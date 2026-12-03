import CloudKit
import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit

final class Phase6CloudKitImmutableRecordReconciliationTests: XCTestCase {
    private let opaqueRecordName = "lj1_immutable_collision_fixture"
    private let maximumPayloadByteCount = 1_024

    func testExactImmutableServerRecordAttachesIdempotently() throws {
        let local = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("exact-payload".utf8)
        )
        let server = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("exact-payload".utf8)
        )

        XCTAssertEqual(
            makeReconciler().reconcile(
                localRecord: local,
                serverRecord: server,
                serverAccountSession: try currentAccountSession()
            ),
            .attachExisting(recordName: opaqueRecordName)
        )
    }

    func testSameNameWithDifferentLogicalDigestIsQuarantined() throws {
        let local = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("same-payload".utf8)
        )
        let server = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "b",
            payload: Data("same-payload".utf8)
        )

        XCTAssertEqual(
            makeReconciler().reconcile(
                localRecord: local,
                serverRecord: server,
                serverAccountSession: try currentAccountSession()
            ),
            .quarantine(
                recordName: opaqueRecordName,
                reason: .logicalDigestMismatch
            )
        )
    }

    func testSameNameWithDifferentRecordTypeIsQuarantined() throws {
        let local = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("same-payload".utf8)
        )
        let server = try makeRecord(
            kind: .eventChunk,
            logicalDigestByte: "a",
            payload: Data("same-payload".utf8)
        )

        XCTAssertEqual(
            makeReconciler().reconcile(
                localRecord: local,
                serverRecord: server,
                serverAccountSession: try currentAccountSession()
            ),
            .quarantine(
                recordName: opaqueRecordName,
                reason: .recordTypeMismatch
            )
        )
    }

    func testSameNameWithDifferentPayloadDigestIsQuarantined() throws {
        let local = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("local-payload".utf8)
        )
        let server = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("different-server-payload".utf8)
        )

        XCTAssertEqual(
            makeReconciler().reconcile(
                localRecord: local,
                serverRecord: server,
                serverAccountSession: try currentAccountSession()
            ),
            .quarantine(
                recordName: opaqueRecordName,
                reason: .payloadDigestMismatch
            )
        )
    }

    func testRecordFromWrongZoneIsRejectedBeforeAttach() throws {
        let local = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("exact-payload".utf8)
        )
        let server = copy(
            local,
            recordID: CKRecord.ID(
                recordName: opaqueRecordName,
                zoneID: CKRecordZone.ID(
                    zoneName: "LocalJournalAuditV1-wrong-run",
                    ownerName: CKCurrentUserDefaultName
                )
            )
        )

        XCTAssertEqual(
            makeReconciler().reconcile(
                localRecord: local,
                serverRecord: server,
                serverAccountSession: try currentAccountSession()
            ),
            .rejected(.zoneMismatch)
        )
    }

    func testRecordFromWrongAccountGenerationIsRejectedBeforeAttach() throws {
        let local = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("exact-payload".utf8)
        )
        let server = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("exact-payload".utf8)
        )
        let staleSession = try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: "e", count: 64),
            generation: SyncAccountGeneration(8)
        )

        XCTAssertEqual(
            makeReconciler().reconcile(
                localRecord: local,
                serverRecord: server,
                serverAccountSession: staleSession
            ),
            .rejected(.accountGenerationMismatch)
        )
    }

    func testServerRecordChangedRequiresFetchAndCompareBeforeAnyRetry() throws {
        let local = try makeRecord(
            kind: .eventEnvelope,
            logicalDigestByte: "a",
            payload: Data("exact-payload".utf8)
        )

        let plan = makeReconciler().planAfterServerRecordChanged(
            localRecord: local,
            callbackAccountSession: try currentAccountSession()
        )

        XCTAssertEqual(
            plan.nextAction,
            .fetchAndCompare(
                zoneName: CloudKitRecordCodec.managedZoneName,
                recordName: opaqueRecordName
            )
        )
        XCTAssertFalse(plan.allowsSaveBeforeComparison)
        XCTAssertFalse(plan.allowsOverwrite)
    }

    private func makeReconciler() -> CloudKitImmutableRecordReconciler {
        CloudKitImmutableRecordReconciler(
            codec: CloudKitRecordCodec(
                maximumPayloadByteCount: maximumPayloadByteCount
            ),
            currentAccountSession: try! currentAccountSession(),
            expectedZoneID: CKRecordZone.ID(
                zoneName: CloudKitRecordCodec.managedZoneName,
                ownerName: CKCurrentUserDefaultName
            )
        )
    }

    private func currentAccountSession() throws -> CloudKitAccountSessionFence {
        try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: "e", count: 64),
            generation: SyncAccountGeneration(7)
        )
    }

    private func makeRecord(
        kind: SyncComponentKind,
        logicalDigestByte: String,
        payload: Data
    ) throws -> CKRecord {
        let material = try CloudKitRecordMaterial(
            component: SyncComponentID(
                kind: kind,
                logicalDigest: String(repeating: logicalDigestByte, count: 64)
            ),
            opaqueRecordName: opaqueRecordName,
            payload: payload
        )
        return try CloudKitRecordCodec(
            maximumPayloadByteCount: maximumPayloadByteCount
        ).encode(material)
    }

    private func copy(
        _ source: CKRecord,
        recordID: CKRecord.ID
    ) -> CKRecord {
        let destination = CKRecord(
            recordType: source.recordType,
            recordID: recordID
        )
        for key in source.allKeys() {
            destination[key] = source[key]
        }
        for key in source.encryptedValues.allKeys() {
            destination.encryptedValues[key] = source.encryptedValues[key]
        }
        return destination
    }
}
