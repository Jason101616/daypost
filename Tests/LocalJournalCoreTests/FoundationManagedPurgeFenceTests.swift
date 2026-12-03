import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedPurgeFenceTests: XCTestCase {
    func testPermanentDeleteAtomicallyCommitsFenceRedactionReachabilityAndDraftFloor() async throws {
        let fixture = try ManagedPurgeFenceFixture(label: "atomic-purge")
        defer { fixture.remove() }
        let created = try await fixture.createEntry()
        try fixture.seedBoundDraft(baseRevision: created)

        var repository = try await fixture.openRepository()
        do {
            _ = try await repository.commit(
                fixture.permanentDeleteCommand(revision: created),
                failurePoint: .beforeCommit
            )
            XCTFail("The injected purge transaction must roll back.")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .injectedTransactionFailure(.beforeCommit)
            )
        }
        await repository.close()

        var database = try ManagedPurgeRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM purge_fences"), 0)
        XCTAssertEqual(
            try database.integer(
                "SELECT lifecycle_state FROM entry_projection WHERE entry_id = '\(fixture.entryID.description)'"
            ),
            0
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT discard_floor FROM protected_draft_state WHERE draft_id = '\(fixture.draftID)'"
            ),
            0
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM protected_draft_generations WHERE canonical_payload IS NOT NULL"
            ),
            1
        )
        database.close()

        repository = try await fixture.openRepository()
        let outcome = try await repository.commit(
            fixture.permanentDeleteCommand(revision: created)
        )
        XCTAssertEqual(outcome.outcome, .committed)
        await repository.close()

        database = try ManagedPurgeRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM purge_fences"), 1)
        let purgeID = try database.text(
            "SELECT purge_id FROM purge_fences WHERE entry_id = '\(fixture.entryID.description)'"
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM redaction_manifests WHERE entry_id = '\(fixture.entryID.description)'"
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM event_nodes
                WHERE event_hash = '\(created.selectedHeadHash)'
                  AND node_kind = 1
                  AND canonical_event IS NULL
                  AND canonical_stub IS NOT NULL
                  AND purge_id = '\(purgeID)'
                """
            ),
            1
        )
        XCTAssertGreaterThanOrEqual(
            try database.integer(
                "SELECT COUNT(*) FROM purge_reachability WHERE entry_id = '\(fixture.entryID.description)' AND purge_id = '\(purgeID)'"
            ),
            2,
            "The known event and bound draft copies must both be inventoried."
        )
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM entry_projection
                WHERE entry_id = '\(fixture.entryID.description)'
                  AND lifecycle_state = 2 AND title = '' AND body = ''
                """
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM protected_draft_state
                WHERE draft_id = '\(fixture.draftID)'
                  AND discard_floor = \(fixture.draftGeneration)
                  AND lifecycle_state != 0
                """
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM protected_draft_generations
                WHERE draft_id = '\(fixture.draftID)'
                  AND generation = \(fixture.draftGeneration)
                  AND payload_state = 1
                  AND canonical_payload IS NULL
                  AND purge_id = '\(purgeID)'
                """
            ),
            1
        )
    }

    func testDelayedPreFenceEditIsQuarantinedRegisteredAndNeverVisible() async throws {
        let fixture = try ManagedPurgeFenceFixture(label: "delayed-edit")
        defer { fixture.remove() }
        let created = try await fixture.createEntry()
        let repository = try await fixture.openRepository()
        _ = try await repository.commit(fixture.permanentDeleteCommand(revision: created))
        await repository.close()

        let delayed = try fixture.delayedPreFenceMutation(parentRevision: created)
        let store = try await JournalManagedStore.open(at: fixture.databaseURL)
        do {
            _ = try await store.applyCanonicalManaged(delayed)
        } catch {
            // Rejecting the canonical apply is valid only if durable quarantine
            // evidence is still registered below.
        }
        await store.close()

        let database = try ManagedPurgeRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM event_nodes WHERE event_hash = '\(delayed.members[0].eventHash)'"
            ),
            0,
            "A delayed pre-fence edit must not join the canonical graph."
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM entry_head_candidates WHERE event_hash = '\(delayed.members[0].eventHash)'"
            ),
            0
        )
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM entry_projection
                WHERE entry_id = '\(fixture.entryID.description)'
                  AND lifecycle_state = 2 AND title = '' AND body = ''
                """
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM purge_reachability
                WHERE entry_id = '\(fixture.entryID.description)'
                  AND copy_digest = '\(delayed.members[0].eventHash)'
                """
            ),
            1,
            "The quarantined edit must have a content-free, purge-bound reachability record."
        )
    }

    func testRedactedNodeWithoutExactFenceOrManifestFailsClosedOnReopen() async throws {
        for missingEvidence in ["manifest", "fence"] {
            let fixture = try ManagedPurgeFenceFixture(
                label: "missing-redaction-\(missingEvidence)"
            )
            defer { fixture.remove() }
            let created = try await fixture.createEntry()
            let repository = try await fixture.openRepository()
            _ = try await repository.commit(fixture.permanentDeleteCommand(revision: created))
            await repository.close()

            let database = try ManagedPurgeRawDatabase(
                url: fixture.databaseURL,
                enforceForeignKeys: false
            )
            if missingEvidence == "manifest" {
                try database.execute(
                    "DELETE FROM redaction_manifests WHERE original_event_hash = '\(created.selectedHeadHash)'"
                )
            } else {
                try database.execute(
                    "DELETE FROM purge_fences WHERE entry_id = '\(fixture.entryID.description)'"
                )
            }
            database.close()

            do {
                let unexpected = try await JournalManagedStore.open(at: fixture.databaseURL)
                await unexpected.close()
                XCTFail("A redacted node missing its exact \(missingEvidence) must fail closed.")
            } catch {
                XCTAssertFalse(
                    String(describing: error).contains(fixture.rootURL.path),
                    "Integrity errors must remain content- and path-free."
                )
            }
        }
    }

    func testPurgeDominatedDraftCannotPromoteEvenAfterDirectStateCorruption() async throws {
        let fixture = try ManagedPurgeFenceFixture(label: "draft-promotion-fence")
        defer { fixture.remove() }
        let created = try await fixture.createEntry()
        try fixture.seedBoundDraft(baseRevision: created)
        let repository = try await fixture.openRepository()
        _ = try await repository.commit(fixture.permanentDeleteCommand(revision: created))
        await repository.close()

        let database = try ManagedPurgeRawDatabase(
            url: fixture.databaseURL,
            enforceForeignKeys: false
        )
        var corruptionCommitted = false
        do {
            try database.execute("BEGIN IMMEDIATE")
            try database.execute(
                """
                UPDATE protected_draft_generations
                SET payload_state = 2, canonical_payload = NULL, purge_id = NULL
                WHERE draft_id = '\(fixture.draftID)'
                  AND generation = \(fixture.draftGeneration)
                """
            )
            try database.execute(
                """
                INSERT INTO draft_promotions (
                    namespace_id, draft_id, generation, entry_id,
                    operation_id, event_hash, canonical_receipt, promoted_at_ms
                ) VALUES (
                    '\(fixture.namespaceID)', '\(fixture.draftID)',
                    \(fixture.draftGeneration), '\(fixture.entryID.description)',
                    '\(created.operationID.uuidString.lowercased())',
                    '\(created.selectedHeadHash)', X'70757267652D646F6D696E61746564', 10
                )
                """
            )
            try database.execute("COMMIT")
            corruptionCommitted = true
        } catch {
            try? database.execute("ROLLBACK")
        }
        database.close()

        if corruptionCommitted {
            do {
                let unexpected = try await JournalManagedStore.open(at: fixture.databaseURL)
                await unexpected.close()
                XCTFail("A purge-dominated draft promotion must fail the mandatory open audit.")
            } catch {
                XCTAssertFalse(String(describing: error).contains(fixture.rootURL.path))
            }
        } else {
            let reopened = try await JournalManagedStore.open(at: fixture.databaseURL)
            let active = try await reopened.projectionWindow(lifecycleState: 0, limit: 10)
            XCTAssertTrue(active.summaries.isEmpty)
            await reopened.close()
        }
    }
}

private struct ManagedPurgeFenceFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let entryID = try! EntryID("91000000-0000-4000-8000-000000000001")
    let draftID = "task-owned-draft"
    let draftGeneration: Int64 = 7

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-purge-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    var writerEvidence: JournalManagedWriterEvidence {
        .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "c", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    func createEntry() async throws -> ManagedHeadRevision {
        let scope = JournalManagedStoreScope(
            namespaceID: namespaceID,
            localStoreID: "task-owned-\(UUID().uuidString)",
            migrationEpoch: "task-owned-purge-epoch",
            createdAtMilliseconds: 1
        )
        let store = try await JournalManagedStore.create(at: databaseURL, scope: scope)
        let repository = SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
        let result = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                namespaceID: namespaceID,
                operationID: operationID(1),
                semanticCommandDigest: digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: try snapshot(title: "Private title", body: "Private body")
                    ),
                ],
                createdAtMilliseconds: 1
            )
        )
        await repository.close()
        return try XCTUnwrap(result.revisions.first)
    }

    func openRepository() async throws -> SQLiteJournalRepository {
        let store = try await JournalManagedStore.open(at: databaseURL)
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func permanentDeleteCommand(
        revision: ManagedHeadRevision
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: namespaceID,
            operationID: operationID(2),
            semanticCommandDigest: digest("2"),
            changes: [
                .tombstone(
                    entryID: entryID,
                    expectedRevision: revision,
                    deletionSemantic: .permanent,
                    updatedAtMilliseconds: 2
                ),
            ],
            createdAtMilliseconds: 2
        )
    }

    func delayedPreFenceMutation(
        parentRevision: ManagedHeadRevision
    ) throws -> JournalManagedStoreMutation {
        let operationID = operationID(3)
        let semanticDigest = digest("3")
        let snapshot = try snapshot(
            title: "Delayed private title",
            body: "Delayed private body",
            updatedAtMilliseconds: 3
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: [parentRevision.selectedHeadHash],
            operationEntryIDs: nil,
            writerEvidence: writerEvidence,
            snapshot: snapshot
        )
        let canonicalEvent = try event.canonicalJSONData()
        return JournalManagedStoreMutation(
            namespaceID: namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonicalEvent,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvent,
                    parentHashes: event.parentEventHashes,
                    completeHeadSetDigest: headSetDigest([event.selfHash]),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 3,
                    exportTargetDigest: digest("e")
                ),
            ],
            syncChangeID: "delayed-pre-fence-edit",
            syncLogicalKind: 0,
            syncLogicalDigest: digest("d"),
            createdAtMilliseconds: 3
        )
    }

    func seedBoundDraft(baseRevision: ManagedHeadRevision) throws {
        let database = try ManagedPurgeRawDatabase(url: databaseURL)
        defer { database.close() }
        try database.execute(
            """
            INSERT INTO protected_draft_generations (
                namespace_id, draft_id, generation, entry_id,
                base_head_set_digest, payload_state, canonical_payload,
                purge_id, created_at_ms, updated_at_ms
            ) VALUES (
                '\(namespaceID)', '\(draftID)', \(draftGeneration),
                '\(entryID.description)', '\(baseRevision.completeHeadSetDigest)',
                0, X'7461736B2D6F776E65642D6472616674', NULL, 1, 1
            )
            """
        )
        try database.execute(
            """
            INSERT INTO protected_draft_state (
                namespace_id, draft_id, current_generation,
                discard_floor, lifecycle_state, updated_at_ms
            ) VALUES (
                '\(namespaceID)', '\(draftID)', \(draftGeneration), 0, 0, 1
            )
            """
        )
    }

    func snapshot(
        title: String,
        body: String,
        updatedAtMilliseconds: Int64 = 1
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

    func operationID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "92000000-0000-4000-8000-%012d", value))!
    }

    func digest(_ value: Character) -> String {
        String(repeating: value, count: 64)
    }

    func headSetDigest(_ hashes: [String]) -> String {
        var payload = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { payload.append(contentsOf: $0) }
            payload.append(Data(hash.utf8))
        }
        var scoped = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        scoped.append(0)
        scoped.append(payload)
        return SHA256.hash(data: scoped).map { String(format: "%02x", $0) }.joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class ManagedPurgeRawDatabase {
    private var database: OpaquePointer?

    init(url: URL, enforceForeignKeys: Bool = true) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else {
            throw NSError(domain: "FoundationManagedPurgeFenceTests", code: 1)
        }
        sqlite3_extended_result_codes(database, 1)
        if enforceForeignKeys,
           sqlite3_exec(database, "PRAGMA foreign_keys = ON", nil, nil, nil) != SQLITE_OK {
            throw NSError(domain: "FoundationManagedPurgeFenceTests", code: 2)
        }
    }

    func execute(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationManagedPurgeFenceTests",
                code: Int(database.map(sqlite3_extended_errcode) ?? SQLITE_MISUSE)
            )
        }
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedPurgeFenceTests", code: 3)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationManagedPurgeFenceTests", code: 4)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedPurgeFenceTests", code: 5)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw NSError(domain: "FoundationManagedPurgeFenceTests", code: 6)
        }
        return String(cString: value)
    }

    func close() {
        guard let database else { return }
        sqlite3_close_v2(database)
        self.database = nil
    }

    deinit {
        close()
    }
}
