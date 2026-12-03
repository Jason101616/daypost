import Foundation
import SQLite3

public enum JournalManagedStoreSchema {
    public static let currentVersion = 10
    public static let applicationID: Int32 = 0x4C4A4D53 // "LJMS"

    static let tableNames: Set<String> = [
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
        "remote_component_delivery",
        "remote_delivery_scheduler",
        "cloud_inbox",
        "sync_engine_state",
        "readable_text_inbound_component",
        "readable_text_inbound_component_identity",
        "readable_text_inbound_transport_entry_membership",
        "readable_text_inbound_materialization",
        "readable_text_inbound_publication_entry_evidence",
        "readable_text_inbound_publication_event_evidence",
        "readable_text_inbound_redaction_receipt",
        "readable_text_inbound_quarantine",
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
        "search_index_state",
    ]

    static func configure(_ database: OpaquePointer) throws {
        try execute(database, "PRAGMA foreign_keys = ON", diagnostic: .configureConnection)
        try execute(database, "PRAGMA journal_mode = WAL", diagnostic: .configureConnection)
        try execute(database, "PRAGMA synchronous = FULL", diagnostic: .configureConnection)
        try execute(database, "PRAGMA trusted_schema = OFF", diagnostic: .configureConnection)
        try execute(database, "PRAGMA temp_store = MEMORY", diagnostic: .configureConnection)
        let busyResult = sqlite3_busy_timeout(database, 5_000)
        guard busyResult == SQLITE_OK else {
            throw JournalManagedStoreError.sqlite(
                code: busyResult,
                diagnostic: .configureConnection
            )
        }
    }

    static func bootstrap(
        _ database: OpaquePointer,
        scope: JournalManagedStoreScope,
        failurePoint: JournalManagedSchemaMigrationPoint?
    ) throws {
        let existingTables = try userTableNames(database)
        guard existingTables.isEmpty else {
            throw JournalManagedStoreError.invalidStoreIdentity
        }

        try execute(database, "BEGIN IMMEDIATE", diagnostic: .beginTransaction)
        do {
            try execute(
                database,
                "PRAGMA application_id = \(applicationID)",
                diagnostic: .migrateSchema
            )
            try createVersionOneTables(database)
            try createVersionTwoTables(database)
            try createVersionThreeSchema(database)
            try createVersionFourSchema(database)
            try createVersionFiveSchema(database)
            try createVersionSixSchema(database)
            try createVersionSevenSchema(database)
            try createVersionEightSchema(database)
            try createVersionNineSchema(database)
            try createVersionTenSchema(database)
            try inject(.afterTables, requested: failurePoint)
            try insertScope(database, scope: scope)
            try insertVersionEightSchedulerRows(database)
            try inject(.afterScope, requested: failurePoint)
            try requireNoForeignKeyViolations(database)
            try inject(.afterForeignKeyCheckBeforeVersion, requested: failurePoint)
            try execute(
                database,
                "PRAGMA user_version = \(currentVersion)",
                diagnostic: .migrateSchema
            )
            try execute(database, "COMMIT", diagnostic: .commitTransaction)
        } catch let transactionError {
            do {
                try execute(database, "ROLLBACK", diagnostic: .rollbackTransaction)
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    static func migrateIfNeeded(
        _ database: OpaquePointer,
        failurePoint: JournalManagedSchemaMigrationPoint?
    ) throws {
        let foundApplicationID = try integer(database, sql: "PRAGMA application_id")
        guard foundApplicationID == Int(applicationID) else {
            throw JournalManagedStoreError.invalidStoreIdentity
        }

        let foundVersion = try integer(database, sql: "PRAGMA user_version")
        guard foundVersion <= currentVersion else {
            throw JournalManagedStoreError.futureSchemaVersion(
                found: foundVersion,
                supported: currentVersion
            )
        }
        guard foundVersion < currentVersion else { return }

        try execute(database, "BEGIN IMMEDIATE", diagnostic: .beginTransaction)
        do {
            if foundVersion < 1 {
                try createVersionOneTables(database)
            }
            if foundVersion < 2 {
                try createVersionTwoTables(database)
            }
            if foundVersion < 3 {
                try createVersionThreeSchema(database)
            }
            if foundVersion < 4 {
                try createVersionFourSchema(database)
            }
            if foundVersion < 5 {
                try createVersionFiveSchema(database)
            }
            if foundVersion < 6 {
                try createVersionSixSchema(database)
            }
            if foundVersion < 7 {
                try createVersionSevenSchema(database)
            }
            if foundVersion < 8 {
                try createVersionEightSchema(database)
            }
            if foundVersion < 9 {
                try createVersionNineSchema(database)
            }
            if foundVersion < 10 {
                try createVersionTenSchema(database)
            }
            try inject(.afterTables, requested: failurePoint)
            try requireNoForeignKeyViolations(database)
            try inject(.afterForeignKeyCheckBeforeVersion, requested: failurePoint)
            try execute(
                database,
                "PRAGMA user_version = \(currentVersion)",
                diagnostic: .migrateSchema
            )
            try execute(database, "COMMIT", diagnostic: .commitTransaction)
        } catch let transactionError {
            do {
                try execute(database, "ROLLBACK", diagnostic: .rollbackTransaction)
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    static func userTableNames(_ database: OpaquePointer) throws -> Set<String> {
        var statement: OpaquePointer?
        let sql = """
        SELECT name
        FROM sqlite_master
        WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
        """
        let prepareResult = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw JournalManagedStoreError.sqlite(
                code: prepareResult,
                diagnostic: .inspectSchema
            )
        }
        defer { sqlite3_finalize(statement) }

        var names = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw JournalManagedStoreError.sqlite(
                    code: result,
                    diagnostic: .inspectSchema
                )
            }
            guard let value = sqlite3_column_text(statement, 0) else {
                throw JournalManagedStoreError.sqlite(
                    code: SQLITE_CORRUPT,
                    diagnostic: .inspectSchema
                )
            }
            names.insert(String(cString: value))
        }
        return names
    }

    static func integer(_ database: OpaquePointer, sql: String) throws -> Int {
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw JournalManagedStoreError.sqlite(
                code: prepareResult,
                diagnostic: .inspectSchema
            )
        }
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            throw JournalManagedStoreError.sqlite(
                code: result,
                diagnostic: .inspectSchema
            )
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    static func text(_ database: OpaquePointer, sql: String) throws -> String {
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw JournalManagedStoreError.sqlite(
                code: prepareResult,
                diagnostic: .inspectSchema
            )
        }
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
            throw JournalManagedStoreError.sqlite(
                code: result,
                diagnostic: .inspectSchema
            )
        }
        return String(cString: value)
    }

    static func execute(
        _ database: OpaquePointer,
        _ sql: String,
        diagnostic: JournalManagedSQLiteDiagnostic
    ) throws {
        let result = sqlite3_exec(database, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw JournalManagedStoreError.sqlite(code: result, diagnostic: diagnostic)
        }
    }

    private static func insertScope(
        _ database: OpaquePointer,
        scope: JournalManagedStoreScope
    ) throws {
        let sql = """
        INSERT INTO journal_scope (
            namespace_id,
            singleton_key,
            local_store_id,
            account_binding_state,
            account_scope_digest,
            pending_account_scope_digest,
            authority_mode,
            migration_epoch,
            legacy_root_fingerprint,
            created_at_ms,
            updated_at_ms
        ) VALUES (?, 1, ?, ?, ?, NULL, 0, ?, NULL, ?, ?)
        """
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw JournalManagedStoreError.sqlite(
                code: prepareResult,
                diagnostic: .migrateSchema
            )
        }
        defer { sqlite3_finalize(statement) }

        try bind(scope.namespaceID, to: statement, at: 1)
        try bind(scope.localStoreID, to: statement, at: 2)
        try bind(scope.accountScopeDigest == nil ? Int64(0) : Int64(2), to: statement, at: 3)
        try bind(scope.accountScopeDigest, to: statement, at: 4)
        try bind(scope.migrationEpoch, to: statement, at: 5)
        try bind(scope.createdAtMilliseconds, to: statement, at: 6)
        try bind(scope.createdAtMilliseconds, to: statement, at: 7)
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw JournalManagedStoreError.sqlite(code: result, diagnostic: .migrateSchema)
        }
    }

    private static func bind(_ value: String, to statement: OpaquePointer, at index: Int32) throws {
        let result = value.withCString {
            sqlite3_bind_text(statement, index, $0, -1, SQLITE_TRANSIENT_MANAGED_SCHEMA)
        }
        guard result == SQLITE_OK else {
            throw JournalManagedStoreError.sqlite(code: result, diagnostic: .bindValue)
        }
    }

    private static func bind(
        _ value: String?,
        to statement: OpaquePointer,
        at index: Int32
    ) throws {
        guard let value else {
            let result = sqlite3_bind_null(statement, index)
            guard result == SQLITE_OK else {
                throw JournalManagedStoreError.sqlite(code: result, diagnostic: .bindValue)
            }
            return
        }
        try bind(value, to: statement, at: index)
    }

    private static func bind(_ value: Int64, to statement: OpaquePointer, at index: Int32) throws {
        let result = sqlite3_bind_int64(statement, index, value)
        guard result == SQLITE_OK else {
            throw JournalManagedStoreError.sqlite(code: result, diagnostic: .bindValue)
        }
    }

    private static func requireNoForeignKeyViolations(_ database: OpaquePointer) throws {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            "PRAGMA foreign_key_check",
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw JournalManagedStoreError.sqlite(
                code: result,
                diagnostic: .foreignKeyCheck
            )
        }
        defer { sqlite3_finalize(statement) }
        let stepResult = sqlite3_step(statement)
        guard stepResult == SQLITE_DONE else {
            if stepResult == SQLITE_ROW {
                throw JournalManagedStoreError.integrityFailure(.foreignKeyViolation)
            }
            throw JournalManagedStoreError.sqlite(
                code: stepResult,
                diagnostic: .foreignKeyCheck
            )
        }
    }

    private static func inject(
        _ point: JournalManagedSchemaMigrationPoint,
        requested: JournalManagedSchemaMigrationPoint?
    ) throws {
        guard requested == point else { return }
        throw JournalManagedStoreError.injectedMigrationFailure(point)
    }

    private static func createVersionOneTables(_ database: OpaquePointer) throws {
        for statement in versionOneDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionTwoTables(_ database: OpaquePointer) throws {
        for statement in versionTwoDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionThreeSchema(
        _ database: OpaquePointer
    ) throws {
        for statement in versionThreeDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
        try backfillVersionThreeProjectionDays(database)
    }

    private static func createVersionFourSchema(
        _ database: OpaquePointer
    ) throws {
        for (column, statement) in versionFourDDL {
            if try columnExists(
                column,
                in: "migration_ledger",
                database: database
            ) {
                continue
            }
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionFiveSchema(
        _ database: OpaquePointer
    ) throws {
        if !(try columnExists("canonical_stub", in: "event_nodes", database: database)) {
            try execute(
                database,
                "ALTER TABLE event_nodes ADD COLUMN canonical_stub BLOB",
                diagnostic: .migrateSchema
            )
        }
        if !(try columnExists("purge_id", in: "event_nodes", database: database)) {
            try execute(
                database,
                "ALTER TABLE event_nodes ADD COLUMN purge_id TEXT",
                diagnostic: .migrateSchema
            )
        }
        for statement in versionFiveDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionSixSchema(
        _ database: OpaquePointer
    ) throws {
        for statement in versionSixDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionSevenSchema(
        _ database: OpaquePointer
    ) throws {
        for (column, statement) in versionSevenColumns {
            if try columnExists(column, in: "sync_outbox", database: database) {
                continue
            }
            try execute(database, statement, diagnostic: .migrateSchema)
        }
        for statement in versionSevenDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionEightSchema(
        _ database: OpaquePointer
    ) throws {
        for statement in versionEightDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionNineSchema(
        _ database: OpaquePointer
    ) throws {
        // Earlier unshipped v8 task-owned fixtures predate honest provenance
        // counters. Their aggregate history cannot be reconstructed, so the
        // v9 upgrade marks it unknown and starts exact counters at zero.
        for (column, statement) in versionNineRemoteDeliveryColumns {
            if try columnExists(
                column,
                in: "remote_component_delivery",
                database: database
            ) {
                continue
            }
            try execute(database, statement, diagnostic: .migrateSchema)
        }
        for statement in versionNineDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func createVersionTenSchema(
        _ database: OpaquePointer
    ) throws {
        // Version nine's readable inbound table was an unshipped cache row
        // whose foreign key made permanent payload erasure impossible. There
        // is no honest way to synthesize the new immutable receipt from that
        // cache alone, so fail closed instead of blessing historical rows.
        let existingMaterializations = try integer(
            database,
            sql: "SELECT COUNT(*) FROM readable_text_inbound_materialization"
        )
        let existingComponents = try integer(
            database,
            sql: "SELECT COUNT(*) FROM readable_text_inbound_component"
        )
        guard existingMaterializations == 0, existingComponents == 0 else {
            throw JournalManagedStoreError.invalidStoreIdentity
        }
        for statement in versionTenDDL {
            try execute(database, statement, diagnostic: .migrateSchema)
        }
    }

    private static func insertVersionEightSchedulerRows(
        _ database: OpaquePointer
    ) throws {
        try execute(
            database,
            """
            INSERT OR IGNORE INTO remote_delivery_scheduler (
                namespace_id, consecutive_text_records, updated_at_ms
            )
            SELECT namespace_id, 0, updated_at_ms FROM journal_scope
            """,
            diagnostic: .migrateSchema
        )
    }

    private static func columnExists(
        _ column: String,
        in table: String,
        database: OpaquePointer
    ) throws -> Bool {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(\(table))",
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw JournalManagedStoreError.sqlite(
                code: result,
                diagnostic: .migrateSchema
            )
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: text) == column { return true }
        }
        return false
    }

    private static func backfillVersionThreeProjectionDays(
        _ database: OpaquePointer
    ) throws {
        var selectStatement: OpaquePointer?
        let selectSQL = """
        SELECT p.namespace_id, p.entry_id, e.canonical_event
        FROM entry_projection p
        JOIN event_nodes e
          ON e.namespace_id = p.namespace_id
         AND e.entry_id = p.entry_id
         AND e.event_hash = p.selected_event_hash
        WHERE p.journal_day IS NULL
        ORDER BY p.namespace_id, p.entry_id
        """
        let prepareResult = sqlite3_prepare_v2(
            database,
            selectSQL,
            -1,
            &selectStatement,
            nil
        )
        guard prepareResult == SQLITE_OK, let selectStatement else {
            throw JournalManagedStoreError.sqlite(
                code: prepareResult,
                diagnostic: .migrateSchema
            )
        }
        defer { sqlite3_finalize(selectStatement) }
        var updates: [(namespaceID: String, entryID: String, day: String)] = []
        while true {
            let result = sqlite3_step(selectStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  let namespaceText = sqlite3_column_text(selectStatement, 0),
                  let entryText = sqlite3_column_text(selectStatement, 1) else {
                throw JournalManagedStoreError.sqlite(
                    code: result,
                    diagnostic: .migrateSchema
                )
            }
            let byteCount = Int(sqlite3_column_bytes(selectStatement, 2))
            guard byteCount > 0,
                  let bytes = sqlite3_column_blob(selectStatement, 2) else {
                throw JournalManagedStoreError.integrityFailure(
                    .projectionReference
                )
            }
            let event: JournalManagedEventV1
            do {
                event = try JournalManagedEventV1.decodeCanonicalJSONData(
                    Data(bytes: bytes, count: byteCount)
                )
            } catch {
                throw JournalManagedStoreError.integrityFailure(
                    .projectionReference
                )
            }
            guard case .snapshot(let snapshot) = event.payload else { continue }
            updates.append(
                (
                    String(cString: namespaceText),
                    String(cString: entryText),
                    snapshot.journalDay
                )
            )
        }
        for update in updates {
            var updateStatement: OpaquePointer?
            let updateSQL = """
            UPDATE entry_projection
            SET journal_day = ?
            WHERE namespace_id = ? AND entry_id = ?
            """
            let updatePrepareResult = sqlite3_prepare_v2(
                database,
                updateSQL,
                -1,
                &updateStatement,
                nil
            )
            guard updatePrepareResult == SQLITE_OK, let updateStatement else {
                throw JournalManagedStoreError.sqlite(
                    code: updatePrepareResult,
                    diagnostic: .migrateSchema
                )
            }
            do {
                try bind(update.day, to: updateStatement, at: 1)
                try bind(update.namespaceID, to: updateStatement, at: 2)
                try bind(update.entryID, to: updateStatement, at: 3)
                let result = sqlite3_step(updateStatement)
                guard result == SQLITE_DONE else {
                    throw JournalManagedStoreError.sqlite(
                        code: result,
                        diagnostic: .migrateSchema
                    )
                }
                sqlite3_finalize(updateStatement)
            } catch {
                sqlite3_finalize(updateStatement)
                throw error
            }
        }
    }

    private static let versionOneDDL: [String] = [
        """
        CREATE TABLE IF NOT EXISTS store_meta (
            key TEXT PRIMARY KEY NOT NULL,
            value BLOB NOT NULL
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS journal_scope (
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
                (account_binding_state = 0
                 AND account_scope_digest IS NULL
                 AND pending_account_scope_digest IS NULL)
                OR
                (account_binding_state = 1
                 AND account_scope_digest IS NULL
                 AND pending_account_scope_digest IS NOT NULL)
                OR
                (account_binding_state IN (2, 3)
                 AND account_scope_digest IS NOT NULL
                 AND pending_account_scope_digest IS NULL)
            )
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS operations (
            namespace_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            expected_member_count INTEGER NOT NULL CHECK (expected_member_count > 0),
            canonical_manifest BLOB NOT NULL,
            semantic_digest TEXT NOT NULL,
            completeness_state INTEGER NOT NULL CHECK (completeness_state IN (0, 1)),
            first_seen_at_ms INTEGER NOT NULL,
            completed_at_ms INTEGER,
            PRIMARY KEY (namespace_id, operation_id),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS event_nodes (
            namespace_id TEXT NOT NULL,
            event_hash TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            schema_version INTEGER NOT NULL CHECK (schema_version = 1),
            node_kind INTEGER NOT NULL CHECK (node_kind IN (0, 1)),
            payload_kind INTEGER NOT NULL,
            canonical_event BLOB,
            canonical_stub BLOB,
            purge_id TEXT,
            source_kind INTEGER NOT NULL,
            inserted_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, event_hash),
            UNIQUE (namespace_id, event_hash, operation_id),
            UNIQUE (namespace_id, event_hash, entry_id),
            UNIQUE (namespace_id, event_hash, entry_id, operation_id),
            UNIQUE (namespace_id, operation_id, entry_id),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT,
            CHECK (
                (node_kind = 0 AND canonical_event IS NOT NULL
                 AND canonical_stub IS NULL AND purge_id IS NULL)
                OR
                (node_kind = 1 AND canonical_event IS NULL
                 AND canonical_stub IS NOT NULL AND purge_id IS NOT NULL)
            )
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS event_parents (
            namespace_id TEXT NOT NULL,
            event_hash TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            parent_hash TEXT NOT NULL,
            ordinal INTEGER NOT NULL CHECK (ordinal >= 0),
            PRIMARY KEY (namespace_id, event_hash, entry_id, ordinal),
            UNIQUE (namespace_id, event_hash, entry_id, parent_hash),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, event_hash, entry_id)
                REFERENCES event_nodes(namespace_id, event_hash, entry_id)
                ON DELETE CASCADE,
            FOREIGN KEY (namespace_id, parent_hash, entry_id)
                REFERENCES event_nodes(namespace_id, event_hash, entry_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS operation_members (
            namespace_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            event_hash TEXT NOT NULL,
            complete_head_set_digest TEXT NOT NULL,
            ordinal INTEGER NOT NULL CHECK (ordinal >= 0),
            PRIMARY KEY (namespace_id, operation_id, entry_id),
            UNIQUE (namespace_id, operation_id, ordinal),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id)
                ON DELETE CASCADE,
            FOREIGN KEY (namespace_id, event_hash, entry_id, operation_id)
                REFERENCES event_nodes(namespace_id, event_hash, entry_id, operation_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS entry_head_candidates (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            event_hash TEXT NOT NULL,
            head_kind INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, entry_id, event_hash),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, event_hash, entry_id)
                REFERENCES event_nodes(namespace_id, event_hash, entry_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS entry_projection (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            selected_event_hash TEXT,
            complete_head_set_digest TEXT NOT NULL,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            created_at_ms INTEGER,
            created_at_provenance INTEGER NOT NULL
                CHECK (created_at_provenance BETWEEN 0 AND 3),
            updated_at_ms INTEGER NOT NULL,
            is_starred INTEGER NOT NULL CHECK (is_starred IN (0, 1)),
            lifecycle_state INTEGER NOT NULL,
            conflict_state INTEGER NOT NULL,
            projection_generation INTEGER NOT NULL CHECK (projection_generation >= 0),
            PRIMARY KEY (namespace_id, entry_id),
            UNIQUE (namespace_id, entry_id, complete_head_set_digest),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, selected_event_hash, entry_id)
                REFERENCES event_nodes(namespace_id, event_hash, entry_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS conflicts (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            conflict_digest TEXT NOT NULL,
            canonical_conflict BLOB NOT NULL,
            detected_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, entry_id, conflict_digest),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS sync_outbox (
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
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS export_outbox (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            complete_head_set_digest TEXT NOT NULL,
            export_target_digest TEXT NOT NULL,
            state INTEGER NOT NULL,
            attempt_count INTEGER NOT NULL CHECK (attempt_count >= 0),
            next_attempt_at_ms INTEGER,
            created_at_ms INTEGER NOT NULL,
            PRIMARY KEY (
                namespace_id,
                entry_id,
                complete_head_set_digest,
                export_target_digest
            ),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS cloud_record_map (
            namespace_id TEXT NOT NULL,
            logical_digest TEXT NOT NULL,
            record_type TEXT NOT NULL,
            record_name TEXT NOT NULL,
            engine_generation INTEGER NOT NULL CHECK (engine_generation > 0),
            change_tag TEXT,
            remote_state INTEGER NOT NULL,
            acknowledged_at_ms INTEGER,
            PRIMARY KEY (namespace_id, logical_digest, record_type),
            UNIQUE (
                namespace_id, logical_digest, record_type,
                record_name, engine_generation
            ),
            UNIQUE (namespace_id, record_name),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS remote_required_components (
            namespace_id TEXT NOT NULL,
            owner_kind INTEGER NOT NULL,
            owner_digest TEXT NOT NULL,
            component_digest TEXT NOT NULL,
            record_type TEXT NOT NULL,
            record_name TEXT NOT NULL,
            engine_generation INTEGER NOT NULL CHECK (engine_generation > 0),
            operation_id TEXT NOT NULL,
            event_hash TEXT,
            event_binding_key TEXT NOT NULL,
            CHECK (
                (owner_kind = 0
                 AND event_hash IS NULL
                 AND event_binding_key = '0000000000000000000000000000000000000000000000000000000000000000')
                OR
                (owner_kind = 1
                 AND event_hash IS NOT NULL
                 AND event_binding_key = event_hash
                 AND owner_digest = event_hash)
            ),
            PRIMARY KEY (
                namespace_id, owner_kind, owner_digest,
                component_digest, record_type
            ),
            UNIQUE (
                namespace_id, owner_kind, owner_digest,
                component_digest, record_type, record_name,
                engine_generation, operation_id, event_binding_key
            ),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, event_hash, operation_id)
                REFERENCES event_nodes(namespace_id, event_hash, operation_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (
                namespace_id, component_digest, record_type,
                record_name, engine_generation
            ) REFERENCES cloud_record_map(
                namespace_id, logical_digest, record_type,
                record_name, engine_generation
            )
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS remote_component_ack (
            namespace_id TEXT NOT NULL,
            owner_kind INTEGER NOT NULL,
            owner_digest TEXT NOT NULL,
            logical_digest TEXT NOT NULL,
            record_type TEXT NOT NULL,
            record_name TEXT NOT NULL,
            engine_generation INTEGER NOT NULL CHECK (engine_generation > 0),
            operation_id TEXT NOT NULL,
            event_hash TEXT,
            event_binding_key TEXT NOT NULL,
            server_change_tag TEXT,
            acknowledged_at_ms INTEGER NOT NULL,
            CHECK (
                (owner_kind = 0
                 AND event_hash IS NULL
                 AND event_binding_key = '0000000000000000000000000000000000000000000000000000000000000000')
                OR
                (owner_kind = 1
                 AND event_hash IS NOT NULL
                 AND event_binding_key = event_hash
                 AND owner_digest = event_hash)
            ),
            PRIMARY KEY (
                namespace_id, owner_kind, owner_digest,
                logical_digest, record_type
            ),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, event_hash, operation_id)
                REFERENCES event_nodes(namespace_id, event_hash, operation_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (
                namespace_id, logical_digest, record_type,
                record_name, engine_generation
            ) REFERENCES cloud_record_map(
                namespace_id, logical_digest, record_type,
                record_name, engine_generation
            ) ON DELETE RESTRICT,
            FOREIGN KEY (
                namespace_id, owner_kind, owner_digest,
                logical_digest, record_type, record_name,
                engine_generation, operation_id, event_binding_key
            ) REFERENCES remote_required_components(
                namespace_id, owner_kind, owner_digest,
                component_digest, record_type, record_name,
                engine_generation, operation_id, event_binding_key
            ) ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS cloud_inbox (
            namespace_id TEXT NOT NULL,
            record_name TEXT NOT NULL,
            record_type TEXT NOT NULL,
            encoded_transport BLOB NOT NULL,
            receive_generation INTEGER NOT NULL CHECK (receive_generation > 0),
            validation_state INTEGER NOT NULL,
            received_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, record_name),
            UNIQUE (namespace_id, record_name, receive_generation),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS sync_engine_state (
            namespace_id TEXT NOT NULL,
            account_scope_digest TEXT NOT NULL,
            zone_name TEXT NOT NULL,
            state_serialization BLOB NOT NULL,
            engine_generation INTEGER NOT NULL CHECK (engine_generation > 0),
            updated_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, account_scope_digest, zone_name),
            FOREIGN KEY (namespace_id, account_scope_digest)
                REFERENCES journal_scope(namespace_id, account_scope_digest)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
    ]

    private static let versionTwoDDL: [String] = [
        """
        ALTER TABLE operations ADD COLUMN operation_kind INTEGER NOT NULL
            DEFAULT 0 CHECK (operation_kind IN (0, 1))
        """,
        """
        CREATE TABLE IF NOT EXISTS device_media_bindings (
            namespace_id TEXT NOT NULL,
            portable_media_id TEXT NOT NULL,
            binding_kind INTEGER NOT NULL,
            protected_local_payload BLOB NOT NULL,
            binding_state INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, portable_media_id, binding_kind),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS purge_fences (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            purge_id TEXT NOT NULL,
            canonical_fence BLOB NOT NULL,
            fence_digest TEXT NOT NULL,
            remote_state INTEGER NOT NULL,
            created_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, entry_id),
            UNIQUE (namespace_id, purge_id),
            UNIQUE (namespace_id, entry_id, purge_id),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS protected_draft_generations (
            namespace_id TEXT NOT NULL,
            draft_id TEXT NOT NULL,
            generation INTEGER NOT NULL CHECK (generation >= 0),
            entry_id TEXT,
            base_head_set_digest TEXT,
            payload_state INTEGER NOT NULL,
            canonical_payload BLOB,
            purge_id TEXT,
            created_at_ms INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, draft_id, generation),
            UNIQUE (namespace_id, draft_id, generation, entry_id),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT,
            CHECK (
                (payload_state = 0
                 AND canonical_payload IS NOT NULL
                 AND purge_id IS NULL)
                OR
                (payload_state = 1
                 AND canonical_payload IS NULL
                 AND entry_id IS NOT NULL
                 AND purge_id IS NOT NULL)
                OR
                (payload_state = 2
                 AND canonical_payload IS NULL
                 AND entry_id IS NOT NULL
                 AND purge_id IS NULL)
            )
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS protected_draft_state (
            namespace_id TEXT NOT NULL,
            draft_id TEXT NOT NULL,
            current_generation INTEGER,
            discard_floor INTEGER NOT NULL CHECK (discard_floor >= 0),
            lifecycle_state INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, draft_id),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, draft_id, current_generation)
                REFERENCES protected_draft_generations(
                    namespace_id,
                    draft_id,
                    generation
                )
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS draft_promotions (
            namespace_id TEXT NOT NULL,
            draft_id TEXT NOT NULL,
            generation INTEGER NOT NULL,
            entry_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            event_hash TEXT NOT NULL,
            canonical_receipt BLOB NOT NULL,
            promoted_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, draft_id, generation),
            UNIQUE (namespace_id, operation_id),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, draft_id, generation, entry_id)
                REFERENCES protected_draft_generations(
                    namespace_id,
                    draft_id,
                    generation,
                    entry_id
                )
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, event_hash, entry_id, operation_id)
                REFERENCES event_nodes(
                    namespace_id,
                    event_hash,
                    entry_id,
                    operation_id
                )
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS migration_ledger (
            namespace_id TEXT NOT NULL,
            migration_epoch TEXT NOT NULL,
            legacy_root_fingerprint TEXT NOT NULL,
            phase INTEGER NOT NULL,
            cursor BLOB,
            source_snapshot_digest TEXT,
            imported_event_count INTEGER NOT NULL CHECK (imported_event_count >= 0),
            imported_entry_count INTEGER NOT NULL CHECK (imported_entry_count >= 0),
            last_error_class INTEGER,
            completed_at_ms INTEGER,
            PRIMARY KEY (namespace_id, migration_epoch),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS legacy_import_artifacts (
            namespace_id TEXT NOT NULL,
            migration_epoch TEXT NOT NULL,
            source_kind INTEGER NOT NULL,
            source_digest TEXT NOT NULL,
            managed_event_hash TEXT,
            import_state INTEGER NOT NULL,
            observed_at_ms INTEGER NOT NULL,
            PRIMARY KEY (
                namespace_id,
                migration_epoch,
                source_kind,
                source_digest
            ),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, managed_event_hash)
                REFERENCES event_nodes(namespace_id, event_hash)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS managed_entry_fts USING fts5(
            namespace_id UNINDEXED,
            entry_id UNINDEXED,
            projection_generation UNINDEXED,
            title,
            body,
            tokenize = 'unicode61'
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS search_index_state (
            namespace_id TEXT PRIMARY KEY NOT NULL,
            source_projection_generation INTEGER NOT NULL
                CHECK (source_projection_generation >= 0),
            indexed_projection_generation INTEGER NOT NULL
                CHECK (indexed_projection_generation >= 0),
            rebuild_generation INTEGER NOT NULL
                CHECK (rebuild_generation >= 0),
            state INTEGER NOT NULL,
            cursor_entry_id TEXT,
            updated_at_ms INTEGER NOT NULL,
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT,
            CHECK (indexed_projection_generation <= source_projection_generation)
        ) WITHOUT ROWID
        """,
    ]

    private static let versionThreeDDL: [String] = [
        """
        ALTER TABLE entry_projection ADD COLUMN journal_day TEXT
        """,
    ]

    private static let versionFourDDL: [(String, String)] = [
        ("supplemental_device_binding_count", """
        ALTER TABLE migration_ledger
        ADD COLUMN supplemental_device_binding_count INTEGER NOT NULL DEFAULT 0
        CHECK (supplemental_device_binding_count >= 0)
        """),
        ("supplemental_device_binding_digest", """
        ALTER TABLE migration_ledger
        ADD COLUMN supplemental_device_binding_digest TEXT NOT NULL
        DEFAULT '3dc1be7c69ddd14d63740b698dcccb365a3f72eb491edff0ea2d584d49e94b59'
        """),
        ("supplemental_draft_generation_count", """
        ALTER TABLE migration_ledger
        ADD COLUMN supplemental_draft_generation_count INTEGER NOT NULL DEFAULT 0
        CHECK (supplemental_draft_generation_count >= 0)
        """),
        ("supplemental_draft_generation_digest", """
        ALTER TABLE migration_ledger
        ADD COLUMN supplemental_draft_generation_digest TEXT NOT NULL
        DEFAULT '479db0a4d8e7b670b8b01b148983073e30628df489488f9a5c1cead630fd2197'
        """),
    ]

    private static let versionFiveDDL: [String] = [
        """
        CREATE TABLE IF NOT EXISTS redaction_manifests (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            original_event_hash TEXT NOT NULL,
            purge_id TEXT NOT NULL,
            canonical_manifest BLOB NOT NULL,
            manifest_digest TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, original_event_hash),
            UNIQUE (namespace_id, entry_id, original_event_hash, purge_id),
            FOREIGN KEY (namespace_id, original_event_hash, entry_id)
                REFERENCES event_nodes(namespace_id, event_hash, entry_id)
                ON DELETE RESTRICT,
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS purge_reachability (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            purge_id TEXT NOT NULL,
            copy_kind INTEGER NOT NULL,
            copy_digest TEXT NOT NULL,
            disposition INTEGER NOT NULL,
            observed_at_ms INTEGER NOT NULL,
            PRIMARY KEY (namespace_id, entry_id, purge_id, copy_kind, copy_digest),
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
    ]

    private static let versionSixDDL: [String] = [
        """
        CREATE TABLE IF NOT EXISTS export_ledger (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            complete_head_set_digest TEXT NOT NULL,
            export_target_digest TEXT NOT NULL,
            export_digest TEXT NOT NULL,
            export_state INTEGER NOT NULL,
            last_exported_at_ms INTEGER,
            PRIMARY KEY (namespace_id, entry_id, export_target_digest),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
    ]

    private static let versionSevenColumns: [(String, String)] = [
        ("lease_account_scope_digest", """
        ALTER TABLE sync_outbox ADD COLUMN lease_account_scope_digest TEXT
        """),
        ("lease_engine_generation", """
        ALTER TABLE sync_outbox ADD COLUMN lease_engine_generation INTEGER
        CHECK (lease_engine_generation IS NULL OR lease_engine_generation > 0)
        """),
        ("lease_token", """
        ALTER TABLE sync_outbox ADD COLUMN lease_token TEXT
        """),
        ("lease_expires_at_ms", """
        ALTER TABLE sync_outbox ADD COLUMN lease_expires_at_ms INTEGER
        CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0)
        """),
    ]

    private static let versionSevenDDL: [String] = [
        """
        CREATE INDEX IF NOT EXISTS sync_outbox_due_delivery
        ON sync_outbox (
            namespace_id, state, next_attempt_at_ms,
            lease_expires_at_ms, created_at_ms, change_id
        )
        """,
    ]

    private static let versionEightDDL: [String] = [
        """
        CREATE TABLE IF NOT EXISTS remote_component_delivery (
            namespace_id TEXT NOT NULL,
            owner_kind INTEGER NOT NULL,
            owner_digest TEXT NOT NULL,
            component_digest TEXT NOT NULL,
            record_type TEXT NOT NULL,
            cost_state INTEGER NOT NULL CHECK (cost_state IN (0, 1)),
            delivery_class INTEGER NOT NULL CHECK (delivery_class IN (0, 1)),
            encoded_byte_count INTEGER NOT NULL CHECK (encoded_byte_count > 0),
            media_byte_count INTEGER NOT NULL CHECK (media_byte_count >= 0),
            enqueue_order INTEGER NOT NULL CHECK (enqueue_order > 0),
            state INTEGER NOT NULL CHECK (state BETWEEN 0 AND 3),
            claim_count INTEGER NOT NULL CHECK (claim_count >= 0),
            retry_count INTEGER NOT NULL CHECK (retry_count >= 0),
            attempt_history_state INTEGER NOT NULL
                CHECK (attempt_history_state IN (0, 1)),
            known_claim_count INTEGER NOT NULL CHECK (known_claim_count >= 0),
            known_retry_count INTEGER NOT NULL CHECK (known_retry_count >= 0),
            attempt_count INTEGER NOT NULL CHECK (attempt_count >= 0),
            next_attempt_at_ms INTEGER,
            last_error_class INTEGER,
            lease_account_scope_digest TEXT,
            lease_engine_generation INTEGER,
            lease_token TEXT,
            lease_expires_at_ms INTEGER,
            created_at_ms INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            CHECK (
                (delivery_class = 0 AND media_byte_count = 0)
                OR (delivery_class = 1 AND media_byte_count > 0)
            ),
            CHECK (encoded_byte_count >= media_byte_count),
            CHECK (known_claim_count <= claim_count),
            CHECK (known_retry_count <= retry_count),
            CHECK (
                attempt_history_state = 0
                OR (
                    known_claim_count = claim_count
                    AND known_retry_count = retry_count
                )
            ),
            CHECK (
                (lease_account_scope_digest IS NULL
                 AND lease_engine_generation IS NULL
                 AND lease_token IS NULL
                 AND lease_expires_at_ms IS NULL)
                OR
                (lease_account_scope_digest IS NOT NULL
                 AND lease_engine_generation IS NOT NULL
                 AND lease_engine_generation > 0
                 AND lease_token IS NOT NULL
                 AND lease_expires_at_ms IS NOT NULL
                 AND lease_expires_at_ms >= 0)
            ),
            PRIMARY KEY (
                namespace_id, owner_kind, owner_digest,
                component_digest, record_type
            ),
            UNIQUE (namespace_id, enqueue_order),
            FOREIGN KEY (
                namespace_id, owner_kind, owner_digest,
                component_digest, record_type
            ) REFERENCES remote_required_components(
                namespace_id, owner_kind, owner_digest,
                component_digest, record_type
            ) ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS remote_delivery_scheduler (
            namespace_id TEXT PRIMARY KEY NOT NULL,
            consecutive_text_records INTEGER NOT NULL
                CHECK (consecutive_text_records >= 0),
            updated_at_ms INTEGER NOT NULL,
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        INSERT OR IGNORE INTO remote_delivery_scheduler (
            namespace_id, consecutive_text_records, updated_at_ms
        )
        SELECT namespace_id, 0, updated_at_ms FROM journal_scope
        """,
        """
        INSERT OR IGNORE INTO remote_component_delivery (
            namespace_id, owner_kind, owner_digest,
            component_digest, record_type,
            cost_state, delivery_class, encoded_byte_count, media_byte_count,
            enqueue_order, state, claim_count, retry_count,
            attempt_history_state, known_claim_count, known_retry_count,
            attempt_count, next_attempt_at_ms, last_error_class,
            lease_account_scope_digest, lease_engine_generation,
            lease_token, lease_expires_at_ms, created_at_ms, updated_at_ms
        )
        SELECT r.namespace_id, r.owner_kind, r.owner_digest,
               r.component_digest, r.record_type,
               0, 0, 1, 0,
               ROW_NUMBER() OVER (
                   PARTITION BY r.namespace_id
                   ORDER BY s.created_at_ms, s.change_id,
                            r.component_digest, r.record_type,
                            r.owner_kind, r.owner_digest
               ),
               CASE
                   WHEN a.logical_digest IS NOT NULL THEN 2
                   WHEN s.state = 3 THEN 3
                   WHEN s.state = 1 THEN 1
                   ELSE 0
               END,
               s.attempt_count,
               MAX(
                   CASE WHEN s.attempt_count > 0 THEN s.attempt_count - 1 ELSE 0 END,
                   CASE WHEN s.last_error_class IS NOT NULL THEN 1 ELSE 0 END
               ),
               0, 0, 0,
               s.attempt_count,
               CASE
                   WHEN a.logical_digest IS NOT NULL OR s.state = 3 THEN NULL
                   ELSE s.next_attempt_at_ms
               END,
               CASE
                   WHEN a.logical_digest IS NOT NULL THEN NULL
                   ELSE s.last_error_class
               END,
               CASE WHEN a.logical_digest IS NOT NULL THEN NULL
                    ELSE s.lease_account_scope_digest END,
               CASE WHEN a.logical_digest IS NOT NULL THEN NULL
                    ELSE s.lease_engine_generation END,
               CASE WHEN a.logical_digest IS NOT NULL THEN NULL
                    ELSE s.lease_token END,
               CASE WHEN a.logical_digest IS NOT NULL THEN NULL
                    ELSE s.lease_expires_at_ms END,
               s.created_at_ms, s.updated_at_ms
        FROM remote_required_components r
        JOIN sync_outbox s
          ON s.namespace_id = r.namespace_id
         AND s.operation_id = r.operation_id
        LEFT JOIN remote_component_ack a
          ON a.namespace_id = r.namespace_id
         AND a.owner_kind = r.owner_kind
         AND a.owner_digest = r.owner_digest
         AND a.logical_digest = r.component_digest
         AND a.record_type = r.record_type
        """,
        """
        UPDATE cloud_record_map AS m
        SET change_tag = (
                SELECT a.server_change_tag
                FROM remote_component_ack a
                WHERE a.namespace_id = m.namespace_id
                  AND a.logical_digest = m.logical_digest
                  AND a.record_type = m.record_type
            ),
            remote_state = 1,
            acknowledged_at_ms = (
                SELECT a.acknowledged_at_ms
                FROM remote_component_ack a
                WHERE a.namespace_id = m.namespace_id
                  AND a.logical_digest = m.logical_digest
                  AND a.record_type = m.record_type
            )
        WHERE EXISTS (
            SELECT 1 FROM remote_component_ack a
            WHERE a.namespace_id = m.namespace_id
              AND a.logical_digest = m.logical_digest
              AND a.record_type = m.record_type
        )
        """,
        """
        UPDATE sync_outbox AS s
        SET state = CASE
                WHEN EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 3
                ) THEN 3
                WHEN NOT EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state != 2
                ) THEN 2
                WHEN EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 1
                ) THEN 1
                ELSE 0
            END,
            attempt_count = (
                SELECT COALESCE(MAX(d.attempt_count), 0)
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                WHERE r.namespace_id = s.namespace_id
                  AND r.operation_id = s.operation_id
            ),
            next_attempt_at_ms = CASE
                WHEN EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 3
                ) THEN NULL
                WHEN EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 1
                ) THEN NULL
                ELSE NULLIF((
                    SELECT MIN(COALESCE(d.next_attempt_at_ms, 0))
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 0
                ), 0)
            END,
            last_error_class = CASE
                WHEN EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 3
                ) THEN (
                    SELECT MAX(d.last_error_class)
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 3
                )
                WHEN EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 1
                ) THEN NULL
                ELSE (
                    SELECT MAX(d.last_error_class)
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state = 0
                )
            END,
            lease_account_scope_digest = CASE
                WHEN NOT EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state != 2
                ) THEN NULL ELSE lease_account_scope_digest END,
            lease_engine_generation = CASE
                WHEN NOT EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state != 2
                ) THEN NULL ELSE lease_engine_generation END,
            lease_token = CASE
                WHEN NOT EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state != 2
                ) THEN NULL ELSE lease_token END,
            lease_expires_at_ms = CASE
                WHEN NOT EXISTS (
                    SELECT 1
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = s.namespace_id
                      AND r.operation_id = s.operation_id
                      AND d.state != 2
                ) THEN NULL ELSE lease_expires_at_ms END
        WHERE EXISTS (
            SELECT 1 FROM remote_required_components r
            WHERE r.namespace_id = s.namespace_id
              AND r.operation_id = s.operation_id
        )
        """,
        """
        CREATE INDEX IF NOT EXISTS remote_component_delivery_due
        ON remote_component_delivery (
            namespace_id, state, next_attempt_at_ms,
            lease_expires_at_ms, delivery_class, enqueue_order
        )
        """,
    ]

    private static let versionNineRemoteDeliveryColumns: [(String, String)] = [
        (
            "attempt_history_state",
            """
            ALTER TABLE remote_component_delivery
            ADD COLUMN attempt_history_state INTEGER NOT NULL DEFAULT 0
                CHECK (attempt_history_state IN (0, 1))
            """
        ),
        (
            "known_claim_count",
            """
            ALTER TABLE remote_component_delivery
            ADD COLUMN known_claim_count INTEGER NOT NULL DEFAULT 0
                CHECK (known_claim_count >= 0)
            """
        ),
        (
            "known_retry_count",
            """
            ALTER TABLE remote_component_delivery
            ADD COLUMN known_retry_count INTEGER NOT NULL DEFAULT 0
                CHECK (known_retry_count >= 0)
            """
        ),
    ]

    private static let versionNineDDL: [String] = [
        """
        CREATE TABLE IF NOT EXISTS readable_text_inbound_component (
            namespace_id TEXT NOT NULL,
            component_kind TEXT NOT NULL CHECK (
                component_kind IN (
                    'operationRoot', 'operationPage',
                    'eventEnvelope', 'eventChunk'
                )
            ),
            component_digest TEXT NOT NULL CHECK (
                length(component_digest) = 64
            ),
            opaque_record_name TEXT NOT NULL CHECK (
                length(opaque_record_name) > 0
            ),
            canonical_payload BLOB NOT NULL CHECK (
                length(canonical_payload) > 0
            ),
            receive_generation INTEGER NOT NULL CHECK (
                receive_generation > 0
            ),
            received_at_ms INTEGER NOT NULL CHECK (received_at_ms >= 0),
            disposition INTEGER NOT NULL CHECK (disposition IN (0, 1)),
            PRIMARY KEY (namespace_id, component_kind, component_digest),
            UNIQUE (namespace_id, opaque_record_name),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS readable_text_inbound_materialization (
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
        """
        CREATE INDEX IF NOT EXISTS readable_text_inbound_pending
        ON readable_text_inbound_component (
            namespace_id, disposition, component_kind,
            receive_generation, received_at_ms
        )
        """,
    ]

    private static let versionTenDDL: [String] = [
        """
        ALTER TABLE purge_reachability
        ADD COLUMN component_kind TEXT CHECK (
            component_kind IS NULL OR component_kind IN (
                'operationRoot', 'operationPage',
                'eventEnvelope', 'eventChunk'
            )
        )
        """,
        """
        ALTER TABLE readable_text_inbound_materialization
        RENAME TO readable_text_inbound_materialization_v9
        """,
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
            canonical_publication_receipt BLOB NOT NULL CHECK (
                length(canonical_publication_receipt) > 0
            ),
            receipt_state INTEGER NOT NULL DEFAULT 0 CHECK (
                receipt_state IN (0, 1)
            ),
            purge_id TEXT,
            redacted_at_ms INTEGER,
            PRIMARY KEY (namespace_id, operation_id),
            UNIQUE (namespace_id, root_component_digest),
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES operations(namespace_id, operation_id)
                ON DELETE RESTRICT,
            CHECK (
                (receipt_state = 0 AND purge_id IS NULL
                    AND redacted_at_ms IS NULL)
                OR
                (receipt_state = 1 AND purge_id IS NOT NULL
                    AND redacted_at_ms IS NOT NULL
                    AND redacted_at_ms >= 0)
            )
        ) WITHOUT ROWID
        """,
        """
        DROP TABLE readable_text_inbound_materialization_v9
        """,
        """
        CREATE TABLE readable_text_inbound_publication_entry_evidence (
            namespace_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            initial_head_set_digest TEXT NOT NULL CHECK (
                length(initial_head_set_digest) = 64
            ),
            projection_digest TEXT NOT NULL CHECK (
                length(projection_digest) = 64
            ),
            conflict_digest TEXT CHECK (
                conflict_digest IS NULL OR length(conflict_digest) = 64
            ),
            PRIMARY KEY (namespace_id, operation_id, entry_id),
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES readable_text_inbound_materialization(
                    namespace_id, operation_id
                ) ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE readable_text_inbound_publication_event_evidence (
            namespace_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            event_operation_id TEXT NOT NULL,
            event_hash TEXT NOT NULL CHECK (length(event_hash) = 64),
            canonical_event_digest TEXT NOT NULL CHECK (
                length(canonical_event_digest) = 64
            ),
            parent_vector_digest TEXT NOT NULL CHECK (
                length(parent_vector_digest) = 64
            ),
            is_head INTEGER NOT NULL CHECK (is_head IN (0, 1)),
            PRIMARY KEY (
                namespace_id, operation_id, entry_id, event_hash
            ),
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES readable_text_inbound_materialization(
                    namespace_id, operation_id
                ) ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE readable_text_inbound_component_identity (
            namespace_id TEXT NOT NULL,
            component_kind TEXT NOT NULL CHECK (
                component_kind IN (
                    'operationRoot', 'operationPage',
                    'eventEnvelope', 'eventChunk'
                )
            ),
            component_digest TEXT NOT NULL CHECK (
                length(component_digest) = 64
            ),
            opaque_record_name_digest TEXT NOT NULL CHECK (
                length(opaque_record_name_digest) = 64
            ),
            operation_id TEXT NOT NULL,
            transport_entry_set_digest TEXT NOT NULL CHECK (
                length(transport_entry_set_digest) = 64
            ),
            first_receive_generation INTEGER NOT NULL CHECK (
                first_receive_generation > 0
            ),
            first_received_at_ms INTEGER NOT NULL CHECK (
                first_received_at_ms >= 0
            ),
            PRIMARY KEY (namespace_id, component_kind, component_digest),
            UNIQUE (namespace_id, opaque_record_name_digest),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE readable_text_inbound_transport_entry_membership (
            namespace_id TEXT NOT NULL,
            transport_entry_set_digest TEXT NOT NULL CHECK (
                length(transport_entry_set_digest) = 64
            ),
            entry_id TEXT NOT NULL,
            PRIMARY KEY (
                namespace_id, transport_entry_set_digest, entry_id
            ),
            FOREIGN KEY (namespace_id)
                REFERENCES journal_scope(namespace_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE readable_text_inbound_quarantine (
            namespace_id TEXT NOT NULL,
            component_kind TEXT NOT NULL CHECK (
                component_kind IN (
                    'operationRoot', 'operationPage',
                    'eventEnvelope', 'eventChunk'
                )
            ),
            component_digest TEXT NOT NULL CHECK (
                length(component_digest) = 64
            ),
            opaque_record_name_digest TEXT NOT NULL CHECK (
                length(opaque_record_name_digest) = 64
            ),
            operation_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            event_hash TEXT CHECK (
                event_hash IS NULL OR length(event_hash) = 64
            ),
            transport_entry_set_digest TEXT NOT NULL CHECK (
                length(transport_entry_set_digest) = 64
            ),
            purge_id TEXT NOT NULL,
            canonical_evidence BLOB NOT NULL CHECK (
                length(canonical_evidence) > 0
            ),
            receive_generation INTEGER NOT NULL CHECK (
                receive_generation > 0
            ),
            quarantined_at_ms INTEGER NOT NULL CHECK (
                quarantined_at_ms >= 0
            ),
            PRIMARY KEY (
                namespace_id, component_kind, component_digest,
                entry_id, purge_id, receive_generation
            ),
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        CREATE TABLE readable_text_inbound_redaction_receipt (
            namespace_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            event_hash TEXT NOT NULL CHECK (length(event_hash) = 64),
            purge_id TEXT NOT NULL,
            canonical_redaction_receipt BLOB NOT NULL CHECK (
                length(canonical_redaction_receipt) > 0
            ),
            redacted_at_ms INTEGER NOT NULL CHECK (redacted_at_ms >= 0),
            PRIMARY KEY (
                namespace_id, operation_id, entry_id, event_hash, purge_id
            ),
            FOREIGN KEY (namespace_id, operation_id)
                REFERENCES readable_text_inbound_materialization(
                    namespace_id, operation_id
                ) ON DELETE RESTRICT,
            FOREIGN KEY (
                namespace_id, entry_id, event_hash, purge_id
            ) REFERENCES redaction_manifests(
                namespace_id, entry_id, original_event_hash, purge_id
            ) ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
    ]
}

public struct JournalManagedStoreScope: Equatable, Sendable {
    public let namespaceID: String
    public let localStoreID: String
    public let migrationEpoch: String
    public let createdAtMilliseconds: Int64
    public let accountScopeDigest: String?

    public init(
        namespaceID: String,
        localStoreID: String,
        migrationEpoch: String,
        createdAtMilliseconds: Int64,
        accountScopeDigest: String? = nil
    ) {
        self.namespaceID = namespaceID
        self.localStoreID = localStoreID
        self.migrationEpoch = migrationEpoch
        self.createdAtMilliseconds = createdAtMilliseconds
        self.accountScopeDigest = accountScopeDigest
    }
}

public enum JournalManagedSchemaMigrationPoint: String, CaseIterable, Equatable, Sendable {
    case afterTables
    case afterScope
    case afterForeignKeyCheckBeforeVersion
}

public enum JournalManagedIntegrityIssue: Equatable, Sendable {
    case quickCheck
    case foreignKeyViolation
    case journalScopeCardinality
    case operationCompleteness
    case operationOutboxCompleteness
    case projectionReference
    case operationKindEvidence
    case legacyImportEvidence
    case legacyAnchorVisibility
    case purgeRedactionEvidence
    case draftPromotionEvidence
    case purgeDominatedDraftPromotion
}

public enum JournalManagedSQLiteDiagnostic: Equatable, Sendable {
    case openConnection
    case configureConnection
    case inspectSchema
    case migrateSchema
    case prepareStatement
    case bindValue
    case executeStatement
    case beginTransaction
    case commitTransaction
    case rollbackTransaction
    case foreignKeyCheck
    case integrityCheck
}

public enum JournalManagedTransactionPoint: String, CaseIterable, Equatable, Sendable {
    case afterOperation
    case afterEventNodes
    case afterOperationMembers
    case afterHeadCandidates
    case afterProjections
    case afterSyncOutbox
    case afterExportOutbox
    case beforeCommit
}

public enum JournalManagedInboundTransactionPoint: String, CaseIterable, Equatable, Sendable {
    case afterInboxBeforeEngineState
    case beforeCommit
}

public enum JournalManagedSyncEngineStateTransactionPoint: String,
    CaseIterable, Equatable, Sendable {
    case beforeCommit
}

public enum JournalManagedRemoteDeliveryClaimTransactionPoint: String,
    CaseIterable, Equatable, Sendable {
    case beforeCommit
}

public enum JournalManagedRemoteDeliveryResultTransactionPoint: String,
    CaseIterable, Equatable, Sendable {
    case afterAcknowledgementBeforeOutboxTransition
    case beforeCommit
}

public enum JournalManagedLegacyImportTransactionPoint: String, CaseIterable, Equatable, Sendable {
    case afterEvents
    case afterDeviceBindings
    case afterDrafts
    case afterArtifactMappings
    case afterLedger
    case beforeCommit
}

public enum JournalManagedLegacyImportSearchPoint: String, Equatable, Sendable {
    case afterCanonicalCommitBeforeSearch
    case beforeSearchStateCommit
}

public enum JournalManagedSearchPoint: String, Equatable, Sendable {
    case afterCanonicalCommitBeforeSearch
    case beforeSearchStateCommit
}

public enum JournalManagedStoreError: Error, Equatable, Sendable {
    case databaseAlreadyExists
    case databaseMissing
    case invalidStoreIdentity
    case futureSchemaVersion(found: Int, supported: Int)
    case sqlite(code: Int32, diagnostic: JournalManagedSQLiteDiagnostic)
    case integrityFailure(JournalManagedIntegrityIssue)
    case invalidMutation
    case operationSemanticDigestMismatch
    case operationEvidenceMismatch
    case invalidRemoteOwnerBinding
    case remoteOwnerMissing
    case remoteRequirementMismatch
    case remoteClosureIncomplete
    case eventHashCollision
    case injectedMigrationFailure(JournalManagedSchemaMigrationPoint)
    case injectedTransactionFailure(JournalManagedTransactionPoint)
    case injectedInboundFailure(JournalManagedInboundTransactionPoint)
    case injectedSyncEngineStateFailure(
        JournalManagedSyncEngineStateTransactionPoint
    )
    case injectedRemoteDeliveryClaimFailure(
        JournalManagedRemoteDeliveryClaimTransactionPoint
    )
    case injectedRemoteDeliveryResultFailure(
        JournalManagedRemoteDeliveryResultTransactionPoint
    )
    case remoteDeliveryFenceMismatch
    case remoteDeliveryResultMismatch
    case injectedLegacyImportFailure(JournalManagedLegacyImportTransactionPoint)
    case closed
}

private let SQLITE_TRANSIENT_MANAGED_SCHEMA = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
