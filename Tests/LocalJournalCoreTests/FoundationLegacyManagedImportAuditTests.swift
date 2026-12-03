import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyManagedImportAuditTests: XCTestCase {
    func testHistoricalExactRetryAfterLaterCursorIsIdempotentWithoutRewindingLedger() async throws {
        let fixture = try LegacyManagedImportAuditFixture(label: "historical-retry")
        defer { fixture.remove() }
        let artifacts = try [
            fixture.snapshotArtifact(index: 1, entryIDIndex: 1, sourceKind: .branchHead),
            fixture.snapshotArtifact(index: 2, entryIDIndex: 2, sourceKind: .branchHead),
        ]
        let first = try fixture.plan(artifacts, maximumArtifactCount: 1)
        let store = try await fixture.createStore()

        _ = try await store.applyLegacyImportBatch(fixture.batch(first, observedAt: 1_750_100_001))
        let second = try fixture.plan(
            artifacts,
            ledger: first.ledger,
            maximumArtifactCount: 1
        )
        _ = try await store.applyLegacyImportBatch(fixture.batch(second, observedAt: 1_750_100_002))

        let historicalRetry: JournalManagedLegacyImportOutcome
        do {
            historicalRetry = try await store.applyLegacyImportBatch(
                fixture.batch(first, observedAt: 1_750_100_003)
            )
        } catch {
            await store.close()
            XCTFail("Historical exact retry must be idempotent; got \(error)")
            return
        }
        XCTAssertEqual(historicalRetry, .alreadyCommitted(searchIndexed: true))
        let durableLedger = try await store.legacyImportLedger(
            migrationEpochDigest: fixture.migrationEpochDigest
        )
        XCTAssertEqual(durableLedger, second.ledger)
        let counts = try await store.counts()
        XCTAssertEqual(counts.events, 2)
        XCTAssertEqual(counts.operations, 2)
        await store.close()
    }

    func testTamperedScopeLedgerOrArtifactEvidenceRejectsReopenOrExactRetry() async throws {
        let tamperVectors: [(label: String, sql: String)] = [
            (
                "scope-fingerprint",
                "UPDATE journal_scope SET legacy_root_fingerprint = '\(String(repeating: "a", count: 64))'"
            ),
            (
                "ledger-manifest",
                "UPDATE migration_ledger SET source_snapshot_digest = '\(String(repeating: "b", count: 64))'"
            ),
            (
                "artifact-epoch",
                "UPDATE legacy_import_artifacts SET migration_epoch = '\(String(repeating: "c", count: 64))'"
            ),
        ]

        for vector in tamperVectors {
            let fixture = try LegacyManagedImportAuditFixture(label: vector.label)
            defer { fixture.remove() }
            let artifact = try fixture.snapshotArtifact(
                index: 10,
                entryIDIndex: 10,
                sourceKind: .branchHead
            )
            let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
            let batch = fixture.batch(planned, observedAt: 1_750_100_010)
            let store = try await fixture.createStore()
            _ = try await store.applyLegacyImportBatch(batch)
            await store.close()

            let raw = try LegacyManagedImportAuditDatabase(url: fixture.databaseURL)
            try raw.execute(vector.sql)
            raw.close()

            var rejected = false
            do {
                let reopened = try await JournalManagedStore.open(at: fixture.databaseURL)
                do {
                    _ = try await reopened.applyLegacyImportBatch(batch)
                } catch {
                    rejected = true
                }
                await reopened.close()
            } catch {
                rejected = true
            }
            XCTAssertTrue(
                rejected,
                "Tampered \(vector.label) evidence must fail closed during open or exact retry"
            )
        }
    }

    func testNormalOperationCannotMasqueradeAsMigrationToBypassOutboxIntegrity() async throws {
        let fixture = try LegacyManagedImportAuditFixture(label: "operation-kind")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        _ = try await store.applyCanonicalManaged(try fixture.normalManagedMutation())
        await store.close()

        let raw = try LegacyManagedImportAuditDatabase(url: fixture.databaseURL)
        try raw.execute("BEGIN IMMEDIATE")
        try raw.execute("UPDATE operations SET operation_kind = 1")
        try raw.execute("DELETE FROM sync_outbox")
        try raw.execute("COMMIT")
        raw.close()

        var rejected = false
        do {
            let reopened = try await JournalManagedStore.open(at: fixture.databaseURL)
            await reopened.close()
        } catch {
            rejected = true
        }
        XCTAssertTrue(rejected, "operation_kind must not suppress normal-operation outbox integrity")
    }

    func testDraftBaseAnchorInjectedIntoHeadAndProjectionIsRejectedOnOpen() async throws {
        let fixture = try LegacyManagedImportAuditFixture(label: "anchor-visibility")
        defer { fixture.remove() }
        let artifact = try fixture.snapshotArtifact(
            index: 20,
            entryIDIndex: 20,
            sourceKind: .draftBaseAnchor,
            role: .draftBaseAnchor
        )
        let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
        let event = try XCTUnwrap(planned.importedEvents.first)
        let store = try await fixture.createStore()
        _ = try await store.applyLegacyImportBatch(
            fixture.batch(planned, observedAt: 1_750_100_020)
        )
        await store.close()

        let raw = try LegacyManagedImportAuditDatabase(url: fixture.databaseURL)
        try raw.execute(
            """
            INSERT INTO entry_head_candidates (
                namespace_id, entry_id, event_hash, head_kind
            ) VALUES (
                '\(fixture.namespaceID)', '\(event.entryID.description)', '\(event.selfHash)', 0
            )
            """
        )
        try raw.insertLeakedProjection(
            namespaceID: fixture.namespaceID,
            entryID: event.entryID.description,
            eventHash: event.selfHash
        )
        raw.close()

        var rejected = false
        do {
            let reopened = try await JournalManagedStore.open(at: fixture.databaseURL)
            await reopened.close()
        } catch {
            rejected = true
        }
        XCTAssertTrue(rejected, "bare draftBaseAnchor visibility must fail integrity on open")
    }

    func testConcurrentLiveAndPermanentTombstoneNeverCreatePurgeFenceInEitherImportOrder() async throws {
        for tombstoneFirst in [false, true] {
            let label = tombstoneFirst ? "tombstone-first" : "live-first"
            let fixture = try LegacyManagedImportAuditFixture(label: label)
            defer { fixture.remove() }
            let live = try fixture.snapshotArtifact(
                index: tombstoneFirst ? 31 : 30,
                entryIDIndex: 30,
                sourceKind: tombstoneFirst ? .conflictHead : .branchHead
            )
            let tombstone = try fixture.tombstoneArtifact(
                index: tombstoneFirst ? 30 : 31,
                entryIDIndex: 30,
                sourceKind: tombstoneFirst ? .branchHead : .conflictHead
            )
            let artifacts = [live, tombstone]
            let first = try fixture.plan(artifacts, maximumArtifactCount: 1)
            XCTAssertEqual(
                first.importedEvents.first.map { event in
                    if case .tombstone = event.payload { return true }
                    return false
                },
                tombstoneFirst
            )

            var store = try await fixture.createStore()
            _ = try await store.applyLegacyImportBatch(
                fixture.batch(first, observedAt: 1_750_100_030)
            )
            await store.close()

            var raw = try LegacyManagedImportAuditDatabase(url: fixture.databaseURL)
            XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM purge_fences"), 0)
            raw.close()

            let second = try fixture.plan(
                artifacts,
                ledger: first.ledger,
                maximumArtifactCount: 1
            )
            store = try await JournalManagedStore.open(at: fixture.databaseURL)
            _ = try await store.applyLegacyImportBatch(
                fixture.batch(second, observedAt: 1_750_100_031)
            )
            await store.close()

            raw = try LegacyManagedImportAuditDatabase(url: fixture.databaseURL)
            XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM entry_head_candidates"), 2)
            XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM conflicts"), 1)
            XCTAssertEqual(
                try raw.integer(
                    "SELECT COUNT(*) FROM entry_projection "
                        + "WHERE selected_event_hash IS NULL AND conflict_state = 1"
                ),
                1
            )
            XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM purge_fences"), 0)
            XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM managed_entry_fts"), 0)
            raw.close()
        }
    }
}

private struct LegacyManagedImportAuditFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "6", count: 64)
    let migrationEpochDigest = String(repeating: "7", count: 64)
    let migrationSeedDigest = String(repeating: "8", count: 64)

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-import-audit-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "audit-\(UUID().uuidString)",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_750_100_000
            )
        )
    }

    func plan(
        _ artifacts: [JournalLegacyShadowImportArtifact],
        ledger: JournalLegacyShadowImportLedger? = nil,
        maximumArtifactCount: Int
    ) throws -> JournalLegacyShadowImportBatchResult {
        let handoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: artifacts,
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: migrationSeedDigest,
            sourceProtocolVersion: 4
        )
        return try JournalLegacyShadowImporter(
            localDeviceIdentity: "task-owned-audit-fixture"
        ).importBatch(
            handoff: handoff,
            artifacts: artifacts,
            ledger: ledger,
            maximumArtifactCount: maximumArtifactCount
        )
    }

    func batch(
        _ result: JournalLegacyShadowImportBatchResult,
        observedAt: Int64
    ) -> JournalManagedLegacyImportBatch {
        JournalManagedLegacyImportBatch(
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            validatedInventorySourceFingerprint: String(repeating: "e", count: 64),
            importHandoff: result.importHandoff,
            result: result,
            observedAtMilliseconds: observedAt
        )
    }

    func snapshotArtifact(
        index: Int,
        entryIDIndex: Int,
        sourceKind: JournalLegacyImportSourceKind,
        role: JournalManagedMigrationRole = .visibleRoot
    ) throws -> JournalLegacyShadowImportArtifact {
        let entryID = EntryID(
            rawValue: UUID(
                uuidString: String(format: "76000000-0000-4000-8000-%012d", entryIDIndex)
            )!
        )
        let day = "2026-07-22"
        let locator = try StorageLocator.current(entryID: entryID, dateString: day)
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: locator.storageBasename,
            date: day,
            title: "Audit title \(index)",
            updatedAt: Date(timeIntervalSince1970: 1_750_100_000 + Double(index))
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecarBytes = try encoder.encode(sidecar)
        let versioned = VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: try XCTUnwrap(DateFormatting.day(from: day)),
                body: "Audit body \(index)",
                sidecar: sidecar,
                entryID: locator.storageBasename
            ),
            revision: try .legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: String(repeating: "9", count: 64)
            ),
            locator: locator
        )
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: versioned,
            canonicalSidecarJSON: sidecarBytes
        )
        return JournalLegacyShadowImportArtifact(
            sourceKind: sourceKind,
            event: event,
            canonicalLegacyEventBytes: try event.canonicalJSONData(),
            canonicalSidecarBytes: sidecarBytes,
            migrationRole: role,
            pairState: .complete,
            operationState: .complete,
            materializationState: .materialized
        )
    }

    func tombstoneArtifact(
        index: Int,
        entryIDIndex: Int,
        sourceKind: JournalLegacyImportSourceKind
    ) throws -> JournalLegacyShadowImportArtifact {
        let snapshot = try snapshotArtifact(
            index: index,
            entryIDIndex: entryIDIndex,
            sourceKind: sourceKind
        )
        guard case .snapshot(let content) = snapshot.event.payload else {
            throw NSError(domain: "FoundationLegacyManagedImportAuditTests", code: 1)
        }
        let pathParts = content.locator.dateString.split(separator: "-")
        let relativeStem = "entries/\(pathParts[0])/\(pathParts[1])/\(content.locator.storageBasename)"
        let projection = try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: "\(relativeStem).md",
                    newData: nil
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: "\(relativeStem).json",
                    newData: nil
                ),
            ]
        )
        var writerAcknowledgement = snapshot.event.writerAcknowledgement
        writerAcknowledgement.protocolVersion = .branchSnapshotV4
        let tombstone = try JournalEntryBranchEvent.tombstone(
            operationID: UUID(
                uuidString: String(format: "77000000-0000-4000-8000-%012d", index)
            )!,
            semanticCommandDigest: String(repeating: "a", count: 64),
            entryID: snapshot.event.entryID,
            parentEventHashes: [],
            authorizationLineage: snapshot.event.authorizationLineage,
            writerAcknowledgement: writerAcknowledgement,
            projection: projection,
            deletedLocators: [content.locator]
        )
        return JournalLegacyShadowImportArtifact(
            sourceKind: sourceKind,
            event: tombstone,
            canonicalLegacyEventBytes: try tombstone.canonicalJSONData(),
            canonicalSidecarBytes: nil,
            migrationRole: .visibleRoot,
            pairState: .notApplicable,
            operationState: .complete,
            materializationState: .materialized
        )
    }

    func normalManagedMutation() throws -> JournalManagedStoreMutation {
        let entryID = try EntryID("78000000-0000-4000-8000-000000000001")
        let operationID = UUID(uuidString: "79000000-0000-4000-8000-000000000001")!
        let semanticDigest = String(repeating: "d", count: 64)
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Normal title",
            body: "Normal body",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1_750_100_100,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1_750_100_101,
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
            writerEvidence: .managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "1", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(repeating: "2", count: 64),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: snapshot
        )
        let canonical = try event.canonicalJSONData()
        return JournalManagedStoreMutation(
            namespaceID: namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonical,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonical,
                    parentHashes: [],
                    completeHeadSetDigest: String(repeating: "3", count: 64),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "4", count: 64)
                ),
            ],
            syncChangeID: "audit-normal-operation",
            syncLogicalKind: 0,
            syncLogicalDigest: String(repeating: "5", count: 64),
            createdAtMilliseconds: 1_750_100_101
        )
    }
}

private final class LegacyManagedImportAuditDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              database != nil else {
            throw NSError(domain: "FoundationLegacyManagedImportAuditTests", code: 2)
        }
        try execute("PRAGMA foreign_keys = ON")
    }

    func execute(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationLegacyManagedImportAuditTests",
                code: Int(database.map(sqlite3_errcode) ?? SQLITE_ERROR)
            )
        }
    }

    func integer(_ sql: String) throws -> Int {
        guard let database else {
            throw NSError(domain: "FoundationLegacyManagedImportAuditTests", code: 3)
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationLegacyManagedImportAuditTests", code: 4)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationLegacyManagedImportAuditTests", code: 5)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func insertLeakedProjection(
        namespaceID: String,
        entryID: String,
        eventHash: String
    ) throws {
        let availableColumns = try columns(in: "entry_projection")
        var names = [
            "namespace_id", "entry_id", "selected_event_hash",
            "complete_head_set_digest", "title", "body",
            "created_at_ms", "created_at_provenance", "updated_at_ms",
            "is_starred", "lifecycle_state", "conflict_state",
            "projection_generation",
        ]
        var values = [
            "'\(namespaceID)'", "'\(entryID)'", "'\(eventHash)'",
            "'\(String(repeating: "e", count: 64))'", "'ANCHOR LEAK'", "'ANCHOR LEAK'",
            "NULL", "0", "0", "0", "0", "0", "1",
        ]
        if availableColumns.contains("journal_day") {
            names.append("journal_day")
            values.append("'2026-07-22'")
        }
        if availableColumns.contains("media_count") {
            names.append("media_count")
            values.append("0")
        }
        try execute(
            "INSERT INTO entry_projection (\(names.joined(separator: ", "))) "
                + "VALUES (\(values.joined(separator: ", ")))"
        )
    }

    func close() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }

    private func columns(in table: String) throws -> Set<String> {
        guard let database else {
            throw NSError(domain: "FoundationLegacyManagedImportAuditTests", code: 6)
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(\(table))",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw NSError(domain: "FoundationLegacyManagedImportAuditTests", code: 7)
        }
        defer { sqlite3_finalize(statement) }
        var result = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let value = sqlite3_column_text(statement, 1) else { continue }
            result.insert(String(cString: value))
        }
        return result
    }
}
