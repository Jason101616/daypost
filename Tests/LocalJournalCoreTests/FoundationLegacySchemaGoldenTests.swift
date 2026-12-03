import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationLegacySchemaGoldenTests: XCTestCase {
    func testFrozenVersionTwoBackfillsJournalDaysFromCanonicalEventsWithoutChangingEventBytes() async throws {
        let fixture = try LegacySchemaGoldenFixture(label: "v2-backfill")
        defer { fixture.remove() }
        let seed = try await fixture.seedCurrentStore()
        try fixture.downgradeToFrozenVersionTwo()

        let before = try fixture.inspect()
        XCTAssertEqual(before.userVersion, 2)
        XCTAssertFalse(before.projectionColumns.contains("journal_day"))
        XCTAssertEqual(before.canonicalEventHexByEntry, seed.canonicalEventHexByEntry)

        let store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let integrity = try await store.verifyIntegrity()
        await store.close()

        let after = try fixture.inspect()
        XCTAssertEqual(after.userVersion, JournalManagedStoreSchema.currentVersion)
        XCTAssertTrue(after.projectionColumns.contains("journal_day"))
        XCTAssertEqual(after.journalDayByEntry, seed.journalDayByEntry)
        XCTAssertEqual(after.canonicalEventHexByEntry, seed.canonicalEventHexByEntry)
        XCTAssertEqual(integrity.journalScopeCount, 1)
    }

    func testFrozenVersionTwoBackfillRollsBackColumnDataAndVersionAtMigrationFailure() async throws {
        let fixture = try LegacySchemaGoldenFixture(label: "v2-rollback")
        defer { fixture.remove() }
        let seed = try await fixture.seedCurrentStore()
        try fixture.downgradeToFrozenVersionTwo()

        do {
            _ = try await JournalManagedStore.open(
                at: fixture.databaseURL,
                migrationFailurePoint: .afterForeignKeyCheckBeforeVersion
            )
            XCTFail("Expected injected v2-to-v3 migration failure")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .injectedMigrationFailure(.afterForeignKeyCheckBeforeVersion)
            )
        }

        let rolledBack = try fixture.inspect()
        XCTAssertEqual(rolledBack.userVersion, 2)
        XCTAssertFalse(rolledBack.projectionColumns.contains("journal_day"))
        XCTAssertEqual(rolledBack.canonicalEventHexByEntry, seed.canonicalEventHexByEntry)
        XCTAssertEqual(rolledBack.projectionTitleByEntry, seed.projectionTitleByEntry)

        let retried = try await JournalManagedStore.open(at: fixture.databaseURL)
        await retried.close()
        let committed = try fixture.inspect()
        XCTAssertEqual(
            committed.userVersion,
            JournalManagedStoreSchema.currentVersion
        )
        XCTAssertEqual(committed.journalDayByEntry, seed.journalDayByEntry)
        XCTAssertEqual(committed.canonicalEventHexByEntry, seed.canonicalEventHexByEntry)
    }

    func testFrozenVersionOneOperationsMigrateToCanonicalNormalKindAndPreserveOutboxes() async throws {
        let fixture = try LegacySchemaGoldenFixture(label: "v1-operation-kind")
        defer { fixture.remove() }
        let seed = try await fixture.seedCurrentStore()
        try fixture.downgradeToFrozenVersionOne()

        let before = try fixture.inspect()
        XCTAssertEqual(before.userVersion, 1)
        XCTAssertFalse(before.operationColumns.contains("operation_kind"))
        XCTAssertEqual(before.operationCount, 1)
        XCTAssertEqual(before.syncOutboxCount, 1)
        XCTAssertEqual(before.exportOutboxCount, 2)

        let store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let integrity = try await store.verifyIntegrity()
        await store.close()

        let after = try fixture.inspect()
        XCTAssertEqual(after.userVersion, JournalManagedStoreSchema.currentVersion)
        XCTAssertEqual(after.operationKindByID, [seed.operationID: 0])
        XCTAssertEqual(after.syncOutboxCount, 1)
        XCTAssertEqual(after.exportOutboxCount, 2)
        XCTAssertEqual(after.canonicalEventHexByEntry, seed.canonicalEventHexByEntry)
        XCTAssertEqual(integrity.journalScopeCount, 1)

        let operationKind = try fixture.column(
            named: "operation_kind",
            in: "operations"
        )
        XCTAssertEqual(operationKind?.type.uppercased(), "INTEGER")
        XCTAssertEqual(operationKind?.isNotNull, true)
        XCTAssertEqual(operationKind?.defaultValue, "0")
        XCTAssertThrowsError(
            try fixture.execute(
                "UPDATE operations SET operation_kind = 2"
            )
        )
    }

    func testLoweredVersionMarkerOnCurrentSchemaFailsClosedWithoutRewritingRows() async throws {
        let fixture = try LegacySchemaGoldenFixture(label: "false-downgrade")
        defer { fixture.remove() }
        let seed = try await fixture.seedCurrentStore()
        try fixture.execute("PRAGMA user_version = 1")

        do {
            _ = try await JournalManagedStore.open(at: fixture.databaseURL)
            XCTFail("A lowered version marker on current schema must not be accepted")
        } catch let error as JournalManagedStoreError {
            guard case .sqlite(_, .migrateSchema) = error else {
                return XCTFail("Unexpected fail-closed error: \(error)")
            }
        }

        let after = try fixture.inspect()
        XCTAssertEqual(after.userVersion, 1)
        XCTAssertTrue(after.operationColumns.contains("operation_kind"))
        XCTAssertTrue(after.projectionColumns.contains("journal_day"))
        XCTAssertEqual(after.operationKindByID, [seed.operationID: 0])
        XCTAssertEqual(after.journalDayByEntry, seed.journalDayByEntry)
        XCTAssertEqual(after.canonicalEventHexByEntry, seed.canonicalEventHexByEntry)
        XCTAssertEqual(after.syncOutboxCount, 1)
        XCTAssertEqual(after.exportOutboxCount, 2)
    }
}

private struct LegacySchemaGoldenSeed {
    let operationID: String
    let journalDayByEntry: [String: String]
    let projectionTitleByEntry: [String: String]
    let canonicalEventHexByEntry: [String: String]
}

private struct LegacySchemaGoldenInspection {
    let userVersion: Int
    let operationColumns: Set<String>
    let projectionColumns: Set<String>
    let operationKindByID: [String: Int]
    let journalDayByEntry: [String: String]
    let projectionTitleByEntry: [String: String]
    let canonicalEventHexByEntry: [String: String]
    let operationCount: Int
    let syncOutboxCount: Int
    let exportOutboxCount: Int
}

private struct LegacySchemaGoldenColumn {
    let type: String
    let isNotNull: Bool
    let defaultValue: String?
}

private struct LegacySchemaGoldenFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let entryIDs: [EntryID]

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-legacy-schema-golden-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "4", count: 64),
            localStoreID: "golden-store-\(UUID().uuidString)",
            migrationEpoch: "golden-schema-epoch",
            createdAtMilliseconds: 1_700_000_000_000
        )
        entryIDs = [
            try EntryID("94000000-0000-4000-8000-000000000001"),
            try EntryID("94000000-0000-4000-8000-000000000002"),
        ]
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func seedCurrentStore() async throws -> LegacySchemaGoldenSeed {
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: scope
        )
        let operationID = UUID(
            uuidString: "95000000-0000-4000-8000-000000000001"
        )!
        let operationIDString = operationID.uuidString.lowercased()
        let semanticDigest = String(repeating: "5", count: 64)
        let writer = JournalManagedWriterEvidence.managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "6", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "7", count: 64),
                appBuild: 75,
                managedProtocolVersion: 1
            )
        )
        let days = ["2024-02-29", "2026-07-22"]
        let titles = ["Frozen A", "Frozen B"]
        let snapshots = try days.enumerated().map { index, day in
            try JournalManagedSnapshotV1(
                journalDay: day,
                title: titles[index],
                body: "Canonical body \(index)",
                isStarred: index == 1,
                isTrashed: false,
                createdAtMilliseconds: 1_700_000_000_000 + Int64(index),
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: 1_700_000_000_100 + Int64(index),
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        }
        let membership = entryIDs.sorted { $0.description < $1.description }
        let events = try snapshots.enumerated().map { index, snapshot in
            try JournalManagedEventV1.snapshot(
                journalNamespaceID: scope.namespaceID,
                entryID: entryIDs[index],
                operationID: operationID,
                semanticCommandDigest: semanticDigest,
                parentEventHashes: [],
                operationEntryIDs: membership,
                writerEvidence: writer,
                snapshot: snapshot
            )
        }
        let canonicalEvents = try events.map { try $0.canonicalJSONData() }
        let mutation = JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationIDString,
            semanticDigest: semanticDigest,
            canonicalManifest: canonicalEvents.reduce(into: Data()) {
                $0.append($1)
            },
            members: events.enumerated().map { index, event in
                JournalManagedStoreMutation.Member(
                    entryID: entryIDs[index].description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvents[index],
                    parentHashes: [],
                    completeHeadSetDigest: String(
                        repeating: index == 0 ? "8" : "9",
                        count: 64
                    ),
                    title: titles[index],
                    body: "Canonical body \(index)",
                    createdAtMilliseconds: 1_700_000_000_000 + Int64(index),
                    createdAtProvenance: .nativeManagedCreate,
                    updatedAtMilliseconds: 1_700_000_000_100 + Int64(index),
                    isStarred: index == 1,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "a", count: 64)
                )
            },
            syncChangeID: "golden-change",
            syncLogicalKind: 0,
            syncLogicalDigest: String(repeating: "b", count: 64),
            createdAtMilliseconds: 1_700_000_000_200
        )
        _ = try await store.apply(mutation)
        await store.close()

        let inspection = try inspect()
        return LegacySchemaGoldenSeed(
            operationID: operationIDString,
            journalDayByEntry: Dictionary(
                uniqueKeysWithValues: zip(
                    entryIDs.map(\.description),
                    days
                )
            ),
            projectionTitleByEntry: Dictionary(
                uniqueKeysWithValues: zip(
                    entryIDs.map(\.description),
                    titles
                )
            ),
            canonicalEventHexByEntry: inspection.canonicalEventHexByEntry
        )
    }

    func downgradeToFrozenVersionTwo() throws {
        try downgradeToFrozenVersion(2)
    }

    func downgradeToFrozenVersionOne() throws {
        try downgradeToFrozenVersion(1)
    }

    private func downgradeToFrozenVersion(_ version: Int) throws {
        var statements = [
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
            "DROP TABLE IF EXISTS redaction_manifests",
            "DROP TABLE IF EXISTS purge_reachability",
            "DROP INDEX IF EXISTS sync_outbox_due_delivery",
            "ALTER TABLE sync_outbox DROP COLUMN lease_expires_at_ms",
            "ALTER TABLE sync_outbox DROP COLUMN lease_token",
            "ALTER TABLE sync_outbox DROP COLUMN lease_engine_generation",
            "ALTER TABLE sync_outbox DROP COLUMN lease_account_scope_digest",
            "ALTER TABLE entry_projection DROP COLUMN journal_day",
        ]
        if version == 1 {
            statements.append(contentsOf: [
                "DROP TABLE IF EXISTS managed_entry_fts",
                "DROP TABLE IF EXISTS search_index_state",
                "DROP TABLE IF EXISTS draft_promotions",
                "DROP TABLE IF EXISTS protected_draft_state",
                "DROP TABLE IF EXISTS protected_draft_generations",
                "DROP TABLE IF EXISTS purge_fences",
                "DROP TABLE IF EXISTS device_media_bindings",
                "DROP TABLE IF EXISTS legacy_import_artifacts",
                "DROP TABLE IF EXISTS migration_ledger",
                "ALTER TABLE operations DROP COLUMN operation_kind",
            ])
        } else {
            statements.append(contentsOf: [
                "ALTER TABLE migration_ledger DROP COLUMN supplemental_draft_generation_digest",
                "ALTER TABLE migration_ledger DROP COLUMN supplemental_draft_generation_count",
                "ALTER TABLE migration_ledger DROP COLUMN supplemental_device_binding_digest",
                "ALTER TABLE migration_ledger DROP COLUMN supplemental_device_binding_count",
            ])
        }
        statements.append(contentsOf: [
            "PRAGMA user_version = \(version)",
            "COMMIT",
            "PRAGMA foreign_keys = ON",
        ])
        let database = try open(flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(database) }
        for statement in statements {
            guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
                throw sqliteError(database)
            }
        }
    }

    func inspect() throws -> LegacySchemaGoldenInspection {
        let database = try open(flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(database) }
        let operationColumns = try columnNames(in: "operations", database: database)
        let projectionColumns = try columnNames(
            in: "entry_projection",
            database: database
        )
        return LegacySchemaGoldenInspection(
            userVersion: try integer("PRAGMA user_version", database: database),
            operationColumns: operationColumns,
            projectionColumns: projectionColumns,
            operationKindByID: operationColumns.contains("operation_kind")
                ? try integerDictionary(
                    "SELECT operation_id, operation_kind FROM operations",
                    database: database
                )
                : [:],
            journalDayByEntry: projectionColumns.contains("journal_day")
                ? try textDictionary(
                    "SELECT entry_id, journal_day FROM entry_projection WHERE journal_day IS NOT NULL",
                    database: database
                )
                : [:],
            projectionTitleByEntry: try textDictionary(
                "SELECT entry_id, title FROM entry_projection",
                database: database
            ),
            canonicalEventHexByEntry: try textDictionary(
                "SELECT entry_id, hex(canonical_event) FROM event_nodes",
                database: database
            ),
            operationCount: try integer(
                "SELECT COUNT(*) FROM operations",
                database: database
            ),
            syncOutboxCount: try integer(
                "SELECT COUNT(*) FROM sync_outbox",
                database: database
            ),
            exportOutboxCount: try integer(
                "SELECT COUNT(*) FROM export_outbox",
                database: database
            )
        )
    }

    func column(named name: String, in table: String) throws -> LegacySchemaGoldenColumn? {
        let database = try open(flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(\(table))",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw sqliteError(database)
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let nameText = sqlite3_column_text(statement, 1),
                  String(cString: nameText) == name else { continue }
            let type = sqlite3_column_text(statement, 2).map(String.init(cString:)) ?? ""
            let defaultValue = sqlite3_column_text(statement, 4).map(String.init(cString:))
            return LegacySchemaGoldenColumn(
                type: type,
                isNotNull: sqlite3_column_int(statement, 3) != 0,
                defaultValue: defaultValue
            )
        }
        return nil
    }

    func execute(_ sql: String) throws {
        let database = try open(flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(database)
        }
    }

    private func open(flags: Int32) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            if let database { sqlite3_close(database) }
            throw NSError(domain: "FoundationLegacySchemaGoldenTests", code: 1)
        }
        return database
    }

    private func columnNames(
        in table: String,
        database: OpaquePointer
    ) throws -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(\(table))",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw sqliteError(database)
        }
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 1) else { continue }
            names.insert(String(cString: text))
        }
        return names
    }

    private func integer(
        _ sql: String,
        database: OpaquePointer
    ) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw sqliteError(database)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw sqliteError(database)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func textDictionary(
        _ sql: String,
        database: OpaquePointer
    ) throws -> [String: String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw sqliteError(database)
        }
        defer { sqlite3_finalize(statement) }
        var values: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let key = sqlite3_column_text(statement, 0),
                  let value = sqlite3_column_text(statement, 1) else {
                throw sqliteError(database)
            }
            values[String(cString: key)] = String(cString: value)
        }
        return values
    }

    private func integerDictionary(
        _ sql: String,
        database: OpaquePointer
    ) throws -> [String: Int] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw sqliteError(database)
        }
        defer { sqlite3_finalize(statement) }
        var values: [String: Int] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let key = sqlite3_column_text(statement, 0) else {
                throw sqliteError(database)
            }
            values[String(cString: key)] = Int(sqlite3_column_int64(statement, 1))
        }
        return values
    }

    private func sqliteError(_ database: OpaquePointer) -> NSError {
        NSError(
            domain: "FoundationLegacySchemaGoldenTests",
            code: Int(sqlite3_extended_errcode(database)),
            userInfo: [
                NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database)),
            ]
        )
    }
}
