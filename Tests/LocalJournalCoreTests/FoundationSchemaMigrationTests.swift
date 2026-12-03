import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationSchemaMigrationTests: XCTestCase {
    func testCreateConfiguresDurableConnectionAndCurrentSchema() async throws {
        let fixture = try ManagedStoreFixture(label: "schema-create")
        defer { fixture.remove() }

        let store = try await JournalManagedStore.create(
            at: fixture.databaseURL,
            scope: fixture.scope
        )
        let configuration = try await store.connectionConfiguration()
        let schemaVersion = try await store.schemaVersion()
        let tableNames = try await store.schemaTableNames()
        let integrity = try await store.verifyIntegrity()

        XCTAssertEqual(schemaVersion, JournalManagedStoreSchema.currentVersion)
        XCTAssertEqual(configuration.foreignKeys, true)
        XCTAssertEqual(configuration.journalMode.lowercased(), "wal")
        XCTAssertEqual(configuration.synchronous, 2)
        XCTAssertEqual(configuration.trustedSchema, false)
        XCTAssertEqual(configuration.tempStore, 2)
        XCTAssertEqual(configuration.busyTimeoutMilliseconds, 5_000)
        XCTAssertTrue(
            tableNames.isSuperset(
                of: Set([
                "store_meta",
                "journal_scope",
                "event_nodes",
                "event_parents",
                "operations",
                "operation_members",
                "entry_head_candidates",
                "entry_projection",
                "conflicts",
                "sync_outbox",
                "export_outbox",
                "cloud_record_map",
                "remote_required_components",
                "remote_component_ack",
                "cloud_inbox",
                "sync_engine_state",
                "readable_text_inbound_component",
                "readable_text_inbound_materialization",
                "device_media_bindings",
                "purge_fences",
                "protected_draft_generations",
                "protected_draft_state",
                "draft_promotions",
                "migration_ledger",
                "legacy_import_artifacts",
                "managed_entry_fts",
                "search_index_state",
                ])
            )
        )
        XCTAssertEqual(integrity.journalScopeCount, 1)
        await store.close()
    }

    func testOpenMigratesVersionZeroSchemaAndAdvancesVersionAtEnd() async throws {
        let fixture = try ManagedStoreFixture(label: "schema-v0")
        defer { fixture.remove() }
        try createVersionZeroDatabase(at: fixture.databaseURL, scope: fixture.scope)

        let store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let schemaVersion = try await store.schemaVersion()
        let tableNames = try await store.schemaTableNames()
        let integrity = try await store.verifyIntegrity()

        XCTAssertEqual(schemaVersion, JournalManagedStoreSchema.currentVersion)
        XCTAssertTrue(tableNames.contains("sync_outbox"))
        XCTAssertEqual(integrity.journalScopeCount, 1)
        await store.close()
    }

    func testMigrationFailureRollsBackTablesAndUserVersion() async throws {
        let fixture = try ManagedStoreFixture(label: "schema-rollback")
        defer { fixture.remove() }
        try createVersionZeroDatabase(at: fixture.databaseURL, scope: fixture.scope)

        do {
            _ = try await JournalManagedStore.open(
                at: fixture.databaseURL,
                migrationFailurePoint: .afterForeignKeyCheckBeforeVersion
            )
            XCTFail("Expected injected migration failure")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .injectedMigrationFailure(.afterForeignKeyCheckBeforeVersion)
            )
        }

        let inspection = try inspectDatabase(at: fixture.databaseURL)
        XCTAssertEqual(inspection.userVersion, 0)
        XCTAssertEqual(inspection.tables, Set(["journal_scope"]))
    }

    func testFutureSchemaVersionFailsClosedWithoutMutation() async throws {
        let fixture = try ManagedStoreFixture(label: "schema-future")
        defer { fixture.remove() }
        let futureVersion = JournalManagedStoreSchema.currentVersion + 1
        try createRawDatabase(
            at: fixture.databaseURL,
            statements: [
                "PRAGMA application_id = \(JournalManagedStoreSchema.applicationID)",
                "PRAGMA user_version = \(futureVersion)",
            ]
        )

        do {
            _ = try await JournalManagedStore.open(at: fixture.databaseURL)
            XCTFail("Expected future schema rejection")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .futureSchemaVersion(found: futureVersion, supported: JournalManagedStoreSchema.currentVersion)
            )
        }

        let inspection = try inspectDatabase(at: fixture.databaseURL)
        XCTAssertEqual(inspection.userVersion, futureVersion)
        XCTAssertTrue(inspection.tables.isEmpty)
    }

    func testOpenFailsClosedForZeroOrMultipleJournalScopes() async throws {
        for count in [0, 2] {
            let fixture = try ManagedStoreFixture(label: "scope-count-\(count)")
            defer { fixture.remove() }
            try createMalformedCurrentDatabase(at: fixture.databaseURL, scopeCount: count)

            do {
                _ = try await JournalManagedStore.open(at: fixture.databaseURL)
                XCTFail("Expected scope-cardinality rejection for count \(count)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .integrityFailure(.journalScopeCardinality)
                )
            }
        }
    }

    func testVersionSixToCurrentAddsRemoteDeliveryLeaseColumnsAtomically() async throws {
        for failurePoint: JournalManagedSchemaMigrationPoint? in [
            .afterTables,
            nil,
        ] {
            let fixture = try ManagedStoreFixture(
                label: "schema-v6-remote-delivery-\(failurePoint?.rawValue ?? "green")"
            )
            defer { fixture.remove() }
            try await createVersionSixFixture(at: fixture.databaseURL, scope: fixture.scope)

            if let failurePoint {
                do {
                    _ = try await JournalManagedStore.open(
                        at: fixture.databaseURL,
                        migrationFailurePoint: failurePoint
                    )
                    XCTFail("Expected version-six migration rollback")
                } catch {
                    XCTAssertEqual(
                        error as? JournalManagedStoreError,
                        .injectedMigrationFailure(failurePoint)
                    )
                }
                XCTAssertEqual(try rawIntegerAtURL(fixture.databaseURL, sql: "PRAGMA user_version"), 6)
                XCTAssertEqual(
                    try rawColumnNames(at: fixture.databaseURL, table: "sync_outbox"),
                    versionSixSyncOutboxColumns
                )
            } else {
                let store = try await JournalManagedStore.open(at: fixture.databaseURL)
                let migratedVersion = try await store.schemaVersion()
                XCTAssertEqual(migratedVersion, JournalManagedStoreSchema.currentVersion)
                await store.close()
                XCTAssertTrue(
                    try rawColumnNames(at: fixture.databaseURL, table: "sync_outbox")
                        .isSuperset(of: remoteDeliveryLeaseColumns)
                )
            }
        }
    }

    func testVersionNineComponentOnlyInboundFailsClosedWithoutChangingSchemaRowsOrBytes() async throws {
        let fixture = try ManagedStoreFixture(
            label: "schema-v9-readable-component"
        )
        defer { fixture.remove() }
        try await createVersionNineReadableInboundFixture(
            at: fixture.databaseURL,
            scope: fixture.scope,
            content: .componentOnly
        )
        let before = try inspectVersionNineReadableInbound(
            at: fixture.databaseURL
        )
        try assertExactVersionNineReadableInboundSchema(
            before,
            at: fixture.databaseURL
        )
        XCTAssertEqual(before.userVersion, 9)
        XCTAssertEqual(before.components.count, 1)
        XCTAssertTrue(before.materializations.isEmpty)
        XCTAssertFalse(
            before.tables.contains("readable_text_inbound_quarantine")
        )
        XCTAssertFalse(
            before.tables.contains("readable_text_inbound_redaction_receipt")
        )

        do {
            let store = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await store.close()
            XCTFail("A nonempty v9 inbound component cache must fail migration")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .invalidStoreIdentity
            )
        }

        let after = try inspectVersionNineReadableInbound(
            at: fixture.databaseURL
        )
        XCTAssertEqual(after, before)
        XCTAssertEqual(after.userVersion, 9)
        XCTAssertFalse(
            after.tables.contains("readable_text_inbound_quarantine")
        )
        XCTAssertFalse(
            after.tables.contains("readable_text_inbound_redaction_receipt")
        )
    }

    func testVersionNineMaterializationFailsClosedWithoutChangingSchemaRowsOrBytes() async throws {
        let fixture = try ManagedStoreFixture(
            label: "schema-v9-readable-materialization"
        )
        defer { fixture.remove() }
        try await createVersionNineReadableInboundFixture(
            at: fixture.databaseURL,
            scope: fixture.scope,
            content: .materialization
        )
        let before = try inspectVersionNineReadableInbound(
            at: fixture.databaseURL
        )
        try assertExactVersionNineReadableInboundSchema(
            before,
            at: fixture.databaseURL
        )
        XCTAssertEqual(before.userVersion, 9)
        XCTAssertEqual(before.components.count, 1)
        XCTAssertEqual(before.materializations.count, 1)
        XCTAssertFalse(
            before.tables.contains("readable_text_inbound_quarantine")
        )
        XCTAssertFalse(
            before.tables.contains("readable_text_inbound_redaction_receipt")
        )

        do {
            let store = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await store.close()
            XCTFail("A v9 materialization must fail migration")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .invalidStoreIdentity
            )
        }

        let after = try inspectVersionNineReadableInbound(
            at: fixture.databaseURL
        )
        XCTAssertEqual(after, before)
        XCTAssertEqual(after.userVersion, 9)
        XCTAssertFalse(
            after.tables.contains("readable_text_inbound_quarantine")
        )
        XCTAssertFalse(
            after.tables.contains("readable_text_inbound_redaction_receipt")
        )
    }

    func testVersionNineEmptyInboundMigratesToCurrentSchema() async throws {
        let fixture = try ManagedStoreFixture(
            label: "schema-v9-readable-empty"
        )
        defer { fixture.remove() }
        try await createVersionNineReadableInboundFixture(
            at: fixture.databaseURL,
            scope: fixture.scope,
            content: .empty
        )
        let before = try inspectVersionNineReadableInbound(
            at: fixture.databaseURL
        )
        try assertExactVersionNineReadableInboundSchema(
            before,
            at: fixture.databaseURL
        )
        XCTAssertEqual(before.userVersion, 9)
        XCTAssertTrue(before.components.isEmpty)
        XCTAssertTrue(before.materializations.isEmpty)
        XCTAssertFalse(
            before.tables.contains("readable_text_inbound_quarantine")
        )
        XCTAssertFalse(
            before.tables.contains("readable_text_inbound_redaction_receipt")
        )

        let store = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let migratedVersion = try await store.schemaVersion()
        XCTAssertEqual(
            migratedVersion,
            JournalManagedStoreSchema.currentVersion
        )
        let tableNames = try await store.schemaTableNames()
        XCTAssertTrue(tableNames.contains("readable_text_inbound_quarantine"))
        XCTAssertTrue(
            tableNames.contains("readable_text_inbound_redaction_receipt")
        )
        _ = try await store.verifyIntegrity()
        await store.close()
        XCTAssertTrue(
            try rawColumnNames(
                at: fixture.databaseURL,
                table: "readable_text_inbound_materialization"
            ).contains("canonical_publication_receipt")
        )
    }

    private func assertExactVersionNineReadableInboundSchema(
        _ snapshot: VersionNineReadableInboundSnapshot,
        at databaseURL: URL
    ) throws {
        let versionTenOnlyTables: Set<String> = [
            "readable_text_inbound_component_identity",
            "readable_text_inbound_transport_entry_membership",
            "readable_text_inbound_publication_entry_evidence",
            "readable_text_inbound_publication_event_evidence",
            "readable_text_inbound_quarantine",
            "readable_text_inbound_redaction_receipt",
        ]
        XCTAssertTrue(
            snapshot.tables.isDisjoint(with: versionTenOnlyTables),
            "A synthetic v9 fixture may not retain any v10-only table"
        )
        XCTAssertEqual(
            try rawColumnNames(
                at: databaseURL,
                table: "purge_reachability"
            ),
            Set([
                "namespace_id", "entry_id", "purge_id", "copy_kind",
                "copy_digest", "disposition", "observed_at_ms",
            ]),
            "A synthetic v9 fixture may not retain v10 component_kind"
        )
        XCTAssertEqual(
            try rawColumnNames(
                at: databaseURL,
                table: "readable_text_inbound_materialization"
            ),
            Set([
                "namespace_id", "operation_id", "root_component_kind",
                "root_component_digest", "materialized_at_ms",
            ]),
            "A synthetic v9 fixture must keep the exact v9 materialization"
        )
    }
}

private struct ManagedStoreFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite", isDirectory: false)
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "store-\(UUID().uuidString)",
            migrationEpoch: "epoch-fixture",
            createdAtMilliseconds: 1_700_000_000_000
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private func createVersionZeroDatabase(
    at url: URL,
    scope: JournalManagedStoreScope
) throws {
    try createRawDatabase(
        at: url,
        statements: [
            "PRAGMA application_id = \(JournalManagedStoreSchema.applicationID)",
            """
            CREATE TABLE journal_scope (
                namespace_id TEXT PRIMARY KEY NOT NULL,
                singleton_key INTEGER NOT NULL DEFAULT 1 UNIQUE CHECK (singleton_key = 1),
                local_store_id TEXT NOT NULL UNIQUE,
                account_binding_state INTEGER NOT NULL,
                account_scope_digest TEXT,
                pending_account_scope_digest TEXT,
                authority_mode INTEGER NOT NULL,
                migration_epoch TEXT NOT NULL,
                legacy_root_fingerprint TEXT,
                created_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL,
                UNIQUE (namespace_id, account_scope_digest),
                CHECK (
                    (account_binding_state = 0 AND account_scope_digest IS NULL
                     AND pending_account_scope_digest IS NULL)
                    OR
                    (account_binding_state = 1 AND account_scope_digest IS NULL
                     AND pending_account_scope_digest IS NOT NULL)
                    OR
                    (account_binding_state IN (2, 3) AND account_scope_digest IS NOT NULL
                     AND pending_account_scope_digest IS NULL)
                )
            ) WITHOUT ROWID
            """,
            """
            INSERT INTO journal_scope (
                namespace_id, singleton_key, local_store_id,
                account_binding_state, account_scope_digest,
                pending_account_scope_digest, authority_mode,
                migration_epoch, legacy_root_fingerprint,
                created_at_ms, updated_at_ms
            ) VALUES (
                '\(scope.namespaceID)', 1, '\(scope.localStoreID)',
                0, NULL, NULL, 0, '\(scope.migrationEpoch)', NULL,
                \(scope.createdAtMilliseconds), \(scope.createdAtMilliseconds)
            )
            """,
            "PRAGMA user_version = 0",
        ]
    )
}

private func createMalformedCurrentDatabase(
    at url: URL,
    scopeCount: Int
) throws {
    var statements = [
        "PRAGMA application_id = \(JournalManagedStoreSchema.applicationID)",
        "CREATE TABLE journal_scope (namespace_id TEXT PRIMARY KEY NOT NULL) WITHOUT ROWID",
    ]
    for index in 0..<scopeCount {
        statements.append("INSERT INTO journal_scope(namespace_id) VALUES ('scope-\(index)')")
    }
    statements.append("PRAGMA user_version = \(JournalManagedStoreSchema.currentVersion)")
    try createRawDatabase(at: url, statements: statements)
}

private func createRawDatabase(at url: URL, statements: [String]) throws {
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 1)
    }
    defer { sqlite3_close(database) }

    for statement in statements {
        guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationSchemaMigrationTests",
                code: Int(sqlite3_errcode(database))
            )
        }
    }
}

private func inspectDatabase(at url: URL) throws -> (userVersion: Int, tables: Set<String>) {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 2)
    }
    defer { sqlite3_close(database) }

    let version = try rawInteger(database, sql: "PRAGMA user_version")
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
        database,
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
        -1,
        &statement,
        nil
    ) == SQLITE_OK, let statement else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 3)
    }
    defer { sqlite3_finalize(statement) }

    var tables = Set<String>()
    while sqlite3_step(statement) == SQLITE_ROW {
        if let value = sqlite3_column_text(statement, 0) {
            tables.insert(String(cString: value))
        }
    }
    return (version, tables)
}

private let versionSixSyncOutboxColumns: Set<String> = [
    "namespace_id", "change_id", "operation_id", "logical_kind",
    "logical_digest", "state", "attempt_count", "next_attempt_at_ms",
    "last_error_class", "created_at_ms", "updated_at_ms",
]

private let remoteDeliveryLeaseColumns: Set<String> = [
    "lease_account_scope_digest", "lease_engine_generation", "lease_token",
    "lease_expires_at_ms",
]

private enum VersionNineReadableInboundContent: Equatable {
    case empty
    case componentOnly
    case materialization
}

private struct VersionNineReadableInboundComponentSnapshot: Equatable {
    let namespaceID: String
    let componentKind: String
    let componentDigest: String
    let opaqueRecordName: String
    let canonicalPayload: Data
    let receiveGeneration: Int64
    let receivedAtMilliseconds: Int64
    let disposition: Int64
}

private struct VersionNineReadableInboundMaterializationSnapshot: Equatable {
    let namespaceID: String
    let operationID: String
    let rootComponentKind: String
    let rootComponentDigest: String
    let materializedAtMilliseconds: Int64
}

private struct VersionNineReadableInboundSnapshot: Equatable {
    let userVersion: Int
    let tables: Set<String>
    let componentSchema: String
    let materializationSchema: String
    let pendingIndexSchema: String
    let components: [VersionNineReadableInboundComponentSnapshot]
    let materializations:
        [VersionNineReadableInboundMaterializationSnapshot]
}

private func createVersionNineReadableInboundFixture(
    at url: URL,
    scope: JournalManagedStoreScope,
    content: VersionNineReadableInboundContent
) async throws {
    let store = try await JournalManagedStore.create(at: url, scope: scope)
    await store.close()
    var database: OpaquePointer?
    guard sqlite3_open_v2(
        url.path,
        &database,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
        nil
    ) == SQLITE_OK, let database else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 20)
    }
    defer { sqlite3_close(database) }
    let rootDigest = String(repeating: "1", count: 64)
    let operationID = "74000000-0000-4000-8000-000000000001"
    var statements = [
        "PRAGMA foreign_keys = OFF",
        "BEGIN IMMEDIATE",
        "DROP TABLE IF EXISTS readable_text_inbound_redaction_receipt",
        "DROP TABLE IF EXISTS readable_text_inbound_quarantine",
        "DROP TABLE purge_reachability",
        """
        CREATE TABLE purge_reachability (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            purge_id TEXT NOT NULL,
            copy_kind INTEGER NOT NULL,
            copy_digest TEXT NOT NULL,
            disposition INTEGER NOT NULL,
            observed_at_ms INTEGER NOT NULL,
            PRIMARY KEY (
                namespace_id, entry_id, purge_id, copy_kind, copy_digest
            ),
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        "DROP TABLE IF EXISTS readable_text_inbound_publication_event_evidence",
        "DROP TABLE IF EXISTS readable_text_inbound_publication_entry_evidence",
        "DROP TABLE IF EXISTS readable_text_inbound_transport_entry_membership",
        "DROP TABLE IF EXISTS readable_text_inbound_component_identity",
        "DROP TABLE readable_text_inbound_materialization",
        """
        CREATE TABLE readable_text_inbound_materialization (
            namespace_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            root_component_kind TEXT NOT NULL DEFAULT 'operationRoot'
                CHECK (root_component_kind = 'operationRoot'),
            root_component_digest TEXT NOT NULL CHECK (
                length(root_component_digest) = 64
            ),
            materialized_at_ms INTEGER NOT NULL CHECK (
                materialized_at_ms >= 0
            ),
            PRIMARY KEY (namespace_id, operation_id),
            UNIQUE (namespace_id, root_component_digest),
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (
                namespace_id, root_component_kind, root_component_digest
            ) REFERENCES readable_text_inbound_component(
                namespace_id, component_kind, component_digest
            ) ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
    ]
    if content != .empty {
        statements.append(
            """
            INSERT INTO readable_text_inbound_component (
                namespace_id, component_kind, component_digest,
                opaque_record_name, canonical_payload,
                receive_generation, received_at_ms, disposition
            ) VALUES (
                '\(scope.namespaceID)', 'operationRoot', '\(rootDigest)',
                'lj1_v9_component_fixture', X'0001027F80FF',
                7, 1700000000700,
                \(content == .materialization ? 1 : 0)
            )
            """
        )
    }
    if content == .materialization {
        statements.append(
            """
            INSERT INTO operations (
                namespace_id, operation_id, expected_member_count,
                canonical_manifest, semantic_digest, completeness_state,
                first_seen_at_ms, completed_at_ms
            ) VALUES (
                '\(scope.namespaceID)', '\(operationID)', 1,
                X'ABCD', '\(String(repeating: "2", count: 64))',
                0, 1700000000700, NULL
            )
            """
        )
        statements.append(
            """
            INSERT INTO readable_text_inbound_materialization (
                namespace_id, operation_id, root_component_kind,
                root_component_digest, materialized_at_ms
            ) VALUES (
                '\(scope.namespaceID)', '\(operationID)', 'operationRoot',
                '\(rootDigest)', 1700000000701
            )
            """
        )
    }
    statements.append("PRAGMA user_version = 9")
    statements.append("COMMIT")
    statements.append("PRAGMA foreign_keys = ON")
    for statement in statements {
        guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationSchemaMigrationTests",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
    }
}

private func inspectVersionNineReadableInbound(
    at url: URL
) throws -> VersionNineReadableInboundSnapshot {
    var database: OpaquePointer?
    guard sqlite3_open_v2(
        url.path,
        &database,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
        nil
    ) == SQLITE_OK, let database else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 21)
    }
    defer { sqlite3_close(database) }
    let inspection = try inspectDatabase(at: url)
    let componentSchema = try rawRequiredText(
        database,
        sql: """
        SELECT sql FROM sqlite_master
        WHERE type = 'table' AND name = 'readable_text_inbound_component'
        """
    )
    let materializationSchema = try rawRequiredText(
        database,
        sql: """
        SELECT sql FROM sqlite_master
        WHERE type = 'table'
          AND name = 'readable_text_inbound_materialization'
        """
    )
    let pendingIndexSchema = try rawRequiredText(
        database,
        sql: """
        SELECT sql FROM sqlite_master
        WHERE type = 'index' AND name = 'readable_text_inbound_pending'
        """
    )
    let componentStatement = try rawPreparedStatement(
        database,
        sql: """
        SELECT namespace_id, component_kind, component_digest,
               opaque_record_name, canonical_payload,
               receive_generation, received_at_ms, disposition
        FROM readable_text_inbound_component
        ORDER BY namespace_id, component_kind, component_digest
        """
    )
    defer { sqlite3_finalize(componentStatement) }
    var components: [VersionNineReadableInboundComponentSnapshot] = []
    while sqlite3_step(componentStatement) == SQLITE_ROW {
        components.append(
            VersionNineReadableInboundComponentSnapshot(
                namespaceID: rawColumnText(componentStatement, index: 0),
                componentKind: rawColumnText(componentStatement, index: 1),
                componentDigest: rawColumnText(componentStatement, index: 2),
                opaqueRecordName: rawColumnText(componentStatement, index: 3),
                canonicalPayload: rawColumnData(
                    componentStatement,
                    index: 4
                ),
                receiveGeneration: sqlite3_column_int64(
                    componentStatement,
                    5
                ),
                receivedAtMilliseconds: sqlite3_column_int64(
                    componentStatement,
                    6
                ),
                disposition: sqlite3_column_int64(componentStatement, 7)
            )
        )
    }
    let materializationStatement = try rawPreparedStatement(
        database,
        sql: """
        SELECT namespace_id, operation_id, root_component_kind,
               root_component_digest, materialized_at_ms
        FROM readable_text_inbound_materialization
        ORDER BY namespace_id, operation_id
        """
    )
    defer { sqlite3_finalize(materializationStatement) }
    var materializations:
        [VersionNineReadableInboundMaterializationSnapshot] = []
    while sqlite3_step(materializationStatement) == SQLITE_ROW {
        materializations.append(
            VersionNineReadableInboundMaterializationSnapshot(
                namespaceID: rawColumnText(
                    materializationStatement,
                    index: 0
                ),
                operationID: rawColumnText(
                    materializationStatement,
                    index: 1
                ),
                rootComponentKind: rawColumnText(
                    materializationStatement,
                    index: 2
                ),
                rootComponentDigest: rawColumnText(
                    materializationStatement,
                    index: 3
                ),
                materializedAtMilliseconds: sqlite3_column_int64(
                    materializationStatement,
                    4
                )
            )
        )
    }
    return VersionNineReadableInboundSnapshot(
        userVersion: inspection.userVersion,
        tables: inspection.tables,
        componentSchema: componentSchema,
        materializationSchema: materializationSchema,
        pendingIndexSchema: pendingIndexSchema,
        components: components,
        materializations: materializations
    )
}

private func createVersionSixFixture(
    at url: URL,
    scope: JournalManagedStoreScope
) async throws {
    let store = try await JournalManagedStore.create(at: url, scope: scope)
    await store.close()
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 10)
    }
    defer { sqlite3_close(database) }
    let statements = [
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
        "ALTER TABLE purge_reachability RENAME TO purge_reachability_current",
        """
        CREATE TABLE purge_reachability (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            purge_id TEXT NOT NULL,
            copy_kind INTEGER NOT NULL,
            copy_digest TEXT NOT NULL,
            disposition INTEGER NOT NULL,
            observed_at_ms INTEGER NOT NULL,
            PRIMARY KEY (
                namespace_id, entry_id, purge_id, copy_kind, copy_digest
            ),
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        INSERT INTO purge_reachability (
            namespace_id, entry_id, purge_id, copy_kind, copy_digest,
            disposition, observed_at_ms
        )
        SELECT namespace_id, entry_id, purge_id, copy_kind, copy_digest,
               disposition, observed_at_ms
        FROM purge_reachability_current
        """,
        "DROP TABLE purge_reachability_current",
        "DROP INDEX IF EXISTS sync_outbox_due_delivery",
        "ALTER TABLE sync_outbox RENAME TO sync_outbox_current",
        """
        CREATE TABLE sync_outbox (
            namespace_id TEXT NOT NULL,
            change_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            logical_kind INTEGER NOT NULL,
            logical_digest TEXT NOT NULL,
            state INTEGER NOT NULL,
            attempt_count INTEGER NOT NULL CHECK (attempt_count >= 0),
            next_attempt_at_ms INTEGER,
            last_error_class INTEGER,
            created_at_ms INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, change_id),
            UNIQUE (namespace_id, operation_id, logical_kind, logical_digest),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id) ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id) ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        INSERT INTO sync_outbox (
            namespace_id, change_id, operation_id, logical_kind,
            logical_digest, state, attempt_count, next_attempt_at_ms,
            last_error_class, created_at_ms, updated_at_ms
        )
        SELECT namespace_id, change_id, operation_id, logical_kind,
               logical_digest, state, attempt_count, next_attempt_at_ms,
               last_error_class, created_at_ms, updated_at_ms
        FROM sync_outbox_current
        """,
        "DROP TABLE sync_outbox_current",
        "PRAGMA user_version = 6",
        "COMMIT",
        "PRAGMA foreign_keys = ON",
    ]
    for statement in statements {
        guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationSchemaMigrationTests",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
    }
    try assertExactVersionSixManagedSchema(at: url)
}

private let versionSixManagedUserTables: Set<String> = [
    "store_meta",
    "journal_scope",
    "operations",
    "event_nodes",
    "event_parents",
    "operation_members",
    "entry_head_candidates",
    "entry_projection",
    "conflicts",
    "sync_outbox",
    "export_ledger",
    "export_outbox",
    "cloud_record_map",
    "remote_required_components",
    "remote_component_ack",
    "cloud_inbox",
    "sync_engine_state",
    "device_media_bindings",
    "purge_fences",
    "redaction_manifests",
    "purge_reachability",
    "protected_draft_generations",
    "protected_draft_state",
    "draft_promotions",
    "migration_ledger",
    "legacy_import_artifacts",
    "managed_entry_fts",
    "managed_entry_fts_data",
    "managed_entry_fts_idx",
    "managed_entry_fts_content",
    "managed_entry_fts_docsize",
    "managed_entry_fts_config",
    "search_index_state",
]

private func assertExactVersionSixManagedSchema(at url: URL) throws {
    let inspection = try inspectDatabase(at: url)
    XCTAssertEqual(inspection.userVersion, 6)
    XCTAssertEqual(
        inspection.tables,
        versionSixManagedUserTables,
        "A synthetic v6 fixture must contain exactly the v6 user tables"
    )
    XCTAssertEqual(
        try rawColumnNames(at: url, table: "sync_outbox"),
        versionSixSyncOutboxColumns,
        "A synthetic v6 fixture must contain exactly the v6 outbox columns"
    )
    XCTAssertEqual(
        try rawColumnNames(at: url, table: "purge_reachability"),
        Set([
            "namespace_id", "entry_id", "purge_id", "copy_kind",
            "copy_digest", "disposition", "observed_at_ms",
        ]),
        "A synthetic v6 fixture may not retain v10 component_kind"
    )
}

private func rawIntegerAtURL(_ url: URL, sql: String) throws -> Int {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 11)
    }
    defer { sqlite3_close(database) }
    return try rawInteger(database, sql: sql)
}

private func rawColumnNames(at url: URL, table: String) throws -> Set<String> {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 12)
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 13)
    }
    defer { sqlite3_finalize(statement) }
    var names = Set<String>()
    while sqlite3_step(statement) == SQLITE_ROW {
        if let value = sqlite3_column_text(statement, 1) {
            names.insert(String(cString: value))
        }
    }
    return names
}

private func rawInteger(_ database: OpaquePointer, sql: String) throws -> Int {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 4)
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 5)
    }
    return Int(sqlite3_column_int64(statement, 0))
}

private func rawPreparedStatement(
    _ database: OpaquePointer,
    sql: String
) throws -> OpaquePointer {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
        database,
        sql,
        -1,
        &statement,
        nil
    ) == SQLITE_OK, let statement else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 22)
    }
    return statement
}

private func rawRequiredText(
    _ database: OpaquePointer,
    sql: String
) throws -> String {
    let statement = try rawPreparedStatement(database, sql: sql)
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
          let value = sqlite3_column_text(statement, 0) else {
        throw NSError(domain: "FoundationSchemaMigrationTests", code: 23)
    }
    return String(cString: value)
}

private func rawColumnText(
    _ statement: OpaquePointer,
    index: Int32
) -> String {
    guard let value = sqlite3_column_text(statement, index) else {
        return ""
    }
    return String(cString: value)
}

private func rawColumnData(
    _ statement: OpaquePointer,
    index: Int32
) -> Data {
    let count = Int(sqlite3_column_bytes(statement, index))
    guard count > 0, let bytes = sqlite3_column_blob(statement, index) else {
        return Data()
    }
    return Data(bytes: bytes, count: count)
}
