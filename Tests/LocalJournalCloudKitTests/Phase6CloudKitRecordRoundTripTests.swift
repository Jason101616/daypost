import CloudKit
import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitRecordRoundTripTests: XCTestCase {
    private let maximumPayloadByteCount = 64

    func testEveryCurrentSyncComponentKindUsesFrozenRecordType() throws {
        let expected: [SyncComponentKind: String] = [
            .namespace: "LJNamespaceV1",
            .operationRoot: "LJOperationV1",
            .operationPage: "LJOperationPageV1",
            .eventEnvelope: "LJEventEnvelopeV1",
            .eventChunk: "LJEventChunkV1",
            .ancestorStub: "LJRedactedEventStubV1",
            .purgeRoot: "LJPurgeFenceV1",
            .purgePage: "LJPurgeFencePageV1",
            .textManifest: "LJRedactionManifestV1",
            .mediaManifest: "LJMediaManifestV1",
            .mediaBlob: "LJMediaBlobV1",
        ]

        XCTAssertEqual(Set(expected.keys), Set(SyncComponentKind.allCases))
        for kind in SyncComponentKind.allCases {
            XCTAssertEqual(try CloudKitRecordCodec.recordType(for: kind), expected[kind])
        }
    }

    func testEncodeUsesExactManagedZoneAndCallerSuppliedOpaqueRecordID() throws {
        let material = try makeMaterial(kind: .eventEnvelope)
        let record = try makeCodec().encode(material)

        XCTAssertEqual(record.recordID.recordName, material.opaqueRecordName)
        XCTAssertEqual(record.recordID.zoneID.zoneName, "LocalJournalManagedV1")
        XCTAssertEqual(record.recordID.zoneID.ownerName, CKCurrentUserDefaultName)
        XCTAssertFalse(record.recordID.recordName.contains(material.component.logicalDigest))
    }

    func testDevelopmentAuditAuthorizationScopesCodecToExactTemporaryZone() throws {
        let runID = UUID(
            uuidString: "69000000-0000-4000-8000-000000000001"
        )!
        let zoneName = "LocalJournalAuditV1-\(runID.uuidString)"
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(
            CloudKitDevelopmentAuditPreflight(
                allowRealDevelopmentAudit: true,
                authorizedContainerIdentifier: "iCloud.com.example.daypost.legacy",
                containerIdentifier: "iCloud.com.example.daypost.legacy",
                authorizedTaskOwnershipMarker: "phase6-owned-run",
                environment: .development,
                databaseScope: .privateDatabase,
                accountAlias: "dedicated-qa",
                teamIdentifier: "TEAMID1234",
                deviceIdentifier: "task-owned-device",
                runID: runID,
                zoneName: zoneName,
                taskOwnershipMarker: "phase6-owned-run"
            )
        )
        let codec = CloudKitRecordCodec(
            maximumPayloadByteCount: maximumPayloadByteCount,
            developmentAuditAuthorization: authorization
        )
        let material = try makeMaterial(kind: .eventEnvelope)
        let record = try codec.encode(material)

        XCTAssertEqual(record.recordID.zoneID.zoneName, zoneName)
        XCTAssertEqual(record.recordID.zoneID.ownerName, CKCurrentUserDefaultName)
        XCTAssertEqual(try codec.decode(record), .decoded(material))
    }

    func testCodecQuarantinesRecordFromDifferentZoneThanItsAuthority() throws {
        let runID = UUID(
            uuidString: "69000000-0000-4000-8000-000000000002"
        )!
        let zoneName = "LocalJournalAuditV1-\(runID.uuidString)"
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(
            CloudKitDevelopmentAuditPreflight(
                allowRealDevelopmentAudit: true,
                authorizedContainerIdentifier: "iCloud.com.example.daypost.legacy",
                containerIdentifier: "iCloud.com.example.daypost.legacy",
                authorizedTaskOwnershipMarker: "phase6-owned-run",
                environment: .development,
                databaseScope: .privateDatabase,
                accountAlias: "dedicated-qa",
                teamIdentifier: "TEAMID1234",
                deviceIdentifier: "task-owned-device",
                runID: runID,
                zoneName: zoneName,
                taskOwnershipMarker: "phase6-owned-run"
            )
        )
        let auditCodec = CloudKitRecordCodec(
            maximumPayloadByteCount: maximumPayloadByteCount,
            developmentAuditAuthorization: authorization
        )
        let fixedCodec = makeCodec()
        let auditRecord = try auditCodec.encode(
            makeMaterial(kind: .operationPage)
        )

        XCTAssertEqual(
            try fixedCodec.decode(auditRecord),
            .quarantined(.zoneMismatch)
        )
    }

    func testClearFieldsAreAllowlistedAndPayloadAndDigestsAreEncryptedValuesOnly() throws {
        let material = try makeMaterial(kind: .operationRoot)
        let record = try makeCodec().encode(material)
        let encryptedKeys = Set(record.encryptedValues.allKeys())
        let clearKeys = Set(record.allKeys()).subtracting(encryptedKeys)

        XCTAssertEqual(
            clearKeys,
            Set(["schemaVersion", "payloadByteCount"])
        )
        XCTAssertEqual(
            encryptedKeys,
            Set(["logicalDigest", "payload", "payloadSHA256"])
        )
        XCTAssertEqual(
            record.encryptedValues["logicalDigest"] as? String,
            material.component.logicalDigest
        )
        XCTAssertEqual(
            record.encryptedValues["payload"] as? Data,
            material.payload
        )
        XCTAssertNotNil(record.encryptedValues["payloadSHA256"] as? String)
    }

    func testStableEncodeDecodeRoundTripIgnoresUnknownOptionalEncryptedField() throws {
        let codec = makeCodec()
        let material = try makeMaterial(kind: .operationPage)
        let firstRecord = try codec.encode(material)
        firstRecord.encryptedValues["futureOptionalField"] = "ignored" as CKRecordValue

        guard case .decoded(let decoded) = try codec.decode(firstRecord) else {
            return XCTFail("Current schema must decode")
        }
        XCTAssertEqual(decoded, material)

        let secondRecord = try codec.encode(decoded)
        XCTAssertEqual(secondRecord.recordType, firstRecord.recordType)
        XCTAssertEqual(secondRecord.recordID, firstRecord.recordID)
        XCTAssertEqual(clearSnapshot(secondRecord), clearSnapshot(firstRecord))
        XCTAssertEqual(encryptedSnapshot(secondRecord), [
            "logicalDigest": material.component.logicalDigest,
            "payload": material.payload.base64EncodedString(),
            "payloadSHA256": try XCTUnwrap(
                firstRecord.encryptedValues["payloadSHA256"] as? String
            ),
        ])
    }

    func testUnknownRequiredSchemaVersionIsQuarantined() throws {
        let codec = makeCodec()
        let record = try codec.encode(makeMaterial(kind: .eventChunk))
        let unsupported = CloudKitRecordCodec.currentSchemaVersion + 1
        record["schemaVersion"] = NSNumber(value: unsupported)

        XCTAssertEqual(
            try codec.decode(record),
            .quarantined(.unsupportedRequiredSchemaVersion(unsupported))
        )
    }

    func testAdvertisedOversizeIsRejectedBeforeMissingPayloadIsInspected() throws {
        let codec = makeCodec()
        let record = try codec.encode(makeMaterial(kind: .purgeRoot))
        let advertised = maximumPayloadByteCount + 1
        record["payloadByteCount"] = NSNumber(value: advertised)
        record.encryptedValues["payload"] = nil

        XCTAssertEqual(
            try codec.decode(record),
            .quarantined(
                .payloadTooLarge(
                    advertisedByteCount: advertised,
                    limit: maximumPayloadByteCount
                )
            )
        )
    }

    func testEmptyAndExactMaximumPayloadRoundTripButMaximumPlusOneFails() throws {
        let codec = makeCodec()
        for payload in [
            Data(),
            Data(repeating: 0x7a, count: maximumPayloadByteCount),
        ] {
            let material = try makeMaterial(kind: .purgePage, payload: payload)
            guard case .decoded(let decoded) = try codec.decode(codec.encode(material)) else {
                return XCTFail("In-bound payload must round-trip")
            }
            XCTAssertEqual(decoded, material)
        }

        let oversized = try makeMaterial(
            kind: .purgePage,
            payload: Data(repeating: 0x7b, count: maximumPayloadByteCount + 1)
        )
        XCTAssertThrowsError(try codec.encode(oversized)) { error in
            XCTAssertEqual(
                error as? CloudKitRecordCodecError,
                .payloadTooLarge(
                    advertisedByteCount: self.maximumPayloadByteCount + 1,
                    limit: self.maximumPayloadByteCount
                )
            )
        }
    }

    func testTamperedEncryptedPayloadDigestFailsClosed() throws {
        let codec = makeCodec()
        let record = try codec.encode(makeMaterial(kind: .ancestorStub))
        record.encryptedValues["payloadSHA256"] = String(
            repeating: "f",
            count: 64
        ) as CKRecordValue

        XCTAssertEqual(
            try codec.decode(record),
            .quarantined(.payloadDigestMismatch)
        )
    }

    func testDescriptionsDoNotLeakPayloadOrLogicalDigest() throws {
        let secret = "PHASE6-SECRET-PAYLOAD-DO-NOT-LOG"
        let material = try makeMaterial(
            kind: .textManifest,
            payload: Data(secret.utf8)
        )
        let codec = makeCodec()
        let record = try codec.encode(material)
        let result = try codec.decode(record)

        for description in [
            String(describing: material),
            String(describing: record),
            String(describing: result),
        ] {
            XCTAssertFalse(description.contains(secret))
            XCTAssertFalse(description.contains(material.component.logicalDigest))
        }
    }

    private func makeCodec() -> CloudKitRecordCodec {
        CloudKitRecordCodec(maximumPayloadByteCount: maximumPayloadByteCount)
    }

    private func makeMaterial(
        kind: SyncComponentKind,
        payload: Data = Data("portable-payload".utf8)
    ) throws -> CloudKitRecordMaterial {
        let digestByte = String(format: "%x", kindIndex(kind) + 1)
        return try CloudKitRecordMaterial(
            component: SyncComponentID(
                kind: kind,
                logicalDigest: String(repeating: digestByte, count: 64)
            ),
            opaqueRecordName: "lj1_opaque_\(kind.rawValue)",
            payload: payload
        )
    }

    private func kindIndex(_ kind: SyncComponentKind) -> Int {
        SyncComponentKind.allCases.firstIndex(of: kind)!
    }

    private func clearSnapshot(_ record: CKRecord) -> [String: String] {
        let encryptedKeys = Set(record.encryptedValues.allKeys())
        return Dictionary(uniqueKeysWithValues: record.allKeys().compactMap { key in
            guard !encryptedKeys.contains(key) else { return nil }
            return (key, String(describing: record[key]!))
        })
    }

    private func encryptedSnapshot(_ record: CKRecord) -> [String: String] {
        Dictionary(uniqueKeysWithValues: record.encryptedValues.allKeys().compactMap { key in
            if let data = record.encryptedValues[key] as? Data {
                return (key, data.base64EncodedString())
            }
            guard let value = record.encryptedValues[key] else { return nil }
            return (key, String(describing: value))
        })
    }
}
