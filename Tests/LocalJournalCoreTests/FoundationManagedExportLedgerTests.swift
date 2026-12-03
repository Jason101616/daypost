import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationManagedExportLedgerTests: XCTestCase {
    func testSuccessfulExactACKPersistsCompleteLedgerIdentity() async throws {
        let fixture = try ManagedExportLedgerFixture(label: "success")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        try fixture.installPlanLedgerFixtureIfMissing()
        let committed = try await fixture.commitSnapshot(store: store, ordinal: 1)
        let exporter = fixture.exporter(store: store)

        let outcome = try await exporter.exportPending(observedAtMilliseconds: 20)
        guard case .exported(let receipt) = outcome else {
            return XCTFail("Expected successful exact export")
        }

        XCTAssertEqual(
            try fixture.ledgerRows(),
            [
                ManagedExportLedgerRow(
                    namespaceID: fixture.scope.namespaceID,
                    entryID: committed.entryID,
                    headSetDigest: committed.headSetDigest,
                    targetDigest: fixture.targetDigest,
                    exportDigest: receipt.exportDigest,
                    state: 1,
                    lastExportedAtMilliseconds: 20
                ),
            ],
            "ACK and ledger must persist the exact namespace/entry/head/target/receipt/time identity"
        )
        XCTAssertEqual(
            try fixture.outboxState(
                entryID: committed.entryID,
                headSetDigest: committed.headSetDigest
            ),
            1
        )
        await store.close()
    }

    func testSameTargetNewHeadReplacesLedgerIdentity() async throws {
        let fixture = try ManagedExportLedgerFixture(label: "new-head")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        try fixture.installPlanLedgerFixtureIfMissing()
        let first = try await fixture.commitSnapshot(store: store, ordinal: 1)
        let exporter = fixture.exporter(store: store)
        guard case .exported = try await exporter.exportPending(
            observedAtMilliseconds: 20
        ) else {
            return XCTFail("Expected first export")
        }
        let second = try await fixture.commitSnapshot(
            store: store,
            ordinal: 2,
            parentHash: first.eventHash
        )

        let secondOutcome = try await exporter.exportPending(
            observedAtMilliseconds: 40
        )
        guard case .exported(let secondReceipt) = secondOutcome else {
            return XCTFail("Expected second export")
        }

        XCTAssertEqual(
            try fixture.ledgerRows(),
            [
                ManagedExportLedgerRow(
                    namespaceID: fixture.scope.namespaceID,
                    entryID: second.entryID,
                    headSetDigest: second.headSetDigest,
                    targetDigest: fixture.targetDigest,
                    exportDigest: secondReceipt.exportDigest,
                    state: 1,
                    lastExportedAtMilliseconds: 40
                ),
            ],
            "The ledger primary identity is namespace/entry/target; a newer exact head replaces the prior head receipt"
        )
        await store.close()
    }

    func testLedgerWriteFailureRollsBackOutboxACK() async throws {
        let fixture = try ManagedExportLedgerFixture(label: "ledger-failure")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        try fixture.installPlanLedgerFixtureIfMissing()
        let committed = try await fixture.commitSnapshot(store: store, ordinal: 1)
        try fixture.installLedgerWriteFailureTrigger()
        let exporter = fixture.exporter(store: store)

        do {
            _ = try await exporter.exportPending(observedAtMilliseconds: 20)
            XCTFail("A failed ledger write must fail the exact ACK transaction")
        } catch {
            // Durable database state below is authoritative.
        }

        XCTAssertTrue(try fixture.ledgerRows().isEmpty)
        XCTAssertEqual(
            try fixture.outboxState(
                entryID: committed.entryID,
                headSetDigest: committed.headSetDigest
            ),
            0,
            "Ledger failure and outbox ACK must roll back together"
        )
        await store.close()
    }

    func testMissingOrTamperedPublishedReceiptWritesNoLedgerOrACK()
        async throws {
        for damage in ManagedExportLedgerReceiptDamage.allCases {
            let fixture = try ManagedExportLedgerFixture(
                label: "receipt-\(damage.rawValue)"
            )
            defer { fixture.remove() }
            let store = try await fixture.createStore()
            try fixture.installPlanLedgerFixtureIfMissing()
            let committed = try await fixture.commitSnapshot(
                store: store,
                ordinal: 1
            )
            let probe = ManagedExportLedgerDamageProbe()
            let exporter = JournalManagedPortableExporter(
                store: store,
                destinationRootURL: fixture.exportURL,
                fileManager: ManagedExportLedgerSabotagingFileManager(
                    destinationRootURL: fixture.exportURL,
                    damage: damage,
                    probe: probe
                )
            )

            do {
                _ = try await exporter.exportPending(observedAtMilliseconds: 20)
                XCTFail("Damaged published receipt must fail before ledger/ACK")
            } catch {
                // Durable database state below is authoritative.
            }

            XCTAssertTrue(probe.didApplyDamage)
            XCTAssertTrue(try fixture.ledgerRows().isEmpty)
            XCTAssertEqual(
                try fixture.outboxState(
                    entryID: committed.entryID,
                    headSetDigest: committed.headSetDigest
                ),
                0
            )
            await store.close()
        }
    }

    func testPriorSchemaMigrationCreatesUsablePlanLedger() async throws {
        let fixture = try ManagedExportLedgerFixture(label: "migration")
        defer { fixture.remove() }
        var store = try await fixture.createStore()
        await store.close()
        try fixture.forceSchemaVersionBeforeExportLedgerAndRemoveLedger()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let tables = try await store.schemaTableNames()
        XCTAssertTrue(
            tables.contains("export_ledger"),
            "Opening a schema from before the export ledger must install export_ledger"
        )
        await store.close()
        guard try fixture.tableExists("export_ledger") else { return }

        XCTAssertEqual(
            try fixture.ledgerColumns(),
            [
                "namespace_id", "entry_id", "complete_head_set_digest",
                "export_target_digest", "export_digest", "export_state",
                "last_exported_at_ms",
            ]
        )
        XCTAssertEqual(
            try fixture.ledgerPrimaryKeyColumns(),
            ["namespace_id", "entry_id", "export_target_digest"]
        )
        let row = ManagedExportLedgerRow(
            namespaceID: fixture.scope.namespaceID,
            entryID: fixture.entryID.description,
            headSetDigest: ManagedExportLedgerFixture.digest("migration-head"),
            targetDigest: fixture.targetDigest,
            exportDigest: ManagedExportLedgerFixture.digest("migration-export"),
            state: 1,
            lastExportedAtMilliseconds: 30
        )
        try fixture.insertLedgerRow(row)
        XCTAssertEqual(try fixture.ledgerRows(), [row])
    }
}

private struct ManagedExportLedgerRow: Equatable {
    let namespaceID: String
    let entryID: String
    let headSetDigest: String
    let targetDigest: String
    let exportDigest: String
    let state: Int
    let lastExportedAtMilliseconds: Int64?
}

private enum ManagedExportLedgerReceiptDamage: String, CaseIterable {
    case missing
    case tampered
}

private final class ManagedExportLedgerSabotagingFileManager: FileManager,
    @unchecked Sendable {
    private let destinationRootURL: URL
    private let damage: ManagedExportLedgerReceiptDamage
    private let probe: ManagedExportLedgerDamageProbe

    init(
        destinationRootURL: URL,
        damage: ManagedExportLedgerReceiptDamage,
        probe: ManagedExportLedgerDamageProbe
    ) {
        self.destinationRootURL = destinationRootURL
        self.damage = damage
        self.probe = probe
        super.init()
    }

    override func fileExists(atPath path: String) -> Bool {
        probe.withPendingDamage {
            let manifestURL = destinationRootURL.appendingPathComponent(
                "managed-export-manifest.json"
            )
            guard path != manifestURL.path,
                  super.fileExists(atPath: manifestURL.path) else { return false }
            switch damage {
            case .missing:
                try? super.removeItem(at: manifestURL)
            case .tampered:
                try? Data("{\"tampered\":true}".utf8).write(
                    to: manifestURL,
                    options: .atomic
                )
            }
            return true
        }
        return super.fileExists(atPath: path)
    }
}

private final class ManagedExportLedgerDamageProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var damageApplied = false

    var didApplyDamage: Bool {
        lock.withLock { damageApplied }
    }

    func withPendingDamage(_ operation: () -> Bool) {
        lock.withLock {
            guard !damageApplied else { return }
            damageApplied = operation()
        }
    }
}

private struct ManagedExportLedgerFixture {
    struct Commit {
        let entryID: String
        let eventHash: String
        let headSetDigest: String
    }

    let rootURL: URL
    let databaseURL: URL
    let exportURL: URL
    let scope: JournalManagedStoreScope
    let entryID = try! EntryID("78000000-0000-4000-8000-000000000001")
    let targetDigest = digest("ledger-export-target")

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-export-ledger-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        exportURL = rootURL.appendingPathComponent(
            "Managed Journal Export",
            isDirectory: true
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "b", count: 64),
            localStoreID: "export-ledger-\(UUID().uuidString)",
            migrationEpoch: "export-ledger",
            createdAtMilliseconds: 1
        )
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func exporter(store: JournalManagedStore) -> JournalManagedPortableExporter {
        JournalManagedPortableExporter(
            store: store,
            destinationRootURL: exportURL
        )
    }

    func commitSnapshot(
        store: JournalManagedStore,
        ordinal: Int,
        parentHash: String? = nil
    ) async throws -> Commit {
        let operationID = UUID(
            uuidString: String(
                format: "79000000-0000-4000-8000-%012d",
                ordinal
            )
        )!
        let semanticDigest = Self.digest("semantic-\(ordinal)")
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Ledger head \(ordinal)",
            body: "Exact export ledger body \(ordinal)",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: Int64(ordinal * 10),
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: parentHash.map { [$0] } ?? [],
            writerEvidence: .managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "c", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(repeating: "d", count: 64),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: snapshot
        )
        let headSetDigest = Self.headSetDigest([event.selfHash])
        let canonicalEvent = try event.canonicalJSONData()
        let mutation = JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonicalEvent,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvent,
                    parentHashes: parentHash.map { [$0] } ?? [],
                    completeHeadSetDigest: headSetDigest,
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: Int64(ordinal),
                    exportTargetDigest: targetDigest
                ),
            ],
            syncChangeID: "export-ledger-operation-\(ordinal)",
            syncLogicalKind: 0,
            syncLogicalDigest: Self.digest("sync-\(ordinal)"),
            createdAtMilliseconds: Int64(ordinal * 10)
        )
        let outcome = try await store.applyCanonicalManaged(mutation)
        XCTAssertEqual(outcome, .committed)
        return Commit(
            entryID: entryID.description,
            eventHash: event.selfHash,
            headSetDigest: headSetDigest
        )
    }

    func installPlanLedgerFixtureIfMissing() throws {
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS export_ledger (
                namespace_id TEXT NOT NULL,
                entry_id TEXT NOT NULL,
                complete_head_set_digest TEXT NOT NULL,
                export_target_digest TEXT NOT NULL,
                export_digest TEXT NOT NULL,
                export_state INTEGER NOT NULL,
                last_exported_at_ms INTEGER,
                PRIMARY KEY (namespace_id, entry_id, export_target_digest)
            ) WITHOUT ROWID
            """
        )
    }

    func installLedgerWriteFailureTrigger() throws {
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        try execute(
            database,
            sql: """
            CREATE TRIGGER fail_export_ledger_write
            BEFORE INSERT ON export_ledger
            BEGIN
                SELECT RAISE(ABORT, 'task-owned export ledger failure');
            END
            """
        )
    }

    func forceSchemaVersionBeforeExportLedgerAndRemoveLedger() throws {
        let exportLedgerSchemaVersion = 6
        guard JournalManagedStoreSchema.currentVersion >= exportLedgerSchemaVersion else {
            throw ManagedExportLedgerFixtureError.sqlite
        }
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        for sql in [
            "PRAGMA foreign_keys = OFF",
            "BEGIN IMMEDIATE",
            "DROP INDEX IF EXISTS readable_text_inbound_pending",
            "DROP TABLE IF EXISTS readable_text_inbound_redaction_receipt",
            "DROP TABLE IF EXISTS readable_text_inbound_publication_event_evidence",
            "DROP TABLE IF EXISTS readable_text_inbound_publication_entry_evidence",
            "DROP TABLE IF EXISTS readable_text_inbound_quarantine",
            "DROP TABLE IF EXISTS readable_text_inbound_transport_entry_membership",
            "DROP TABLE IF EXISTS readable_text_inbound_component_identity",
            "DROP TABLE IF EXISTS readable_text_inbound_materialization",
            "DROP TABLE IF EXISTS readable_text_inbound_component",
            "DROP TABLE IF EXISTS remote_component_delivery",
            "DROP TABLE IF EXISTS remote_delivery_scheduler",
            "DROP TABLE IF EXISTS export_ledger",
            "DROP INDEX IF EXISTS sync_outbox_due_delivery",
            "ALTER TABLE sync_outbox DROP COLUMN lease_expires_at_ms",
            "ALTER TABLE sync_outbox DROP COLUMN lease_token",
            "ALTER TABLE sync_outbox DROP COLUMN lease_engine_generation",
            "ALTER TABLE sync_outbox DROP COLUMN lease_account_scope_digest",
            "ALTER TABLE purge_reachability DROP COLUMN component_kind",
            "PRAGMA user_version = \(exportLedgerSchemaVersion - 1)",
            "COMMIT",
            "PRAGMA foreign_keys = ON",
        ] {
            try execute(database, sql: sql)
        }
    }

    func tableExists(_ table: String) throws -> Bool {
        let database = try openDatabase(readOnly: true)
        defer { sqlite3_close(database) }
        return try integer(
            database,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='\(table)'"
        ) == 1
    }

    func ledgerRows() throws -> [ManagedExportLedgerRow] {
        guard try tableExists("export_ledger") else { return [] }
        let database = try openDatabase(readOnly: true)
        defer { sqlite3_close(database) }
        let sql = """
        SELECT namespace_id, entry_id, complete_head_set_digest,
               export_target_digest, export_digest, export_state,
               last_exported_at_ms
        FROM export_ledger
        ORDER BY namespace_id, entry_id, export_target_digest
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw ManagedExportLedgerFixtureError.sqlite }
        defer { sqlite3_finalize(statement) }
        var rows: [ManagedExportLedgerRow] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw ManagedExportLedgerFixtureError.sqlite
            }
            rows.append(
                ManagedExportLedgerRow(
                    namespaceID: try text(statement, 0),
                    entryID: try text(statement, 1),
                    headSetDigest: try text(statement, 2),
                    targetDigest: try text(statement, 3),
                    exportDigest: try text(statement, 4),
                    state: Int(sqlite3_column_int64(statement, 5)),
                    lastExportedAtMilliseconds: sqlite3_column_type(statement, 6)
                        == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 6)
                )
            )
        }
        return rows
    }

    func outboxState(entryID: String, headSetDigest: String) throws -> Int {
        let database = try openDatabase(readOnly: true)
        defer { sqlite3_close(database) }
        return try integer(
            database,
            sql: """
            SELECT state FROM export_outbox
            WHERE namespace_id='\(scope.namespaceID)'
              AND entry_id='\(entryID)'
              AND complete_head_set_digest='\(headSetDigest)'
              AND export_target_digest='\(targetDigest)'
            """
        )
    }

    func ledgerColumns() throws -> [String] {
        try pragmaColumns().map(\.name)
    }

    func ledgerPrimaryKeyColumns() throws -> [String] {
        try pragmaColumns().filter { $0.primaryKey > 0 }
            .sorted { $0.primaryKey < $1.primaryKey }.map(\.name)
    }

    func insertLedgerRow(_ row: ManagedExportLedgerRow) throws {
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        try execute(
            database,
            sql: """
            INSERT INTO export_ledger (
                namespace_id, entry_id, complete_head_set_digest,
                export_target_digest, export_digest, export_state,
                last_exported_at_ms
            ) VALUES (
                '\(row.namespaceID)', '\(row.entryID)', '\(row.headSetDigest)',
                '\(row.targetDigest)', '\(row.exportDigest)', \(row.state),
                \(row.lastExportedAtMilliseconds.map(String.init) ?? "NULL")
            )
            """
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func pragmaColumns() throws -> [(name: String, primaryKey: Int)] {
        let database = try openDatabase(readOnly: true)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(export_ledger)",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw ManagedExportLedgerFixtureError.sqlite
        }
        defer { sqlite3_finalize(statement) }
        var columns: [(String, Int)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            columns.append(
                (try text(statement, 1), Int(sqlite3_column_int64(statement, 5)))
            )
        }
        return columns
    }

    private func openDatabase(readOnly: Bool = false) throws -> OpaquePointer {
        var database: OpaquePointer?
        let flags = readOnly
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else { throw ManagedExportLedgerFixtureError.sqlite }
        return database
    }

    private func execute(_ database: OpaquePointer, sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ManagedExportLedgerFixtureError.sqlite
        }
    }

    private func integer(_ database: OpaquePointer, sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw ManagedExportLedgerFixtureError.sqlite }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw ManagedExportLedgerFixtureError.sqlite
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) throws -> String {
        guard let value = sqlite3_column_text(statement, index) else {
            throw ManagedExportLedgerFixtureError.sqlite
        }
        return String(cString: value)
    }

    private static func headSetDigest(_ hashes: [String]) -> String {
        var payload = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { payload.append(contentsOf: $0) }
            payload.append(Data(hash.utf8))
        }
        var scoped = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        scoped.append(0)
        scoped.append(payload)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }.joined()
    }
}

private enum ManagedExportLedgerFixtureError: Error {
    case sqlite
}
