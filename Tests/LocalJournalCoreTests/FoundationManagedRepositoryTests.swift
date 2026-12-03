import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedRepositoryTests: XCTestCase {
    func testManagedHeadRevisionRoundTripsAsDistinctVersionToken() throws {
        let entryID = EntryID(
            rawValue: UUID(
                uuidString: "41000000-0000-4000-8000-000000000001"
            )!
        )
        let operationID = UUID(
            uuidString: "41000000-0000-4000-8000-000000000002"
        )!
        let revision = try ManagedHeadRevision(
            entryID: entryID,
            selectedHeadHash: String(repeating: "a", count: 64),
            completeHeadSetDigest: String(repeating: "b", count: 64),
            operationID: operationID
        )
        let token = JournalVersionToken.managedHead(revision)

        let encoded = try JSONEncoder().encode(token)
        let decoded = try JSONDecoder().decode(
            JournalVersionToken.self,
            from: encoded
        )

        XCTAssertEqual(decoded, token)
        XCTAssertEqual(decoded.entryID, entryID)
        XCTAssertNil(decoded.legacyRevision)
        XCTAssertEqual(decoded.managedRevision, revision)
    }

    func testLegacyPairCompatibilityAccessorNeverReinterpretsDigest() throws {
        let entryID = EntryID(
            rawValue: UUID(
                uuidString: "42000000-0000-4000-8000-000000000001"
            )!
        )
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let revision = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: String(repeating: "c", count: 64)
        )
        let token = JournalVersionToken.legacyPair(revision)

        XCTAssertEqual(token.entryID, entryID)
        XCTAssertEqual(token.legacyRevision, revision)
        XCTAssertNil(token.managedRevision)
        XCTAssertEqual(
            token.legacyRevision?.observedDigest,
            String(repeating: "c", count: 64)
        )
    }

    func testManagedHeadRevisionRejectsNonCanonicalDigests() throws {
        let entryID = EntryID()
        let operationID = UUID()

        XCTAssertThrowsError(
            try ManagedHeadRevision(
                entryID: entryID,
                selectedHeadHash: String(repeating: "A", count: 64),
                completeHeadSetDigest: String(repeating: "b", count: 64),
                operationID: operationID
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalVersionTokenError,
                .invalidSelectedHeadHash
            )
        }
        XCTAssertThrowsError(
            try ManagedHeadRevision(
                entryID: entryID,
                selectedHeadHash: String(repeating: "a", count: 64),
                completeHeadSetDigest: "not-a-digest",
                operationID: operationID
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalVersionTokenError,
                .invalidCompleteHeadSetDigest
            )
        }
    }

    func testManagedHeadRevisionDecodeFailsClosedOnInvalidDigest() throws {
        let entryID = EntryID(
            rawValue: UUID(
                uuidString: "43000000-0000-4000-8000-000000000001"
            )!
        )
        let operationID = UUID(
            uuidString: "43000000-0000-4000-8000-000000000002"
        )!
        let invalid = """
        {
          "entryID":"\(entryID.description)",
          "selectedHeadHash":"invalid",
          "completeHeadSetDigest":"\(String(repeating: "d", count: 64))",
          "operationID":"\(operationID.uuidString)"
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(
            try JSONDecoder().decode(ManagedHeadRevision.self, from: invalid)
        )
    }

    func testManagedCreateExactRetryAndSemanticMismatch() async throws {
        let fixture = try ManagedRepositoryFixture(label: "create-retry")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let snapshot = try fixture.snapshot(title: "First", body: "Body 1")
        let command = SQLiteManagedRepositoryCommand(
            operationID: fixture.operationID(1),
            semanticCommandDigest: fixture.digest("1"),
            changes: [
                .snapshot(
                    entryID: entryID,
                    expectedRevision: nil,
                    snapshot: snapshot
                ),
            ]
        )

        let first = try await repository.commit(command)
        let retry = try await repository.commit(command)
        let loaded = try await repository.managedEntry(id: entryID)

        XCTAssertEqual(first.outcome, .committed)
        XCTAssertEqual(retry.outcome, .alreadyCommitted)
        XCTAssertEqual(first.revisions, retry.revisions)
        XCTAssertEqual(loaded.snapshot, snapshot)
        XCTAssertEqual(loaded.revision, first.revisions[0])

        let mismatch = SQLiteManagedRepositoryCommand(
            operationID: command.operationID,
            semanticCommandDigest: fixture.digest("2"),
            changes: command.changes
        )
        do {
            _ = try await repository.commit(mismatch)
            XCTFail("Expected operation semantic mismatch")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationSemanticDigestMismatch
            )
        }
        await repository.close()
    }

    func testManagedUpdateFaultIsAtomicThenCommitsAgainstExactHeads() async throws {
        let fixture = try ManagedRepositoryFixture(label: "update-atomic")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(1),
                semanticCommandDigest: fixture.digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: try fixture.snapshot(title: "Before", body: "Before")
                    ),
                ]
            )
        )
        let expected = created.revisions[0]
        let update = SQLiteManagedRepositoryCommand(
            operationID: fixture.operationID(2),
            semanticCommandDigest: fixture.digest("2"),
            changes: [
                .snapshot(
                    entryID: entryID,
                    expectedRevision: expected,
                    snapshot: try fixture.snapshot(title: "After", body: "After")
                ),
            ]
        )

        do {
            _ = try await repository.commit(update, failurePoint: .afterProjections)
            XCTFail("Expected injected store failure")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .injectedTransactionFailure(.afterProjections)
            )
        }
        let afterFailure = try await repository.managedEntry(id: entryID)
        XCTAssertEqual(afterFailure.snapshot.body, "Before")

        let committed = try await repository.commit(update)
        XCTAssertEqual(committed.outcome, .committed)
        let afterCommit = try await repository.managedEntry(id: entryID)
        XCTAssertEqual(afterCommit.snapshot.body, "After")
        await repository.close()
    }

    func testExactRetryAfterLaterOperationReturnsOriginalRevisionAndPreservesLatestProjection() async throws {
        let fixture = try ManagedRepositoryFixture(label: "historical-retry")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let firstCommand = SQLiteManagedRepositoryCommand(
            operationID: fixture.operationID(1),
            semanticCommandDigest: fixture.digest("1"),
            changes: [
                .snapshot(
                    entryID: entryID,
                    expectedRevision: nil,
                    snapshot: try fixture.snapshot(title: "First", body: "First")
                ),
            ]
        )
        let first = try await repository.commit(firstCommand)
        let second = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(2),
                semanticCommandDigest: fixture.digest("2"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: first.revisions[0],
                        snapshot: try fixture.snapshot(
                            title: "Second",
                            body: "Second",
                            updatedAtMilliseconds: 2
                        )
                    ),
                ]
            )
        )

        let historicalRetry = try await repository.commit(firstCommand)
        let current = try await repository.managedEntry(id: entryID)

        XCTAssertEqual(historicalRetry.outcome, .alreadyCommitted)
        XCTAssertEqual(historicalRetry.revisions, first.revisions)
        XCTAssertNotEqual(historicalRetry.revisions, second.revisions)
        XCTAssertEqual(current.snapshot.body, "Second")
        XCTAssertEqual(current.revision, second.revisions[0])
        await repository.close()
    }

    func testUnknownCreatedAtRoundTripsAsNullWithClosedProvenanceAfterRestart() async throws {
        let fixture = try ManagedRepositoryFixture(label: "unknown-created-at")
        defer { fixture.remove() }
        var repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let unknownSnapshot = try fixture.snapshot(
            title: "Imported",
            body: "Creation time unavailable",
            createdAtMilliseconds: nil,
            createdAtProvenance: .unknown
        )
        _ = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(1),
                semanticCommandDigest: fixture.digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: unknownSnapshot
                    ),
                ]
            )
        )
        let loaded = try await repository.managedEntry(id: entryID)
        let window = try await repository.timelineWindow(limit: 10)
        XCTAssertNil(loaded.snapshot.createdAtMilliseconds)
        XCTAssertEqual(loaded.snapshot.createdAtProvenance, .unknown)
        XCTAssertNil(window.summaries.first?.createdAtMilliseconds)
        XCTAssertEqual(window.summaries.first?.createdAtProvenance, .unknown)
        await repository.close()

        repository = try await fixture.openRepository()
        let reopened = try await repository.managedEntry(id: entryID)
        let reopenedWindow = try await repository.timelineWindow(limit: 10)
        XCTAssertNil(reopened.snapshot.createdAtMilliseconds)
        XCTAssertEqual(reopened.snapshot.createdAtProvenance, .unknown)
        XCTAssertNil(reopenedWindow.summaries.first?.createdAtMilliseconds)
        XCTAssertEqual(reopenedWindow.summaries.first?.createdAtProvenance, .unknown)
        await repository.close()
    }

    func testManagedBatchLifecycleIsOneCompleteOperation() async throws {
        let fixture = try ManagedRepositoryFixture(label: "batch")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let firstID = fixture.entryID(1)
        let secondID = fixture.entryID(2)
        let initial = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(1),
                semanticCommandDigest: fixture.digest("1"),
                changes: [
                    .snapshot(
                        entryID: firstID,
                        expectedRevision: nil,
                        snapshot: try fixture.snapshot(title: "A", body: "A")
                    ),
                    .snapshot(
                        entryID: secondID,
                        expectedRevision: nil,
                        snapshot: try fixture.snapshot(title: "B", body: "B")
                    ),
                ]
            )
        )
        let byID = Dictionary(uniqueKeysWithValues: initial.revisions.map { ($0.entryID, $0) })
        let trashed = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(2),
                semanticCommandDigest: fixture.digest("2"),
                changes: [
                    .snapshot(
                        entryID: firstID,
                        expectedRevision: byID[firstID],
                        snapshot: try fixture.snapshot(
                            title: "A",
                            body: "A",
                            isTrashed: true,
                            updatedAtMilliseconds: 2
                        )
                    ),
                    .snapshot(
                        entryID: secondID,
                        expectedRevision: byID[secondID],
                        snapshot: try fixture.snapshot(
                            title: "B",
                            body: "B",
                            isTrashed: true,
                            updatedAtMilliseconds: 2
                        )
                    ),
                ]
            )
        )

        let active = try await repository.timelineWindow(lifecycleState: 0, limit: 10)
        let trash = try await repository.timelineWindow(lifecycleState: 1, limit: 10)
        let status = try await repository.operationStatus(fixture.operationID(2))
        XCTAssertEqual(trashed.revisions.count, 2)
        XCTAssertTrue(active.summaries.isEmpty)
        XCTAssertEqual(trash.summaries.count, 2)
        XCTAssertEqual(status, .complete(expectedMembers: 2, actualMembers: 2))
        await repository.close()
    }

    func testTombstoneCommandConsumesExactRevisionAndExposesOnlyDeletionProjection() async throws {
        let fixture = try ManagedRepositoryFixture(label: "tombstone")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(1),
                semanticCommandDigest: fixture.digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: try fixture.snapshot(title: "Before", body: "Body")
                    ),
                ]
            )
        )
        let tombstoned = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(2),
                semanticCommandDigest: fixture.digest("2"),
                changes: [
                    .tombstone(
                        entryID: entryID,
                        expectedRevision: created.revisions[0],
                        deletionSemantic: .trash,
                        updatedAtMilliseconds: 2
                    ),
                ]
            )
        )

        XCTAssertEqual(tombstoned.outcome, .committed)
        let active = try await repository.timelineWindow(lifecycleState: 0, limit: 10)
        let trash = try await repository.timelineWindow(lifecycleState: 1, limit: 10)
        XCTAssertTrue(active.summaries.isEmpty)
        XCTAssertEqual(trash.summaries.count, 1)
        XCTAssertEqual(trash.summaries[0].title, "")
        XCTAssertNil(trash.summaries[0].createdAtMilliseconds)
        XCTAssertEqual(trash.summaries[0].createdAtProvenance, .unknown)
        do {
            _ = try await repository.managedEntry(id: entryID)
            XCTFail("A tombstone must not be exposed as a snapshot")
        } catch {
            XCTAssertEqual(error as? SQLiteJournalRepositoryError, .entryNotFound)
        }

        let staleTombstone = SQLiteManagedRepositoryCommand(
            operationID: fixture.operationID(3),
            semanticCommandDigest: fixture.digest("3"),
            changes: [
                .tombstone(
                    entryID: entryID,
                    expectedRevision: created.revisions[0],
                    deletionSemantic: .permanent,
                    updatedAtMilliseconds: 3
                ),
            ]
        )
        do {
            _ = try await repository.commit(staleTombstone)
            XCTFail("Expected stale tombstone revision conflict")
        } catch {
            XCTAssertEqual(error as? SQLiteJournalRepositoryError, .revisionConflict)
        }
        await repository.close()
    }

    func testResolveSnapshotRequiresCompleteConflictHeadSetAndConsumesEveryParent() async throws {
        let fixture = try ManagedRepositoryFixture(label: "resolve-conflict")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let entryID = fixture.entryID(1)
        let initial = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(1),
                semanticCommandDigest: fixture.digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: try fixture.snapshot(title: "Initial", body: "Initial")
                    ),
                ]
            )
        )

        let branchOperationID = fixture.operationID(2)
        let branchSnapshot = try fixture.snapshot(
            title: "Concurrent",
            body: "Concurrent",
            updatedAtMilliseconds: 2
        )
        let branchEvent = try JournalManagedEventV1.snapshot(
            journalNamespaceID: fixture.scope.namespaceID,
            entryID: entryID,
            operationID: branchOperationID,
            semanticCommandDigest: fixture.digest("2"),
            parentEventHashes: [],
            operationEntryIDs: nil,
            writerEvidence: fixture.writerEvidence,
            snapshot: branchSnapshot
        )
        let branchBytes = try branchEvent.canonicalJSONData()
        let conflictHeads = [
            initial.revisions[0].selectedHeadHash,
            branchEvent.selfHash,
        ].sorted()
        let conflictDigest = fixture.headSetDigest(conflictHeads)
        _ = try await store.applyCanonicalManaged(
            JournalManagedStoreMutation(
                namespaceID: fixture.scope.namespaceID,
                operationID: branchOperationID.uuidString.lowercased(),
                semanticDigest: fixture.digest("2"),
                canonicalManifest: branchBytes,
                members: [
                    JournalManagedStoreMutation.Member(
                        entryID: entryID.description,
                        eventHash: branchEvent.selfHash,
                        canonicalEvent: branchBytes,
                        parentHashes: [],
                        completeHeadSetDigest: conflictDigest,
                        title: branchSnapshot.title,
                        body: branchSnapshot.body,
                        createdAtMilliseconds: branchSnapshot.createdAtMilliseconds,
                        createdAtProvenance: branchSnapshot.createdAtProvenance,
                        updatedAtMilliseconds: branchSnapshot.updatedAtMilliseconds,
                        isStarred: branchSnapshot.isStarred,
                        lifecycleState: 0,
                        conflictState: 1,
                        projectionGeneration: 2,
                        exportTargetDigest: fixture.hash("export")
                    ),
                ],
                syncChangeID: "branch-2",
                syncLogicalKind: 0,
                syncLogicalDigest: fixture.hash("sync-2"),
                createdAtMilliseconds: 2
            )
        )

        let resolvedSnapshot = try fixture.snapshot(
            title: "Resolved",
            body: "Resolved",
            updatedAtMilliseconds: 3
        )
        let badResolve = SQLiteManagedRepositoryCommand(
            operationID: fixture.operationID(3),
            semanticCommandDigest: fixture.digest("3"),
            changes: [
                .resolveSnapshot(
                    entryID: entryID,
                    expectedHeadHashes: conflictHeads,
                    expectedHeadSetDigest: fixture.hash("wrong-head-set"),
                    snapshot: resolvedSnapshot
                ),
            ]
        )
        do {
            _ = try await repository.commit(badResolve)
            XCTFail("Expected incomplete conflict CAS evidence to fail")
        } catch {
            XCTAssertEqual(error as? SQLiteJournalRepositoryError, .revisionConflict)
        }

        var exactResolve = badResolve
        exactResolve.changes = [
            .resolveSnapshot(
                entryID: entryID,
                expectedHeadHashes: conflictHeads,
                expectedHeadSetDigest: conflictDigest,
                snapshot: resolvedSnapshot
            ),
        ]
        let resolved = try await repository.commit(exactResolve)
        let remainingHeads = try await store.headEventHashes(entryID: entryID.description)
        let loaded = try await repository.managedEntry(id: entryID)
        XCTAssertEqual(resolved.outcome, .committed)
        XCTAssertEqual(remainingHeads, [resolved.revisions[0].selectedHeadHash])
        XCTAssertEqual(loaded.snapshot, resolvedSnapshot)
        XCTAssertEqual(loaded.revision, resolved.revisions[0])
        await repository.close()
    }

    func testCorruptCanonicalEventFailsClosedAndAckInboxSchemaIsVerified() async throws {
        let fixture = try ManagedRepositoryFixture(label: "codec-corruption")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let committed = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                operationID: fixture.operationID(1),
                semanticCommandDigest: fixture.digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: try fixture.snapshot(title: "Safe", body: "Canonical")
                    ),
                ]
            )
        )
        let ackInbox = try await repository.ackInboxIntegrity()
        XCTAssertEqual(
            ackInbox,
            .verified(
                mappingCount: 0,
                requiredComponentCount: 0,
                inboxCount: 0,
                acknowledgementCount: 0,
                engineStateCount: 0
            )
        )

        try corruptEvent(
            at: fixture.databaseURL,
            eventHash: committed.revisions[0].selectedHeadHash
        )
        do {
            _ = try await repository.managedEntry(id: entryID)
            XCTFail("Expected canonical event decode rejection")
        } catch {
            XCTAssertEqual(error as? SQLiteJournalRepositoryError, .invalidCanonicalEvent)
        }
        await repository.close()
    }
}

private struct ManagedRepositoryFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-repository-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "fixture-store-\(UUID().uuidString)",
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

    func createRepository() async throws -> SQLiteJournalRepository {
        let store = try await createStore()
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func openRepository() async throws -> SQLiteJournalRepository {
        let store = try await JournalManagedStore.open(at: databaseURL)
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(String(format: "51000000-0000-4000-8000-%012d", value))
    }

    func operationID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "52000000-0000-4000-8000-%012d", value))!
    }

    func digest(_ value: Character) -> String {
        String(repeating: value, count: 64)
    }

    func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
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
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func snapshot(
        title: String,
        body: String,
        isTrashed: Bool = false,
        createdAtMilliseconds: Int64? = 1,
        createdAtProvenance: JournalManagedCreatedAtProvenance = .nativeManagedCreate,
        updatedAtMilliseconds: Int64 = 1
    ) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: title,
            body: body,
            isStarred: false,
            isTrashed: isTrashed,
            createdAtMilliseconds: createdAtMilliseconds,
            createdAtProvenance: createdAtProvenance,
            updatedAtMilliseconds: updatedAtMilliseconds,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private func corruptEvent(at url: URL, eventHash: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationManagedRepositoryTests", code: 1)
    }
    defer { sqlite3_close(database) }
    let sql = "UPDATE event_nodes SET canonical_event = X'00' WHERE event_hash = ?"
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw NSError(domain: "FoundationManagedRepositoryTests", code: 2)
    }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, eventHash, -1, SQLITE_TRANSIENT_REPOSITORY_TEST)
    guard sqlite3_step(statement) == SQLITE_DONE else {
        throw NSError(domain: "FoundationManagedRepositoryTests", code: 3)
    }
}

private let SQLITE_TRANSIENT_REPOSITORY_TEST = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
