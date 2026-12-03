#if canImport(Darwin)
import Darwin
#endif
import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitDevelopmentAuditReceiptStoreTests: XCTestCase {
    private let containerIdentifier = "iCloud.com.example.daypost"
    private let runID = UUID(
        uuidString: "69000000-0000-4000-8000-000000000009"
    )!
    private let createdAt = Date(timeIntervalSince1970: 2_000_000_000)

    func testInitializesOnlyAnExplicitFreshOrPreviouslyOwnedRoot() throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }

        _ = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: receiptFile(in: root).path)
        )
        XCTAssertEqual(try fileMode(root), 0o700)

        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: URL(fileURLWithPath: "/"),
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unsafeRoot
            )
        }
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: currentHomeDirectory,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unsafeRoot
            )
        }

        let foreign = taskRoot()
        defer { removeTaskRoot(foreign) }
        try FileManager.default.createDirectory(
            at: foreign,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: foreign.path
        )
        try Data("foreign".utf8).write(
            to: foreign.appendingPathComponent("unowned.txt")
        )
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: foreign,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .rootNotTaskOwned
            )
        }
    }

    func testRootNameIsExactlyBoundToRunAndZoneStrategy() throws {
        let validRoot = taskRoot()
        defer { removeTaskRoot(validRoot) }
        let wrongName = validRoot.deletingLastPathComponent()
            .appendingPathComponent("arbitrary-personal-directory")

        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: wrongName,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unsafeRoot
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: wrongName.path))

        let fixedRoot = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(fixedRoot) }
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: fixedRoot,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unsafeRoot
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixedRoot.path))
    }

    func testExistingRootRequiresExactOwnerDirectoryAndMode0700() throws {
        let emptyRoot = taskRoot()
        defer { removeTaskRoot(emptyRoot) }
        try FileManager.default.createDirectory(
            at: emptyRoot,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: emptyRoot.path
        )
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: emptyRoot,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .invalidPermissions
            )
        }

        let restartRoot = taskRoot()
        defer { removeTaskRoot(restartRoot) }
        _ = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: restartRoot,
            authorization: temporaryAuthorization
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: restartRoot.path
        )
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: restartRoot,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .invalidPermissions
            )
        }
    }

    func testEnvelopeIsVersionedCanonicalSortedJSONWithMode0600() throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }
        _ = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )

        let file = receiptFile(in: root)
        let data = try Data(contentsOf: file)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(
            (object["zoneReceipts"] as? [[String: Any]])?.count,
            0
        )
        XCTAssertEqual(
            (object["recordReceipts"] as? [[String: Any]])?.count,
            0
        )

        let canonical = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        XCTAssertEqual(data, canonical)
        XCTAssertEqual(try fileMode(file), 0o600)
    }

    func testZoneReceiptRoundTripsAndReloadsAfterRestart() async throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }
        var store: CloudKitDevelopmentAuditFileReceiptStore? = try .init(
            rootURL: root,
            authorization: temporaryAuthorization
        )

        try await store?.persistZoneOwnershipReceipt(zoneReceipt)
        let firstLoad = try await store?.zoneOwnershipReceipts(
            zoneName: temporaryZoneName
        )
        XCTAssertEqual(firstLoad, [zoneReceipt])
        store = nil

        let restarted = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let restartedLoad = try await restarted.zoneOwnershipReceipts(
            zoneName: temporaryZoneName
        )
        XCTAssertEqual(restartedLoad, [zoneReceipt])
        XCTAssertEqual(try fileMode(receiptFile(in: root)), 0o600)
    }

    func testFixedZoneRecordReceiptsRoundTripInCanonicalOrder() async throws {
        let root = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(root) }
        var store: CloudKitDevelopmentAuditFileReceiptStore? = try .init(
            rootURL: root,
            authorization: fixedAuthorization
        )
        let a = recordReceipt(name: "audit-record-a")
        let b = recordReceipt(name: "audit-record-b")

        try await store?.persistRecordOwnershipReceipts([b, a])
        let firstLoad = try await store?.recordOwnershipReceipts(
            zoneName: fixedZoneName,
            recordNames: ["audit-record-b", "audit-record-a"]
        )
        XCTAssertEqual(firstLoad, [a, b])
        store = nil

        let restarted = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: fixedAuthorization
        )
        let restartedLoad = try await restarted.recordOwnershipReceipts(
            zoneName: fixedZoneName,
            recordNames: ["audit-record-a", "audit-record-b"]
        )
        XCTAssertEqual(restartedLoad, [a, b])
    }

    func testSameScopedZoneAndRecordReceiptsAreUnique() async throws {
        let zoneRoot = taskRoot()
        defer { removeTaskRoot(zoneRoot) }
        let zoneStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: zoneRoot,
            authorization: temporaryAuthorization
        )
        try await zoneStore.persistZoneOwnershipReceipt(zoneReceipt)
        let duplicateZone = await captureStoreError {
            try await zoneStore.persistZoneOwnershipReceipt(self.zoneReceipt)
        }
        XCTAssertEqual(duplicateZone, .duplicateReceipt)

        let recordRoot = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(recordRoot) }
        let recordStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: recordRoot,
            authorization: fixedAuthorization
        )
        let receipt = recordReceipt(name: "audit-record-a")
        let duplicateBatch = await captureStoreError {
            try await recordStore.persistRecordOwnershipReceipts([
                receipt,
                receipt,
            ])
        }
        XCTAssertEqual(duplicateBatch, .duplicateReceipt)
        try await recordStore.persistRecordOwnershipReceipts([receipt])
        let duplicateStored = await captureStoreError {
            try await recordStore.persistRecordOwnershipReceipts([receipt])
        }
        XCTAssertEqual(duplicateStored, .duplicateReceipt)
    }

    func testMismatchedReceiptScopeFailsClosedWithoutMutation() async throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let before = try Data(contentsOf: receiptFile(in: root))
        let mismatches = [
            zoneReceiptValue(accountAlias: "wrong-account"),
            zoneReceiptValue(containerIdentifier: "iCloud.other"),
            zoneReceiptValue(runID: UUID()),
            zoneReceiptValue(zoneName: "LocalJournalAuditV1-wrong"),
            zoneReceiptValue(taskOwnershipMarker: "wrong-owner"),
        ]

        for receipt in mismatches {
            let error = await captureStoreError {
                try await store.persistZoneOwnershipReceipt(receipt)
            }
            XCTAssertEqual(error, .scopeMismatch)
            XCTAssertEqual(try Data(contentsOf: receiptFile(in: root)), before)
        }
    }

    func testRestartWithDifferentAccountRunContainerZoneOrOwnerFailsClosed() throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }
        _ = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )

        for (authorization, expectedError) in mismatchedAuthorizations {
            XCTAssertThrowsError(
                try CloudKitDevelopmentAuditFileReceiptStore(
                    rootURL: root,
                    authorization: authorization
                )
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitDevelopmentAuditReceiptStoreError,
                    expectedError
                )
            }
        }
    }

    func testCorruptTruncatedAndUnknownVersionEnvelopesFailClosed() throws {
        let corruptPayloads: [(Data, CloudKitDevelopmentAuditReceiptStoreError)] = [
            (Data(), .corruptEnvelope),
            (Data("{".utf8), .corruptEnvelope),
            (Data("[]".utf8), .corruptEnvelope),
        ]

        for (payload, expected) in corruptPayloads {
            let root = try initializedRoot(authorization: temporaryAuthorization)
            defer { removeTaskRoot(root) }
            try payload.write(to: receiptFile(in: root))
            XCTAssertThrowsError(
                try CloudKitDevelopmentAuditFileReceiptStore(
                    rootURL: root,
                    authorization: temporaryAuthorization
                )
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitDevelopmentAuditReceiptStoreError,
                    expected
                )
            }
        }

        let root = try initializedRoot(authorization: temporaryAuthorization)
        defer { removeTaskRoot(root) }
        try mutateEnvelope(in: root) { object in
            object["version"] = 99
        }
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: root,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unknownVersion
            )
        }
    }

    func testDuplicateOrMismatchedPersistedEnvelopeFailsClosed() async throws {
        let duplicateRoot = taskRoot()
        defer { removeTaskRoot(duplicateRoot) }
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: duplicateRoot,
            authorization: temporaryAuthorization
        )
        try await store.persistZoneOwnershipReceipt(zoneReceipt)
        try mutateEnvelope(in: duplicateRoot) { object in
            let receipts = object["zoneReceipts"] as! [[String: Any]]
            object["zoneReceipts"] = receipts + receipts
        }
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: duplicateRoot,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .duplicateReceipt
            )
        }

        let mismatchRoot = try initializedRoot(
            authorization: temporaryAuthorization
        )
        defer { removeTaskRoot(mismatchRoot) }
        try mutateEnvelope(in: mismatchRoot) { object in
            var scope = object["scope"] as! [String: Any]
            scope["accountAlias"] = "foreign-account"
            object["scope"] = scope
        }
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: mismatchRoot,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .scopeMismatch
            )
        }
    }

    func testRootSymlinkTraversalAndRecordTraversalAreRejected() async throws {
        let target = taskRoot(authorization: fixedAuthorization)
        let symlink = taskRoot(authorization: fixedAuthorization)
        defer {
            removeTaskRoot(symlink)
            removeTaskRoot(target)
        }
        try FileManager.default.createDirectory(
            at: target,
            withIntermediateDirectories: false
        )
        try FileManager.default.createSymbolicLink(
            at: symlink,
            withDestinationURL: target
        )
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: symlink,
                authorization: fixedAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unsafeRoot
            )
        }

        let traversalBase = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(traversalBase) }
        let traversal = URL(
            fileURLWithPath:
                traversalBase.path + "/../foreign"
        )
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: traversal,
                authorization: fixedAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unsafeRoot
            )
        }

        let root = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(root) }
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: fixedAuthorization
        )
        let traversalError = await captureStoreError {
            try await store.persistRecordOwnershipReceipts([
                self.recordReceipt(name: "../escape")
            ])
        }
        XCTAssertEqual(traversalError, .invalidRecordIdentity)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.deletingLastPathComponent()
                    .appendingPathComponent("escape").path
            )
        )
    }

    func testSymlinkedParentWithNonexistentLeafFailsClosed() throws {
        let realRoot = taskRoot()
        let linkSentinel = taskRoot()
        defer {
            removeTaskRoot(linkSentinel)
            removeTaskRoot(realRoot)
        }
        let realParent = realRoot.deletingLastPathComponent()
        let linkContainer = linkSentinel.deletingLastPathComponent()
        let symlinkedParent = linkContainer.appendingPathComponent(
            "symlinked-parent",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: symlinkedParent,
            withDestinationURL: realParent
        )
        let nonexistentLeaf = symlinkedParent.appendingPathComponent(
            expectedRootComponent(for: temporaryAuthorization),
            isDirectory: true
        )

        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: nonexistentLeaf,
                authorization: temporaryAuthorization
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditReceiptStoreError,
                .unsafeRoot
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: realRoot.path))
    }

    func testPreRenameFaultLeavesCanonicalEnvelopeUnchangedAcrossRestart() async throws {
        let root = try initializedRoot(authorization: temporaryAuthorization)
        defer { removeTaskRoot(root) }
        let before = try Data(contentsOf: receiptFile(in: root))
        let fault = FaultPlan(point: .afterTemporaryFileSyncBeforeRename)
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization,
            faultInjector: fault.inject
        )

        let preRenameError = await captureStoreError {
            try await store.persistZoneOwnershipReceipt(self.zoneReceipt)
        }
        XCTAssertEqual(preRenameError, .writeFailedBeforeRename)
        XCTAssertEqual(try Data(contentsOf: receiptFile(in: root)), before)

        let restarted = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let restartedReceipts = try await restarted.zoneOwnershipReceipts(
            zoneName: temporaryZoneName
        )
        XCTAssertEqual(restartedReceipts, [])
    }

    func testPostRenameFaultReportsUnknownButRestartReloadsNewEnvelope() async throws {
        let root = try initializedRoot(authorization: temporaryAuthorization)
        defer { removeTaskRoot(root) }
        let fault = FaultPlan(point: .afterRenameBeforeParentDirectorySync)
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization,
            faultInjector: fault.inject
        )

        let postRenameError = await captureStoreError {
            try await store.persistZoneOwnershipReceipt(self.zoneReceipt)
        }
        XCTAssertEqual(postRenameError, .durabilityUnknownAfterRename)
        let restarted = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let restartedReceipts = try await restarted.zoneOwnershipReceipts(
            zoneName: temporaryZoneName
        )
        XCTAssertEqual(restartedReceipts, [zoneReceipt])
        XCTAssertEqual(try fileMode(receiptFile(in: root)), 0o600)
    }

    func testConfirmedCleanupStateIsDurableWithoutDeleteAll() async throws {
        let zoneRoot = taskRoot()
        defer { removeTaskRoot(zoneRoot) }
        let zoneStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: zoneRoot,
            authorization: temporaryAuthorization
        )
        try await zoneStore.persistZoneOwnershipReceipt(zoneReceipt)
        try await zoneStore.markZoneDeletionConfirmed(zoneReceipt)
        let restartedZone = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: zoneRoot,
            authorization: temporaryAuthorization
        )
        let restartedZoneReceipts = try await restartedZone.zoneOwnershipReceipts(
            zoneName: temporaryZoneName
        )
        XCTAssertEqual(restartedZoneReceipts, [])

        let recordRoot = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(recordRoot) }
        let recordStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: recordRoot,
            authorization: fixedAuthorization
        )
        let receipts = [
            recordReceipt(name: "audit-record-a"),
            recordReceipt(name: "audit-record-b"),
        ]
        try await recordStore.persistRecordOwnershipReceipts(receipts)
        try await recordStore.markRecordDeletionsConfirmed(receipts)
        let restartedRecords = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: recordRoot,
            authorization: fixedAuthorization
        )
        let restartedRecordReceipts = try await restartedRecords
            .recordOwnershipReceipts(
                zoneName: fixedZoneName,
                recordNames: receipts.map(\.recordName)
            )
        XCTAssertEqual(restartedRecordReceipts, [])
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: recordRoot.path)
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: receiptFile(in: recordRoot).path
            )
        )
    }

    func testTemporaryMutationAndCleanupLedgerSurvivesEveryRestartBoundary() async throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }
        var store: CloudKitDevelopmentAuditFileReceiptStore? = try .init(
            rootURL: root,
            authorization: temporaryAuthorization
        )

        let intent = try await store?.persistPreMutationIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: []
        )
        XCTAssertEqual(intent?.mutationKind, .temporaryZoneCreate)
        XCTAssertEqual(intent?.state, .mutationIntentPersisted)
        XCTAssertEqual(intent?.containerIdentifier, containerIdentifier)
        XCTAssertEqual(intent?.environment, .development)
        XCTAssertEqual(intent?.databaseScope, .privateDatabase)
        XCTAssertEqual(intent?.accountAlias, "qa-account-a")
        XCTAssertEqual(intent?.runID, runID)
        XCTAssertEqual(intent?.zoneName, temporaryZoneName)
        XCTAssertEqual(intent?.taskOwnershipMarker, taskOwnershipMarker)
        XCTAssertEqual(intent?.fixtureManifestDigest, fixtureManifestDigest)
        XCTAssertEqual(intent?.recordNames, [])
        XCTAssertNil(intent?.serverConfirmation)
        store = nil

        store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let restartedIntent = try await store?.recoveryInventory()
        XCTAssertEqual(restartedIntent, intent)
        try await store?.persistZoneOwnershipReceipt(zoneReceipt)
        let confirmed = try await store?.markMutationServerConfirmed(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: [],
            serverConfirmation: .temporaryZoneOwnershipMarkerRefetched
        )
        XCTAssertEqual(confirmed?.state, .mutationServerConfirmed)
        XCTAssertEqual(
            confirmed?.serverConfirmation,
            .temporaryZoneOwnershipMarkerRefetched
        )

        let cleanup = try await store?.persistCleanupIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: []
        )
        XCTAssertEqual(cleanup?.state, .cleanupIntentPersisted)
        store = nil

        store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let restartedCleanup = try await store?.recoveryInventory()
        XCTAssertEqual(restartedCleanup?.state, .cleanupIntentPersisted)
        let completed = try await store?.markCleanupAbsentCompleted(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: [],
            serverConfirmation: .temporaryZoneAbsenceRefetched
        )
        XCTAssertEqual(completed?.state, .cleanupCompleted)
        XCTAssertEqual(
            completed?.serverConfirmation,
            .temporaryZoneAbsenceRefetched
        )
        let activeZoneReceipts = try await store?.zoneOwnershipReceipts(
            zoneName: temporaryZoneName
        )
        XCTAssertEqual(activeZoneReceipts, [])
        store = nil

        let restarted = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let restartedTombstone = try await restarted.recoveryInventory()
        XCTAssertEqual(restartedTombstone?.state, .cleanupCompleted)
        let verified = try await restarted
            .markCleanupAbsentIndependentlyVerified(
                fixtureManifestDigest: fixtureManifestDigest,
                recordNames: [],
                serverConfirmation: .temporaryZoneAbsenceRefetched
            )
        XCTAssertEqual(verified.state, .cleanupIndependentlyVerified)
    }

    func testFixedRecordLedgerCompletesOnlyExactOwnedInventoryAndPreservesTombstones() async throws {
        let root = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(root) }
        var store: CloudKitDevelopmentAuditFileReceiptStore? = try .init(
            rootURL: root,
            authorization: fixedAuthorization
        )
        let receipts = [
            recordReceipt(name: "audit-record-b"),
            recordReceipt(name: "audit-record-a"),
        ]
        let names = receipts.map(\.recordName)

        let intent = try await store?.persistPreMutationIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: names
        )
        XCTAssertEqual(intent?.mutationKind, .fixedRunRecordSave)
        XCTAssertEqual(intent?.recordNames, names.sorted())
        try await store?.persistRecordOwnershipReceipts(receipts)
        let confirmed = try await store?.markMutationServerConfirmed(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: names,
            serverConfirmation: .fixedRunRecordSetRefetched
        )
        XCTAssertEqual(confirmed?.state, .mutationServerConfirmed)
        _ = try await store?.persistCleanupIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: names
        )
        store = nil

        store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: fixedAuthorization
        )
        let completed = try await store?.markCleanupAbsentCompleted(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: names,
            serverConfirmation: .fixedRunRecordsAbsentNamespacePreserved
        )
        XCTAssertEqual(completed?.state, .cleanupCompleted)
        XCTAssertEqual(completed?.recordNames, names.sorted())
        let activeRecordReceipts = try await store?.recordOwnershipReceipts(
            zoneName: fixedZoneName,
            recordNames: names
        )
        XCTAssertEqual(activeRecordReceipts, [])
        store = nil

        let restarted = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: fixedAuthorization
        )
        let loadedTombstone = try await restarted.recoveryInventory()
        let tombstone = try XCTUnwrap(loadedTombstone)
        XCTAssertEqual(tombstone.state, .cleanupCompleted)
        XCTAssertEqual(tombstone.recordNames, names.sorted())
        XCTAssertEqual(
            tombstone.serverConfirmation,
            .fixedRunRecordsAbsentNamespacePreserved
        )
    }

    func testLedgerRejectsManifestRecordAndConfirmationMismatchWithoutMutation() async throws {
        let root = taskRoot(authorization: fixedAuthorization)
        defer { removeTaskRoot(root) }
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: fixedAuthorization
        )
        let receipt = recordReceipt(name: "audit-record-a")
        try await store.persistPreMutationIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: [receipt.recordName]
        )
        try await store.persistRecordOwnershipReceipts([receipt])
        let before = try Data(contentsOf: receiptFile(in: root))

        let wrongManifest = await captureStoreError {
            try await store.markMutationServerConfirmed(
                fixtureManifestDigest: String(repeating: "b", count: 64),
                recordNames: [receipt.recordName],
                serverConfirmation: .fixedRunRecordSetRefetched
            )
        }
        XCTAssertEqual(wrongManifest, .scopeMismatch)
        let wrongRecords = await captureStoreError {
            try await store.markMutationServerConfirmed(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: ["audit-record-b"],
                serverConfirmation: .fixedRunRecordSetRefetched
            )
        }
        XCTAssertEqual(wrongRecords, .scopeMismatch)
        let wrongConfirmation = await captureStoreError {
            try await store.markMutationServerConfirmed(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: [receipt.recordName],
                serverConfirmation: .temporaryZoneOwnershipMarkerRefetched
            )
        }
        XCTAssertEqual(wrongConfirmation, .scopeMismatch)
        XCTAssertEqual(try Data(contentsOf: receiptFile(in: root)), before)
    }

    func testCleanupCannotStartWithoutConfirmedOwnershipOrCompleteWithoutIntent() async throws {
        let zoneRoot = taskRoot()
        defer { removeTaskRoot(zoneRoot) }
        let zoneStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: zoneRoot,
            authorization: temporaryAuthorization
        )
        try await zoneStore.persistPreMutationIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: []
        )

        let beforeReceipt = await captureStoreError {
            try await zoneStore.markMutationServerConfirmed(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: [],
                serverConfirmation: .temporaryZoneOwnershipMarkerRefetched
            )
        }
        XCTAssertEqual(beforeReceipt, .missingReceipt)
        let beforeConfirmation = await captureStoreError {
            try await zoneStore.persistCleanupIntent(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: []
            )
        }
        XCTAssertEqual(beforeConfirmation, .invalidTransition)
        let beforeIntent = await captureStoreError {
            try await zoneStore.markCleanupAbsentCompleted(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: [],
                serverConfirmation: .temporaryZoneAbsenceRefetched
            )
        }
        XCTAssertEqual(beforeIntent, .invalidTransition)
    }

    func testTamperedLedgerScopeManifestAndConfirmationFailClosedOnRestart() async throws {
        let mutations: [(inout [String: Any]) -> Void] = [
            { object in
                var scope = object["scope"] as! [String: Any]
                scope["environment"] = "production"
                object["scope"] = scope
            },
            { object in
                var ledger = object["runLedger"] as! [String: Any]
                ledger["fixtureManifestDigest"] = String(repeating: "A", count: 64)
                object["runLedger"] = ledger
            },
            { object in
                var ledger = object["runLedger"] as! [String: Any]
                ledger["serverConfirmation"] = "untrusted-confirmation"
                object["runLedger"] = ledger
            },
        ]

        for mutation in mutations {
            let root = taskRoot()
            defer { removeTaskRoot(root) }
            let store = try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: root,
                authorization: temporaryAuthorization
            )
            try await store.persistPreMutationIntent(
                fixtureManifestDigest: fixtureManifestDigest,
                recordNames: []
            )
            try mutateEnvelope(in: root, mutation)
            XCTAssertThrowsError(
                try CloudKitDevelopmentAuditFileReceiptStore(
                    rootURL: root,
                    authorization: temporaryAuthorization
                )
            ) { error in
                XCTAssertTrue(
                    [
                        CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch,
                        .corruptEnvelope,
                    ].contains(error as? CloudKitDevelopmentAuditReceiptStoreError)
                )
            }
        }
    }

    func testLedgerWriteFaultsExposeOnlyDurablePreOrPostStateAndExactReplayRecovers() async throws {
        let preRoot = try initializedRoot(
            authorization: temporaryAuthorization
        )
        defer { removeTaskRoot(preRoot) }
        let before = try Data(contentsOf: receiptFile(in: preRoot))
        let preFault = FaultPlan(
            point: .afterTemporaryFileSyncBeforeRename
        )
        let preStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: preRoot,
            authorization: temporaryAuthorization,
            faultInjector: preFault.inject
        )
        let preError = await captureStoreError {
            try await preStore.persistPreMutationIntent(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: []
            )
        }
        XCTAssertEqual(preError, .writeFailedBeforeRename)
        XCTAssertEqual(try Data(contentsOf: receiptFile(in: preRoot)), before)
        let preRestart = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: preRoot,
            authorization: temporaryAuthorization
        )
        let preInventory = try await preRestart.recoveryInventory()
        XCTAssertNil(preInventory)

        let postRoot = taskRoot()
        defer { removeTaskRoot(postRoot) }
        let baseStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: postRoot,
            authorization: temporaryAuthorization
        )
        try await baseStore.persistPreMutationIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: []
        )
        try await baseStore.persistZoneOwnershipReceipt(zoneReceipt)
        let postFault = FaultPlan(
            point: .afterRenameBeforeParentDirectorySync
        )
        let postStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: postRoot,
            authorization: temporaryAuthorization,
            faultInjector: postFault.inject
        )
        let postError = await captureStoreError {
            try await postStore.markMutationServerConfirmed(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: [],
                serverConfirmation: .temporaryZoneOwnershipMarkerRefetched
            )
        }
        XCTAssertEqual(postError, .durabilityUnknownAfterRename)

        let postRestart = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: postRoot,
            authorization: temporaryAuthorization
        )
        let replayed = try await postRestart.markMutationServerConfirmed(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: [],
            serverConfirmation: .temporaryZoneOwnershipMarkerRefetched
        )
        XCTAssertEqual(replayed.state, .mutationServerConfirmed)
    }

    func testIndependentVerificationReplayStillRequiresExactAbsenceConfirmation() async throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        try await store.persistPreMutationIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: []
        )
        try await store.persistZoneOwnershipReceipt(zoneReceipt)
        try await store.markMutationServerConfirmed(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: [],
            serverConfirmation: .temporaryZoneOwnershipMarkerRefetched
        )
        try await store.persistCleanupIntent(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: []
        )
        try await store.markCleanupAbsentCompleted(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: [],
            serverConfirmation: .temporaryZoneAbsenceRefetched
        )
        try await store.markCleanupAbsentIndependentlyVerified(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: [],
            serverConfirmation: .temporaryZoneAbsenceRefetched
        )
        let before = try Data(contentsOf: receiptFile(in: root))

        let error = await captureStoreError {
            try await store.markCleanupAbsentIndependentlyVerified(
                fixtureManifestDigest: self.fixtureManifestDigest,
                recordNames: [],
                serverConfirmation: .fixedRunRecordsAbsentNamespacePreserved
            )
        }
        XCTAssertEqual(error, .scopeMismatch)
        XCTAssertEqual(try Data(contentsOf: receiptFile(in: root)), before)
    }

    func testPendingLedgerRejectsDeletedOrOutOfManifestOwnershipInventoryOnRestart() async throws {
        let mutations: [(inout [[String: Any]]) -> Void] = [
            { receipts in
                receipts[0]["deletionConfirmed"] = true
            },
            { receipts in
                var receipt = receipts[0]["receipt"] as! [String: Any]
                receipt["recordName"] = "audit-record-b"
                receipts[0]["receipt"] = receipt
            },
        ]

        for mutation in mutations {
            let root = taskRoot(authorization: fixedAuthorization)
            defer { removeTaskRoot(root) }
            let store = try CloudKitDevelopmentAuditFileReceiptStore(
                rootURL: root,
                authorization: fixedAuthorization
            )
            try await store.persistPreMutationIntent(
                fixtureManifestDigest: fixtureManifestDigest,
                recordNames: ["audit-record-a"]
            )
            try await store.persistRecordOwnershipReceipts([
                recordReceipt(name: "audit-record-a")
            ])
            try mutateEnvelope(in: root) { object in
                var receipts = object["recordReceipts"] as! [[String: Any]]
                mutation(&receipts)
                object["recordReceipts"] = receipts
            }
            XCTAssertThrowsError(
                try CloudKitDevelopmentAuditFileReceiptStore(
                    rootURL: root,
                    authorization: fixedAuthorization
                )
            ) { error in
                XCTAssertTrue(
                    [
                        CloudKitDevelopmentAuditReceiptStoreError
                            .corruptEnvelope,
                        .scopeMismatch,
                    ].contains(
                        error as? CloudKitDevelopmentAuditReceiptStoreError
                    )
                )
            }
        }
    }

    func testDescriptionsErrorsAndReflectionsAreContentFree() throws {
        let root = taskRoot()
        defer { removeTaskRoot(root) }
        let store = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: temporaryAuthorization
        )
        let values: [Any] = [
            store,
            CloudKitDevelopmentAuditReceiptStoreFaultPoint
                .afterTemporaryFileSyncBeforeRename,
            CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch,
            CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope,
        ]
        let secrets = [
            root.path,
            "qa-account-a",
            taskOwnershipMarker,
            temporaryZoneName,
            "server-marker-record",
        ]

        for value in values {
            let rendered = [String(describing: value), String(reflecting: value)]
            for secret in secrets {
                XCTAssertFalse(rendered.contains { $0.contains(secret) })
            }
        }
    }

    func testSourceHasNoCloudKitKeychainOrNetworkImplementation() throws {
        let testURL = URL(fileURLWithPath: #filePath)
        let root = testURL.deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let shippingSourceURL = root.appendingPathComponent(
            "Sources/LocalJournalCloudKit/CloudKitDevelopmentAuditReceiptStore.swift"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: shippingSourceURL.path)
        )
        let source = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/LocalJournalCloudKitInternalSupport/CloudKitDevelopmentAuditReceiptStore.swift"
            ),
            encoding: .utf8
        )
        for forbidden in [
            "import CloudKit",
            "CKContainer",
            "SecItem",
            "Keychain",
            "URLSession",
        ] {
            XCTAssertFalse(source.contains(forbidden), forbidden)
        }
    }

    private var fixedZoneName: String { "LocalJournalManagedV1" }

    private var temporaryZoneName: String {
        "LocalJournalAuditV1-\(runID.uuidString)"
    }

    private var taskOwnershipMarker: String {
        "localjournal.task-owned.\(runID.uuidString)"
    }

    private var receiptExpiry: Date {
        createdAt.addingTimeInterval(3_600)
    }

    private var fixtureManifestDigest: String {
        String(repeating: "a", count: 64)
    }

    private var temporaryAuthorization: CloudKitDevelopmentAuditAuthorization {
        authorization(zoneName: temporaryZoneName)
    }

    private var fixedAuthorization: CloudKitDevelopmentAuditAuthorization {
        authorization(zoneName: fixedZoneName)
    }

    private func authorization(
        zoneName: String,
        accountAlias: String = "qa-account-a",
        containerIdentifier: String? = nil,
        runID: UUID? = nil,
        taskOwnershipMarker: String? = nil
    ) -> CloudKitDevelopmentAuditAuthorization {
        let resolvedRunID = runID ?? self.runID
        return CloudKitDevelopmentAuditAuthorization(
            containerIdentifier:
                containerIdentifier ?? self.containerIdentifier,
            accountAlias: accountAlias,
            teamIdentifier: "LOCALJOURNALTEAM",
            deviceIdentifier: "qa-device-udid",
            runID: resolvedRunID,
            zoneName: zoneName,
            taskOwnershipMarker:
                taskOwnershipMarker
                ?? "localjournal.task-owned.\(resolvedRunID.uuidString)",
            isPerRunZone: zoneName.hasPrefix("LocalJournalAuditV1-")
        )
    }

    private var mismatchedAuthorizations: [(
        CloudKitDevelopmentAuditAuthorization,
        CloudKitDevelopmentAuditReceiptStoreError
    )] {
        let otherRunID = UUID()
        return [
            (
                authorization(
                    zoneName: temporaryZoneName,
                    accountAlias: "wrong"
                ),
                .scopeMismatch
            ),
            (
                authorization(
                    zoneName: temporaryZoneName,
                    containerIdentifier: "iCloud.other"
                ),
                .scopeMismatch
            ),
            (
                authorization(
                    zoneName: "LocalJournalAuditV1-\(otherRunID.uuidString)",
                    runID: otherRunID
                ),
                .unsafeRoot
            ),
            (
                authorization(
                    zoneName: temporaryZoneName,
                    taskOwnershipMarker: "wrong-owner"
                ),
                .scopeMismatch
            ),
            (authorization(zoneName: fixedZoneName), .unsafeRoot),
        ]
    }

    private var zoneReceipt: CloudKitDevelopmentAuditZoneOwnershipReceipt {
        zoneReceiptValue()
    }

    private func zoneReceiptValue(
        accountAlias: String = "qa-account-a",
        containerIdentifier: String? = nil,
        runID: UUID? = nil,
        zoneName: String? = nil,
        taskOwnershipMarker: String? = nil
    ) -> CloudKitDevelopmentAuditZoneOwnershipReceipt {
        CloudKitDevelopmentAuditZoneOwnershipReceipt(
            containerIdentifier:
                containerIdentifier ?? self.containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: accountAlias,
            teamIdentifier: "LOCALJOURNALTEAM",
            deviceIdentifier: "qa-device-udid",
            runID: runID ?? self.runID,
            zoneName: zoneName ?? temporaryZoneName,
            taskOwnershipMarker:
                taskOwnershipMarker ?? self.taskOwnershipMarker,
            serverCreationIdentifier: "server-marker-record",
            createdAt: createdAt,
            expiresAt: receiptExpiry
        )
    }

    private func recordReceipt(
        name: String
    ) -> CloudKitDevelopmentAuditRecordOwnershipReceipt {
        CloudKitDevelopmentAuditRecordOwnershipReceipt(
            containerIdentifier: containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: "qa-account-a",
            teamIdentifier: "LOCALJOURNALTEAM",
            deviceIdentifier: "qa-device-udid",
            runID: runID,
            zoneName: fixedZoneName,
            taskOwnershipMarker: taskOwnershipMarker,
            recordName: name,
            recordType: "LJEventEnvelopeV1",
            createdAt: createdAt,
            expiresAt: receiptExpiry
        )
    }

    private func taskRoot(
        authorization: CloudKitDevelopmentAuditAuthorization? = nil
    ) -> URL {
        let resolvedAuthorization = authorization ?? temporaryAuthorization
        let basePath = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_TASK_OWNED_TEST_ROOT"
        ] ?? NSTemporaryDirectory()
        var resolvedBase = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(basePath, &resolvedBase) != nil else {
            preconditionFailure("could not resolve task-owned test base")
        }
        let terminator = resolvedBase.firstIndex(of: 0)
            ?? resolvedBase.endIndex
        let resolvedBasePath = String(
            decoding: resolvedBase[..<terminator].map {
                UInt8(bitPattern: $0)
            },
            as: UTF8.self
        )
        let parent = URL(
            fileURLWithPath: resolvedBasePath,
            isDirectory: true
        )
            .appendingPathComponent(
                "LocalJournalAuditReceiptStoreTests-\(UUID().uuidString)",
                isDirectory: true
            )
        do {
            try FileManager.default.createDirectory(
                at: parent,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            preconditionFailure("could not create task-owned test parent")
        }
        return parent.appendingPathComponent(
            expectedRootComponent(for: resolvedAuthorization),
            isDirectory: true
        )
    }

    private var currentHomeDirectory: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
        #else
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    private func expectedRootComponent(
        for authorization: CloudKitDevelopmentAuditAuthorization
    ) -> String {
        let strategy = authorization.isPerRunZone ? "temporary" : "fixed"
        return "LocalJournalCloudKitAudit-\(authorization.runID.uuidString)-\(strategy)"
    }

    private func initializedRoot(
        authorization: CloudKitDevelopmentAuditAuthorization
    ) throws -> URL {
        let root = taskRoot(authorization: authorization)
        _ = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: root,
            authorization: authorization
        )
        return root
    }

    private func removeTaskRoot(_ root: URL) {
        try? FileManager.default.removeItem(
            at: root.deletingLastPathComponent()
        )
    }

    private func receiptFile(in root: URL) -> URL {
        root.appendingPathComponent(
            CloudKitDevelopmentAuditFileReceiptStore.receiptFileName,
            isDirectory: false
        )
    }

    private func fileMode(_ file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(
            atPath: file.path
        )
        return try XCTUnwrap(
            (attributes[.posixPermissions] as? NSNumber)?.intValue
        )
    }

    private func mutateEnvelope(
        in root: URL,
        _ mutation: (inout [String: Any]) -> Void
    ) throws {
        let file = receiptFile(in: root)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: file)
            ) as? [String: Any]
        )
        mutation(&object)
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: file)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: file.path
        )
    }

    private func captureStoreError<T>(
        _ operation: () async throws -> T
    ) async -> CloudKitDevelopmentAuditReceiptStoreError? {
        do {
            _ = try await operation()
            return nil
        } catch let error as CloudKitDevelopmentAuditReceiptStoreError {
            return error
        } catch {
            XCTFail("unexpected error type: \(String(describing: type(of: error)))")
            return nil
        }
    }
}

private final class FaultPlan: @unchecked Sendable {
    private let point: CloudKitDevelopmentAuditReceiptStoreFaultPoint

    init(point: CloudKitDevelopmentAuditReceiptStoreFaultPoint) {
        self.point = point
    }

    func inject(
        _ observed: CloudKitDevelopmentAuditReceiptStoreFaultPoint
    ) throws {
        if observed == point {
            throw RawReceiptStoreFault("secret-fault-context")
        }
    }
}

private struct RawReceiptStoreFault: Error {
    let context: String

    init(_ context: String) {
        self.context = context
    }
}
