import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyManagedImportStoreTests: XCTestCase {
    func testVisibleRootBatchPersistsGraphMappingLedgerAndSearchWithoutPublication() async throws {
        let fixture = try LegacyManagedImportStoreFixture(label: "visible")
        defer { fixture.remove() }
        let artifact = try fixture.artifact(index: 1, role: .visibleRoot)
        let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
        let store = try await fixture.createStore()

        let outcome = try await store.applyLegacyImportBatch(
            fixture.batch(planned, observedAtMilliseconds: 1_750_000_001)
        )

        XCTAssertEqual(outcome, .committed(searchIndexed: true))
        let visibleCounts = try await store.counts()
        XCTAssertEqual(
            visibleCounts,
            JournalManagedStoreCounts(
                events: 1,
                operations: 1,
                operationMembers: 1,
                headCandidates: 1,
                projections: 1,
                syncOutboxItems: 0,
                exportOutboxItems: 0
            )
        )
        let visibleLedger = try await store.legacyImportLedger(
            migrationEpochDigest: fixture.migrationEpochDigest
        )
        XCTAssertEqual(visibleLedger, planned.ledger)
        _ = try await store.verifyIntegrity()
        await store.close()

        let database = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM migration_ledger"), 1)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM legacy_import_artifacts"), 1)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM managed_entry_fts"), 1)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM search_index_state WHERE state = 1 AND indexed_projection_generation = 1"
            ),
            1
        )
    }

    func testDraftBaseAnchorPersistsOnlyGraphMappingAndLedger() async throws {
        let fixture = try LegacyManagedImportStoreFixture(label: "anchor")
        defer { fixture.remove() }
        let artifact = try fixture.artifact(index: 2, role: .draftBaseAnchor)
        let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
        let store = try await fixture.createStore()

        let anchorOutcome = try await store.applyLegacyImportBatch(
            fixture.batch(planned, observedAtMilliseconds: 1_750_000_002)
        )
        XCTAssertEqual(anchorOutcome, .committed(searchIndexed: true))
        let anchorCounts = try await store.counts()
        XCTAssertEqual(
            anchorCounts,
            JournalManagedStoreCounts(
                events: 1,
                operations: 1,
                operationMembers: 1,
                headCandidates: 0,
                projections: 0,
                syncOutboxItems: 0,
                exportOutboxItems: 0
            )
        )
        _ = try await store.verifyIntegrity()
        await store.close()

        let database = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM legacy_import_artifacts"), 1)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM managed_entry_fts"), 0)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM purge_fences"), 0)
    }

    func testEveryCanonicalImportFaultRollsBackEventsMappingsAndCursor() async throws {
        for point in JournalManagedLegacyImportTransactionPoint.allCases {
            let fixture = try LegacyManagedImportStoreFixture(
                label: "rollback-\(point.rawValue)"
            )
            defer { fixture.remove() }
            let artifact = try fixture.artifact(index: 3, role: .visibleRoot)
            let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
            let store = try await fixture.createStore()

            do {
                _ = try await store.applyLegacyImportBatch(
                    fixture.batch(planned, observedAtMilliseconds: 1_750_000_003),
                    failurePoint: point
                )
                XCTFail("Expected fault at \(point)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .injectedLegacyImportFailure(point)
                )
            }
            let rolledBackCounts = try await store.counts()
            let rolledBackLedger = try await store.legacyImportLedger(
                migrationEpochDigest: fixture.migrationEpochDigest
            )
            XCTAssertEqual(rolledBackCounts, .zero)
            XCTAssertNil(rolledBackLedger)
            await store.close()

            let database = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
            XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM legacy_import_artifacts"), 0)
            database.close()
        }
    }

    func testRestartUsesDurableCursorAndRepeatedImportIsExactFixedPoint() async throws {
        let fixture = try LegacyManagedImportStoreFixture(label: "restart")
        defer { fixture.remove() }
        let artifacts = try [
            fixture.artifact(index: 4, role: .visibleRoot),
            fixture.artifact(index: 5, role: .visibleRoot),
        ]
        let first = try fixture.plan(artifacts, maximumArtifactCount: 1)
        var store = try await fixture.createStore()
        let firstOutcome = try await store.applyLegacyImportBatch(
            fixture.batch(first, observedAtMilliseconds: 1_750_000_004)
        )
        XCTAssertEqual(firstOutcome, .committed(searchIndexed: true))
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let durable = try await store.legacyImportLedger(
            migrationEpochDigest: fixture.migrationEpochDigest
        )
        XCTAssertEqual(durable, first.ledger)
        let second = try fixture.plan(
            artifacts,
            ledger: try XCTUnwrap(durable),
            maximumArtifactCount: 1
        )
        let secondOutcome = try await store.applyLegacyImportBatch(
            fixture.batch(second, observedAtMilliseconds: 1_750_000_005)
        )
        XCTAssertEqual(secondOutcome, .committed(searchIndexed: true))
        XCTAssertEqual(second.ledger.isComplete, true)

        let retryOutcome = try await store.applyLegacyImportBatch(
            fixture.batch(second, observedAtMilliseconds: 1_750_000_006)
        )
        XCTAssertEqual(retryOutcome, .alreadyCommitted(searchIndexed: true))
        let restartCounts = try await store.counts()
        XCTAssertEqual(restartCounts.events, 2)
        await store.close()
    }

    func testSearchFaultCannotRollBackCanonicalImportAndRestartableRebuildCompletes() async throws {
        let fixture = try LegacyManagedImportStoreFixture(label: "search-fault")
        defer { fixture.remove() }
        let artifact = try fixture.artifact(index: 6, role: .visibleRoot)
        let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
        let store = try await fixture.createStore()

        let searchFaultOutcome = try await store.applyLegacyImportBatch(
            fixture.batch(planned, observedAtMilliseconds: 1_750_000_006),
            searchFailurePoint: .afterCanonicalCommitBeforeSearch
        )
        XCTAssertEqual(searchFaultOutcome, .committed(searchIndexed: false))
        let searchFaultCounts = try await store.counts()
        XCTAssertEqual(searchFaultCounts.events, 1)
        XCTAssertEqual(searchFaultCounts.projections, 1)

        let before = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(try before.integer("SELECT COUNT(*) FROM managed_entry_fts"), 0)
        XCTAssertEqual(
            try before.integer("SELECT COUNT(*) FROM search_index_state WHERE state = 0"),
            1
        )
        before.close()

        let rebuilt = try await store.resumeLegacyImportSearchIndex()
        XCTAssertEqual(rebuilt, true)
        await store.close()
        let after = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
        defer { after.close() }
        XCTAssertEqual(try after.integer("SELECT COUNT(*) FROM managed_entry_fts"), 1)
        XCTAssertEqual(
            try after.integer("SELECT COUNT(*) FROM search_index_state WHERE state = 1"),
            1
        )
    }

    func testConflictRootsRemainSiblingsAndNeverEnterSearchOrInferPurge() async throws {
        let fixture = try LegacyManagedImportStoreFixture(label: "conflict")
        defer { fixture.remove() }
        let artifacts = try [
            fixture.artifact(
                index: 7,
                entryIDIndex: 700,
                role: .visibleRoot,
                sourceKind: .conflictHead
            ),
            fixture.artifact(
                index: 8,
                entryIDIndex: 700,
                role: .visibleRoot,
                sourceKind: .conflictHead
            ),
        ]
        let planned = try fixture.plan(artifacts, maximumArtifactCount: 2)
        let store = try await fixture.createStore()

        let outcome = try await store.applyLegacyImportBatch(
            fixture.batch(planned, observedAtMilliseconds: 1_750_000_008)
        )
        XCTAssertEqual(outcome, .committed(searchIndexed: true))
        let counts = try await store.counts()
        XCTAssertEqual(counts.events, 2)
        XCTAssertEqual(counts.headCandidates, 2)
        XCTAssertEqual(counts.projections, 1)
        await store.close()

        let database = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM conflicts"), 1)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM entry_projection WHERE selected_event_hash IS NULL AND conflict_state = 1"
            ),
            1
        )
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM managed_entry_fts"), 0)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM purge_fences"), 0)
    }

    func testSolePermanentTombstoneCreatesContentFreeFenceWithoutPriorPayload() async throws {
        let fixture = try LegacyManagedImportStoreFixture(label: "purge-fence")
        defer { fixture.remove() }
        let artifact = try fixture.tombstoneArtifact(index: 9, entryIDIndex: 900)
        let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
        let store = try await fixture.createStore()

        _ = try await store.applyLegacyImportBatch(
            fixture.batch(planned, observedAtMilliseconds: 1_750_000_009)
        )
        let counts = try await store.counts()
        XCTAssertEqual(counts.events, 1)
        XCTAssertEqual(counts.projections, 1)
        await store.close()

        let database = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM purge_fences"), 1)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM entry_projection WHERE lifecycle_state = 2 AND title = '' AND body = ''"
            ),
            1
        )
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM managed_entry_fts"), 0)
        XCTAssertEqual(
            try database.integer("SELECT COUNT(*) FROM event_nodes WHERE payload_kind = 0"),
            0
        )
    }

    func testDeviceBindingAndProtectedDraftGenerationCommitWithCursorAtomically() async throws {
        let fixture = try LegacyManagedImportStoreFixture(label: "binding-draft")
        defer { fixture.remove() }
        let artifact = try fixture.artifact(
            index: 10,
            role: .visibleRoot,
            includeMedia: true
        )
        let planned = try fixture.plan([artifact], maximumArtifactCount: 1)
        let event = try XCTUnwrap(planned.importedEvents.first)
        guard case .snapshot(let snapshot) = event.payload else {
            return XCTFail("Expected snapshot")
        }
        let portableID = try XCTUnwrap(snapshot.portableMediaReferences.first)
            .portableMediaID
        let bindingSecret = Data("task-owned-local-binding-secret".utf8)
        let draft = JournalFirstInstallDraftRecord(
            entryID: event.entryID,
            generation: 3,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
            title: "Draft",
            body: "Protected payload",
            updatedAt: Date(timeIntervalSince1970: 1_750_000_010)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let draftBytes = try encoder.encode(draft)
        let batch = fixture.batch(
            planned,
            observedAtMilliseconds: 1_750_000_010,
            deviceMediaBindings: [
                JournalManagedLegacyDeviceMediaBinding(
                    portableMediaID: portableID,
                    bindingKind: 0,
                    protectedLocalPayload: bindingSecret,
                    bindingState: 1,
                    updatedAtMilliseconds: 1_750_000_010
                ),
            ],
            draftGenerations: [
                JournalManagedLegacyDraftGeneration(
                    kind: .firstInstall,
                    canonicalPayload: draftBytes,
                    baseDisposition: .visibleRoot,
                    baseSourceDigest: event.legacySourceDigest,
                    createdAtMilliseconds: 1_750_000_010,
                    updatedAtMilliseconds: 1_750_000_010
                ),
            ]
        )
        let store = try await fixture.createStore()

        _ = try await store.applyLegacyImportBatch(batch)
        await store.close()

        let database = try LegacyManagedImportRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM device_media_bindings"), 1)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM protected_draft_generations"), 1)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM protected_draft_state"), 1)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM protected_draft_generations WHERE payload_state = 0 AND canonical_payload IS NOT NULL"
            ),
            1
        )
        XCTAssertFalse(try event.canonicalJSONData().contains(bindingSecret))
        XCTAssertEqual(try encoder.encode(draft), draftBytes)
    }
}

private struct LegacyManagedImportStoreFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "6", count: 64)
    let migrationEpochDigest = String(repeating: "7", count: 64)
    let migrationSeedDigest = String(repeating: "8", count: 64)

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-import-\(label)-\(UUID().uuidString)",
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
                localStoreID: "store-\(UUID().uuidString)",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_750_000_000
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
            localDeviceIdentity: "task-owned-fixture"
        ).importBatch(
            handoff: handoff,
            artifacts: artifacts,
            ledger: ledger,
            maximumArtifactCount: maximumArtifactCount
        )
    }

    func batch(
        _ result: JournalLegacyShadowImportBatchResult,
        observedAtMilliseconds: Int64,
        deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding] = [],
        draftGenerations: [JournalManagedLegacyDraftGeneration] = []
    ) -> JournalManagedLegacyImportBatch {
        JournalManagedLegacyImportBatch(
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            validatedInventorySourceFingerprint: String(repeating: "e", count: 64),
            importHandoff: result.importHandoff,
            result: result,
            observedAtMilliseconds: observedAtMilliseconds,
            deviceMediaBindings: deviceMediaBindings,
            draftGenerations: draftGenerations
        )
    }

    func artifact(
        index: Int,
        entryIDIndex: Int? = nil,
        role: JournalManagedMigrationRole,
        sourceKind: JournalLegacyImportSourceKind? = nil,
        includeMedia: Bool = false
    ) throws -> JournalLegacyShadowImportArtifact {
        let suffix = String(format: "%012d", entryIDIndex ?? index)
        let entryID = EntryID(
            rawValue: UUID(uuidString: "73000000-0000-4000-8000-\(suffix)")!
        )
        let day = "2026-07-22"
        let locator = try StorageLocator.current(entryID: entryID, dateString: day)
        let body = "Managed import body \(index)"
        let media = includeMedia ? [MediaRef(
            schemaVersion: 3,
            globalKey: "task-global-\(index)",
            localIdentifier: "task-local-\(index)",
            originDeviceID: "task-device",
            mediaType: .photo,
            filename: "task-\(index).jpg",
            pixelWidth: 100,
            pixelHeight: 100
        )] : []
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: locator.storageBasename,
            date: day,
            title: "Managed import \(index)",
            mediaRefs: media,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index))
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecarBytes = try encoder.encode(sidecar)
        let versioned = VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: try XCTUnwrap(DateFormatting.day(from: day)),
                body: body,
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
            sourceKind: sourceKind
                ?? (role == .draftBaseAnchor ? .draftBaseAnchor : .branchHead),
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
        entryIDIndex: Int
    ) throws -> JournalLegacyShadowImportArtifact {
        let snapshot = try artifact(
            index: index,
            entryIDIndex: entryIDIndex,
            role: .visibleRoot
        )
        guard case .snapshot(let content) = snapshot.event.payload else {
            throw NSError(domain: "FoundationLegacyManagedImportStoreTests", code: 5)
        }
        let dateParts = content.locator.dateString.split(separator: "-")
        let relativeBase = "entries/\(dateParts[0])/\(dateParts[1])/\(content.locator.storageBasename)"
        let projection = try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: relativeBase + ".json",
                    newData: nil
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: relativeBase + ".md",
                    newData: nil
                ),
            ]
        )
        let writer = JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: snapshot.event.writerAcknowledgement
                .deviceIdentityDigest,
            appBuild: snapshot.event.writerAcknowledgement.appBuild,
            protocolVersion: .branchSnapshotV4
        )
        let tombstone = try JournalEntryBranchEvent.tombstone(
            operationID: UUID(
                uuidString: String(
                    format: "74000000-0000-4000-8000-%012d",
                    index
                )
            )!,
            semanticCommandDigest: String(repeating: "a", count: 64),
            entryID: snapshot.event.entryID,
            parentEventHashes: [],
            authorizationLineage: snapshot.event.authorizationLineage,
            writerAcknowledgement: writer,
            projection: projection,
            deletedLocators: [content.locator]
        )
        return JournalLegacyShadowImportArtifact(
            sourceKind: .branchHead,
            event: tombstone,
            canonicalLegacyEventBytes: try tombstone.canonicalJSONData(),
            canonicalSidecarBytes: nil,
            migrationRole: .visibleRoot,
            pairState: .notApplicable,
            operationState: .complete,
            materializationState: .materialized
        )
    }
}

private final class LegacyManagedImportRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              database != nil else {
            throw NSError(domain: "FoundationLegacyManagedImportStoreTests", code: 1)
        }
    }

    func integer(_ sql: String) throws -> Int {
        guard let database else {
            throw NSError(domain: "FoundationLegacyManagedImportStoreTests", code: 2)
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationLegacyManagedImportStoreTests", code: 3)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationLegacyManagedImportStoreTests", code: 4)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func close() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }
}
