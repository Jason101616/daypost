import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedSearchGenerationTests: XCTestCase {
    func testNormalManagedMutationIndexesItsProjectionGenerationAndQueriesManagedFTS() async throws {
        let fixture = try ManagedSearchGenerationFixture(label: "normal-mutation")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let mutation = try fixture.snapshotMutation(
            revision: 1,
            title: "Generation one",
            body: "managed-search-generation-token",
            isTrashed: false
        )

        let outcome = try await store.applyCanonicalManaged(mutation)
        let results = try await store.searchManagedProjections(
            "managed-search-generation-token",
            limit: 10
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(results.map(\.entryID), [fixture.entryID.description])
        XCTAssertEqual(results.map(\.projectionGeneration), [1])
        XCTAssertEqual(results.map(\.lifecycleState), [0])
        XCTAssertEqual(results.map(\.conflictState), [0])
        XCTAssertTrue(SQLiteJournalRepository.conformsToLegacyJournalRepository)
        await store.close()

        let raw = try ManagedSearchGenerationRawDatabase(url: fixture.databaseURL)
        defer { raw.close() }
        XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM managed_entry_fts"), 1)
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM search_index_state
                WHERE source_projection_generation = 1
                  AND indexed_projection_generation = 1
                  AND state = 1
                """
            ),
            1
        )
    }

    func testSearchFailureAfterCanonicalCommitLeavesRestartablePendingGeneration() async throws {
        let fixture = try ManagedSearchGenerationFixture(label: "post-commit-failure")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let mutation = try fixture.snapshotMutation(
            revision: 1,
            title: "Durable canonical title",
            body: "restartable-index-token",
            isTrashed: false
        )

        let outcome = try await store.applyCanonicalManaged(
            mutation,
            searchFailurePoint: JournalManagedSearchPoint.afterCanonicalCommitBeforeSearch
        )
        let countsBeforeResume = try await store.counts()
        let resultsBeforeResume = try await store.searchManagedProjections(
            "restartable-index-token",
            limit: 10
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(countsBeforeResume.events, 1)
        XCTAssertEqual(countsBeforeResume.projections, 1)
        XCTAssertTrue(resultsBeforeResume.isEmpty)

        let pending = try ManagedSearchGenerationRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(try pending.integer("SELECT COUNT(*) FROM managed_entry_fts"), 0)
        XCTAssertEqual(
            try pending.integer(
                """
                SELECT COUNT(*) FROM search_index_state
                WHERE source_projection_generation = 1
                  AND indexed_projection_generation = 0
                  AND state = 0
                """
            ),
            1
        )
        pending.close()

        let resumedSearch = try await store.resumeManagedSearchIndex()
        XCTAssertTrue(resumedSearch)
        let results = try await store.searchManagedProjections(
            "restartable-index-token",
            limit: 10
        )
        XCTAssertEqual(results.map(\.entryID), [fixture.entryID.description])
        let countsAfterResume = try await store.counts()
        XCTAssertEqual(countsAfterResume, countsBeforeResume)
        await store.close()

        let resumed = try ManagedSearchGenerationRawDatabase(url: fixture.databaseURL)
        defer { resumed.close() }
        XCTAssertEqual(try resumed.integer("SELECT COUNT(*) FROM managed_entry_fts"), 1)
        XCTAssertEqual(
            try resumed.integer(
                """
                SELECT COUNT(*) FROM search_index_state
                WHERE source_projection_generation = 1
                  AND indexed_projection_generation = 1
                  AND rebuild_generation = 1
                  AND state = 1
                """
            ),
            1
        )
    }

    func testQueryRejectsStaleIndexedGenerationAfterManagedTrashMutation() async throws {
        let fixture = try ManagedSearchGenerationFixture(label: "stale-filter")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let active = try fixture.snapshotMutation(
            revision: 1,
            title: "Initially active",
            body: "stale-only-managed-token",
            isTrashed: false
        )
        let activeOutcome = try await store.applyCanonicalManaged(active)
        XCTAssertEqual(activeOutcome, .committed)
        let activeResults = try await store.searchManagedProjections(
            "stale-only-managed-token",
            limit: 10
        )
        XCTAssertEqual(activeResults.count, 1)

        let trashed = try fixture.snapshotMutation(
            revision: 2,
            title: "Now trashed",
            body: "stale-only-managed-token",
            isTrashed: true,
            parentEventHashes: [active.members[0].eventHash]
        )
        let trashedOutcome = try await store.applyCanonicalManaged(
            trashed,
            searchFailurePoint: JournalManagedSearchPoint.afterCanonicalCommitBeforeSearch
        )
        XCTAssertEqual(trashedOutcome, .committed)

        let stale = try ManagedSearchGenerationRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(
            try stale.integer(
                "SELECT COUNT(*) FROM managed_entry_fts WHERE projection_generation = 1"
            ),
            1,
            "The fault must leave the prior derived row in place so the query proves stale filtering."
        )
        XCTAssertEqual(
            try stale.integer(
                """
                SELECT COUNT(*) FROM entry_projection
                WHERE projection_generation = 2 AND lifecycle_state = 1
                """
            ),
            1
        )
        stale.close()

        let staleFilteredResults = try await store.searchManagedProjections(
            "stale-only-managed-token",
            limit: 10
        )
        XCTAssertTrue(
            staleFilteredResults.isEmpty,
            "A stale FTS hit must be rechecked against current generation and lifecycle state."
        )
        let resumedSearch = try await store.resumeManagedSearchIndex()
        XCTAssertTrue(resumedSearch)
        let rebuiltSearchResults = try await store.searchManagedProjections(
            "stale-only-managed-token",
            limit: 10
        )
        XCTAssertTrue(rebuiltSearchResults.isEmpty)
        await store.close()

        let rebuilt = try ManagedSearchGenerationRawDatabase(url: fixture.databaseURL)
        defer { rebuilt.close() }
        XCTAssertEqual(try rebuilt.integer("SELECT COUNT(*) FROM managed_entry_fts"), 0)
        XCTAssertEqual(
            try rebuilt.integer(
                """
                SELECT COUNT(*) FROM search_index_state
                WHERE source_projection_generation = 2
                  AND indexed_projection_generation = 2
                  AND state = 1
                """
            ),
            1
        )
    }

    func testDeletedDerivedRowsRebuildFromManagedProjectionWithoutChangingCanonicalCounts() async throws {
        let fixture = try ManagedSearchGenerationFixture(label: "derived-rebuild")
        defer { fixture.remove() }
        var store = try await fixture.createStore()
        let mutation = try fixture.snapshotMutation(
            revision: 1,
            title: "Rebuildable title",
            body: "rebuild-managed-token",
            isTrashed: false
        )
        let mutationOutcome = try await store.applyCanonicalManaged(mutation)
        XCTAssertEqual(mutationOutcome, .committed)
        let canonicalCounts = try await store.counts()
        await store.close()

        let damagedDerivedState = try ManagedSearchGenerationRawDatabase(url: fixture.databaseURL)
        try damagedDerivedState.execute("DELETE FROM managed_entry_fts")
        try damagedDerivedState.execute(
            """
            UPDATE search_index_state
            SET indexed_projection_generation = 0,
                state = 0,
                cursor_entry_id = NULL
            """
        )
        damagedDerivedState.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let resumedSearch = try await store.resumeManagedSearchIndex()
        XCTAssertTrue(resumedSearch)
        let rebuiltCounts = try await store.counts()
        XCTAssertEqual(rebuiltCounts, canonicalCounts)
        let rebuiltResults = try await store.searchManagedProjections(
            "rebuild-managed-token",
            limit: 10
        )
        XCTAssertEqual(rebuiltResults.map(\.entryID), [fixture.entryID.description])
        await store.close()

        let rebuilt = try ManagedSearchGenerationRawDatabase(url: fixture.databaseURL)
        defer { rebuilt.close() }
        XCTAssertEqual(try rebuilt.integer("SELECT COUNT(*) FROM event_nodes"), 1)
        XCTAssertEqual(try rebuilt.integer("SELECT COUNT(*) FROM entry_projection"), 1)
        XCTAssertEqual(try rebuilt.integer("SELECT COUNT(*) FROM managed_entry_fts"), 1)
    }
}

private struct ManagedSearchGenerationFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let entryID: EntryID

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-ManagedSearchGeneration-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "managed-search-\(UUID().uuidString)",
            migrationEpoch: "managed-search-fixture",
            createdAtMilliseconds: 1_700_000_000_000
        )
        entryID = try EntryID("64000000-0000-4000-8000-000000000001")
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func snapshotMutation(
        revision: Int,
        title: String,
        body: String,
        isTrashed: Bool,
        parentEventHashes: [String] = []
    ) throws -> JournalManagedStoreMutation {
        let operationID = UUID(
            uuidString: String(
                format: "65000000-0000-4000-8000-%012d",
                revision
            )
        )!
        let semanticDigest = String(repeating: revision == 1 ? "b" : "c", count: 64)
        let writerEvidence = JournalManagedWriterEvidence.managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "d", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "e", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: title,
            body: body,
            isStarred: false,
            isTrashed: isTrashed,
            createdAtMilliseconds: 1_700_000_000_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1_700_000_000_000 + Int64(revision),
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: parentEventHashes,
            operationEntryIDs: nil,
            writerEvidence: writerEvidence,
            snapshot: snapshot
        )
        let canonicalEvent = try event.canonicalJSONData()
        return JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonicalEvent,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvent,
                    parentHashes: parentEventHashes,
                    completeHeadSetDigest: String(
                        repeating: revision == 1 ? "f" : "9",
                        count: 64
                    ),
                    title: title,
                    body: body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: isTrashed ? 1 : 0,
                    conflictState: 0,
                    projectionGeneration: Int64(revision),
                    exportTargetDigest: String(repeating: "8", count: 64)
                ),
            ],
            syncChangeID: "managed-search-change-\(revision)",
            syncLogicalKind: 0,
            syncLogicalDigest: String(repeating: revision == 1 ? "7" : "6", count: 64),
            createdAtMilliseconds: 1_700_000_000_100 + Int64(revision)
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class ManagedSearchGenerationRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READWRITE,
            nil
        ) == SQLITE_OK else {
            throw NSError(domain: "ManagedSearchGenerationRawDatabase", code: 1)
        }
    }

    func execute(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "ManagedSearchGenerationRawDatabase",
                code: Int(database.map(sqlite3_errcode) ?? SQLITE_MISUSE)
            )
        }
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "ManagedSearchGenerationRawDatabase", code: 2)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "ManagedSearchGenerationRawDatabase", code: 3)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func close() {
        sqlite3_close(database)
        database = nil
    }

    deinit {
        close()
    }
}
