import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedRepositoryFaultPerformanceTests: XCTestCase {
    func testBusyCommandLeavesExactPreStateAndRetryCommitsOnce() async throws {
        let fixture = try ManagedRepositoryFaultPerformanceFixture(label: "busy")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let command = try fixture.command(ordinal: 1, body: "busy retry")
        let lock = try SQLiteWriteLock(databaseURL: fixture.databaseURL)
        defer { lock.close() }
        try lock.beginImmediate()

        do {
            _ = try await repository.commit(command)
            XCTFail("Expected the external SQLite writer lock to return BUSY")
        } catch {
            assertSQLitePrimaryCode(error, equals: SQLITE_BUSY)
        }
        let failedCounts = try await store.counts()
        XCTAssertEqual(failedCounts, .zero)

        try lock.rollback()
        let retry = try await repository.commit(command)
        let committedCounts = try await store.counts()
        XCTAssertEqual(retry.outcome, .committed)
        XCTAssertEqual(committedCounts.events, 1)
        XCTAssertEqual(committedCounts.operations, 1)
        XCTAssertEqual(committedCounts.projections, 1)
        XCTAssertEqual(committedCounts.syncOutboxItems, 1)
        XCTAssertEqual(committedCounts.exportOutboxItems, 1)
        await repository.close()
    }

    func testDiskFullCommandLeavesExactPreStateAndRetryCommitsOnce() async throws {
        let fixture = try ManagedRepositoryFaultPerformanceFixture(label: "full")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let command = try fixture.command(
            ordinal: 1,
            body: String(repeating: "full-page-payload-", count: 80_000)
        )

        do {
            _ = try await repository.commit(
                command,
                ioFault: .diskFull
            )
            XCTFail("Expected the controlled command fault to return FULL")
        } catch {
            assertSQLitePrimaryCode(error, equals: SQLITE_FULL)
        }
        let failedCounts = try await store.counts()
        XCTAssertEqual(failedCounts, .zero)

        let retry = try await repository.commit(command)
        let committedCounts = try await store.counts()
        XCTAssertEqual(retry.outcome, .committed)
        XCTAssertEqual(committedCounts.events, 1)
        XCTAssertEqual(committedCounts.operations, 1)
        XCTAssertEqual(committedCounts.projections, 1)
        await repository.close()
    }

    func testTenThousandEntryTimelineSearchAndCommandBudgets() async throws {
        let fixture = try ManagedRepositoryFaultPerformanceFixture(label: "10k")
        defer { fixture.remove() }
        let created = try await fixture.createStore()
        await created.close()
        try fixture.seedProjectionAndSearchRows(count: 10_000)

        let store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        _ = try await store.projectionWindow(limit: 50)
        _ = try await store.searchManagedProjections("needle", limit: 50)

        var timelineSamples: [Duration] = []
        var searchSamples: [Duration] = []
        var lastWindow: JournalManagedProjectionWindow?
        var lastSearch: [JournalManagedProjectionSummary] = []
        for _ in 0..<5 {
            let timelineStart = ContinuousClock.now
            lastWindow = try await store.projectionWindow(limit: 50)
            timelineSamples.append(timelineStart.duration(to: .now))

            let searchStart = ContinuousClock.now
            lastSearch = try await store.searchManagedProjections(
                "needle",
                limit: 50
            )
            searchSamples.append(searchStart.duration(to: .now))
        }

        var commandSamples: [Duration] = []
        for ordinal in 10_001...10_005 {
            let command = try fixture.command(
                ordinal: ordinal,
                body: String(repeating: "x", count: 1_024)
            )
            let commandStart = ContinuousClock.now
            let outcome = try await repository.commit(command)
            commandSamples.append(commandStart.duration(to: .now))
            XCTAssertEqual(outcome.outcome, .committed)
        }

        let timelineP95 = p95(timelineSamples)
        let searchP95 = p95(searchSamples)
        let commandP95 = p95(commandSamples)
        let commandMaximum = commandSamples.max()!
        print(
            "PERF_METRIC managed_repository_10k "
                + "timeline_p95=\(timelineP95) search_p95=\(searchP95) "
                + "command_p95=\(commandP95) command_max=\(commandMaximum) "
                + "body_bytes_loaded=\(lastWindow?.bodyBytesLoaded ?? -1)"
        )

        XCTAssertEqual(lastWindow?.summaries.count, 50)
        XCTAssertEqual(lastWindow?.totalMatchingCount, 10_000)
        XCTAssertEqual(lastWindow?.bodyBytesLoaded, 0)
        XCTAssertEqual(lastSearch.count, 50)
        XCTAssertLessThan(
            timelineP95,
            .seconds(1),
            "10k first-window p95 must remain below the frozen 1 second target"
        )
        XCTAssertLessThan(
            searchP95,
            .seconds(1),
            "10k warm managed search p95 must remain locally interactive"
        )
        XCTAssertLessThan(
            commandP95,
            .milliseconds(100),
            "Text-only local command p95 must meet the Phase 5 target"
        )
        XCTAssertLessThan(
            commandMaximum,
            .milliseconds(500),
            "No ordinary local command may exceed the existing hard budget"
        )
        await repository.close()
    }

    private func p95(_ samples: [Duration]) -> Duration {
        samples.sorted()[Int(ceil(Double(samples.count) * 0.95)) - 1]
    }

    private func assertSQLitePrimaryCode(
        _ error: Error,
        equals expectedCode: Int32,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case JournalManagedStoreError.sqlite(let code, _) = error else {
            return XCTFail(
                "Expected managed SQLite error, got \(error)",
                file: file,
                line: line
            )
        }
        XCTAssertEqual(code & 0xFF, expectedCode, file: file, line: line)
    }
}

private struct ManagedRepositoryFaultPerformanceFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-repository-fault-performance-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "fault-performance-fixture-\(UUID().uuidString)",
            migrationEpoch: "fixture-epoch",
            createdAtMilliseconds: 1
        )
        writerEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "c", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func command(
        ordinal: Int,
        body: String
    ) throws -> SQLiteManagedRepositoryCommand {
        let entryID = try EntryID(
            String(format: "75000000-0000-4000-8000-%012d", ordinal)
        )
        let operationID = UUID(
            uuidString: String(
                format: "76000000-0000-4000-8000-%012d",
                ordinal
            )
        )!
        return SQLiteManagedRepositoryCommand(
            namespaceID: scope.namespaceID,
            operationID: operationID,
            semanticCommandDigest: digest("command-\(ordinal)"),
            changes: [
                .snapshot(
                    entryID: entryID,
                    expectedRevision: nil,
                    snapshot: try JournalManagedSnapshotV1(
                        journalDay: "2026-07-22",
                        title: "Command \(ordinal)",
                        body: body,
                        isStarred: false,
                        isTrashed: false,
                        createdAtMilliseconds: 1,
                        createdAtProvenance: .nativeManagedCreate,
                        updatedAtMilliseconds: Int64(ordinal),
                        portableMediaReferences: [],
                        pinnedPortableMediaIDs: [],
                        hiddenPortableMediaIDs: []
                    )
                ),
            ],
            createdAtMilliseconds: Int64(ordinal)
        )
    }

    func seedProjectionAndSearchRows(count: Int) throws {
        let database = try RawFaultPerformanceDatabase(url: databaseURL)
        defer { database.close() }
        try database.execute("BEGIN IMMEDIATE")
        do {
            let projection = try database.prepare(
                """
                INSERT INTO entry_projection (
                    namespace_id, entry_id, selected_event_hash,
                    complete_head_set_digest, title, body,
                    created_at_ms, created_at_provenance, updated_at_ms,
                    is_starred, lifecycle_state, conflict_state,
                    projection_generation, journal_day
                ) VALUES (?, ?, NULL, ?, ?, ?, 1, 1, ?, 0, 0, 0, 1, '2026-07-22')
                """
            )
            let search = try database.prepare(
                """
                INSERT INTO managed_entry_fts (
                    namespace_id, entry_id, projection_generation, title, body
                ) VALUES (?, ?, 1, ?, ?)
                """
            )
            defer {
                sqlite3_finalize(projection)
                sqlite3_finalize(search)
            }
            let body = String(repeating: "body-byte-", count: 128)
            for index in 0..<count {
                let entryID = String(
                    format: "77000000-0000-4000-8000-%012d",
                    index
                )
                let title = String(format: "Needle Entry %05d", index)
                try database.step(
                    projection,
                    text: [
                        scope.namespaceID,
                        entryID,
                        digest("head-set-\(index)"),
                        title,
                        body,
                    ],
                    integer: Int64(index + 1)
                )
                try database.step(
                    search,
                    text: [scope.namespaceID, entryID, title, body]
                )
            }
            try database.execute(
                """
                INSERT OR REPLACE INTO search_index_state (
                    namespace_id, source_projection_generation,
                    indexed_projection_generation, rebuild_generation,
                    state, cursor_entry_id, updated_at_ms
                ) VALUES (
                    '\(scope.namespaceID)', 1, 1, 1, 1, NULL, \(count)
                )
                """
            )
            try database.execute("COMMIT")
        } catch {
            try? database.execute("ROLLBACK")
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private final class SQLiteWriteLock {
    private var database: OpaquePointer?
    private var ownsTransaction = false

    init(databaseURL: URL) throws {
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        ) == SQLITE_OK else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
    }

    func beginImmediate() throws {
        guard let database,
              sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
        ownsTransaction = true
    }

    func rollback() throws {
        guard ownsTransaction, let database,
              sqlite3_exec(database, "ROLLBACK", nil, nil, nil) == SQLITE_OK else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
        ownsTransaction = false
    }

    func close() {
        if ownsTransaction, let database {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
        }
        if let database { sqlite3_close_v2(database) }
        database = nil
        ownsTransaction = false
    }
}

private final class RawFaultPerformanceDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        ) == SQLITE_OK else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
        sqlite3_extended_result_codes(database, 1)
        try execute("PRAGMA foreign_keys = ON")
    }

    func execute(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        guard let database else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
        return statement
    }

    func step(
        _ statement: OpaquePointer,
        text values: [String],
        integer: Int64? = nil
    ) throws {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        for (offset, value) in values.enumerated() {
            guard value.withCString({
                sqlite3_bind_text(
                    statement,
                    Int32(offset + 1),
                    $0,
                    -1,
                    SQLITE_TRANSIENT_FAULT_PERFORMANCE
                )
            }) == SQLITE_OK else {
                throw ManagedRepositoryFaultPerformanceError.sqlite
            }
        }
        if let integer {
            guard sqlite3_bind_int64(
                statement,
                Int32(values.count + 1),
                integer
            ) == SQLITE_OK else {
                throw ManagedRepositoryFaultPerformanceError.sqlite
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw ManagedRepositoryFaultPerformanceError.sqlite
        }
    }

    func close() {
        if let database { sqlite3_close_v2(database) }
        database = nil
    }
}

private enum ManagedRepositoryFaultPerformanceError: Error {
    case sqlite
}

private let SQLITE_TRANSIENT_FAULT_PERFORMANCE = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
