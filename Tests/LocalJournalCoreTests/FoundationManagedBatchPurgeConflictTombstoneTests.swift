import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedBatchPurgeConflictTombstoneTests: XCTestCase {
    func testBatchPermanentDeleteUsesOneOperationAndPurgesEveryEntryWithExactRetryAndMismatchFence()
        async throws
    {
        let fixture = try ManagedBatchPurgeFixture(label: "batch-permanent")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let first = try await fixture.createAndTrashEntry(
            index: 1,
            repository: repository
        )
        let second = try await fixture.createAndTrashEntry(
            index: 2,
            repository: repository
        )
        let operationID = fixture.operationID(20)
        let targets = [first, second].map {
            LifecycleTarget(
                entryID: $0.id,
                expectedVersionToken: $0.versionToken
            )
        }
        let command = BatchLifecycleCommand(
            operationID: operationID,
            targets: targets,
            action: .deletePermanently
        )

        let applied = await repository.batch(command)
        guard assertDeletedBatch(
            applied,
            expectedOperationID: operationID,
            expectedEntryIDs: [first.id, second.id],
            alreadyApplied: false
        ) else {
            await repository.close()
            return
        }
        let committedEvidence = try fixture.evidence()
        let retry = await repository.batch(command)
        assertDeletedBatch(
            retry,
            expectedOperationID: operationID,
            expectedEntryIDs: [first.id, second.id],
            alreadyApplied: true
        )
        XCTAssertEqual(try fixture.evidence(), committedEvidence)

        let mismatch = await repository.batch(
            BatchLifecycleCommand(
                operationID: operationID,
                targets: targets,
                action: .restoreFromTrash
            )
        )
        assertRejected(mismatch, code: .operationIDPayloadMismatch)
        XCTAssertEqual(try fixture.evidence(), committedEvidence)
        await repository.close()

        let database = try ManagedBatchPurgeDatabase(
            url: fixture.databaseURL,
            readOnly: true
        )
        defer { database.close() }
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM operations WHERE operation_id = '\(operationID.uuidString.lowercased())'"
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM operation_members WHERE operation_id = '\(operationID.uuidString.lowercased())'"
            ),
            2
        )
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM purge_fences"), 2)
        for entryID in [first.id, second.id] {
            XCTAssertEqual(
                try database.integer(
                    "SELECT COUNT(*) FROM purge_fences WHERE entry_id = '\(entryID.description)'"
                ),
                1
            )
            XCTAssertGreaterThanOrEqual(
                try database.integer(
                    "SELECT COUNT(*) FROM redaction_manifests WHERE entry_id = '\(entryID.description)'"
                ),
                2
            )
            XCTAssertGreaterThanOrEqual(
                try database.integer(
                    "SELECT COUNT(*) FROM purge_reachability WHERE entry_id = '\(entryID.description)'"
                ),
                2
            )
            XCTAssertEqual(
                try database.integer(
                    "SELECT COUNT(*) FROM entry_projection WHERE entry_id = '\(entryID.description)' AND lifecycle_state = 2 AND title = '' AND body = ''"
                ),
                1
            )
        }
    }

    func testEveryBatchPermanentDeleteFailurePointRollsBackBothEntriesAndAllPurgeEvidence()
        async throws
    {
        for point in JournalManagedTransactionPoint.allCases {
            let fixture = try ManagedBatchPurgeFixture(
                label: "batch-rollback-\(point.rawValue)"
            )
            defer { fixture.remove() }
            let repository = try await fixture.createRepository()
            let first = try await fixture.createAndTrashEntry(
                index: 1,
                repository: repository
            )
            let second = try await fixture.createAndTrashEntry(
                index: 2,
                repository: repository
            )
            let before = try fixture.evidence()
            let command = fixture.permanentBatchStoreCommand(
                operation: 20,
                entries: [first, second]
            )

            do {
                _ = try await repository.commit(command, failurePoint: point)
                XCTFail("Expected injected batch purge failure at \(point)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .injectedTransactionFailure(point)
                )
            }
            XCTAssertEqual(try fixture.evidence(), before)
            await repository.close()
        }
    }

    func testConflictTombstoneJoinsEveryHeadPurgesPermanentlyAndReplaysAsDeleted()
        async throws
    {
        let fixture = try ManagedBatchPurgeFixture(label: "conflict-tombstone")
        defer { fixture.remove() }
        var repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try appliedEntry(
            await repository.create(
                try fixture.createCommand(
                    operation: 1,
                    entryID: entryID,
                    title: "Initial secret",
                    body: "Initial secret body"
                )
            )
        )
        let initialRevision = try XCTUnwrap(created.versionToken.managedRevision)
        await repository.close()
        let heads = try await fixture.addConcurrentBranch(
            entryID: entryID,
            initialRevision: initialRevision
        )
        repository = try await fixture.openRepository()
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let operationID = fixture.operationID(3)
        let command = ResolveBranchConflictCommand(
            operationID: operationID,
            entryID: entryID,
            expectedHeadHashes: heads,
            expectedLocators: [locator],
            resolution: .tombstone
        )

        let applied = await repository.resolveBranchConflict(command)
        guard assertDeletedLifecycle(
            applied,
            operationID: operationID,
            entryID: entryID,
            alreadyApplied: false
        ) else {
            await repository.close()
            return
        }
        let committedEvidence = try fixture.evidence()
        let retry = await repository.resolveBranchConflict(command)
        assertDeletedLifecycle(
            retry,
            operationID: operationID,
            entryID: entryID,
            alreadyApplied: true
        )
        XCTAssertEqual(try fixture.evidence(), committedEvidence)

        let mismatch = await repository.resolveBranchConflict(
            ResolveBranchConflictCommand(
                operationID: operationID,
                entryID: entryID,
                expectedHeadHashes: heads,
                expectedLocators: [locator],
                resolution: .snapshot(
                    JournalBranchResolutionContent(
                        locator: locator,
                        title: "Must not resurrect",
                        body: "Must not resurrect",
                        isStarred: false,
                        pinnedMedia: [],
                        hiddenMedia: [],
                        mediaRefs: [],
                        isTrashed: false
                    )
                )
            )
        )
        assertRejected(mismatch, code: .operationIDPayloadMismatch)
        XCTAssertEqual(try fixture.evidence(), committedEvidence)
        await repository.close()

        let database = try ManagedBatchPurgeDatabase(
            url: fixture.databaseURL,
            readOnly: true
        )
        defer { database.close() }
        let operation = operationID.uuidString.lowercased()
        let tombstoneHash = try database.text(
            "SELECT event_hash FROM operation_members WHERE operation_id = '\(operation)'"
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM event_parents WHERE event_hash = '\(tombstoneHash)'"
            ),
            heads.count
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM event_nodes WHERE entry_id = '\(entryID.description)' AND event_hash IN ('\(heads[0])', '\(heads[1])') AND node_kind = 1 AND canonical_event IS NULL AND canonical_stub IS NOT NULL"
            ),
            2
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM purge_fences WHERE entry_id = '\(entryID.description)'"
            ),
            1
        )
        XCTAssertGreaterThanOrEqual(
            try database.integer(
                "SELECT COUNT(*) FROM purge_reachability WHERE entry_id = '\(entryID.description)'"
            ),
            2
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM entry_projection WHERE entry_id = '\(entryID.description)' AND lifecycle_state = 2 AND title = '' AND body = ''"
            ),
            1
        )
    }

    func testHistoricalMultiEntryOperationRetainsCompleteMemberEvidenceAfterOneThenBothEntriesArePurged()
        async throws
    {
        let fixture = try ManagedBatchPurgeFixture(label: "historical-operation")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let historicalOperationID = fixture.operationID(1)
        let historical = try await repository.commit(
            fixture.multiEntryCreateStoreCommand(operation: 1)
        )
        let revisions = Dictionary(
            uniqueKeysWithValues: historical.revisions.map {
                ($0.entryID, $0)
            }
        )
        let firstID = fixture.entryID(1)
        let secondID = fixture.entryID(2)
        let firstInitial = try XCTUnwrap(revisions[firstID])
        let secondInitial = try XCTUnwrap(revisions[secondID])
        let firstTrashed = try lifecycleEntry(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: fixture.operationID(2),
                    entryID: firstID,
                    expectedVersionToken: .managedHead(firstInitial),
                    action: .moveToTrash
                )
            )
        )
        let secondTrashed = try lifecycleEntry(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: fixture.operationID(3),
                    entryID: secondID,
                    expectedVersionToken: .managedHead(secondInitial),
                    action: .moveToTrash
                )
            )
        )
        let firstDeleted = await repository.lifecycle(
            LifecycleCommand(
                operationID: fixture.operationID(4),
                entryID: firstID,
                expectedVersionToken: firstTrashed.versionToken,
                action: .deletePermanently
            )
        )
        assertDeletedLifecycle(
            firstDeleted,
            operationID: fixture.operationID(4),
            entryID: firstID,
            alreadyApplied: false
        )
        try assertHistoricalOperation(
            fixture: fixture,
            operationID: historicalOperationID,
            revisions: [firstInitial, secondInitial],
            purgedEntryIDs: [firstID]
        )

        let secondDeleted = await repository.lifecycle(
            LifecycleCommand(
                operationID: fixture.operationID(5),
                entryID: secondID,
                expectedVersionToken: secondTrashed.versionToken,
                action: .deletePermanently
            )
        )
        assertDeletedLifecycle(
            secondDeleted,
            operationID: fixture.operationID(5),
            entryID: secondID,
            alreadyApplied: false
        )
        try assertHistoricalOperation(
            fixture: fixture,
            operationID: historicalOperationID,
            revisions: [firstInitial, secondInitial],
            purgedEntryIDs: [firstID, secondID]
        )
        await repository.close()

        let reopened = try await JournalManagedStore.open(at: fixture.databaseURL)
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }
}

private func assertHistoricalOperation(
    fixture: ManagedBatchPurgeFixture,
    operationID: UUID,
    revisions: [ManagedHeadRevision],
    purgedEntryIDs: Set<EntryID>,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    let database = try ManagedBatchPurgeDatabase(
        url: fixture.databaseURL,
        readOnly: true
    )
    defer { database.close() }
    let operation = operationID.uuidString.lowercased()
    XCTAssertEqual(
        try database.integer(
            "SELECT expected_member_count FROM operations WHERE operation_id = '\(operation)'"
        ),
        revisions.count,
        file: file,
        line: line
    )
    XCTAssertEqual(
        try database.integer(
            "SELECT COUNT(*) FROM operation_members WHERE operation_id = '\(operation)'"
        ),
        revisions.count,
        file: file,
        line: line
    )
    let manifest = try database.data(
        "SELECT canonical_manifest FROM operations WHERE operation_id = '\(operation)'"
    )
    for revision in revisions {
        let index = revision.entryID == fixture.entryID(1) ? 1 : 2
        let secret = Data("historical-secret-body-\(index)".utf8)
        XCTAssertEqual(
            manifest.range(of: secret) != nil,
            !purgedEntryIDs.contains(revision.entryID),
            "Purging one member must redact only that member's content from the historical operation manifest.",
            file: file,
            line: line
        )
        XCTAssertTrue(
            manifest.range(of: Data(revision.selectedHeadHash.utf8)) != nil,
            "The operation manifest must retain one canonical or redacted member stub per member.",
            file: file,
            line: line
        )
        let expectedKind = purgedEntryIDs.contains(revision.entryID) ? 1 : 0
        XCTAssertEqual(
            try database.integer(
                "SELECT node_kind FROM event_nodes WHERE event_hash = '\(revision.selectedHeadHash)'"
            ),
            expectedKind,
            file: file,
            line: line
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM event_nodes WHERE event_hash = '\(revision.selectedHeadHash)' AND ((node_kind = 0 AND canonical_event IS NOT NULL AND canonical_stub IS NULL) OR (node_kind = 1 AND canonical_event IS NULL AND canonical_stub IS NOT NULL))"
            ),
            1,
            file: file,
            line: line
        )
    }
}

private struct ManagedBatchPurgeFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-batch-purge-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "batch-purge-fixture-\(UUID().uuidString.lowercased())",
            migrationEpoch: String(repeating: "b", count: 64),
            createdAtMilliseconds: 1
        )
        writerEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "c", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "d", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    func createRepository() async throws -> SQLiteJournalRepository {
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: scope
        )
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func openRepository() async throws -> SQLiteJournalRepository {
        let store = try await JournalManagedStore.open(at: databaseURL)
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func createAndTrashEntry(
        index: Int,
        repository: SQLiteJournalRepository
    ) async throws -> VersionedEntry {
        let entryID = self.entryID(index)
        let created = try appliedEntry(
            await repository.create(
                try createCommand(
                    operation: index,
                    entryID: entryID,
                    title: "Private \(index)",
                    body: "Private body \(index)"
                )
            )
        )
        return try lifecycleEntry(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: operationID(10 + index),
                    entryID: entryID,
                    expectedVersionToken: created.versionToken,
                    action: .moveToTrash
                )
            )
        )
    }

    func createCommand(
        operation: Int,
        entryID: EntryID,
        title: String,
        body: String
    ) throws -> CreateEntryCommand {
        CreateEntryCommand(
            operationID: operationID(operation),
            entryID: entryID,
            locator: try StorageLocator.current(
                entryID: entryID,
                dateString: "2026-07-22"
            ),
            title: title,
            body: body
        )
    }

    func permanentBatchStoreCommand(
        operation: Int,
        entries: [VersionedEntry]
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: scope.namespaceID,
            operationID: operationID(operation),
            semanticCommandDigest: digest("f"),
            changes: entries.compactMap { entry in
                guard let revision = entry.versionToken.managedRevision else {
                    return nil
                }
                return .tombstone(
                    entryID: entry.id,
                    expectedRevision: revision,
                    deletionSemantic: .permanent,
                    updatedAtMilliseconds: 20
                )
            },
            createdAtMilliseconds: 20
        )
    }

    func multiEntryCreateStoreCommand(
        operation: Int
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: scope.namespaceID,
            operationID: operationID(operation),
            semanticCommandDigest: digest("1"),
            changes: [1, 2].map { index in
                .snapshot(
                    entryID: entryID(index),
                    expectedRevision: nil,
                    snapshot: try! snapshot(
                        title: "historical-secret-title-\(index)",
                        body: "historical-secret-body-\(index)",
                        updatedAtMilliseconds: 1
                    )
                )
            },
            createdAtMilliseconds: 1
        )
    }

    func addConcurrentBranch(
        entryID: EntryID,
        initialRevision: ManagedHeadRevision
    ) async throws -> [String] {
        let operationID = self.operationID(2)
        let snapshot = try snapshot(
            title: "Concurrent secret",
            body: "Concurrent secret body",
            updatedAtMilliseconds: 2
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: digest("2"),
            parentEventHashes: [],
            operationEntryIDs: nil,
            writerEvidence: writerEvidence,
            snapshot: snapshot
        )
        let bytes = try event.canonicalJSONData()
        let heads = [initialRevision.selectedHeadHash, event.selfHash].sorted()
        let store = try await JournalManagedStore.open(at: databaseURL)
        _ = try await store.applyCanonicalManaged(
            JournalManagedStoreMutation(
                namespaceID: scope.namespaceID,
                operationID: operationID.uuidString.lowercased(),
                semanticDigest: digest("2"),
                canonicalManifest: bytes,
                members: [
                    JournalManagedStoreMutation.Member(
                        entryID: entryID.description,
                        eventHash: event.selfHash,
                        canonicalEvent: bytes,
                        parentHashes: [],
                        completeHeadSetDigest: headSetDigest(heads),
                        title: snapshot.title,
                        body: snapshot.body,
                        createdAtMilliseconds: snapshot.createdAtMilliseconds,
                        createdAtProvenance: snapshot.createdAtProvenance,
                        updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                        isStarred: snapshot.isStarred,
                        lifecycleState: 0,
                        conflictState: 1,
                        projectionGeneration: 2,
                        exportTargetDigest: digest("e")
                    ),
                ],
                syncChangeID: "batch-purge-conflict-branch",
                syncLogicalKind: 0,
                syncLogicalDigest: digest("f"),
                createdAtMilliseconds: 2
            )
        )
        await store.close()
        return heads
    }

    func snapshot(
        title: String,
        body: String,
        updatedAtMilliseconds: Int64
    ) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: title,
            body: body,
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: updatedAtMilliseconds,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
    }

    func evidence() throws -> ManagedBatchPurgeEvidence {
        let database = try ManagedBatchPurgeDatabase(
            url: databaseURL,
            readOnly: true
        )
        defer { database.close() }
        return try database.evidence()
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(String(format: "99000000-0000-4000-8000-%012d", value))
    }

    func operationID(_ value: Int) -> UUID {
        UUID(
            uuidString: String(
                format: "9A000000-0000-4000-8000-%012d",
                value
            )
        )!
    }

    func digest(_ value: Character) -> String {
        String(repeating: value, count: 64)
    }

    func headSetDigest(_ hashes: [String]) -> String {
        var data = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(Data(hash.utf8))
        }
        var scoped = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped).map {
            String(format: "%02x", $0)
        }.joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private struct ManagedBatchPurgeEvidence: Equatable {
    let operations: String
    let events: String
    let members: String
    let projections: String
    let fences: String
    let manifests: String
    let reachability: String
    let outboxes: String
}

private final class ManagedBatchPurgeDatabase {
    private var database: OpaquePointer?

    init(url: URL, readOnly: Bool) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(
            url.path,
            &database,
            flags | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw ManagedBatchPurgeDatabaseError.open
        }
    }

    deinit {
        close()
    }

    func evidence() throws -> ManagedBatchPurgeEvidence {
        try ManagedBatchPurgeEvidence(
            operations: text(
                "SELECT COALESCE(group_concat(piece, '|'), '') FROM (SELECT operation_id || ':' || hex(canonical_manifest) || ':' || semantic_digest || ':' || completeness_state AS piece FROM operations ORDER BY operation_id)"
            ),
            events: text(
                "SELECT COALESCE(group_concat(piece, '|'), '') FROM (SELECT event_hash || ':' || node_kind || ':' || COALESCE(hex(canonical_event), '') || ':' || COALESCE(hex(canonical_stub), '') || ':' || COALESCE(purge_id, '') AS piece FROM event_nodes ORDER BY event_hash)"
            ),
            members: text(
                "SELECT COALESCE(group_concat(piece, '|'), '') FROM (SELECT operation_id || ':' || entry_id || ':' || event_hash AS piece FROM operation_members ORDER BY operation_id, entry_id)"
            ),
            projections: text(
                "SELECT COALESCE(group_concat(piece, '|'), '') FROM (SELECT entry_id || ':' || lifecycle_state || ':' || COALESCE(selected_event_hash, '') || ':' || title || ':' || body AS piece FROM entry_projection ORDER BY entry_id)"
            ),
            fences: text(
                "SELECT COALESCE(group_concat(piece, '|'), '') FROM (SELECT entry_id || ':' || purge_id || ':' || hex(canonical_fence) AS piece FROM purge_fences ORDER BY entry_id)"
            ),
            manifests: text(
                "SELECT COALESCE(group_concat(piece, '|'), '') FROM (SELECT entry_id || ':' || original_event_hash || ':' || purge_id || ':' || hex(canonical_manifest) AS piece FROM redaction_manifests ORDER BY entry_id, original_event_hash)"
            ),
            reachability: text(
                "SELECT COALESCE(group_concat(piece, '|'), '') FROM (SELECT entry_id || ':' || purge_id || ':' || copy_kind || ':' || copy_digest AS piece FROM purge_reachability ORDER BY entry_id, purge_id, copy_kind, copy_digest)"
            ),
            outboxes: text(
                "SELECT (SELECT COUNT(*) FROM sync_outbox) || ':' || (SELECT COUNT(*) FROM export_outbox)"
            )
        )
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedBatchPurgeDatabaseError.query
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw ManagedBatchPurgeDatabaseError.query
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedBatchPurgeDatabaseError.query
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw ManagedBatchPurgeDatabaseError.query
        }
        return String(cString: value)
    }

    func data(_ sql: String) throws -> Data {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedBatchPurgeDatabaseError.query
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw ManagedBatchPurgeDatabaseError.query
        }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else {
            return Data()
        }
        return Data(bytes: bytes, count: count)
    }

    func close() {
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
    }
}

private enum ManagedBatchPurgeDatabaseError: Error {
    case open
    case query
}

private func appliedEntry(
    _ result: RepositoryResult<VersionedEntry>
) throws -> VersionedEntry {
    guard case .applied(_, let value) = result else {
        throw ManagedBatchPurgeAssertionError.expectedApplied
    }
    return value
}

private func lifecycleEntry(
    _ result: RepositoryResult<LifecycleValue>
) throws -> VersionedEntry {
    guard case .applied(_, .entry(let value)) = result else {
        throw ManagedBatchPurgeAssertionError.expectedApplied
    }
    return value
}

@discardableResult
private func assertDeletedBatch(
    _ result: RepositoryResult<[LifecycleValue]>,
    expectedOperationID: UUID,
    expectedEntryIDs: [EntryID],
    alreadyApplied: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) -> Bool {
    let values: [LifecycleValue]
    switch (alreadyApplied, result) {
    case (false, .applied(let operationID, let appliedValues)),
         (true, .alreadyApplied(let operationID, let appliedValues)):
        XCTAssertEqual(operationID, expectedOperationID, file: file, line: line)
        values = appliedValues
    default:
        XCTFail("Unexpected batch purge result", file: file, line: line)
        return false
    }
    XCTAssertEqual(
        values,
        expectedEntryIDs.map(LifecycleValue.deleted),
        file: file,
        line: line
    )
    return true
}

@discardableResult
private func assertDeletedLifecycle(
    _ result: RepositoryResult<LifecycleValue>,
    operationID: UUID,
    entryID: EntryID,
    alreadyApplied: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) -> Bool {
    switch (alreadyApplied, result) {
    case (false, .applied(let actualOperationID, .deleted(let actualEntryID))),
         (true, .alreadyApplied(let actualOperationID, .deleted(let actualEntryID))):
        XCTAssertEqual(actualOperationID, operationID, file: file, line: line)
        XCTAssertEqual(actualEntryID, entryID, file: file, line: line)
    default:
        XCTFail("Unexpected permanent deletion result", file: file, line: line)
        return false
    }
    return true
}

private func assertRejected<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    code: RepositoryRejection.Code,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .rejected(_, let error) = result else {
        return XCTFail("Expected rejected result", file: file, line: line)
    }
    XCTAssertEqual(error.code, code, file: file, line: line)
}

private enum ManagedBatchPurgeAssertionError: Error {
    case expectedApplied
}
