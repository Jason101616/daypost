import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationManagedRecoveryRoundTripTests: XCTestCase {
    func testRecoveryRoundTripRestoresCanonicalAndProtectedStateWithoutMutatingSource() async throws {
        let fixture = try ManagedRecoveryRoundTripFixture(label: "complete-round-trip")
        defer { fixture.remove() }
        try await fixture.seed()

        let sourceBefore = try fixture.snapshot(at: fixture.sourceDatabaseURL)
        let sourceStore = try await JournalManagedStore.open(
            at: fixture.sourceDatabaseURL
        )
        let expectedLease = try await sourceStore.remoteDeliveryStatus(
            changeID: fixture.remoteChangeID
        )
        await sourceStore.close()
        let verification = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )
        let restoredStore = try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
            backupDatabaseURL: fixture.backupDatabaseURL,
            restoreDirectoryURL: fixture.restoreDirectoryURL
        )
        let searchResults = try await restoredStore.searchManagedProjections(
            fixture.searchToken,
            limit: 10
        )
        let restoredLease = try await restoredStore.remoteDeliveryStatus(
            changeID: fixture.remoteChangeID
        )
        _ = try await restoredStore.verifyIntegrity()
        await restoredStore.close()

        let restoredURL = fixture.restoreDirectoryURL.appendingPathComponent("journal.sqlite")
        let backup = try fixture.snapshot(at: fixture.backupDatabaseURL)
        let restored = try fixture.snapshot(at: restoredURL)
        let sourceAfter = try fixture.snapshot(at: fixture.sourceDatabaseURL)

        XCTAssertEqual(verification.counts.events, 1)
        XCTAssertEqual(searchResults.map(\.entryID), [fixture.entryID.description])
        XCTAssertEqual(restoredLease, expectedLease)
        XCTAssertEqual(restoredLease?.state, .leased)
        XCTAssertEqual(sourceAfter, sourceBefore, "Backup/restore must not mutate the source store.")
        XCTAssertEqual(backup, sourceBefore)
        XCTAssertEqual(restored, sourceBefore)
        XCTAssertEqual(restored.tableCounts["conflicts"], 1)
        XCTAssertEqual(restored.tableCounts["sync_outbox"], 1)
        XCTAssertEqual(restored.tableCounts["export_outbox"], 1)
        XCTAssertEqual(restored.tableCounts["device_media_bindings"], 1)
        XCTAssertEqual(restored.tableCounts["protected_draft_generations"], 1)
        XCTAssertEqual(restored.tableCounts["protected_draft_state"], 1)
        XCTAssertEqual(restored.tableCounts["migration_ledger"], 1)
        XCTAssertEqual(restored.tableCounts["managed_entry_fts"], 1)
        XCTAssertEqual(restored.tableCounts["search_index_state"], 1)
    }

    func testRestoreDiscardsDerivedSearchDamageAndRebuildsFromCanonicalProjection() async throws {
        let fixture = try ManagedRecoveryRoundTripFixture(label: "search-rebuild")
        defer { fixture.remove() }
        try await fixture.seed()
        _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )

        let damaged = try ManagedRecoveryRawDatabase(
            url: fixture.backupDatabaseURL,
            readOnly: false
        )
        try damaged.execute("DELETE FROM managed_entry_fts")
        try damaged.execute(
            """
            UPDATE search_index_state
            SET state = 1,
                indexed_projection_generation = source_projection_generation,
                cursor_entry_id = NULL
            """
        )
        damaged.close()

        let restoredStore = try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
            backupDatabaseURL: fixture.backupDatabaseURL,
            restoreDirectoryURL: fixture.restoreDirectoryURL
        )
        let rebuiltResults = try await restoredStore.searchManagedProjections(
            fixture.searchToken,
            limit: 10
        )
        await restoredStore.close()

        XCTAssertEqual(
            rebuiltResults.map(\.entryID),
            [fixture.entryID.description],
            "Recovery restore must rebuild disposable FTS state from canonical projections."
        )
        let restoredURL = fixture.restoreDirectoryURL.appendingPathComponent("journal.sqlite")
        let restored = try ManagedRecoveryRawDatabase(url: restoredURL, readOnly: true)
        defer { restored.close() }
        XCTAssertEqual(try restored.integer("SELECT COUNT(*) FROM managed_entry_fts"), 1)
        XCTAssertEqual(
            try restored.integer(
                """
                SELECT COUNT(*) FROM search_index_state
                WHERE state = 1
                  AND indexed_projection_generation = source_projection_generation
                """
            ),
            1
        )
    }

    func testCorruptOrCanonicalTamperedBackupFailsClosedAndRemovesRestoreDirectory() async throws {
        let fixture = try ManagedRecoveryRoundTripFixture(label: "fail-closed")
        defer { fixture.remove() }
        try await fixture.seed()

        let corruptURL = fixture.rootURL.appendingPathComponent("corrupt.sqlite")
        _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: corruptURL
        )
        let originalBytes = try Data(contentsOf: corruptURL)
        try Data(originalBytes.prefix(128)).write(to: corruptURL, options: .atomic)
        let corruptRestore = fixture.rootURL.appendingPathComponent(
            "corrupt-restored",
            isDirectory: true
        )
        do {
            let unexpected = try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
                backupDatabaseURL: corruptURL,
                restoreDirectoryURL: corruptRestore
            )
            await unexpected.close()
            XCTFail("A truncated recovery backup must not open.")
        } catch {
            XCTAssertFalse(String(describing: error).contains(fixture.rootURL.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptRestore.path))

        _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )
        let tampered = try ManagedRecoveryRawDatabase(
            url: fixture.backupDatabaseURL,
            readOnly: false
        )
        try tampered.execute(
            "UPDATE conflicts SET canonical_conflict = X'74616D7065726564'"
        )
        tampered.close()

        do {
            let unexpected = try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
                backupDatabaseURL: fixture.backupDatabaseURL,
                restoreDirectoryURL: fixture.restoreDirectoryURL
            )
            await unexpected.close()
            XCTFail("A canonical conflict payload changed after backup verification must fail closed.")
        } catch {
            XCTAssertFalse(String(describing: error).contains(fixture.rootURL.path))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.restoreDirectoryURL.path),
            "A rejected backup must not publish a partial restore directory."
        )
    }

    func testBackupAttestationRejectsEveryRemoteLeaseAttemptAndStateTamper() async throws {
        let tamperStatements = [
            "UPDATE sync_outbox SET lease_account_scope_digest = '\(String(repeating: "c", count: 64))'",
            "UPDATE sync_outbox SET lease_engine_generation = 8",
            "UPDATE sync_outbox SET lease_token = '91000000-0000-4000-8000-000000000099'",
            "UPDATE sync_outbox SET lease_expires_at_ms = lease_expires_at_ms + 1",
            "UPDATE sync_outbox SET attempt_count = attempt_count + 1",
            "UPDATE sync_outbox SET state = 0",
        ]

        for (index, statement) in tamperStatements.enumerated() {
            let fixture = try ManagedRecoveryRoundTripFixture(
                label: "remote-lease-tamper-\(index)"
            )
            defer { fixture.remove() }
            try await fixture.seed()
            _ = try await JournalSQLiteRecoveryBackup
                .createVerifiedBackup(
                sourceDatabaseURL: fixture.sourceDatabaseURL,
                destinationDatabaseURL: fixture.backupDatabaseURL
            )
            let tampered = try ManagedRecoveryRawDatabase(
                url: fixture.backupDatabaseURL,
                readOnly: false
            )
            try tampered.execute(statement)
            tampered.close()

            do {
                _ = try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
                    at: fixture.backupDatabaseURL
                )
                XCTFail(
                    "Remote delivery tamper \(index) must fail full Store inspection"
                )
            } catch {
                XCTAssertEqual(
                    error as? JournalSQLiteRecoveryBackupError,
                    .invalidManagedStore
                )
            }

            do {
                let unexpected = try await JournalSQLiteRecoveryBackup
                    .restoreAndOpenVerifiedBackup(
                        backupDatabaseURL: fixture.backupDatabaseURL,
                        restoreDirectoryURL: fixture.restoreDirectoryURL
                    )
                await unexpected.close()
                XCTFail("Remote delivery tamper \(index) must invalidate attestation")
            } catch {
                XCTAssertEqual(
                    error as? JournalSQLiteRecoveryBackupError,
                    .invalidManagedStore
                )
            }
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.restoreDirectoryURL.path
                )
            )
        }
    }

    func testBackupCanonicalEventFingerprintCoversSourceAndInsertTime() async throws {
        let cases: [(label: String, sql: String)] = [
            (
                "inserted-at",
                "UPDATE event_nodes SET inserted_at_ms = inserted_at_ms + 1"
            ),
            (
                "source-kind",
                "UPDATE event_nodes SET source_kind = 0.5"
            ),
        ]

        for testCase in cases {
            try await assertBackupCanonicalEventFingerprintChanges(
                label: testCase.label,
                sql: testCase.sql
            )
        }
    }

    func testBackupCanonicalEventFingerprintCoversSchemaVersion() async throws {
        let fixture = try ManagedRecoveryRoundTripFixture(
            label: "event-fingerprint-schema-version"
        )
        defer { fixture.remove() }
        try await fixture.seed()
        _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )
        let changed = try ManagedRecoveryRawDatabase(
            url: fixture.backupDatabaseURL,
            readOnly: false
        )
        try changed.execute(
            """
            PRAGMA ignore_check_constraints = ON;
            UPDATE event_nodes SET schema_version = 2;
            """
        )
        changed.close()

        do {
            _ = try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
                at: fixture.backupDatabaseURL
            )
            XCTFail("Invalid event schema version must reject inspection")
        } catch {
            XCTAssertEqual(
                error as? JournalSQLiteRecoveryBackupError,
                .invalidManagedStore
            )
        }
        do {
            let unexpected = try await JournalSQLiteRecoveryBackup
                .restoreAndOpenVerifiedBackup(
                    backupDatabaseURL: fixture.backupDatabaseURL,
                    restoreDirectoryURL: fixture.restoreDirectoryURL
                )
            await unexpected.close()
            XCTFail("Invalid event schema version must reject restore")
        } catch {
            XCTAssertEqual(
                error as? JournalSQLiteRecoveryBackupError,
                .invalidManagedStore
            )
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.restoreDirectoryURL.path
            )
        )
    }

    private func assertBackupCanonicalEventFingerprintChanges(
        label: String,
        sql: String
    ) async throws {
        let fixture = try ManagedRecoveryRoundTripFixture(
            label: "event-fingerprint-\(label)"
        )
        defer { fixture.remove() }
        try await fixture.seed()
        let expected = try await JournalSQLiteRecoveryBackup
            .createVerifiedBackup(
                sourceDatabaseURL: fixture.sourceDatabaseURL,
                destinationDatabaseURL: fixture.backupDatabaseURL
            )
        let changed = try ManagedRecoveryRawDatabase(
            url: fixture.backupDatabaseURL,
            readOnly: false
        )
        try changed.execute(sql)
        changed.close()

        let observed = try await JournalSQLiteRecoveryBackup
            .inspectVerifiedBackup(at: fixture.backupDatabaseURL)
        XCTAssertNotEqual(
            observed.canonicalEventSHA256,
            expected.canonicalEventSHA256,
            "\(label) must change canonical event attestation"
        )

        do {
            let unexpected = try await JournalSQLiteRecoveryBackup
                .restoreAndOpenVerifiedBackup(
                    backupDatabaseURL: fixture.backupDatabaseURL,
                    restoreDirectoryURL: fixture.restoreDirectoryURL
                )
            await unexpected.close()
            XCTFail("\(label) must not match the original manifest")
        } catch {
            XCTAssertEqual(
                error as? JournalSQLiteRecoveryBackupError,
                .invalidManagedStore
            )
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.restoreDirectoryURL.path
            ),
            "Rejected restore must not publish a directory"
        )
    }
}

private struct ManagedRecoverySnapshot: Equatable {
    let tableCounts: [String: Int]
    let eventDigest: String
    let conflictDigest: String
    let outboxDigest: String
    let draftDigest: String
    let deviceMediaDigest: String
    let ledgerDigest: String
    let searchDigest: String
}

private struct ManagedRecoveryRoundTripFixture {
    let rootURL: URL
    let sourceDatabaseURL: URL
    let backupDatabaseURL: URL
    let restoreDirectoryURL: URL
    let namespaceID = String(repeating: "1", count: 64)
    let migrationEpochDigest = String(repeating: "2", count: 64)
    let migrationSeedDigest = String(repeating: "3", count: 64)
    let validatedInventoryFingerprint = String(repeating: "4", count: 64)
    let entryID = EntryID(
        rawValue: UUID(uuidString: "81000000-0000-4000-8000-000000000001")!
    )
    let draftEntryID = EntryID(
        rawValue: UUID(uuidString: "81000000-0000-4000-8000-000000000002")!
    )
    let searchToken = "managed-recovery-round-trip-token"
    let accountScopeDigest = String(repeating: "d", count: 64)
    let remoteChangeID = "task-owned-recovery-change"

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-ManagedRecovery-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        sourceDatabaseURL = rootURL.appendingPathComponent("source.sqlite")
        backupDatabaseURL = rootURL.appendingPathComponent("verified.sqlite")
        restoreDirectoryURL = rootURL.appendingPathComponent("restored", isDirectory: true)
    }

    func seed() async throws {
        let store = try await JournalManagedStore.create(
            at: sourceDatabaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "task-owned-recovery-fixture",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_760_000_000_000,
                accountScopeDigest: accountScopeDigest
            )
        )

        let handoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: [],
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: migrationSeedDigest,
            sourceProtocolVersion: 4
        )
        let result = try JournalLegacyShadowImporter(
            localDeviceIdentity: "task-owned-recovery-fixture"
        ).importBatch(
            handoff: handoff,
            artifacts: [],
            ledger: nil,
            maximumArtifactCount: 1
        )
        let draft = JournalFirstInstallDraftRecord(
            entryID: draftEntryID,
            generation: 7,
            date: Date(timeIntervalSinceReferenceDate: 760_000_000),
            title: "Task-owned protected draft",
            body: "Task-owned recovery draft payload",
            createdAt: Date(timeIntervalSinceReferenceDate: 760_000_001),
            updatedAt: Date(timeIntervalSinceReferenceDate: 760_000_002)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let mutation = try makeMutation()
        _ = try await store.applyCanonicalManaged(mutation)
        _ = try await store.registerRequiredRemoteComponents([
            JournalManagedRemoteRequiredComponent(
                namespaceID: namespaceID,
                ownerKind: .operation,
                ownerDigest: mutation.syncLogicalDigest,
                logicalDigest: String(repeating: "e", count: 64),
                recordType: "LJEventEnvelopeV1",
                recordName: "task-owned-recovery-record",
                engineGeneration: 7,
                operationID: mutation.operationID
            ),
        ])
        let leased = try await store.claimDueRemoteChanges(
            accountScopeDigest: accountScopeDigest,
            engineGeneration: 7,
            nowMilliseconds: 1_760_000_000_023,
            leaseDurationMilliseconds: 10_000,
            maximumOperationCount: 1
        )
        XCTAssertEqual(leased.count, 1)
        _ = try await store.applyLegacyImportBatch(
            JournalManagedLegacyImportBatch(
                journalNamespaceID: namespaceID,
                migrationEpochDigest: migrationEpochDigest,
                validatedInventorySourceFingerprint: validatedInventoryFingerprint,
                importHandoff: result.importHandoff,
                result: result,
                observedAtMilliseconds: 1_760_000_000_010,
                deviceMediaBindings: [
                    JournalManagedLegacyDeviceMediaBinding(
                        portableMediaID: try JournalPortableMediaID(
                            rawValue: String(repeating: "5", count: 64)
                        ),
                        bindingKind: 0,
                        protectedLocalPayload: Data("task-owned-device-binding".utf8),
                        bindingState: 1,
                        updatedAtMilliseconds: 1_760_000_000_011
                    ),
                ],
                draftGenerations: [
                    JournalManagedLegacyDraftGeneration(
                        kind: .firstInstall,
                        canonicalPayload: try encoder.encode(draft),
                        baseDisposition: .unbound,
                        baseSourceDigest: nil,
                        createdAtMilliseconds: 1_760_000_000_012,
                        updatedAtMilliseconds: 1_760_000_000_013
                    ),
                ]
            )
        )
        _ = try await store.verifyIntegrity()
        await store.close()

        let raw = try ManagedRecoveryRawDatabase(url: sourceDatabaseURL, readOnly: false)
        try raw.execute(
            """
            INSERT INTO conflicts (
                namespace_id, entry_id, conflict_digest,
                canonical_conflict, detected_at_ms
            ) VALUES (
                '\(namespaceID)', '\(entryID.description)',
                '\(String(repeating: "6", count: 64))',
                X'7461736B2D6F776E65642D636F6E666C696374',
                1760000000030
            )
            """
        )
        raw.close()

        let reopened = try await JournalManagedStore.open(at: sourceDatabaseURL)
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }

    func makeMutation() throws -> JournalManagedStoreMutation {
        let operationID = UUID(uuidString: "82000000-0000-4000-8000-000000000001")!
        let semanticDigest = String(repeating: "7", count: 64)
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Recovery search fixture",
            body: searchToken,
            isStarred: true,
            isTrashed: false,
            createdAtMilliseconds: 1_760_000_000_020,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1_760_000_000_021,
            portableMediaReferences: [
                try JournalPortableMediaReference(
                    id: JournalPortableMediaID(rawValue: String(repeating: "5", count: 64)),
                    kind: .image
                ),
            ],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: [],
            writerEvidence: .managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "8", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(repeating: "9", count: 64),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: snapshot
        )
        return JournalManagedStoreMutation(
            namespaceID: namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: Data("task-owned-managed-operation".utf8),
            members: [
                .init(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: try event.canonicalJSONData(),
                    parentHashes: [],
                    completeHeadSetDigest: String(repeating: "a", count: 64),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "b", count: 64)
                ),
            ],
            syncChangeID: remoteChangeID,
            syncLogicalKind: 0,
            syncLogicalDigest: String(repeating: "c", count: 64),
            createdAtMilliseconds: 1_760_000_000_022
        )
    }

    func snapshot(at url: URL) throws -> ManagedRecoverySnapshot {
        let database = try ManagedRecoveryRawDatabase(url: url, readOnly: true)
        defer { database.close() }
        let tables = [
            "event_nodes", "conflicts", "sync_outbox", "export_outbox",
            "device_media_bindings", "protected_draft_generations",
            "protected_draft_state", "migration_ledger", "managed_entry_fts",
            "search_index_state",
        ]
        return try ManagedRecoverySnapshot(
            tableCounts: Dictionary(uniqueKeysWithValues: tables.map {
                ($0, try database.integer("SELECT COUNT(*) FROM \($0)"))
            }),
            eventDigest: try database.fingerprint(
                "SELECT * FROM event_nodes ORDER BY namespace_id, event_hash"
            ),
            conflictDigest: try database.fingerprint(
                "SELECT * FROM conflicts ORDER BY namespace_id, entry_id, conflict_digest"
            ),
            outboxDigest: try database.combinedFingerprint([
                "SELECT * FROM sync_outbox ORDER BY namespace_id, change_id",
                "SELECT * FROM export_outbox ORDER BY namespace_id, entry_id",
            ]),
            draftDigest: try database.combinedFingerprint([
                "SELECT * FROM protected_draft_generations ORDER BY namespace_id, draft_id, generation",
                "SELECT * FROM protected_draft_state ORDER BY namespace_id, draft_id",
            ]),
            deviceMediaDigest: try database.fingerprint(
                "SELECT * FROM device_media_bindings ORDER BY namespace_id, portable_media_id, binding_kind"
            ),
            ledgerDigest: try database.fingerprint(
                "SELECT * FROM migration_ledger ORDER BY namespace_id, migration_epoch"
            ),
            searchDigest: try database.combinedFingerprint([
                "SELECT * FROM managed_entry_fts ORDER BY namespace_id, entry_id, projection_generation",
                "SELECT * FROM search_index_state ORDER BY namespace_id",
            ])
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class ManagedRecoveryRawDatabase {
    private var database: OpaquePointer?
    private let databasePath: String

    init(url: URL, readOnly: Bool) throws {
        databasePath = url.path
        let location = readOnly ? url.absoluteString + "?immutable=1" : url.path
        let flags = readOnly
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(location, &database, flags, nil) == SQLITE_OK,
              database != nil else {
            throw NSError(domain: "FoundationManagedRecoveryRoundTripTests", code: 1)
        }
    }

    func close() {
        if let database { sqlite3_close_v2(database) }
        database = nil
    }

    func execute(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw error(code: 2)
        }
    }

    func integer(_ sql: String) throws -> Int {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw error(code: 3) }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func fingerprint(_ sql: String) throws -> String {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var hasher = SHA256()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw error(code: 4) }
            var columnCount = sqlite3_column_count(statement).bigEndian
            withUnsafeBytes(of: &columnCount) { hasher.update(data: Data($0)) }
            for index in 0..<sqlite3_column_count(statement) {
                var type = sqlite3_column_type(statement, index).bigEndian
                withUnsafeBytes(of: &type) { hasher.update(data: Data($0)) }
                let byteCount = Int(sqlite3_column_bytes(statement, index))
                var encodedCount = Int64(byteCount).bigEndian
                withUnsafeBytes(of: &encodedCount) { hasher.update(data: Data($0)) }
                if byteCount > 0, let bytes = sqlite3_column_blob(statement, index) {
                    hasher.update(data: Data(bytes: bytes, count: byteCount))
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func combinedFingerprint(_ statements: [String]) throws -> String {
        var hasher = SHA256()
        for statement in statements {
            hasher.update(data: Data(try fingerprint(statement).utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(
                domain: "FoundationManagedRecoveryRoundTripTests",
                code: database.map { Int(sqlite3_extended_errcode($0)) } ?? 5,
                userInfo: [NSLocalizedDescriptionKey: "\(databasePath): \(sql)"]
            )
        }
        return statement
    }

    private func error(code: Int) -> NSError {
        NSError(
            domain: "FoundationManagedRecoveryRoundTripTests",
            code: database.map { Int(sqlite3_extended_errcode($0)) } ?? code
        )
    }
}
