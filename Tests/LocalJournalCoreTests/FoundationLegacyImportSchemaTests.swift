import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyImportSchemaTests: XCTestCase {
    private let phaseThreeTables: Set<String> = [
        "device_media_bindings",
        "purge_fences",
        "protected_draft_generations",
        "protected_draft_state",
        "draft_promotions",
        "migration_ledger",
        "legacy_import_artifacts",
        "managed_entry_fts",
        "search_index_state",
    ]

    func testFreshStoreIncludesCompletePhaseThreeImportAndDerivedSearchSchema() async throws {
        let fixture = try LegacyImportSchemaFixture(label: "fresh")
        defer { fixture.remove() }

        let store = try await JournalManagedStore.create(
            at: fixture.databaseURL,
            scope: fixture.scope
        )
        defer { Task { await store.close() } }

        let schemaVersion = try await store.schemaVersion()
        XCTAssertEqual(schemaVersion, JournalManagedStoreSchema.currentVersion)
        let tables = try await store.schemaTableNames()
        XCTAssertTrue(tables.isSuperset(of: phaseThreeTables))
    }

    func testCompleteVersionOneStoreMigratesAtomicallyWithoutReplacingScope() async throws {
        let fixture = try LegacyImportSchemaFixture(label: "v1")
        defer { fixture.remove() }

        let original = try await JournalManagedStore.create(
            at: fixture.databaseURL,
            scope: fixture.scope
        )
        await original.close()
        try downgradeFixtureToVersionOne(at: fixture.databaseURL)

        let reopened = try await JournalManagedStore.open(at: fixture.databaseURL)
        defer { Task { await reopened.close() } }

        let schemaVersion = try await reopened.schemaVersion()
        let tables = try await reopened.schemaTableNames()
        let integrity = try await reopened.verifyIntegrity()
        XCTAssertEqual(schemaVersion, JournalManagedStoreSchema.currentVersion)
        XCTAssertTrue(tables.isSuperset(of: phaseThreeTables))
        XCTAssertEqual(integrity.journalScopeCount, 1)
    }

    func testVersionOneMigrationFaultRollsBackBothTablesAndVersion() async throws {
        let fixture = try LegacyImportSchemaFixture(label: "rollback")
        defer { fixture.remove() }

        let original = try await JournalManagedStore.create(
            at: fixture.databaseURL,
            scope: fixture.scope
        )
        await original.close()
        try downgradeFixtureToVersionOne(at: fixture.databaseURL)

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

        let inspection = try inspectLegacyImportSchema(at: fixture.databaseURL)
        XCTAssertEqual(inspection.version, 1)
        XCTAssertTrue(inspection.tables.isDisjoint(with: phaseThreeTables))
    }
}

private struct LegacyImportSchemaFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-legacy-import-schema-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "7", count: 64),
            localStoreID: "store-\(UUID().uuidString)",
            migrationEpoch: "phase3-epoch",
            createdAtMilliseconds: 1_700_000_000_000
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private func downgradeFixtureToVersionOne(at url: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
        throw NSError(domain: "FoundationLegacyImportSchemaTests", code: 1)
    }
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
        "DROP TABLE IF EXISTS redaction_manifests",
        "DROP TABLE IF EXISTS purge_reachability",
        "DROP INDEX IF EXISTS sync_outbox_due_delivery",
        "ALTER TABLE sync_outbox DROP COLUMN lease_expires_at_ms",
        "ALTER TABLE sync_outbox DROP COLUMN lease_token",
        "ALTER TABLE sync_outbox DROP COLUMN lease_engine_generation",
        "ALTER TABLE sync_outbox DROP COLUMN lease_account_scope_digest",
        "DROP TABLE IF EXISTS managed_entry_fts",
        "DROP TABLE IF EXISTS search_index_state",
        "DROP TABLE IF EXISTS draft_promotions",
        "DROP TABLE IF EXISTS protected_draft_state",
        "DROP TABLE IF EXISTS protected_draft_generations",
        "DROP TABLE IF EXISTS purge_fences",
        "DROP TABLE IF EXISTS device_media_bindings",
        "DROP TABLE IF EXISTS legacy_import_artifacts",
        "DROP TABLE IF EXISTS migration_ledger",
        "ALTER TABLE entry_projection DROP COLUMN journal_day",
        "ALTER TABLE operations DROP COLUMN operation_kind",
        "PRAGMA user_version = 1",
        "COMMIT",
        "PRAGMA foreign_keys = ON",
    ] {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationLegacyImportSchemaTests",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
    }
}

private func inspectLegacyImportSchema(
    at url: URL
) throws -> (version: Int, tables: Set<String>) {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationLegacyImportSchemaTests", code: 2)
    }
    defer { sqlite3_close(database) }

    var versionStatement: OpaquePointer?
    guard sqlite3_prepare_v2(
        database,
        "PRAGMA user_version",
        -1,
        &versionStatement,
        nil
    ) == SQLITE_OK, let versionStatement else {
        throw NSError(domain: "FoundationLegacyImportSchemaTests", code: 3)
    }
    defer { sqlite3_finalize(versionStatement) }
    guard sqlite3_step(versionStatement) == SQLITE_ROW else {
        throw NSError(domain: "FoundationLegacyImportSchemaTests", code: 4)
    }
    let version = Int(sqlite3_column_int(versionStatement, 0))

    var tableStatement: OpaquePointer?
    guard sqlite3_prepare_v2(
        database,
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
        -1,
        &tableStatement,
        nil
    ) == SQLITE_OK, let tableStatement else {
        throw NSError(domain: "FoundationLegacyImportSchemaTests", code: 5)
    }
    defer { sqlite3_finalize(tableStatement) }

    var tables = Set<String>()
    while sqlite3_step(tableStatement) == SQLITE_ROW {
        guard let text = sqlite3_column_text(tableStatement, 0) else { continue }
        tables.insert(String(cString: text))
    }
    return (version, tables)
}
