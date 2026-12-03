import Foundation
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport
import LocalJournalCore
import XCTest

final class Phase8CloudKitProductionQAShadowGuardTests: XCTestCase {
    func testCallerConstructedNamespaceDigestOrSaveCallbackCannotAuthorizePublishUntilExactFixedRecordIsServerRefetched()
        throws
    {
        var preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.namespaceAcknowledgement =
            makeCallerConstructedAcknowledgement()
        assertRejected(
            preflight,
            as: .namespaceServerRefetchProvenanceRequired
        )

        let scope = try makeNamespaceVerificationScope()
        let readback = makeNamespaceReadback(for: scope)

        XCTAssertThrowsError(
            try CloudKitProductionQANamespaceProvenanceVerifier.verify(
                .saveCallback(readback),
                against: scope
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQANamespaceVerificationError,
                .saveCallbackCannotAuthorize
            )
        }

        preflight.namespaceAcknowledgement =
            try CloudKitProductionQANamespaceProvenanceVerifier.verify(
                .serverRefetched(readback),
                against: scope
            )
        let authorization = try CloudKitProductionQAShadowGuard.authorize(
            preflight
        )

        XCTAssertTrue(authorization.mayPublishComponents)
    }

    func testServerRefetchRequiresExactRecordScopeAndCanonicalPayload()
        throws
    {
        let scope = try makeNamespaceVerificationScope()
        let otherSession = try CloudKitAccountSessionFence(
            accountScopeDigest: digest("8"),
            generation: try SyncAccountGeneration(9)
        )
        let otherPayload = try CloudKitProductionQANamespaceCanonicalPayload(
            namespaceID: scope.payload.namespaceID,
            manifestDigest: digest("7"),
            lineageDigest: scope.payload.lineageDigest,
            addressingKey: scope.payload.addressingKey
        )
        let otherLineagePayload =
            try CloudKitProductionQANamespaceCanonicalPayload(
                namespaceID: scope.payload.namespaceID,
                manifestDigest: scope.payload.manifestDigest,
                lineageDigest: digest("6"),
                addressingKey: scope.payload.addressingKey
            )
        let otherAddressingKeyPayload =
            try CloudKitProductionQANamespaceCanonicalPayload(
                namespaceID: scope.payload.namespaceID,
                manifestDigest: scope.payload.manifestDigest,
                lineageDigest: scope.payload.lineageDigest,
                addressingKey: Data(repeating: 0x7b, count: 32)
            )

        assertNamespaceVerificationRejected(
            makeNamespaceReadback(for: scope, recordName: "caller-name"),
            against: scope,
            as: .fixedRecordMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(for: scope, recordType: "CallerType"),
            against: scope,
            as: .fixedRecordMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(for: scope, environment: .development),
            against: scope,
            as: .scopeMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(for: scope, databaseScope: .publicDatabase),
            against: scope,
            as: .scopeMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(for: scope, accountSession: otherSession),
            against: scope,
            as: .scopeMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(
                for: scope,
                runID: UUID(
                    uuidString: "80000000-0000-4000-8000-000000000099"
                )!
            ),
            against: scope,
            as: .scopeMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(for: scope, zoneName: "ForeignZone"),
            against: scope,
            as: .scopeMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(
                for: scope,
                schemaDeploymentReceiptDigest: digest("0")
            ),
            against: scope,
            as: .scopeMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(for: scope, payload: otherPayload),
            against: scope,
            as: .canonicalPayloadMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(
                for: scope,
                payload: otherLineagePayload
            ),
            against: scope,
            as: .canonicalPayloadMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(
                for: scope,
                payload: otherAddressingKeyPayload
            ),
            against: scope,
            as: .canonicalPayloadMismatch
        )
        assertNamespaceVerificationRejected(
            makeNamespaceReadback(
                for: scope,
                serverRecordDigest: digest("0")
            ),
            against: scope,
            as: .serverRecordDigestMismatch
        )
    }

    func testExactNamespaceBootstrapIsTheOnlyActionAllowedBeforeServerACK()
        throws
    {
        var preflight = makePreflight(action: .namespaceCompareAndCreate)
        preflight.namespaceAcknowledgement = nil

        let authorization = try CloudKitProductionQAShadowGuard.authorize(
            preflight
        )

        XCTAssertEqual(authorization.action, .namespaceCompareAndCreate)
        XCTAssertFalse(authorization.mayPublishComponents)
        XCTAssertEqual(authorization.uiAuthority, .localSQLite)
        XCTAssertEqual(authorization.liveJournalAuthority, .fileRepository)

        preflight.action = .publishMinimumTextFixture
        assertRejected(preflight, as: .namespaceAcknowledgementRequired)
    }

    func testComponentPublishRequiresExactServerACKAndNeverAllowsRealJournal()
        throws
    {
        let preflight = makePreflight(action: .publishMinimumTextFixture)
        let authorization = try CloudKitProductionQAShadowGuard.authorize(
            preflight
        )

        XCTAssertTrue(authorization.mayPublishComponents)
        XCTAssertFalse(authorization.includesRealJournal)
        XCTAssertEqual(authorization.dataCategory, .minimumTextFixture)

        var wrongNamespace = preflight
        wrongNamespace.namespaceAcknowledgement = makeAcknowledgement(
            namespaceID: digest("f")
        )
        assertRejected(wrongNamespace, as: .namespaceAcknowledgementMismatch)

        var wrongRun = preflight
        wrongRun.namespaceAcknowledgement = makeAcknowledgement(
            runID: UUID(
                uuidString: "80000000-0000-4000-8000-000000000099"
            )!
        )
        assertRejected(wrongRun, as: .namespaceAcknowledgementMismatch)
    }

    func testExplicitProductionQAOptInAndExactAuthorizedScopeAreMandatory() {
        var preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.allowRealProductionQAAudit = false
        assertRejected(preflight, as: .explicitOptInRequired)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.containerIdentifier = "iCloud.example.foreign"
        assertRejected(preflight, as: .containerMismatch)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.accountAlias = "qa-account-b"
        assertRejected(preflight, as: .accountAllowlistMismatch)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.runID = UUID()
        assertRejected(preflight, as: .runOwnershipMismatch)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.taskOwnershipMarker = "foreign-run"
        assertRejected(preflight, as: .runOwnershipMismatch)
    }

    func testProductionPrivateFixedZoneOnly() {
        var preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.environment = .development
        assertRejected(preflight, as: .productionEnvironmentRequired)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.databaseScope = .sharedDatabase
        assertRejected(preflight, as: .privateDatabaseRequired)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.zoneName = "LocalJournalAuditV1-\(runID.uuidString)"
        assertRejected(preflight, as: .fixedManagedZoneRequired)
    }

    func testSchemaReceiptMustMatchTheExplicitDeploymentAuthorization() {
        var preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.authorizedSchemaDeploymentReceiptDigest = digest("0")
        assertRejected(preflight, as: .schemaDeploymentReceiptMismatch)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.schemaDeploymentReceipt = CloudKitProductionSchemaDeploymentReceipt(
            containerIdentifier: containerIdentifier,
            environment: .development,
            schemaGeneration: 1,
            sourceCommit: commit,
            additiveReviewDigest: digest("a"),
            dashboardDiffDigest: digest("b"),
            deploymentReceiptDigest: digest("c")
        )
        assertRejected(preflight, as: .schemaDeploymentReceiptMismatch)
    }

    func testPersonalJournalFingerprintMustBeContentFreeAndUnchanged() {
        var preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.personalJournalCurrentFingerprint = digest("9")
        assertRejected(preflight, as: .personalJournalFingerprintChanged)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.personalJournalBeforeFingerprint = "not-a-digest"
        assertRejected(preflight, as: .invalidFingerprint)
    }

    func testOnlyMinimumTextFixtureAndLocalSQLiteUIAuthorityAreAdmitted() {
        var preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.dataCategory = .managedMedia
        assertRejected(preflight, as: .minimumTextFixtureRequired)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.uiAuthority = .remoteReplica
        assertRejected(preflight, as: .localSQLiteUIAuthorityRequired)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.liveJournalAuthority = .managedSQLite
        assertRejected(preflight, as: .fileJournalAuthorityRequired)

        preflight = makePreflight(action: .publishMinimumTextFixture)
        preflight.includesRealJournal = true
        assertRejected(preflight, as: .realJournalForbidden)
    }

    func testCleanupNeverDeletesZoneNamespaceOrForeignRecords() throws {
        let authorization = try CloudKitProductionQAShadowGuard.authorize(
            makePreflight(action: .cleanupRunOwnedRecords)
        )
        let cleanup = CloudKitProductionQACleanupGuard(
            authorization: authorization
        )

        XCTAssertNoThrow(
            try cleanup.validate(
                .deleteRecords([
                    .init(
                        recordName: "lj1_run_owned_text_component",
                        recordType: "LJEventEnvelopeV1",
                        taskOwnershipMarker: ownershipMarker
                    ),
                ])
            )
        )
        assertCleanupRejected(cleanup, .deleteWholeZone)
        assertCleanupRejected(
            cleanup,
            .deleteRecords([
                .init(
                    recordName: "LJNamespaceV1",
                    recordType: "LJNamespaceV1",
                    taskOwnershipMarker: ownershipMarker
                ),
            ])
        )
        assertCleanupRejected(
            cleanup,
            .deleteRecords([
                .init(
                    recordName: "lj1_foreign",
                    recordType: "LJEventEnvelopeV1",
                    taskOwnershipMarker: "foreign-run"
                ),
            ])
        )
        assertCleanupRejected(
            cleanup,
            .deleteRecords([
                .init(
                    recordName: "lj1_media",
                    recordType: "LJMediaBlobV1",
                    taskOwnershipMarker: ownershipMarker
                ),
            ])
        )
    }

    func testDescriptionsAreContentFreeAndDoNotExposeScopeIdentity() throws {
        let preflight = makePreflight(action: .publishMinimumTextFixture)
        let authorization = try CloudKitProductionQAShadowGuard.authorize(
            preflight
        )

        XCTAssertEqual(
            String(describing: authorization),
            "CloudKitProductionQAShadowAuthorization(redacted)"
        )
        XCTAssertEqual(String(reflecting: authorization), String(describing: authorization))
        XCTAssertFalse(String(describing: authorization).contains(preflight.accountAlias))
        XCTAssertFalse(String(describing: authorization).contains(preflight.namespaceID))
        XCTAssertFalse(String(describing: authorization).contains(preflight.taskOwnershipMarker))
    }

    private let containerIdentifier = "iCloud.com.example.daypost"
    private let runID = UUID(
        uuidString: "80000000-0000-4000-8000-000000000001"
    )!
    private let commit = String(repeating: "1", count: 40)

    private var ownershipMarker: String {
        "localjournal.production-qa.\(runID.uuidString)"
    }

    private var accountSession: CloudKitAccountSessionFence {
        get throws {
            try CloudKitAccountSessionFence(
                accountScopeDigest: digest("9"),
                generation: try SyncAccountGeneration(8)
            )
        }
    }

    private func digest(_ character: Character) -> String {
        String(repeating: character, count: 64)
    }

    private func makeReceipt() -> CloudKitProductionSchemaDeploymentReceipt {
        CloudKitProductionSchemaDeploymentReceipt(
            containerIdentifier: containerIdentifier,
            environment: .production,
            schemaGeneration: 1,
            sourceCommit: commit,
            additiveReviewDigest: digest("a"),
            dashboardDiffDigest: digest("b"),
            deploymentReceiptDigest: digest("c")
        )
    }

    private func makeAcknowledgement(
        namespaceID: String? = nil,
        runID: UUID? = nil
    ) -> CloudKitProductionQANamespaceAcknowledgement {
        let scope = try! makeNamespaceVerificationScope(
            namespaceID: namespaceID,
            runID: runID
        )
        return try! CloudKitProductionQANamespaceProvenanceVerifier.verify(
            .serverRefetched(makeNamespaceReadback(for: scope)),
            against: scope
        )
    }

    private func makeCallerConstructedAcknowledgement()
        -> CloudKitProductionQANamespaceAcknowledgement
    {
        CloudKitProductionQANamespaceAcknowledgement(
            containerIdentifier: containerIdentifier,
            accountAlias: "qa-account-a",
            zoneName: CloudKitProductionQAShadowGuard.fixedManagedZoneName,
            namespaceID: digest("d"),
            runID: runID,
            schemaDeploymentReceiptDigest: digest("c"),
            serverAcknowledgementDigest: digest("e")
        )
    }

    private func makeNamespaceVerificationScope(
        namespaceID: String? = nil,
        runID: UUID? = nil
    ) throws
        -> CloudKitProductionQANamespaceVerificationScope
    {
        let scopedRunID = runID ?? self.runID
        return try CloudKitProductionQANamespaceVerificationScope(
            containerIdentifier: containerIdentifier,
            environment: .production,
            databaseScope: .privateDatabase,
            accountAlias: "qa-account-a",
            accountSession: accountSession,
            runID: scopedRunID,
            taskOwnershipMarker:
                "localjournal.production-qa.\(scopedRunID.uuidString)",
            zoneName: CloudKitProductionQAShadowGuard.fixedManagedZoneName,
            schemaDeploymentReceiptDigest: digest("c"),
            payload: CloudKitProductionQANamespaceCanonicalPayload(
                namespaceID: namespaceID ?? digest("d"),
                manifestDigest: digest("4"),
                lineageDigest: digest("5"),
                addressingKey: Data(repeating: 0x6a, count: 32)
            )
        )
    }

    private func makeNamespaceReadback(
        for scope: CloudKitProductionQANamespaceVerificationScope,
        environment: CloudKitAuditEnvironment? = nil,
        databaseScope: CloudKitAuditDatabaseScope? = nil,
        accountSession: CloudKitAccountSessionFence? = nil,
        runID: UUID? = nil,
        zoneName: String? = nil,
        recordName: String? = nil,
        recordType: String? = nil,
        schemaDeploymentReceiptDigest: String? = nil,
        payload: CloudKitProductionQANamespaceCanonicalPayload? = nil,
        serverRecordDigest: String? = nil
    ) -> CloudKitProductionQANamespaceReadback {
        CloudKitProductionQANamespaceReadback(
            containerIdentifier: scope.containerIdentifier,
            environment: environment ?? scope.environment,
            databaseScope: databaseScope ?? scope.databaseScope,
            accountAlias: scope.accountAlias,
            accountSession: accountSession ?? scope.accountSession,
            runID: runID ?? scope.runID,
            taskOwnershipMarker: scope.taskOwnershipMarker,
            zoneName: zoneName ?? scope.zoneName,
            recordName: recordName ??
                CloudKitProductionQANamespaceProvenanceVerifier
                    .fixedRecordName,
            recordType: recordType ??
                CloudKitProductionQANamespaceProvenanceVerifier
                    .fixedRecordType,
            schemaDeploymentReceiptDigest: schemaDeploymentReceiptDigest
                ?? scope.schemaDeploymentReceiptDigest,
            payload: payload ?? scope.payload,
            serverRecordDigest: serverRecordDigest ??
                CloudKitProductionQANamespaceProvenanceVerifier
                    .canonicalServerRecordDigest(for: scope)
        )
    }

    private func makePreflight(
        action: CloudKitProductionQAShadowAction
    ) -> CloudKitProductionQAShadowPreflight {
        CloudKitProductionQAShadowPreflight(
            allowRealProductionQAAudit: true,
            authorizedContainerIdentifier: containerIdentifier,
            containerIdentifier: containerIdentifier,
            environment: .production,
            databaseScope: .privateDatabase,
            authorizedAccountAlias: "qa-account-a",
            accountAlias: "qa-account-a",
            authorizedRunID: runID,
            runID: runID,
            authorizedTaskOwnershipMarker: ownershipMarker,
            taskOwnershipMarker: ownershipMarker,
            zoneName: CloudKitProductionQAShadowGuard.fixedManagedZoneName,
            authorizedNamespaceID: digest("d"),
            namespaceID: digest("d"),
            dataCategory: .minimumTextFixture,
            cleanupPolicy: .exactRunOwnedRecordsOnly,
            uiAuthority: .localSQLite,
            liveJournalAuthority: .fileRepository,
            includesRealJournal: false,
            personalJournalBeforeFingerprint: digest("f"),
            personalJournalCurrentFingerprint: digest("f"),
            schemaDeploymentReceipt: makeReceipt(),
            authorizedSchemaDeploymentReceiptDigest: digest("c"),
            namespaceAcknowledgement: makeAcknowledgement(),
            action: action
        )
    }

    private func assertRejected(
        _ preflight: CloudKitProductionQAShadowPreflight,
        as expected: CloudKitProductionQAShadowGuardError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try CloudKitProductionQAShadowGuard.authorize(preflight),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQAShadowGuardError,
                expected,
                file: file,
                line: line
            )
        }
    }

    private func assertCleanupRejected(
        _ cleanup: CloudKitProductionQACleanupGuard,
        _ action: CloudKitProductionQACleanupAction,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try cleanup.validate(action),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQAShadowGuardError,
                .cleanupScopeMismatch,
                file: file,
                line: line
            )
        }
    }

    private func assertNamespaceVerificationRejected(
        _ readback: CloudKitProductionQANamespaceReadback,
        against scope: CloudKitProductionQANamespaceVerificationScope,
        as expected: CloudKitProductionQANamespaceVerificationError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try CloudKitProductionQANamespaceProvenanceVerifier.verify(
                .serverRefetched(readback),
                against: scope
            ),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionQANamespaceVerificationError,
                expected,
                file: file,
                line: line
            )
        }
    }
}
