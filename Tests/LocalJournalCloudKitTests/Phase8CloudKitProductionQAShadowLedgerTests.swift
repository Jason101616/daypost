import Foundation
import LocalJournalCore
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport
import XCTest

final class Phase8CloudKitProductionQAShadowLedgerTests: XCTestCase {
    func testPublishAuthorizationAndExplicitBoundVerificationAreRequired()
        throws
    {
        let bootstrapAuthorization = try authorization(
            action: .namespaceCompareAndCreate
        )
        XCTAssertThrowsError(
            try CloudKitProductionQAShadowLedger(
                authorization: bootstrapAuthorization,
                scope: try scope()
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQAShadowLedgerError,
                .publishAuthorizationRequired
            )
        }

        var ledger = try makeLedger()
        XCTAssertEqual(ledger.bindingState, .bindingPrepared)
        XCTAssertThrowsError(
            try ledger.enqueue(
                envelope: try envelope(),
                bindings: try bindings()
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQAShadowLedgerError,
                .namespaceNotBound
            )
        }

        try ledger.markNamespaceBound(namespaceAcknowledgement())
        XCTAssertEqual(ledger.bindingState, .boundVerified)
    }

    func testNamespaceACKMustMatchEveryRunAndSchemaCoordinate() throws {
        let variants: [
            CloudKitProductionQANamespaceAcknowledgement
        ] = [
            namespaceAcknowledgement(
                namespaceID: digest("9")
            ),
            namespaceAcknowledgement(
                runID: UUID(
                    uuidString: "81000000-0000-4000-8000-000000000099"
                )!
            ),
            namespaceAcknowledgement(
                accountAlias: "qa-account-b"
            ),
            namespaceAcknowledgement(
                zoneName: "LocalJournalAuditV1-\(runID.uuidString)"
            ),
            namespaceAcknowledgement(
                schemaReceiptDigest: digest("8")
            ),
            namespaceAcknowledgement(
                serverDigest: "not-a-digest"
            ),
        ]

        for acknowledgement in variants {
            var ledger = try makeLedger()
            XCTAssertThrowsError(
                try ledger.markNamespaceBound(acknowledgement)
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitProductionQAShadowLedgerError,
                    .namespaceAcknowledgementMismatch
                )
            }
            XCTAssertEqual(ledger.bindingState, .bindingPrepared)
        }
    }

    func testOnlyMinimumTextComponentsCanEnterTheShadowLedger() throws {
        var ledger = try boundLedger()
        let operation = try envelope()
        XCTAssertTrue(
            try ledger.enqueue(
                envelope: operation,
                bindings: try bindings()
            )
        )
        XCTAssertFalse(
            try ledger.enqueue(
                envelope: operation,
                bindings: try bindings()
            )
        )

        let mediaComponent = try SyncComponentID(
            kind: .mediaBlob,
            logicalDigest: digest("7")
        )
        let mediaEnvelope = try SyncOperationEnvelope(
            operationID: UUID(
                uuidString: "82000000-0000-4000-8000-000000000002"
            )!,
            namespaceDigest: namespaceID,
            semanticDigest: digest("6"),
            accountGeneration: accountGeneration,
            requiredComponents: [mediaComponent]
        )
        XCTAssertThrowsError(
            try ledger.enqueue(
                envelope: mediaEnvelope,
                bindings: [
                    try SyncRecordBinding(
                        component: mediaComponent,
                        opaqueRecordName: "lj1_media_forbidden",
                        accountGeneration: accountGeneration
                    ),
                ]
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQAShadowLedgerError,
                .nonTextComponentForbidden
            )
        }
    }

    func testPerComponentACKNeverMakesAnIncompleteOperationRecoverable()
        throws
    {
        var ledger = try boundLedgerWithOperation()
        let batch = try ledger.prepareBatch(
            currentTick: 10,
            currentScope: serviceScope(),
            limit: 8
        )
        XCTAssertEqual(batch.count, 2)

        let first = try XCTUnwrap(batch.first)
        let applications = try ledger.apply(
            results: [success(first)],
            currentTick: 10,
            currentScope: serviceScope()
        )
        XCTAssertEqual(applications, [.acknowledged(first.binding.component)])
        XCTAssertEqual(
            ledger.status(operationID: operationID),
            .sending
        )
        XCTAssertFalse(ledger.isOperationFullyAcknowledged(operationID))
        XCTAssertEqual(
            ledger.acknowledgedComponents(operationID: operationID),
            [first.binding.component]
        )

        let second = batch[1]
        _ = try ledger.apply(
            results: [success(second)],
            currentTick: 10,
            currentScope: serviceScope()
        )
        XCTAssertTrue(ledger.isOperationFullyAcknowledged(operationID))
        XCTAssertEqual(
            ledger.status(operationID: operationID),
            .acknowledged
        )
    }

    func testServerSuccessBeforeLocalCommitReplaysAfterRelaunchWithoutFalseACK()
        throws
    {
        var beforeLocalCommit = try boundLedgerWithOperation()
        let firstAttempt = try beforeLocalCommit.prepareBatch(
            currentTick: 20,
            currentScope: serviceScope(),
            limit: 8
        )
        XCTAssertEqual(firstAttempt.count, 2)
        let durableBeforeCallback = try beforeLocalCommit.snapshotData()

        var restarted = try CloudKitProductionQAShadowLedger(
            restoring: durableBeforeCallback,
            authorization: authorization(),
            expectedScope: try scope()
        )
        XCTAssertFalse(restarted.isOperationFullyAcknowledged(operationID))

        let retry = try restarted.prepareBatch(
            currentTick: 22,
            currentScope: serviceScope(),
            limit: 8
        )
        XCTAssertEqual(retry.count, 2)
        XCTAssertNotEqual(
            retry[0].leaseToken,
            firstAttempt[0].leaseToken
        )

        let stale = try restarted.apply(
            results: firstAttempt.map(success),
            currentTick: 22,
            currentScope: serviceScope()
        )
        XCTAssertTrue(stale.allSatisfy {
            if case .rejectedStaleAttempt = $0 { return true }
            return false
        })
        XCTAssertFalse(restarted.isOperationFullyAcknowledged(operationID))

        _ = try restarted.apply(
            results: retry.map(success),
            currentTick: 22,
            currentScope: serviceScope()
        )
        XCTAssertTrue(restarted.isOperationFullyAcknowledged(operationID))
    }

    func testAccountZoneNamespaceAndEngineGenerationFenceEveryMutation()
        throws
    {
        var ledger = try boundLedgerWithOperation()
        let wrongScopes = [
            serviceScope(
                namespaceID: digest("0")
            ),
            serviceScope(
                accountDigest: digest("9")
            ),
            serviceScope(
                zoneName: "LocalJournalAuditV1-\(runID.uuidString)"
            ),
            serviceScope(
                engineGeneration: 8
            ),
        ]

        for wrong in wrongScopes {
            XCTAssertThrowsError(
                try ledger.prepareBatch(
                    currentTick: 1,
                    currentScope: wrong,
                    limit: 1
                )
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitProductionQAShadowLedgerError,
                    .serviceScopeMismatch
                )
            }
        }
        XCTAssertEqual(
            ledger.status(operationID: operationID),
            .queued
        )
    }

    func testSnapshotIsCanonicalRestartableAndRejectsChangedScopeOrCorruption()
        throws
    {
        let ledger = try boundLedgerWithOperation()
        let data = try ledger.snapshotData()
        XCTAssertEqual(
            data,
            try ledger.snapshotData()
        )
        let restarted = try CloudKitProductionQAShadowLedger(
            restoring: data,
            authorization: authorization(),
            expectedScope: try scope()
        )
        XCTAssertEqual(restarted, ledger)

        XCTAssertThrowsError(
            try CloudKitProductionQAShadowLedger(
                restoring: data,
                authorization: authorization(),
                expectedScope: try scope(namespaceID: digest("0"))
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQAShadowLedgerError,
                .scopeMismatch
            )
        }

        var corrupt = data
        corrupt[corrupt.startIndex] ^= 0xff
        XCTAssertThrowsError(
            try CloudKitProductionQAShadowLedger(
                restoring: corrupt,
                authorization: authorization(),
                expectedScope: try scope()
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQAShadowLedgerError,
                .corruptSnapshot
            )
        }
    }

    func testFailureAndQuotaStateRetainEveryComponentAcrossRestart() throws {
        var ledger = try boundLedgerWithOperation()
        let batch = try ledger.prepareBatch(
            currentTick: 30,
            currentScope: serviceScope(),
            limit: 8
        )
        let results = [
            RemoteRecordResult(
                binding: batch[0].binding,
                callbackAccountGeneration: accountGeneration,
                attempt: batch[0].attempt,
                leaseToken: batch[0].leaseToken,
                outcome: .failure(.quotaExceeded)
            ),
            RemoteRecordResult(
                binding: batch[1].binding,
                callbackAccountGeneration: accountGeneration,
                attempt: batch[1].attempt,
                leaseToken: batch[1].leaseToken,
                outcome: .failure(.partialFailure)
            ),
        ]
        _ = try ledger.apply(
            results: results,
            currentTick: 30,
            currentScope: serviceScope()
        )

        XCTAssertEqual(
            ledger.status(operationID: operationID),
            .quotaBlocked
        )
        XCTAssertFalse(ledger.isOperationFullyAcknowledged(operationID))
        let restarted = try CloudKitProductionQAShadowLedger(
            restoring: ledger.snapshotData(),
            authorization: authorization(),
            expectedScope: try scope()
        )
        XCTAssertEqual(restarted, ledger)
        XCTAssertEqual(
            restarted.requiredComponentCount(operationID: operationID),
            2
        )
    }

    func testDescriptionsAndSnapshotDiagnosticsExposeNoScopeOrPayload()
        throws
    {
        let ledger = try boundLedgerWithOperation()
        let description = String(describing: ledger)
        XCTAssertEqual(
            description,
            "CloudKitProductionQAShadowLedger(redacted)"
        )
        XCTAssertEqual(String(reflecting: ledger), description)
        for secret in [
            containerIdentifier,
            accountAlias,
            accountScopeDigest,
            namespaceID,
            ownershipMarker,
            schemaReceiptDigest,
        ] {
            XCTAssertFalse(description.contains(secret))
        }
        XCTAssertFalse(
            String(
                decoding: try JSONEncoder().encode(ledger.diagnostic),
                as: UTF8.self
            ).contains(accountScopeDigest)
        )
    }

    private let containerIdentifier =
        "iCloud.com.example.daypost"
    private let accountAlias = "qa-account-a"
    private let accountScopeDigest = String(repeating: "a", count: 64)
    private let namespaceID = String(repeating: "d", count: 64)
    private let schemaReceiptDigest = String(repeating: "c", count: 64)
    private let runID = UUID(
        uuidString: "81000000-0000-4000-8000-000000000001"
    )!
    private let operationID = UUID(
        uuidString: "82000000-0000-4000-8000-000000000001"
    )!

    private var ownershipMarker: String {
        "localjournal.production-qa.\(runID.uuidString)"
    }

    private var accountGeneration: SyncAccountGeneration {
        try! SyncAccountGeneration(3)
    }

    private var accountSession: CloudKitAccountSessionFence {
        try! CloudKitAccountSessionFence(
            accountScopeDigest: accountScopeDigest,
            generation: accountGeneration
        )
    }

    private func digest(_ character: Character) -> String {
        String(repeating: character, count: 64)
    }

    private func authorization(
        action: CloudKitProductionQAShadowAction =
            .publishMinimumTextFixture
    ) throws -> CloudKitProductionQAShadowAuthorization {
        try CloudKitProductionQAShadowGuard.authorize(
            CloudKitProductionQAShadowPreflight(
                allowRealProductionQAAudit: true,
                authorizedContainerIdentifier: containerIdentifier,
                containerIdentifier: containerIdentifier,
                environment: .production,
                databaseScope: .privateDatabase,
                authorizedAccountAlias: accountAlias,
                accountAlias: accountAlias,
                authorizedRunID: runID,
                runID: runID,
                authorizedTaskOwnershipMarker: ownershipMarker,
                taskOwnershipMarker: ownershipMarker,
                zoneName:
                    CloudKitProductionQAShadowGuard.fixedManagedZoneName,
                authorizedNamespaceID: namespaceID,
                namespaceID: namespaceID,
                dataCategory: .minimumTextFixture,
                cleanupPolicy: .exactRunOwnedRecordsOnly,
                uiAuthority: .localSQLite,
                liveJournalAuthority: .fileRepository,
                includesRealJournal: false,
                personalJournalBeforeFingerprint: digest("f"),
                personalJournalCurrentFingerprint: digest("f"),
                schemaDeploymentReceipt:
                    CloudKitProductionSchemaDeploymentReceipt(
                        containerIdentifier: containerIdentifier,
                        environment: .production,
                        schemaGeneration: 1,
                        sourceCommit: String(repeating: "1", count: 40),
                        additiveReviewDigest: digest("1"),
                        dashboardDiffDigest: digest("2"),
                        deploymentReceiptDigest: schemaReceiptDigest
                    ),
                authorizedSchemaDeploymentReceiptDigest:
                    schemaReceiptDigest,
                namespaceAcknowledgement:
                    namespaceAcknowledgement(),
                action: action
            )
        )
    }

    private func scope(
        namespaceID: String? = nil
    ) throws -> CloudKitProductionQAShadowLedgerScope {
        try CloudKitProductionQAShadowLedgerScope(
            containerIdentifier: containerIdentifier,
            accountAlias: accountAlias,
            runID: runID,
            taskOwnershipMarker: ownershipMarker,
            zoneName: CloudKitProductionQAShadowGuard.fixedManagedZoneName,
            namespaceID: namespaceID ?? self.namespaceID,
            schemaDeploymentReceiptDigest: schemaReceiptDigest,
            accountSession: accountSession,
            engineGeneration: 7
        )
    }

    private func serviceScope(
        namespaceID: String? = nil,
        accountDigest: String? = nil,
        zoneName: String? = nil,
        engineGeneration: Int64 = 7
    ) -> CloudKitSyncEngineServiceScope {
        CloudKitSyncEngineServiceScope(
            namespaceID: namespaceID ?? self.namespaceID,
            accountSession: try! CloudKitAccountSessionFence(
                accountScopeDigest:
                    accountDigest ?? accountScopeDigest,
                generation: accountGeneration
            ),
            zoneName: zoneName
                ?? CloudKitProductionQAShadowGuard.fixedManagedZoneName,
            engineGeneration: engineGeneration
        )
    }

    private func namespaceAcknowledgement(
        namespaceID: String? = nil,
        runID: UUID? = nil,
        accountAlias: String? = nil,
        zoneName: String? = nil,
        schemaReceiptDigest: String? = nil,
        serverDigest: String? = nil
    ) -> CloudKitProductionQANamespaceAcknowledgement {
        let scopedNamespaceID = namespaceID ?? self.namespaceID
        let scopedRunID = runID ?? self.runID
        let scopedAccountAlias = accountAlias ?? self.accountAlias
        let scopedZoneName = zoneName
            ?? CloudKitProductionQAShadowGuard.fixedManagedZoneName
        let scopedSchemaReceiptDigest =
            schemaReceiptDigest ?? self.schemaReceiptDigest

        guard scopedZoneName
                == CloudKitProductionQAShadowGuard.fixedManagedZoneName,
              serverDigest == nil else {
            return CloudKitProductionQANamespaceAcknowledgement(
                containerIdentifier: containerIdentifier,
                accountAlias: scopedAccountAlias,
                zoneName: scopedZoneName,
                namespaceID: scopedNamespaceID,
                runID: scopedRunID,
                schemaDeploymentReceiptDigest:
                    scopedSchemaReceiptDigest,
                serverAcknowledgementDigest:
                    serverDigest ?? digest("e")
            )
        }

        let verificationScope =
            try! CloudKitProductionQANamespaceVerificationScope(
                containerIdentifier: containerIdentifier,
                environment: .production,
                databaseScope: .privateDatabase,
                accountAlias: scopedAccountAlias,
                accountSession: accountSession,
                runID: scopedRunID,
                taskOwnershipMarker:
                    "localjournal.production-qa."
                        + scopedRunID.uuidString,
                zoneName: scopedZoneName,
                schemaDeploymentReceiptDigest:
                    scopedSchemaReceiptDigest,
                payload:
                    CloudKitProductionQANamespaceCanonicalPayload(
                        namespaceID: scopedNamespaceID,
                        manifestDigest: digest("4"),
                        lineageDigest: digest("5"),
                        addressingKey:
                            Data(repeating: 0x6a, count: 32)
                    )
            )
        let readback = CloudKitProductionQANamespaceReadback(
            containerIdentifier:
                verificationScope.containerIdentifier,
            environment: verificationScope.environment,
            databaseScope: verificationScope.databaseScope,
            accountAlias: verificationScope.accountAlias,
            accountSession: verificationScope.accountSession,
            runID: verificationScope.runID,
            taskOwnershipMarker:
                verificationScope.taskOwnershipMarker,
            zoneName: verificationScope.zoneName,
            recordName:
                CloudKitProductionQANamespaceProvenanceVerifier
                    .fixedRecordName,
            recordType:
                CloudKitProductionQANamespaceProvenanceVerifier
                    .fixedRecordType,
            schemaDeploymentReceiptDigest:
                verificationScope.schemaDeploymentReceiptDigest,
            payload: verificationScope.payload,
            serverRecordDigest:
                CloudKitProductionQANamespaceProvenanceVerifier
                    .canonicalServerRecordDigest(
                        for: verificationScope
                    )
        )
        return try! CloudKitProductionQANamespaceProvenanceVerifier.verify(
            .serverRefetched(readback),
            against: verificationScope
        )
    }

    private func components() throws -> [SyncComponentID] {
        [
            try SyncComponentID(
                kind: .operationRoot,
                logicalDigest: digest("3")
            ),
            try SyncComponentID(
                kind: .eventEnvelope,
                logicalDigest: digest("4")
            ),
        ]
    }

    private func envelope() throws -> SyncOperationEnvelope {
        try SyncOperationEnvelope(
            operationID: operationID,
            namespaceDigest: namespaceID,
            semanticDigest: digest("5"),
            accountGeneration: accountGeneration,
            requiredComponents: components()
        )
    }

    private func bindings() throws -> [SyncRecordBinding] {
        let values = try components()
        return [
            try SyncRecordBinding(
                component: values[0],
                opaqueRecordName: "lj1_operation_root",
                accountGeneration: accountGeneration
            ),
            try SyncRecordBinding(
                component: values[1],
                opaqueRecordName: "lj1_event_envelope",
                accountGeneration: accountGeneration
            ),
        ]
    }

    private func makeLedger() throws -> CloudKitProductionQAShadowLedger {
        try CloudKitProductionQAShadowLedger(
            authorization: authorization(),
            scope: scope()
        )
    }

    private func boundLedger() throws -> CloudKitProductionQAShadowLedger {
        var ledger = try makeLedger()
        try ledger.markNamespaceBound(namespaceAcknowledgement())
        return ledger
    }

    private func boundLedgerWithOperation()
        throws -> CloudKitProductionQAShadowLedger
    {
        var ledger = try boundLedger()
        _ = try ledger.enqueue(
            envelope: envelope(),
            bindings: bindings()
        )
        return ledger
    }

    private func success(
        _ pending: PendingRemoteChange
    ) -> RemoteRecordResult {
        RemoteRecordResult(
            binding: pending.binding,
            callbackAccountGeneration: accountGeneration,
            attempt: pending.attempt,
            leaseToken: pending.leaseToken,
            outcome: .success
        )
    }
}
