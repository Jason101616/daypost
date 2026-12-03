import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedDraftPromotionTests: XCTestCase {
    func testPromotionAtomicallyCommitsManagedEventReceiptAndPayloadRelease() async throws {
        let fixture = try ManagedDraftPromotionFixture(label: "atomic-success")
        defer { fixture.remove() }
        try await fixture.initialize()
        try fixture.seedProtectedDraft(baseHeadSetDigest: nil)

        let store = try await fixture.openStore()
        let outcome = try await fixture.promote(store: store, operationIndex: 10)
        let integrity = try await store.verifyIntegrity()
        await store.close()

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(integrity.eventCount, 1)
        let database = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        let promotedHash = try database.text(
            "SELECT event_hash FROM draft_promotions WHERE draft_id = '\(fixture.draftID)'"
        )
        let event = try JournalManagedEventV1.decodeCanonicalJSONData(
            database.blob(
                "SELECT canonical_event FROM event_nodes WHERE event_hash = '\(promotedHash)'"
            )
        )

        XCTAssertEqual(event.entryID, fixture.entryID)
        XCTAssertTrue(event.parentEventHashes.isEmpty)
        XCTAssertEqual(event.operationID, fixture.operationID(10))
        XCTAssertNil(event.migrationRole)
        guard case .snapshot(let snapshot) = event.payload else {
            return XCTFail("A protected draft must promote to a managed snapshot.")
        }
        XCTAssertEqual(snapshot.title, fixture.draftTitle)
        XCTAssertEqual(snapshot.body, fixture.draftBody)
        XCTAssertEqual(snapshot.createdAtProvenance, .protectedDraftOrigin)
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM draft_promotions
                WHERE draft_id = '\(fixture.draftID)'
                  AND generation = \(fixture.generation)
                  AND entry_id = '\(fixture.entryID.description)'
                  AND operation_id = '\(fixture.operationID(10).uuidString.lowercased())'
                  AND event_hash = '\(promotedHash)'
                  AND length(canonical_receipt) > 0
                """
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM protected_draft_generations
                WHERE draft_id = '\(fixture.draftID)'
                  AND generation = \(fixture.generation)
                  AND payload_state = 2
                  AND canonical_payload IS NULL
                  AND purge_id IS NULL
                """
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM sync_outbox WHERE operation_id = '\(fixture.operationID(10).uuidString.lowercased())'"
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM export_outbox WHERE entry_id = '\(fixture.entryID.description)'"
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM entry_projection WHERE entry_id = '\(fixture.entryID.description)' AND selected_event_hash = '\(promotedHash)'"
            ),
            1
        )
    }

    func testEveryPromotionTransactionFailureLeavesExactPreStateThenRetryCompletes() async throws {
        XCTAssertFalse(
            JournalManagedTransactionPoint.allCases.isEmpty,
            "Promotion fault coverage must never become vacuous."
        )
        for point in JournalManagedTransactionPoint.allCases {
            let fixture = try ManagedDraftPromotionFixture(
                label: "rollback-\(point.rawValue)"
            )
            defer { fixture.remove() }
            try await fixture.initialize()
            try fixture.seedProtectedDraft(baseHeadSetDigest: nil)
            let exactPreState = try fixture.databaseState()

            var store = try await fixture.openStore()
            do {
                _ = try await fixture.promote(
                    store: store,
                    operationIndex: 20,
                    failurePoint: point
                )
                XCTFail("Expected injected promotion failure at \(point.rawValue).")
            } catch {
                // The exact logical database state below is authoritative.
            }
            await store.close()

            XCTAssertEqual(
                try fixture.databaseState(),
                exactPreState,
                "Promotion failure at \(point.rawValue) exposed a partial event, receipt, or release."
            )
            store = try await fixture.openStore()
            _ = try await fixture.promote(store: store, operationIndex: 20)
            _ = try await store.verifyIntegrity()
            await store.close()
            XCTAssertTrue(
                try fixture.hasCompletePromotion(operationIndex: 20),
                "Retry after \(point.rawValue) must reach only the complete post-state."
            )
        }
    }

    func testMigratedDraftUsesExactVisibleRootOrNonVisibleDraftBaseAnchor() async throws {
        for role in [
            JournalManagedMigrationRole.visibleRoot,
            JournalManagedMigrationRole.draftBaseAnchor,
        ] {
            let label: String
            switch role {
            case .visibleRoot: label = "visible-root"
            case .draftBaseAnchor: label = "draft-anchor"
            }
            let fixture = try ManagedDraftPromotionFixture(label: label)
            defer { fixture.remove() }
            try await fixture.initialize()
            let base = try await fixture.seedMigrationBase(role: role)
            try fixture.seedProtectedDraft(
                baseHeadSetDigest: fixture.headSetDigest([base.selectedHeadHash])
            )

            let before = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
            if case .draftBaseAnchor = role {
                XCTAssertEqual(
                    try before.integer(
                        "SELECT COUNT(*) FROM entry_head_candidates WHERE event_hash = '\(base.selectedHeadHash)'"
                    ),
                    0
                )
                XCTAssertEqual(
                    try before.integer(
                        "SELECT COUNT(*) FROM entry_projection WHERE entry_id = '\(fixture.entryID.description)'"
                    ),
                    0
                )
            }
            before.close()

            let store = try await fixture.openStore()
            _ = try await fixture.promote(store: store, operationIndex: 30)
            _ = try await store.verifyIntegrity()
            await store.close()

            let database = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
            defer { database.close() }
            let promotedHash = try database.text(
                "SELECT event_hash FROM draft_promotions WHERE draft_id = '\(fixture.draftID)'"
            )
            let promoted = try JournalManagedEventV1.decodeCanonicalJSONData(
                database.blob(
                    "SELECT canonical_event FROM event_nodes WHERE event_hash = '\(promotedHash)'"
                )
            )
            XCTAssertEqual(promoted.parentEventHashes, [base.selectedHeadHash])
            XCTAssertNil(promoted.migrationRole)
            XCTAssertEqual(
                try database.integer(
                    "SELECT COUNT(*) FROM entry_head_candidates WHERE entry_id = '\(fixture.entryID.description)' AND event_hash = '\(promotedHash)'"
                ),
                1
            )
            XCTAssertEqual(
                try database.integer(
                    "SELECT COUNT(*) FROM entry_head_candidates WHERE event_hash = '\(base.selectedHeadHash)'"
                ),
                0,
                "The exact base is ancestry only after promotion."
            )
        }
    }

    func testMissingExactDraftBaseBecomesManualRecoveryAndCannotAutoPromote() async throws {
        let fixture = try ManagedDraftPromotionFixture(label: "missing-base")
        defer { fixture.remove() }
        try await fixture.initialize()
        try fixture.seedProtectedDraft(
            baseHeadSetDigest: String(repeating: "9", count: 64)
        )

        let store = try await fixture.openStore()
        do {
            _ = try await fixture.promote(store: store, operationIndex: 40)
            XCTFail("A missing exact managed base must not auto-promote.")
        } catch {
            // The durable manual-recovery state below is the required outcome.
        }
        await store.close()

        let database = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(
            try database.integer(
                "SELECT lifecycle_state FROM protected_draft_state WHERE draft_id = '\(fixture.draftID)'"
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT payload_state FROM protected_draft_generations WHERE draft_id = '\(fixture.draftID)'"
            ),
            0
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM protected_draft_generations WHERE draft_id = '\(fixture.draftID)' AND canonical_payload IS NOT NULL"
            ),
            1
        )
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM draft_promotions"), 0)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM operations WHERE operation_id = '\(fixture.operationID(40).uuidString.lowercased())'"
            ),
            0
        )
        XCTAssertFalse(try fixture.legacyReleaseAuthorized())
    }

    func testPurgeDominatedDraftCannotPromote() async throws {
        let fixture = try ManagedDraftPromotionFixture(label: "purge-dominated")
        defer { fixture.remove() }
        try await fixture.initialize()
        let base = try await fixture.seedMigrationBase(role: .visibleRoot)
        try fixture.seedProtectedDraft(
            baseHeadSetDigest: fixture.headSetDigest([base.selectedHeadHash])
        )

        let repository = try await fixture.openRepository()
        _ = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                namespaceID: fixture.namespaceID,
                operationID: fixture.operationID(50),
                semanticCommandDigest: fixture.digest("5"),
                changes: [
                    .tombstone(
                        entryID: fixture.entryID,
                        expectedRevision: base,
                        deletionSemantic: .permanent,
                        updatedAtMilliseconds: 50
                    ),
                ],
                createdAtMilliseconds: 50
            )
        )
        await repository.close()

        let store = try await fixture.openStore()
        do {
            _ = try await fixture.promote(store: store, operationIndex: 51)
            XCTFail("A purge-dominated protected generation must never promote.")
        } catch {
            // Expected; exact durable purge state is asserted below.
        }
        await store.close()

        let database = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(
            try database.integer(
                """
                SELECT COUNT(*) FROM protected_draft_generations
                WHERE draft_id = '\(fixture.draftID)'
                  AND generation = \(fixture.generation)
                  AND payload_state = 1
                  AND canonical_payload IS NULL
                  AND purge_id IS NOT NULL
                """
            ),
            1
        )
        XCTAssertGreaterThanOrEqual(
            try database.integer(
                "SELECT discard_floor FROM protected_draft_state WHERE draft_id = '\(fixture.draftID)'"
            ),
            Int(fixture.generation)
        )
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM draft_promotions"), 0)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM operations WHERE operation_id = '\(fixture.operationID(51).uuidString.lowercased())'"
            ),
            0
        )
    }

    func testLegacyDraftReleaseRequiresDurableEquivalentPromotionReceipt() async throws {
        let fixture = try ManagedDraftPromotionFixture(label: "legacy-release")
        defer { fixture.remove() }
        try await fixture.initialize()
        try fixture.seedProtectedDraft(baseHeadSetDigest: nil)
        try fixture.seedTaskOwnedLegacyDraftFile()

        XCTAssertFalse(try fixture.releaseTaskOwnedLegacyDraftIfAuthorized())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.legacyDraftURL.path))

        var store = try await fixture.openStore()
        _ = try await fixture.promote(store: store, operationIndex: 60)
        await store.close()
        store = try await fixture.openStore()
        _ = try await store.verifyIntegrity()
        await store.close()

        XCTAssertTrue(try fixture.legacyReleaseAuthorized())
        XCTAssertTrue(try fixture.releaseTaskOwnedLegacyDraftIfAuthorized())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.legacyDraftURL.path))

        let receiptless = try ManagedDraftPromotionFixture(label: "receiptless-release")
        defer { receiptless.remove() }
        try await receiptless.initialize()
        try receiptless.seedProtectedDraft(baseHeadSetDigest: nil)
        try receiptless.seedTaskOwnedLegacyDraftFile()
        let raw = try ManagedDraftPromotionRawDatabase(url: receiptless.databaseURL)
        try raw.execute(
            """
            UPDATE protected_draft_generations
            SET payload_state = 2, canonical_payload = NULL, purge_id = NULL
            WHERE draft_id = '\(receiptless.draftID)'
              AND generation = \(receiptless.generation)
            """
        )
        raw.close()

        XCTAssertFalse(try receiptless.legacyReleaseAuthorized())
        XCTAssertFalse(try receiptless.releaseTaskOwnedLegacyDraftIfAuthorized())
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: receiptless.legacyDraftURL.path)
        )
        do {
            let unexpected = try await receiptless.openStore()
            await unexpected.close()
            XCTFail("promotedReleased without its exact receipt must fail closed on open.")
        } catch {
            XCTAssertFalse(String(describing: error).contains(receiptless.rootURL.path))
        }
    }

    func testPurgeAfterPromotionRetiresDraftEvidenceAndRemainsIntegrityValid() async throws {
        let fixture = try ManagedDraftPromotionFixture(label: "promote-then-purge")
        defer { fixture.remove() }
        try await fixture.initialize()
        try fixture.seedProtectedDraft(baseHeadSetDigest: nil)

        var store = try await fixture.openStore()
        _ = try await fixture.promote(store: store, operationIndex: 70)
        await store.close()

        let promotedRevision = try fixture.promotedRevision(operationIndex: 70)
        let repository = try await fixture.openRepository()
        _ = try await repository.commit(
            fixture.permanentDeleteCommand(
                revision: promotedRevision,
                operationIndex: 71
            )
        )
        await repository.close()

        store = try await fixture.openStore()
        _ = try await store.verifyIntegrity()
        await store.close()
    }

    func testRetryRejectsWriterExportOrPromotionTimeMismatch() async throws {
        for mismatch in ManagedDraftPromotionRetryMismatch.allCases {
            let fixture = try ManagedDraftPromotionFixture(
                label: "retry-mismatch-\(mismatch)"
            )
            defer { fixture.remove() }
            try await fixture.initialize()
            try fixture.seedProtectedDraft(baseHeadSetDigest: nil)
            let store = try await fixture.openStore()
            _ = try await fixture.promote(store: store, operationIndex: 80)

            let mismatchedWriter = JournalManagedWriterEvidence.managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "b", count: 64),
                    managedLineageGeneration: 2,
                    installationIdentityDigest: String(repeating: "c", count: 64),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            )
            await assertDraftPromotionRejected {
                try await fixture.promote(
                    store: store,
                    operationIndex: 80,
                    writerEvidence: mismatch == .writer
                        ? mismatchedWriter : nil,
                    exportTargetDigest: mismatch == .export
                        ? fixture.digest("f") : nil,
                    createdAtMilliseconds: mismatch == .promotionTime
                        ? 8_000 : nil
                )
            }
            await store.close()
        }
    }

    func testRetryFailsClosedForMissingOrTamperedDurableEvidence() async throws {
        for damage in ManagedDraftPromotionDurableDamage.allCases {
            let fixture = try ManagedDraftPromotionFixture(
                label: "retry-damage-\(damage)"
            )
            defer { fixture.remove() }
            try await fixture.initialize()
            try fixture.seedProtectedDraft(baseHeadSetDigest: nil)
            let store = try await fixture.openStore()
            _ = try await fixture.promote(store: store, operationIndex: 90)

            let database = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
            switch damage {
            case .missingReceipt:
                try database.execute(
                    "UPDATE draft_promotions SET canonical_receipt = X''"
                )
            case .tamperedReceipt:
                try database.execute(
                    "UPDATE draft_promotions SET canonical_receipt = X'00'"
                )
            case .missingSyncOutbox:
                try database.execute(
                    "DELETE FROM sync_outbox WHERE operation_id = '\(fixture.operationID(90).uuidString.lowercased())'"
                )
            case .missingExportOutbox:
                try database.execute(
                    "DELETE FROM export_outbox WHERE entry_id = '\(fixture.entryID.description)'"
                )
            case .mismatchedDraftState:
                try database.execute(
                    """
                    UPDATE protected_draft_state
                    SET current_generation = \(fixture.generation),
                        discard_floor = 0, lifecycle_state = 0
                    WHERE draft_id = '\(fixture.draftID)'
                    """
                )
            }
            database.close()

            await assertDraftPromotionRejected {
                try await fixture.promote(store: store, operationIndex: 90)
            }
            await store.close()
        }
    }

    func testRetryRejectsOrphanOperationWithoutPromotionReceipt() async throws {
        let fixture = try ManagedDraftPromotionFixture(label: "orphan-operation")
        defer { fixture.remove() }
        try await fixture.initialize()
        try fixture.seedProtectedDraft(baseHeadSetDigest: nil)
        let before = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
        let originalPayload = before.blob(
            "SELECT canonical_payload FROM protected_draft_generations WHERE draft_id = '\(fixture.draftID)'"
        )
        before.close()

        let store = try await fixture.openStore()
        _ = try await fixture.promote(store: store, operationIndex: 95)
        let database = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
        try database.execute("DELETE FROM draft_promotions")
        try database.execute(
            """
            UPDATE protected_draft_generations
            SET payload_state = 0, canonical_payload = X'\(originalPayload.hexString)',
                purge_id = NULL
            WHERE draft_id = '\(fixture.draftID)'
            """
        )
        try database.execute(
            """
            UPDATE protected_draft_state
            SET current_generation = \(fixture.generation),
                discard_floor = 0, lifecycle_state = 0
            WHERE draft_id = '\(fixture.draftID)'
            """
        )
        database.close()

        await assertDraftPromotionRejected {
            try await fixture.promote(store: store, operationIndex: 95)
        }
        await store.close()
    }

    func testUnboundRecoveryDraftPreservesProtectedCreationOrigin() async throws {
        let fixture = try ManagedDraftPromotionFixture(label: "unbound-recovery")
        defer { fixture.remove() }
        try await fixture.initialize()
        let originalCreatedAt: Int64 = 1_234
        try fixture.seedUnboundRecoveryDraft(
            createdAtMilliseconds: originalCreatedAt
        )

        let store = try await fixture.openStore()
        _ = try await fixture.promote(store: store, operationIndex: 100)
        await store.close()

        let database = try ManagedDraftPromotionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        let event = try JournalManagedEventV1.decodeCanonicalJSONData(
            database.blob(
                """
                SELECT e.canonical_event
                FROM draft_promotions p
                JOIN event_nodes e
                  ON e.namespace_id = p.namespace_id
                 AND e.event_hash = p.event_hash
                WHERE p.draft_id = '\(fixture.draftID)'
                """
            )
        )
        guard case .snapshot(let snapshot) = event.payload else {
            return XCTFail("Recovery promotion must produce a snapshot.")
        }
        XCTAssertEqual(snapshot.createdAtMilliseconds, originalCreatedAt)
        XCTAssertEqual(snapshot.createdAtProvenance, .protectedDraftOrigin)
    }
}

private enum ManagedDraftPromotionRetryMismatch: String, CaseIterable {
    case writer
    case export
    case promotionTime
}

private enum ManagedDraftPromotionDurableDamage: String, CaseIterable {
    case missingReceipt
    case tamperedReceipt
    case missingSyncOutbox
    case missingExportOutbox
    case mismatchedDraftState
}

private struct ManagedDraftPromotionDatabaseState: Equatable {
    let eventCount: Int
    let operationCount: Int
    let operationMemberCount: Int
    let headCount: Int
    let projectionCount: Int
    let syncOutboxCount: Int
    let exportOutboxCount: Int
    let promotionCount: Int
    let draftGenerationState: String
    let draftPointerState: String
}

private struct ManagedDraftPromotionFixture {
    let rootURL: URL
    let databaseURL: URL
    let legacyDraftURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let entryID = try! EntryID("93000000-0000-4000-8000-000000000001")
    let draftID = String(repeating: "d", count: 64)
    let generation: Int64 = 7
    let draftTitle = "Task-owned protected draft"
    let draftBody = "Task-owned protected draft body"

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-draft-promotion-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        legacyDraftURL = rootURL.appendingPathComponent("legacy-draft.fixture")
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

    var migrationWriterEvidence: JournalManagedWriterEvidence {
        .deterministicMigration(
            JournalManagedMigrationWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                migrationEpochDigest: String(repeating: "4", count: 64),
                migrationManifestDigest: String(repeating: "5", count: 64),
                sourceProtocolVersion: 1
            )
        )
    }

    func initialize() async throws {
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "task-owned-\(UUID().uuidString)",
                migrationEpoch: "task-owned-draft-promotion",
                createdAtMilliseconds: 1
            )
        )
        await store.close()
    }

    func openStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.open(at: databaseURL)
    }

    func openRepository() async throws -> SQLiteJournalRepository {
        let store = try await openStore()
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func promote(
        store: JournalManagedStore,
        operationIndex: Int,
        failurePoint: JournalManagedTransactionPoint? = nil,
        writerEvidence: JournalManagedWriterEvidence? = nil,
        exportTargetDigest: String? = nil,
        createdAtMilliseconds: Int64? = nil
    ) async throws -> JournalManagedMutationOutcome {
        try await store.promoteProtectedDraft(
            draftID: draftID,
            generation: generation,
            operationID: operationID(operationIndex),
            semanticCommandDigest: digest(Character(String(operationIndex % 10))),
            writerEvidence: writerEvidence ?? self.writerEvidence,
            exportTargetDigest: exportTargetDigest ?? digest("e"),
            createdAtMilliseconds: createdAtMilliseconds ?? Int64(operationIndex),
            failurePoint: failurePoint
        )
    }

    func seedProtectedDraft(baseHeadSetDigest: String?) throws {
        let record = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: UInt64(generation),
            date: Date(timeIntervalSinceReferenceDate: 800_000_000),
            title: draftTitle,
            body: draftBody,
            createdAt: Date(timeIntervalSinceReferenceDate: 799_999_000),
            updatedAt: Date(timeIntervalSinceReferenceDate: 800_000_001)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(record)
        let database = try ManagedDraftPromotionRawDatabase(url: databaseURL)
        defer { database.close() }
        try database.execute(
            """
            INSERT INTO protected_draft_generations (
                namespace_id, draft_id, generation, entry_id,
                base_head_set_digest, payload_state, canonical_payload,
                purge_id, created_at_ms, updated_at_ms
            ) VALUES (
                '\(namespaceID)', '\(draftID)', \(generation),
                '\(entryID.description)',
                \(baseHeadSetDigest.map { "'\($0)'" } ?? "NULL"),
                0, X'\(payload.hexString)', NULL, 1, 2
            )
            """
        )
        try database.execute(
            """
            INSERT INTO protected_draft_state (
                namespace_id, draft_id, current_generation,
                discard_floor, lifecycle_state, updated_at_ms
            ) VALUES (
                '\(namespaceID)', '\(draftID)', \(generation), 0, 0, 2
            )
            """
        )
    }

    func seedUnboundRecoveryDraft(createdAtMilliseconds: Int64) throws {
        let record = JournalDraftRecoveryRecord(
            rootID: JournalRootID(identityMaterial: "task-owned-recovery-root"),
            editorInstanceID: UUID(uuidString: "95000000-0000-4000-8000-000000000001")!,
            generation: UInt64(generation),
            entryID: entryID,
            date: Date(timeIntervalSinceReferenceDate: 800_000_000),
            title: draftTitle,
            body: draftBody,
            baseRevision: nil,
            updatedAt: Date(timeIntervalSinceReferenceDate: 800_000_001)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(record)
        let database = try ManagedDraftPromotionRawDatabase(url: databaseURL)
        defer { database.close() }
        try database.execute(
            """
            INSERT INTO protected_draft_generations (
                namespace_id, draft_id, generation, entry_id,
                base_head_set_digest, payload_state, canonical_payload,
                purge_id, created_at_ms, updated_at_ms
            ) VALUES (
                '\(namespaceID)', '\(draftID)', \(generation),
                '\(entryID.description)', NULL, 0, X'\(payload.hexString)', NULL,
                \(createdAtMilliseconds), 800000001000
            )
            """
        )
        try database.execute(
            """
            INSERT INTO protected_draft_state (
                namespace_id, draft_id, current_generation,
                discard_floor, lifecycle_state, updated_at_ms
            ) VALUES (
                '\(namespaceID)', '\(draftID)', \(generation), 0, 0, 800000001000
            )
            """
        )
    }

    func seedMigrationBase(
        role: JournalManagedMigrationRole
    ) async throws -> ManagedHeadRevision {
        let operation = operationID(1)
        let sourceDigest = digest("6")
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Migration base",
            body: "Migration base body",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .verifiedLegacyRootCreate,
            updatedAtMilliseconds: 1,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID,
            operationID: operation,
            semanticCommandDigest: digest("1"),
            parentEventHashes: [],
            writerEvidence: migrationWriterEvidence,
            legacySourceDigest: sourceDigest,
            migrationRole: role,
            snapshot: snapshot
        )
        let bytes = try event.canonicalJSONData()
        let mutation = JournalManagedStoreMutation(
            namespaceID: namespaceID,
            operationID: operation.uuidString.lowercased(),
            semanticDigest: digest("1"),
            canonicalManifest: bytes,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: bytes,
                    parentHashes: [],
                    completeHeadSetDigest: headSetDigest([event.selfHash]),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: digest("e")
                ),
            ],
            syncChangeID: "migration-base",
            syncLogicalKind: 0,
            syncLogicalDigest: digest("7"),
            createdAtMilliseconds: 1
        )
        let store = try await openStore()
        _ = try await store.applyCanonicalManaged(mutation)
        await store.close()

        if case .draftBaseAnchor = role {
            let database = try ManagedDraftPromotionRawDatabase(url: databaseURL)
            try database.execute(
                "DELETE FROM managed_entry_fts WHERE entry_id = '\(entryID.description)'"
            )
            try database.execute(
                "DELETE FROM export_outbox WHERE entry_id = '\(entryID.description)'"
            )
            try database.execute(
                "DELETE FROM entry_projection WHERE entry_id = '\(entryID.description)'"
            )
            try database.execute(
                "DELETE FROM entry_head_candidates WHERE event_hash = '\(event.selfHash)'"
            )
            database.close()
        }
        return try ManagedHeadRevision(
            entryID: entryID,
            selectedHeadHash: event.selfHash,
            completeHeadSetDigest: headSetDigest([event.selfHash]),
            operationID: operation
        )
    }

    func databaseState() throws -> ManagedDraftPromotionDatabaseState {
        let database = try ManagedDraftPromotionRawDatabase(url: databaseURL)
        defer { database.close() }
        return ManagedDraftPromotionDatabaseState(
            eventCount: try database.integer("SELECT COUNT(*) FROM event_nodes"),
            operationCount: try database.integer("SELECT COUNT(*) FROM operations"),
            operationMemberCount: try database.integer("SELECT COUNT(*) FROM operation_members"),
            headCount: try database.integer("SELECT COUNT(*) FROM entry_head_candidates"),
            projectionCount: try database.integer("SELECT COUNT(*) FROM entry_projection"),
            syncOutboxCount: try database.integer("SELECT COUNT(*) FROM sync_outbox"),
            exportOutboxCount: try database.integer("SELECT COUNT(*) FROM export_outbox"),
            promotionCount: try database.integer("SELECT COUNT(*) FROM draft_promotions"),
            draftGenerationState: try database.text(
                """
                SELECT payload_state || ':' || COALESCE(hex(canonical_payload), 'NULL')
                       || ':' || COALESCE(purge_id, 'NULL')
                FROM protected_draft_generations WHERE draft_id = '\(draftID)'
                """
            ),
            draftPointerState: try database.text(
                """
                SELECT COALESCE(current_generation, -1) || ':' || discard_floor
                       || ':' || lifecycle_state
                FROM protected_draft_state WHERE draft_id = '\(draftID)'
                """
            )
        )
    }

    func hasCompletePromotion(operationIndex: Int) throws -> Bool {
        let database = try ManagedDraftPromotionRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer(
            """
            SELECT COUNT(*)
            FROM draft_promotions p
            JOIN event_nodes e
              ON e.namespace_id = p.namespace_id
             AND e.entry_id = p.entry_id
             AND e.operation_id = p.operation_id
             AND e.event_hash = p.event_hash
            JOIN protected_draft_generations g
              ON g.namespace_id = p.namespace_id
             AND g.draft_id = p.draft_id
             AND g.generation = p.generation
            WHERE p.draft_id = '\(draftID)'
              AND p.operation_id = '\(operationID(operationIndex).uuidString.lowercased())'
              AND g.payload_state = 2
              AND g.canonical_payload IS NULL
              AND e.node_kind = 0
              AND e.canonical_event IS NOT NULL
            """
        ) == 1
    }

    func promotedRevision(operationIndex: Int) throws -> ManagedHeadRevision {
        let database = try ManagedDraftPromotionRawDatabase(url: databaseURL)
        defer { database.close() }
        let eventHash = try database.text(
            "SELECT event_hash FROM draft_promotions WHERE draft_id = '\(draftID)'"
        )
        return try ManagedHeadRevision(
            entryID: entryID,
            selectedHeadHash: eventHash,
            completeHeadSetDigest: headSetDigest([eventHash]),
            operationID: operationID(operationIndex)
        )
    }

    func permanentDeleteCommand(
        revision: ManagedHeadRevision,
        operationIndex: Int
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: namespaceID,
            operationID: operationID(operationIndex),
            semanticCommandDigest: digest("1"),
            changes: [
                .tombstone(
                    entryID: entryID,
                    expectedRevision: revision,
                    deletionSemantic: .permanent,
                    updatedAtMilliseconds: Int64(operationIndex)
                ),
            ],
            createdAtMilliseconds: Int64(operationIndex)
        )
    }

    func legacyReleaseAuthorized() throws -> Bool {
        let database = try ManagedDraftPromotionRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer(
            """
            SELECT COUNT(*)
            FROM draft_promotions p
            JOIN protected_draft_generations g
              ON g.namespace_id = p.namespace_id
             AND g.draft_id = p.draft_id
             AND g.generation = p.generation
             AND g.entry_id = p.entry_id
            JOIN event_nodes e
              ON e.namespace_id = p.namespace_id
             AND e.event_hash = p.event_hash
             AND e.entry_id = p.entry_id
             AND e.operation_id = p.operation_id
            WHERE p.draft_id = '\(draftID)'
              AND p.generation = \(generation)
              AND g.payload_state = 2
              AND g.canonical_payload IS NULL
              AND length(p.canonical_receipt) > 0
            """
        ) == 1
    }

    func seedTaskOwnedLegacyDraftFile() throws {
        try Data("task-owned-legacy-draft".utf8).write(
            to: legacyDraftURL,
            options: .atomic
        )
    }

    func releaseTaskOwnedLegacyDraftIfAuthorized() throws -> Bool {
        guard try legacyReleaseAuthorized() else { return false }
        guard FileManager.default.fileExists(atPath: legacyDraftURL.path) else {
            return true
        }
        try FileManager.default.removeItem(at: legacyDraftURL)
        return true
    }

    func operationID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "94000000-0000-4000-8000-%012d", value))!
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

private func assertDraftPromotionRejected(
    file: StaticString = #filePath,
    line: UInt = #line,
    operation: () async throws -> JournalManagedMutationOutcome
) async {
    do {
        _ = try await operation()
        XCTFail("Expected exact draft-promotion evidence mismatch", file: file, line: line)
    } catch {
        // Any fail-closed store rejection is acceptable; durable state is the contract.
    }
}

private final class ManagedDraftPromotionRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else {
            throw NSError(domain: "FoundationManagedDraftPromotionTests", code: 1)
        }
        sqlite3_extended_result_codes(database, 1)
        guard sqlite3_exec(database, "PRAGMA foreign_keys = ON", nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "FoundationManagedDraftPromotionTests", code: 2)
        }
    }

    func execute(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationManagedDraftPromotionTests",
                code: Int(database.map(sqlite3_extended_errcode) ?? SQLITE_MISUSE)
            )
        }
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedDraftPromotionTests", code: 3)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationManagedDraftPromotionTests", code: 4)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedDraftPromotionTests", code: 5)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw NSError(domain: "FoundationManagedDraftPromotionTests", code: 6)
        }
        return String(cString: value)
    }

    func blob(_ sql: String) -> Data {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return Data() }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return Data() }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else {
            return Data()
        }
        return Data(bytes: bytes, count: count)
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

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
