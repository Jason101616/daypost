import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationPerformanceTests: XCTestCase {
    func testTenThousandEntryFirstWindowDoesNotLoadBodiesAndStaysWithinBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-performance-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("journal.sqlite")
        let namespace = String(repeating: "d", count: 64)
        let createdStore = try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespace,
                localStoreID: "performance-fixture",
                migrationEpoch: "performance-epoch",
                createdAtMilliseconds: 1
            )
        )
        await createdStore.close()

        // Fixture construction is deliberately outside the measured region.
        // Each row is a real one-entry managed operation/event, avoiding the
        // O(n^2) membership cost of one artificial 10k-member operation.
        let seeder = try ManagedPerformanceSeeder(
            databaseURL: databaseURL,
            namespaceID: namespace
        )
        try seeder.seedValidSingleEntryOperations(count: 10_000)
        seeder.close()

        let store = try await JournalManagedStore.open(at: databaseURL)
        let integrity = try await store.verifyIntegrity()
        XCTAssertEqual(integrity.operationCount, 10_000)
        XCTAssertEqual(integrity.eventCount, 10_000)

        var samples: [Duration] = []
        var lastWindow: JournalManagedProjectionWindow?
        for _ in 0..<5 {
            let clock = ContinuousClock()
            let start = clock.now
            lastWindow = try await store.projectionWindow(limit: 50, offset: 0)
            samples.append(start.duration(to: clock.now))
        }
        let p95 = samples.sorted().last!
        print(
            "PERF_METRIC managed_first_window entries=10000 limit=50 "
                + "samples=5 p95=\(p95) body_bytes_loaded="
                + "\(lastWindow?.bodyBytesLoaded ?? -1)"
        )

        XCTAssertEqual(lastWindow?.summaries.count, 50)
        XCTAssertEqual(lastWindow?.bodyBytesLoaded, 0)
        XCTAssertEqual(lastWindow?.totalMatchingCount, 10_000)
        XCTAssertLessThan(p95, .seconds(1))
        await store.close()
    }
}

private final class ManagedPerformanceSeeder {
    private enum Binding {
        case text(String)
        case blob(Data)
        case integer(Int64)
        case null
    }

    private let namespaceID: String
    private var database: OpaquePointer?

    init(databaseURL: URL, namespaceID: String) throws {
        self.namespaceID = namespaceID
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        ) == SQLITE_OK, let database else {
            throw failure(1)
        }
        sqlite3_extended_result_codes(database, 1)
        try executeSQL("PRAGMA foreign_keys = ON")
        try executeSQL("BEGIN IMMEDIATE")
    }

    func seedValidSingleEntryOperations(count: Int) throws {
        guard let database else { throw failure(2) }
        let statements = try Statements(database: database)
        defer { statements.finalize() }
        let body = String(repeating: "body-byte-", count: 128)
        let writer = JournalManagedWriterEvidence.managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "c", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
        let exportTargetDigest = digest("performance-export-target")

        do {
            for index in 0..<count {
                let entryID = try EntryID(
                    String(format: "53000000-0000-4000-8000-%012d", index)
                )
                let operationID = UUID(
                    uuidString: String(
                        format: "54000000-0000-4000-8000-%012d",
                        index
                    )
                )!
                let operationString = operationID.uuidString.lowercased()
                let updatedAt = Int64(index + 1)
                let semanticDigest = digest("semantic-\(index)")
                let snapshot = try JournalManagedSnapshotV1(
                    journalDay: "2026-07-22",
                    title: String(format: "Entry %05d", index),
                    body: body,
                    isStarred: false,
                    isTrashed: false,
                    createdAtMilliseconds: 1,
                    createdAtProvenance: .nativeManagedCreate,
                    updatedAtMilliseconds: updatedAt,
                    portableMediaReferences: [],
                    pinnedPortableMediaIDs: [],
                    hiddenPortableMediaIDs: []
                )
                let event = try JournalManagedEventV1.snapshot(
                    journalNamespaceID: namespaceID,
                    entryID: entryID,
                    operationID: operationID,
                    semanticCommandDigest: semanticDigest,
                    parentEventHashes: [],
                    operationEntryIDs: nil,
                    writerEvidence: writer,
                    snapshot: snapshot
                )
                let canonicalEvent = try event.canonicalJSONData()
                let headSetDigest = digest("head-set-\(event.selfHash)")
                let syncLogicalDigest = digest("sync-\(index)")

                try step(
                    statements.operation,
                    [
                        .text(namespaceID), .text(operationString),
                        .blob(canonicalEvent), .text(semanticDigest),
                        .integer(updatedAt), .integer(updatedAt),
                    ]
                )
                try step(
                    statements.event,
                    [
                        .text(namespaceID), .text(event.selfHash),
                        .text(entryID.description), .text(operationString),
                        .blob(canonicalEvent), .integer(updatedAt),
                    ]
                )
                try step(
                    statements.operationMember,
                    [
                        .text(namespaceID), .text(operationString),
                        .text(entryID.description), .text(event.selfHash),
                        .text(headSetDigest),
                    ]
                )
                try step(
                    statements.head,
                    [
                        .text(namespaceID), .text(entryID.description),
                        .text(event.selfHash),
                    ]
                )
                try step(
                    statements.projection,
                    [
                        .text(namespaceID), .text(entryID.description),
                        .text(event.selfHash), .text(headSetDigest),
                        .text(snapshot.title), .text(snapshot.body),
                        .integer(1), .integer(updatedAt),
                    ]
                )
                try step(
                    statements.syncOutbox,
                    [
                        .text(namespaceID), .text("change-\(index)"),
                        .text(operationString), .text(syncLogicalDigest),
                        .integer(updatedAt), .integer(updatedAt),
                    ]
                )
                try step(
                    statements.exportOutbox,
                    [
                        .text(namespaceID), .text(entryID.description),
                        .text(headSetDigest), .text(exportTargetDigest),
                        .integer(updatedAt),
                    ]
                )
            }
            try executeSQL("COMMIT")
        } catch {
            try? executeSQL("ROLLBACK")
            throw error
        }
    }

    func close() {
        guard let database else { return }
        sqlite3_close_v2(database)
        self.database = nil
    }

    private func step(_ statement: OpaquePointer, _ bindings: [Binding]) throws {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch binding {
            case .text(let value):
                result = value.withCString {
                    sqlite3_bind_text(
                        statement,
                        index,
                        $0,
                        -1,
                        SQLITE_TRANSIENT_PERFORMANCE_FIXTURE
                    )
                }
            case .blob(let value):
                result = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(
                        statement,
                        index,
                        bytes.baseAddress,
                        Int32(bytes.count),
                        SQLITE_TRANSIENT_PERFORMANCE_FIXTURE
                    )
                }
            case .integer(let value):
                result = sqlite3_bind_int64(statement, index, value)
            case .null:
                result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw failure(3) }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(4) }
    }

    private func executeSQL(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw failure(5)
        }
    }

    private func failure(_ fallback: Int) -> NSError {
        NSError(
            domain: "FoundationPerformanceTests",
            code: database.map { Int(sqlite3_extended_errcode($0)) } ?? fallback
        )
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private final class Statements {
        let operation: OpaquePointer
        let event: OpaquePointer
        let operationMember: OpaquePointer
        let head: OpaquePointer
        let projection: OpaquePointer
        let syncOutbox: OpaquePointer
        let exportOutbox: OpaquePointer

        init(database: OpaquePointer) throws {
            operation = try Self.prepare(
                database,
                """
                INSERT INTO operations (
                    namespace_id, operation_id, expected_member_count,
                    canonical_manifest, semantic_digest, completeness_state,
                    first_seen_at_ms, completed_at_ms
                ) VALUES (?, ?, 1, ?, ?, 1, ?, ?)
                """
            )
            event = try Self.prepare(
                database,
                """
                INSERT INTO event_nodes (
                    namespace_id, event_hash, entry_id, operation_id,
                    schema_version, node_kind, payload_kind,
                    canonical_event, source_kind, inserted_at_ms
                ) VALUES (?, ?, ?, ?, 1, 0, 0, ?, 0, ?)
                """
            )
            operationMember = try Self.prepare(
                database,
                """
                INSERT INTO operation_members (
                    namespace_id, operation_id, entry_id, event_hash,
                    complete_head_set_digest, ordinal
                ) VALUES (?, ?, ?, ?, ?, 0)
                """
            )
            head = try Self.prepare(
                database,
                """
                INSERT INTO entry_head_candidates (
                    namespace_id, entry_id, event_hash, head_kind
                ) VALUES (?, ?, ?, 0)
                """
            )
            projection = try Self.prepare(
                database,
                """
                INSERT INTO entry_projection (
                    namespace_id, entry_id, selected_event_hash,
                    complete_head_set_digest, title, body,
                    created_at_ms, created_at_provenance, updated_at_ms,
                    is_starred, lifecycle_state, conflict_state,
                    projection_generation
                ) VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, 0, 0, 0, 1)
                """
            )
            syncOutbox = try Self.prepare(
                database,
                """
                INSERT INTO sync_outbox (
                    namespace_id, change_id, operation_id, logical_kind,
                    logical_digest, state, attempt_count, next_attempt_at_ms,
                    last_error_class, created_at_ms, updated_at_ms
                ) VALUES (?, ?, ?, 0, ?, 0, 0, NULL, NULL, ?, ?)
                """
            )
            exportOutbox = try Self.prepare(
                database,
                """
                INSERT INTO export_outbox (
                    namespace_id, entry_id, complete_head_set_digest,
                    export_target_digest, state, attempt_count,
                    next_attempt_at_ms, created_at_ms
                ) VALUES (?, ?, ?, ?, 0, 0, NULL, ?)
                """
            )
        }

        func finalize() {
            sqlite3_finalize(operation)
            sqlite3_finalize(event)
            sqlite3_finalize(operationMember)
            sqlite3_finalize(head)
            sqlite3_finalize(projection)
            sqlite3_finalize(syncOutbox)
            sqlite3_finalize(exportOutbox)
        }

        private static func prepare(
            _ database: OpaquePointer,
            _ sql: String
        ) throws -> OpaquePointer {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw NSError(
                    domain: "FoundationPerformanceTests",
                    code: Int(sqlite3_extended_errcode(database))
                )
            }
            return statement
        }
    }
}

private let SQLITE_TRANSIENT_PERFORMANCE_FIXTURE = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
