import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationSQLiteBackupTests: XCTestCase {
    func testOnlineBackupRestoresSchemaCanonicalBytesOperationsOutboxesAndProjection() async throws {
        let fixture = try SQLiteBackupFixture(label: "round-trip")
        defer { fixture.remove() }
        let sourceStore = try await fixture.createStore()
        let mutation = try fixture.mutation()
        _ = try await sourceStore.applyCanonicalManaged(mutation)
        try await fixture.seedRemoteState(in: sourceStore)

        let verification = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )

        XCTAssertEqual(verification.schemaVersion, JournalManagedStoreSchema.currentVersion)
        XCTAssertEqual(verification.counts, fixture.expectedCounts)
        XCTAssertEqual(verification.remoteStateSHA256.utf8.count, 64)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backupDatabaseURL.path))

        let restoredStore = try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
            backupDatabaseURL: fixture.backupDatabaseURL,
            restoreDirectoryURL: fixture.restoreDirectoryURL
        )
        let restoredSchemaVersion = try await restoredStore.schemaVersion()
        let restoredCounts = try await restoredStore.counts()
        let restoredTableNames = try await restoredStore.schemaTableNames()
        XCTAssertEqual(restoredSchemaVersion, JournalManagedStoreSchema.currentVersion)
        XCTAssertEqual(restoredCounts, fixture.expectedCounts)
        XCTAssertTrue(restoredTableNames.isSuperset(of: fixture.remoteStateTableNames))
        _ = try await restoredStore.verifyIntegrity()
        await restoredStore.close()
        await sourceStore.close()

        let restoredURL = fixture.restoreDirectoryURL.appendingPathComponent("journal.sqlite")
        let backup = try SQLiteBackupInspection(url: fixture.backupDatabaseURL)
        defer { backup.close() }
        let restored = try SQLiteBackupInspection(url: restoredURL)
        defer { restored.close() }
        let expectedEvents = try fixture.events()

        for database in [backup, restored] {
            XCTAssertEqual(
                try database.blob(
                    """
                    SELECT canonical_event FROM event_nodes
                    WHERE event_hash = '\(expectedEvents.0.selfHash)'
                    """
                ),
                try expectedEvents.0.canonicalJSONData()
            )
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM operations"), 1)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM operation_members"), 2)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM sync_outbox"), 1)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM export_outbox"), 2)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM entry_projection"), 2)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM cloud_record_map"), 1)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM remote_required_components"), 1)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM remote_component_ack"), 1)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM cloud_inbox"), 1)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM sync_engine_state"), 1)
            XCTAssertEqual(
                try database.blob("SELECT encoded_transport FROM cloud_inbox"),
                fixture.inboxBytes
            )
            XCTAssertEqual(
                try database.blob("SELECT state_serialization FROM sync_engine_state"),
                fixture.engineStateBytes
            )
            XCTAssertEqual(
                try database.text(
                    """
                    SELECT body FROM entry_projection
                    WHERE entry_id = '\(expectedEvents.1.entryID.description)'
                    """
                ),
                "Backup body B"
            )
        }
    }

    func testInterruptedBackupNeverPublishesPartialDestinationOrDamagesLastVerifiedBackup() async throws {
        let fixture = try SQLiteBackupFixture(label: "interrupted")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        _ = try await store.applyCanonicalManaged(fixture.mutation())

        _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )
        let verifiedBytes = try Data(contentsOf: fixture.backupDatabaseURL)

        for point in JournalSQLiteRecoveryBackupFailurePoint.allCases {
            let interruptedURL = fixture.rootURL.appendingPathComponent(
                "interrupted-\(point.rawValue).sqlite"
            )
            do {
                _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                    sourceDatabaseURL: fixture.sourceDatabaseURL,
                    destinationDatabaseURL: interruptedURL,
                    failurePoint: point
                )
                XCTFail("Expected injected backup failure at \(point)")
            } catch {
                XCTAssertEqual(
                    error as? JournalSQLiteRecoveryBackupError,
                    .injectedFailure(point)
                )
            }

            XCTAssertFalse(FileManager.default.fileExists(atPath: interruptedURL.path))
            XCTAssertEqual(try Data(contentsOf: fixture.backupDatabaseURL), verifiedBytes)
        }

        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.sourceDatabaseURL,
                destinationDatabaseURL: fixture.backupDatabaseURL
            )
            XCTFail("Expected existing verified backup to be immutable")
        } catch {
            XCTAssertEqual(error as? JournalSQLiteRecoveryBackupError, .destinationAlreadyExists)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.backupDatabaseURL), verifiedBytes)
        await store.close()
    }

    func testRestoreRequiresBrandNewDirectoryAndPreservesExistingContents() async throws {
        let fixture = try SQLiteBackupFixture(label: "restore-existing")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        _ = try await store.applyCanonicalManaged(fixture.mutation())
        _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )

        try FileManager.default.createDirectory(
            at: fixture.restoreDirectoryURL,
            withIntermediateDirectories: false
        )
        let sentinelURL = fixture.restoreDirectoryURL.appendingPathComponent("sentinel")
        try Data("owned-existing-content".utf8).write(to: sentinelURL)

        do {
            _ = try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
                backupDatabaseURL: fixture.backupDatabaseURL,
                restoreDirectoryURL: fixture.restoreDirectoryURL
            )
            XCTFail("Expected restore directory rejection")
        } catch {
            XCTAssertEqual(
                error as? JournalSQLiteRecoveryBackupError,
                .restoreDirectoryAlreadyExists
            )
        }

        XCTAssertEqual(try Data(contentsOf: sentinelURL), Data("owned-existing-content".utf8))
        await store.close()
    }

    func testInvalidManagedSourceFailsClosedWithoutPublishingDestinationOrPathContent() async throws {
        let fixture = try SQLiteBackupFixture(label: "invalid-source")
        defer { fixture.remove() }
        try Data("not-a-managed-sqlite-database".utf8).write(to: fixture.sourceDatabaseURL)

        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.sourceDatabaseURL,
                destinationDatabaseURL: fixture.backupDatabaseURL
            )
            XCTFail("Expected invalid source rejection")
        } catch let error as JournalSQLiteRecoveryBackupError {
            XCTAssertFalse(String(describing: error).contains(fixture.rootURL.path))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backupDatabaseURL.path))
    }

    func testVerificationDigestsCoverGraphTablesAndCompleteProjectionColumns() async throws {
        let fixture = try SQLiteBackupFixture(label: "digest-coverage")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        _ = try await store.applyCanonicalManaged(fixture.mutation())
        _ = try await store.applyCanonicalManaged(fixture.childMutation())
        await store.close()

        var verification = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
            sourceDatabaseURL: fixture.sourceDatabaseURL,
            destinationDatabaseURL: fixture.backupDatabaseURL
        )

        try mutateSQLiteBackup(
            fixture.backupDatabaseURL,
            sql: "UPDATE event_parents SET ordinal = 1"
        )
        var changed = try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
            at: fixture.backupDatabaseURL
        )
        XCTAssertNotEqual(changed.operationsSHA256, verification.operationsSHA256)
        verification = changed

        try mutateSQLiteBackup(
            fixture.backupDatabaseURL,
            sql: "UPDATE entry_head_candidates SET head_kind = head_kind + 1"
        )
        changed = try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
            at: fixture.backupDatabaseURL
        )
        XCTAssertNotEqual(changed.operationsSHA256, verification.operationsSHA256)
        verification = changed

        let rootOperationID = try fixture.events().0.operationID.uuidString.lowercased()
        try mutateSQLiteBackup(
            fixture.backupDatabaseURL,
            sql: """
            UPDATE operation_members SET ordinal = ordinal + 10
            WHERE operation_id = '\(rootOperationID)'
            """
        )
        try mutateSQLiteBackup(
            fixture.backupDatabaseURL,
            sql: """
            UPDATE operation_members
            SET ordinal = CASE ordinal WHEN 10 THEN 1 WHEN 11 THEN 0 END
            WHERE operation_id = '\(rootOperationID)'
            """
        )
        changed = try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
            at: fixture.backupDatabaseURL
        )
        XCTAssertNotEqual(changed.operationsSHA256, verification.operationsSHA256)
        verification = changed

        let entryID = try fixture.events().0.entryID.description
        try mutateSQLiteBackup(
            fixture.backupDatabaseURL,
            sql: """
            INSERT INTO conflicts (
                namespace_id, entry_id, conflict_digest,
                canonical_conflict, detected_at_ms
            ) VALUES (
                '\(fixture.scope.namespaceID)', '\(entryID)',
                '\(String(repeating: "9", count: 64))', X'0102', 1700000100099
            )
            """
        )
        changed = try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
            at: fixture.backupDatabaseURL
        )
        XCTAssertNotEqual(changed.operationsSHA256, verification.operationsSHA256)
        verification = changed

        try mutateSQLiteBackup(
            fixture.backupDatabaseURL,
            sql: """
            UPDATE entry_projection SET created_at_provenance = 2
            WHERE entry_id = '\(entryID)'
            """
        )
        changed = try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
            at: fixture.backupDatabaseURL
        )
        XCTAssertNotEqual(changed.projectionsSHA256, verification.projectionsSHA256)
    }
}

private struct SQLiteBackupFixture {
    let rootURL: URL
    let sourceDatabaseURL: URL
    let backupDatabaseURL: URL
    let restoreDirectoryURL: URL
    let scope: JournalManagedStoreScope

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-sqlite-backup-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        sourceDatabaseURL = rootURL.appendingPathComponent("source.sqlite")
        backupDatabaseURL = rootURL.appendingPathComponent("verified.sqlite")
        restoreDirectoryURL = rootURL.appendingPathComponent("restored", isDirectory: true)
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "backup-store-\(UUID().uuidString)",
            migrationEpoch: "backup-fixture-epoch",
            createdAtMilliseconds: 1_700_000_100_000,
            accountScopeDigest: String(repeating: "e", count: 64)
        )
    }

    var expectedCounts: JournalManagedStoreCounts {
        JournalManagedStoreCounts(
            events: 2,
            operations: 1,
            operationMembers: 2,
            headCandidates: 2,
            projections: 2,
            syncOutboxItems: 1,
            exportOutboxItems: 2
        )
    }

    var remoteStateTableNames: Set<String> {
        [
            "cloud_record_map",
            "remote_required_components",
            "remote_component_ack",
            "cloud_inbox",
            "sync_engine_state",
            "readable_text_inbound_component",
            "readable_text_inbound_materialization",
        ]
    }

    var inboxBytes: Data { Data([0x00, 0x7f, 0x80, 0xff, 0x41]) }
    var engineStateBytes: Data { Data([0xfe, 0xed, 0x00, 0x01, 0xca, 0xfe]) }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: sourceDatabaseURL, scope: scope)
    }

    func seedRemoteState(in store: JournalManagedStore) async throws {
        let ownerMutation = try mutation()
        let logicalDigest = String(repeating: "f", count: 64)
        _ = try await store.registerRequiredRemoteComponents([
            JournalManagedRemoteRequiredComponent(
                namespaceID: scope.namespaceID,
                ownerKind: .operation,
                ownerDigest: ownerMutation.syncLogicalDigest,
                logicalDigest: logicalDigest,
                recordType: "LJEventNode",
                recordName: "fixture-event-record",
                engineGeneration: 7,
                operationID: ownerMutation.operationID
            ),
        ])
        _ = try await store.acknowledgeRemoteComponent(
            JournalManagedRemoteAcknowledgement(
                namespaceID: scope.namespaceID,
                ownerKind: .operation,
                ownerDigest: ownerMutation.syncLogicalDigest,
                logicalDigest: logicalDigest,
                recordType: "LJEventNode",
                recordName: "fixture-event-record",
                engineGeneration: 7,
                operationID: ownerMutation.operationID,
                serverChangeTag: "fixture-change-tag",
                acknowledgedAtMilliseconds: 1_700_000_100_010
            )
        )
        _ = try await store.applyInboundBatch(
            envelopes: [
                JournalManagedInboxEnvelope(
                    namespaceID: scope.namespaceID,
                    recordName: "fixture-inbox-record",
                    recordType: "LJOperation",
                    encodedTransport: inboxBytes,
                    receiveGeneration: 7,
                    validationState: 1,
                    receivedAtMilliseconds: 1_700_000_100_011
                ),
            ],
            engineState: JournalManagedSyncEngineState(
                namespaceID: scope.namespaceID,
                accountScopeDigest: String(repeating: "e", count: 64),
                zoneName: "fixture-zone",
                stateSerialization: engineStateBytes,
                engineGeneration: 7,
                updatedAtMilliseconds: 1_700_000_100_012
            )
        )
    }

    func events() throws -> (JournalManagedEventV1, JournalManagedEventV1) {
        let operationID = UUID(uuidString: "71000000-0000-4000-8000-000000000001")!
        let entryA = EntryID(
            rawValue: UUID(uuidString: "72000000-0000-4000-8000-000000000001")!
        )
        let entryB = EntryID(
            rawValue: UUID(uuidString: "72000000-0000-4000-8000-000000000002")!
        )
        let operationEntries = [entryA, entryB]
        let writer: JournalManagedWriterEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "c", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
        let eventA = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryA,
            operationID: operationID,
            semanticCommandDigest: String(repeating: "d", count: 64),
            parentEventHashes: [],
            operationEntryIDs: operationEntries,
            writerEvidence: writer,
            snapshot: JournalManagedSnapshotV1(
                journalDay: "2026-07-22",
                title: "Backup A",
                body: "Backup body A",
                isStarred: false,
                isTrashed: false,
                createdAtMilliseconds: 1_700_000_100_000,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: 1_700_000_100_001,
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        )
        let eventB = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryB,
            operationID: operationID,
            semanticCommandDigest: String(repeating: "d", count: 64),
            parentEventHashes: [],
            operationEntryIDs: operationEntries,
            writerEvidence: writer,
            snapshot: JournalManagedSnapshotV1(
                journalDay: "2026-07-22",
                title: "Backup B",
                body: "Backup body B",
                isStarred: true,
                isTrashed: false,
                createdAtMilliseconds: 1_700_000_100_000,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: 1_700_000_100_002,
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        )
        return (eventA, eventB)
    }

    func mutation() throws -> JournalManagedStoreMutation {
        let (eventA, eventB) = try events()
        return JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: eventA.operationID.uuidString.lowercased(),
            semanticDigest: eventA.semanticCommandDigest,
            canonicalManifest: Data("canonical-manifest-backup-1".utf8),
            members: [
                .init(
                    entryID: eventA.entryID.description,
                    eventHash: eventA.selfHash,
                    canonicalEvent: try eventA.canonicalJSONData(),
                    parentHashes: [],
                    completeHeadSetDigest: String(repeating: "1", count: 64),
                    title: "Backup A",
                    body: "Backup body A",
                    createdAtMilliseconds: 1_700_000_100_000,
                    updatedAtMilliseconds: 1_700_000_100_001,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "3", count: 64)
                ),
                .init(
                    entryID: eventB.entryID.description,
                    eventHash: eventB.selfHash,
                    canonicalEvent: try eventB.canonicalJSONData(),
                    parentHashes: [],
                    completeHeadSetDigest: String(repeating: "2", count: 64),
                    title: "Backup B",
                    body: "Backup body B",
                    createdAtMilliseconds: 1_700_000_100_000,
                    updatedAtMilliseconds: 1_700_000_100_002,
                    isStarred: true,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "4", count: 64)
                ),
            ],
            syncChangeID: "change-backup-1",
            syncLogicalKind: 0,
            syncLogicalDigest: String(repeating: "5", count: 64),
            createdAtMilliseconds: 1_700_000_100_003
        )
    }

    func childMutation() throws -> JournalManagedStoreMutation {
        let root = try events().0
        let operationID = UUID(uuidString: "71000000-0000-4000-8000-000000000002")!
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Backup A child",
            body: "Backup body A child",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1_700_000_100_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1_700_000_100_020,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let child = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: root.entryID,
            operationID: operationID,
            semanticCommandDigest: String(repeating: "6", count: 64),
            parentEventHashes: [root.selfHash],
            writerEvidence: root.writerEvidence,
            snapshot: snapshot
        )
        return JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: child.semanticCommandDigest,
            canonicalManifest: Data("canonical-manifest-backup-child".utf8),
            members: [
                .init(
                    entryID: child.entryID.description,
                    eventHash: child.selfHash,
                    canonicalEvent: try child.canonicalJSONData(),
                    parentHashes: child.parentEventHashes,
                    completeHeadSetDigest: String(repeating: "7", count: 64),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 2,
                    exportTargetDigest: String(repeating: "8", count: 64)
                ),
            ],
            syncChangeID: "change-backup-child",
            syncLogicalKind: 0,
            syncLogicalDigest: String(repeating: "a", count: 64),
            createdAtMilliseconds: 1_700_000_100_021
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class SQLiteBackupInspection {
    private var database: OpaquePointer?

    init(url: URL) throws {
        let immutableURI = url.absoluteString + "?immutable=1"
        guard sqlite3_open_v2(
            immutableURI,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,
            nil
        ) == SQLITE_OK,
              database != nil else {
            throw NSError(domain: "FoundationSQLiteBackupTests", code: 1)
        }
    }

    func integer(_ sql: String) throws -> Int {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationSQLiteBackupTests", code: 2)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw NSError(domain: "FoundationSQLiteBackupTests", code: 3)
        }
        return String(cString: value)
    }

    func blob(_ sql: String) throws -> Data {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationSQLiteBackupTests", code: 4)
        }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    func close() {
        if let database { sqlite3_close_v2(database) }
        database = nil
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationSQLiteBackupTests", code: 5)
        }
        return statement
    }
}

private func mutateSQLiteBackup(_ url: URL, sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationSQLiteBackupTests", code: 6)
    }
    defer { sqlite3_close_v2(database) }
    guard sqlite3_exec(database, "PRAGMA foreign_keys = ON", nil, nil, nil) == SQLITE_OK,
          sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(
            domain: "FoundationSQLiteBackupTests",
            code: Int(sqlite3_extended_errcode(database))
        )
    }
}
