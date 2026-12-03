import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthoritySemanticEvidenceVerifierTests:
    XCTestCase
{
    func testVerifierDerivesExactCrossBoundEvidenceFromFixedRunArtifacts()
        async throws
    {
        let fixture = try SemanticEvidenceFixture(label: "success")
        defer { fixture.remove() }
        let prepared = try await fixture.prepare()

        let verification = try await
            JournalManagedAuthoritySemanticEvidenceVerifier()
                .verify(fixtureRunToken: prepared.token)
        assertNotEncodable(verification)

        let evidence = try await verification.consumeForPreflight()
        assertNotEncodable(evidence)
        XCTAssertEqual(evidence.runID, prepared.token.layout.runID)
        XCTAssertEqual(evidence.namespaceID, prepared.namespaceID)
        XCTAssertEqual(
            evidence.migrationEpochDigest,
            prepared.migrationEpochDigest
        )
        XCTAssertEqual(
            evidence.managedLineageID,
            prepared.handoff.context.managedLineageID
        )
        XCTAssertEqual(
            evidence.migrationManifestDigest,
            prepared.handoff.context.migrationManifestDigest
        )
        XCTAssertEqual(
            evidence.sourceFingerprintDigest,
            prepared.sourceFingerprint.fingerprintDigest
        )
        XCTAssertEqual(evidence.parityReportDigest, prepared.report.reportDigest)
        XCTAssertEqual(
            evidence.parityReceiptDigest,
            prepared.receipt.receiptDigest
        )
        XCTAssertEqual(evidence.rootIdentityDigest.utf8.count, 64)
        XCTAssertEqual(evidence.databaseSnapshotDigest.utf8.count, 64)
        XCTAssertEqual(evidence.databaseByteDigest.utf8.count, 64)
        XCTAssertEqual(evidence.backupReceiptDigest.utf8.count, 64)
        XCTAssertGreaterThan(evidence.requiredFreeBytes, 0)
        XCTAssertGreaterThanOrEqual(
            evidence.availableFreeBytes,
            evidence.requiredFreeBytes
        )

        do {
            _ = try await verification.consumeForPreflight()
            XCTFail("Semantic evidence verification must be single-use")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedAuthoritySemanticEvidenceError,
                .verificationConsumed
            )
        }
    }

    func testArbitraryBytesAndMatchingCallerStyleClaimsCannotMintEvidence()
        async throws
    {
        let fixture = try SemanticEvidenceFixture(label: "arbitrary")
        defer { fixture.remove() }
        let prepared = try await fixture.prepare()
        let callerClaim = """
        {"backupMatches":true,"manifestDigest":"\(prepared.handoff.context.migrationManifestDigest)","parityPassed":true}
        """
        try Data(callerClaim.utf8).write(
            to: prepared.token.layout.parityReportURL,
            options: .atomic
        )

        await assertSemanticEvidenceRejected(.invalidParityEvidence) {
            try await JournalManagedAuthoritySemanticEvidenceVerifier()
                .verify(fixtureRunToken: prepared.token)
        }
    }

    func testIndividuallyValidManifestAndParityFromDifferentRunFailClosed()
        async throws
    {
        let fixture = try SemanticEvidenceFixture(label: "cross-binding")
        defer { fixture.remove() }
        let prepared = try await fixture.prepare()
        let otherHandoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: [],
            journalNamespaceID: String(repeating: "d", count: 64),
            migrationEpochDigest: String(repeating: "e", count: 64),
            migrationSeedDigest: String(repeating: "f", count: 64),
            sourceProtocolVersion: 4
        )
        try otherHandoff.canonicalJSONData().write(
            to: prepared.token.layout.manifestURL,
            options: .atomic
        )

        await assertSemanticEvidenceRejected(.evidenceMismatch) {
            try await JournalManagedAuthoritySemanticEvidenceVerifier()
                .verify(fixtureRunToken: prepared.token)
        }
    }

    func testBackupReceiptCannotBlessAChangedDatabaseSnapshot() async throws {
        let fixture = try SemanticEvidenceFixture(label: "backup-change")
        defer { fixture.remove() }
        let prepared = try await fixture.prepare()
        try executeSemanticEvidenceSQL(
            at: prepared.token.layout.backupURL,
            sql: """
            UPDATE journal_scope
            SET local_store_id = 'changed-after-backup-receipt'
            """
        )

        await assertSemanticEvidenceRejected(.invalidBackupReceipt) {
            try await JournalManagedAuthoritySemanticEvidenceVerifier()
                .verify(fixtureRunToken: prepared.token)
        }
    }

    func testVerifiedBackupMustStillMatchExactCurrentManagedDatabase()
        async throws
    {
        let fixture = try SemanticEvidenceFixture(label: "current-change")
        defer { fixture.remove() }
        let prepared = try await fixture.prepare()
        try executeSemanticEvidenceSQL(
            at: prepared.token.layout.databaseURL,
            sql: """
            UPDATE journal_scope
            SET local_store_id = 'changed-after-verified-backup'
            """
        )

        await assertSemanticEvidenceRejected(.evidenceMismatch) {
            try await JournalManagedAuthoritySemanticEvidenceVerifier()
                .verify(fixtureRunToken: prepared.token)
        }
    }
}

private struct SemanticEvidencePreparedFixture {
    let token: JournalTaskOwnedFixtureRunToken
    let namespaceID: String
    let migrationEpochDigest: String
    let handoff: JournalLegacyShadowImportHandoff
    let sourceFingerprint: JournalLegacySourceFingerprint
    let report: JournalLegacyParityReport
    let receipt: JournalLegacyParityScanReceipt
}

private struct SemanticEvidenceParityEnvelope: Codable {
    let sourceFingerprint: JournalLegacySourceFingerprint
    let report: JournalLegacyParityReport
    let receipt: JournalLegacyParityScanReceipt
}

private struct SemanticEvidenceBackupReceiptFixture: Codable {
    let schemaVersion: Int
    let format: String
    let verification: JournalSQLiteBackupVerification
}

private final class SemanticEvidenceFixture {
    let retainedFactory: JournalTaskOwnedFixtureRunFactory

    init(label: String) throws {
        _ = label
        retainedFactory = try .makeFreshTaskOwnedIssuer()
    }

    func prepare() async throws -> SemanticEvidencePreparedFixture {
        let token = try retainedFactory.allocateSyntheticRun()
        let namespaceID = String(repeating: "a", count: 64)
        let migrationEpochDigest = String(repeating: "b", count: 64)
        let inventory = try JournalLegacyValidatedInventory.freeze(
            branchEvents: [],
            exactPairCandidates: [],
            quarantineEvidence: [],
            drafts: [],
            canonicalDivergences: []
        )
        let handoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: inventory.importerArtifacts,
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: String(repeating: "c", count: 64),
            sourceProtocolVersion: 4
        )
        let result = try JournalLegacyShadowImporter(
            localDeviceIdentity: "semantic-evidence-fixture"
        ).importBatch(
            handoff: handoff,
            artifacts: inventory.importerArtifacts,
            ledger: nil,
            maximumArtifactCount: 1
        )
        let store = try await JournalManagedStore.create(
            at: token.layout.databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "semantic-\(UUID().uuidString.lowercased())",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_750_200_000_000
            )
        )
        _ = try await store.applyLegacyImportBatch(
            JournalManagedLegacyImportBatch(
                journalNamespaceID: namespaceID,
                migrationEpochDigest: migrationEpochDigest,
                validatedInventorySourceFingerprint:
                    inventory.sourceFingerprint,
                importHandoff: handoff,
                result: result,
                observedAtMilliseconds: 1_750_200_001_000
            )
        )
        let sourceFingerprint = try JournalLegacySourceFingerprint(
            regularFileCount: 0,
            directoryCount: 1,
            totalByteCount: 0,
            canonicalListingDigest: inventory.sourceFingerprint,
            sourcePairSetDigest: String(repeating: "1", count: 64),
            metadataDigest: String(repeating: "2", count: 64)
        )
        let parity = try await store.evaluateLegacyParity(
            inventory: inventory,
            sourceFingerprint: sourceFingerprint,
            frozenSearchCorpus: [],
            managedTargetIntegrityGeneration: 1
        )
        let receipt = try XCTUnwrap(parity.receipt)
        _ = try await store.verifyIntegrity()
        await store.close()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try handoff.canonicalJSONData().write(
            to: token.layout.manifestURL,
            options: .withoutOverwriting
        )
        try encoder.encode(
            SemanticEvidenceParityEnvelope(
                sourceFingerprint: sourceFingerprint,
                report: parity.report,
                receipt: receipt
            )
        ).write(
            to: token.layout.parityReportURL,
            options: .withoutOverwriting
        )
        let backupVerification =
            try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: token.layout.databaseURL,
                destinationDatabaseURL: token.layout.backupURL
            )
        let semanticReceiptURL = URL(
            fileURLWithPath:
                token.layout.backupURL.path
                + ".localjournal-verification.json",
            isDirectory: false
        )
        try FileManager.default.removeItem(at: semanticReceiptURL)
        try encoder.encode(
            SemanticEvidenceBackupReceiptFixture(
                schemaVersion: 1,
                format: "LocalJournal.SQLiteRecoveryBackup.v1",
                verification: backupVerification
            )
        ).write(
            to: semanticReceiptURL,
            options: .withoutOverwriting
        )
        return SemanticEvidencePreparedFixture(
            token: token,
            namespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            handoff: handoff,
            sourceFingerprint: sourceFingerprint,
            report: parity.report,
            receipt: receipt
        )
    }

    func remove() {
        retainedFactory.removeTaskOwnedIssuer()
    }
}

private func assertSemanticEvidenceRejected(
    _ expected: JournalManagedAuthoritySemanticEvidenceError,
    operation: () async throws -> Any
) async {
    do {
        _ = try await operation()
        XCTFail("Expected semantic evidence rejection")
    } catch {
        XCTAssertEqual(
            error as? JournalManagedAuthoritySemanticEvidenceError,
            expected
        )
    }
}

private func assertNotEncodable(_ value: Any) {
    XCTAssertFalse(value is any Encodable)
}

private func executeSemanticEvidenceSQL(
    at databaseURL: URL,
    sql: String
) throws {
    var database: OpaquePointer?
    let openResult = sqlite3_open_v2(
        databaseURL.path,
        &database,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
        nil
    )
    guard openResult == SQLITE_OK, let database else {
        if let database { sqlite3_close_v2(database) }
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close_v2(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw CocoaError(.fileWriteUnknown)
    }
}
