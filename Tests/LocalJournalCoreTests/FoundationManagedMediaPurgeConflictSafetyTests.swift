import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedMediaPurgeConflictSafetyTests: XCTestCase {
    func testPermanentPurgeRemovesEveryDeviceBindingAndProtectedLocalPayload() async throws {
        let fixture = try ManagedMediaConflictFixture(label: "media-purge")
        defer { fixture.remove() }
        let (repository, revision) = try await fixture.createMediaEntry()

        XCTAssertEqual(try fixture.bindingCount(), 1)
        XCTAssertEqual(try fixture.protectedBindingByteCount(), fixture.localPayload.count)

        _ = try await repository.commit(
            fixture.permanentDeleteCommand(
                revision: revision,
                operationIndex: 2
            )
        )

        XCTAssertEqual(try fixture.bindingCount(), 0)
        XCTAssertEqual(try fixture.protectedBindingByteCount(), 0)
        await repository.close()
    }

    func testMediaPurgeFailureRollsBackBindingPayloadAndEntireDatabaseState() async throws {
        let fixture = try ManagedMediaConflictFixture(label: "media-purge-rollback")
        defer { fixture.remove() }
        let (repository, revision) = try await fixture.createMediaEntry()
        let exactPreState = try fixture.mediaPurgeState()

        do {
            _ = try await repository.commit(
                fixture.permanentDeleteCommand(
                    revision: revision,
                    operationIndex: 3
                ),
                failurePoint: .beforeCommit
            )
            XCTFail("Expected purge failure before commit.")
        } catch {
            // The exact task-owned SQLite state below is authoritative.
        }

        XCTAssertEqual(try fixture.mediaPurgeState(), exactPreState)
        XCTAssertEqual(try fixture.bindingCount(), 1)
        XCTAssertEqual(try fixture.protectedBindingByteCount(), fixture.localPayload.count)
        await repository.close()
    }

    func testConflictResolutionRequiresExactCompleteHeadSet() async throws {
        let fixture = try ManagedMediaConflictFixture(label: "conflict-exact-heads")
        defer { fixture.remove() }
        let conflict = try await fixture.createConflict()
        let operationsBefore = try fixture.tableCount("operations")

        let incompleteHeads = [conflict.heads[0]]
        await assertConflictResolutionRejected {
            try await conflict.repository.commit(
                fixture.resolveCommand(
                    heads: incompleteHeads,
                    headSetDigest: fixture.headSetDigest(incompleteHeads),
                    snapshot: conflict.resolvedSnapshot,
                    operationIndex: 12
                )
            )
        }

        let headsAfterRejectedSubset = try await conflict.store.headEventHashes(
            entryID: fixture.entryID.description
        )
        XCTAssertEqual(headsAfterRejectedSubset, conflict.heads)
        XCTAssertEqual(try fixture.tableCount("operations"), operationsBefore)
        await conflict.repository.close()
    }

    func testConflictResolutionRejectsLocatorOrCreationMetadataMismatch() async throws {
        for damage in ManagedConflictInvariantDamage.allCases {
            let fixture = try ManagedMediaConflictFixture(
                label: "conflict-invariant-\(damage)"
            )
            defer { fixture.remove() }
            let conflict = try await fixture.createConflict(
                branchDay: damage == .headLocator ? "2026-07-23" : nil,
                branchCreatedAt: damage == .headCreation ? 2_000 : nil
            )
            let proposed: JournalManagedSnapshotV1
            switch damage {
            case .headLocator, .headCreation:
                proposed = conflict.resolvedSnapshot
            case .resolvedLocator:
                proposed = try fixture.snapshot(
                    day: "2026-07-24",
                    title: "Resolved",
                    body: "Resolved",
                    createdAt: 1_000,
                    provenance: .nativeManagedCreate,
                    updatedAt: 4
                )
            case .resolvedCreation:
                proposed = try fixture.snapshot(
                    title: "Resolved",
                    body: "Resolved",
                    createdAt: 3_000,
                    provenance: .verifiedLegacyRootCreate,
                    updatedAt: 4
                )
            }
            let operationsBefore = try fixture.tableCount("operations")

            await assertConflictResolutionRejected {
                try await conflict.repository.commit(
                    fixture.resolveCommand(
                        heads: conflict.heads,
                        headSetDigest: fixture.headSetDigest(conflict.heads),
                        snapshot: proposed,
                        operationIndex: 13
                    )
                )
            }

            XCTAssertEqual(try fixture.tableCount("operations"), operationsBefore)
            let headsAfterRejectedMetadata = try await conflict.store
                .headEventHashes(entryID: fixture.entryID.description)
            XCTAssertEqual(headsAfterRejectedMetadata, conflict.heads)
            await conflict.repository.close()
        }
    }

    func testExactMetadataPreservingResolutionCommitsOneOperationWithAllParents() async throws {
        let fixture = try ManagedMediaConflictFixture(label: "conflict-allowed")
        defer { fixture.remove() }
        let conflict = try await fixture.createConflict()
        let operationsBefore = try fixture.tableCount("operations")
        let membersBefore = try fixture.tableCount("operation_members")

        let command = fixture.resolveCommand(
            heads: conflict.heads,
            headSetDigest: fixture.headSetDigest(conflict.heads),
            snapshot: conflict.resolvedSnapshot,
            operationIndex: 14
        )
        let commit = try await conflict.repository.commit(command)
        let stored = try await conflict.repository.managedEntry(id: fixture.entryID)
        let resolvedHash = commit.revisions[0].selectedHeadHash

        XCTAssertEqual(commit.outcome, .committed)
        XCTAssertEqual(try fixture.tableCount("operations"), operationsBefore + 1)
        XCTAssertEqual(try fixture.tableCount("operation_members"), membersBefore + 1)
        XCTAssertEqual(
            try fixture.operationMemberCount(operationID: command.operationID),
            1
        )
        XCTAssertEqual(
            try fixture.parentHashes(eventHash: resolvedHash),
            conflict.heads
        )
        let headsAfterResolution = try await conflict.store.headEventHashes(
            entryID: fixture.entryID.description
        )
        XCTAssertEqual(headsAfterResolution, [resolvedHash])
        XCTAssertEqual(stored.snapshot, conflict.resolvedSnapshot)
        await conflict.repository.close()
    }
}

private enum ManagedConflictInvariantDamage: String, CaseIterable {
    case headLocator
    case headCreation
    case resolvedLocator
    case resolvedCreation
}

private struct ManagedMediaPurgeState: Equatable {
    let operations: Int
    let events: Int
    let operationMembers: Int
    let heads: Int
    let projections: Int
    let syncOutbox: Int
    let exportOutbox: Int
    let purgeFences: Int
    let redactionManifests: Int
    let purgeReachability: Int
    let deviceBindings: Int
    let protectedPayloadHex: String
}

private struct ManagedConflictFixtureState {
    let repository: SQLiteJournalRepository
    let store: JournalManagedStore
    let heads: [String]
    let resolvedSnapshot: JournalManagedSnapshotV1
}

private struct ManagedMediaConflictFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let entryID = try! EntryID("96000000-0000-4000-8000-000000000001")
    let portableMediaID = try! JournalPortableMediaID(
        rawValue: String(repeating: "9", count: 64)
    )
    let localPayload = Data("task-owned-local-photo-library-payload".utf8)

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-media-conflict-\(label)-\(UUID().uuidString)",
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

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "task-owned-\(UUID().uuidString)",
                migrationEpoch: String(repeating: "d", count: 64),
                createdAtMilliseconds: 1
            )
        )
    }

    func createMediaEntry() async throws -> (
        SQLiteJournalRepository,
        ManagedHeadRevision
    ) {
        let store = try await createStore()
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: writerEvidence
        )
        let reference = try JournalPortableMediaReference(
            id: portableMediaID,
            kind: .image,
            captureDateMilliseconds: 500,
            pixelWidth: 4_032,
            pixelHeight: 3_024
        )
        let mediaSnapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Media entry",
            body: "Media body",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1,
            portableMediaReferences: [reference],
            pinnedPortableMediaIDs: [portableMediaID],
            hiddenPortableMediaIDs: []
        )
        let commit = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                namespaceID: namespaceID,
                operationID: operationID(1),
                semanticCommandDigest: digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: mediaSnapshot
                    ),
                ],
                createdAtMilliseconds: 1,
                deviceMediaBindings: [
                    JournalManagedLegacyDeviceMediaBinding(
                        portableMediaID: portableMediaID,
                        bindingKind: 0,
                        protectedLocalPayload: localPayload,
                        bindingState: 1,
                        updatedAtMilliseconds: 1
                    ),
                ]
            )
        )
        return (repository, commit.revisions[0])
    }

    func createConflict(
        branchDay: String? = nil,
        branchCreatedAt: Int64? = nil
    ) async throws -> ManagedConflictFixtureState {
        let store = try await createStore()
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: writerEvidence
        )
        let initialSnapshot = try snapshot(
            title: "Initial",
            body: "Initial",
            createdAt: 1_000,
            provenance: .nativeManagedCreate,
            updatedAt: 1
        )
        let initial = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                namespaceID: namespaceID,
                operationID: operationID(10),
                semanticCommandDigest: digest("1"),
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: initialSnapshot
                    ),
                ],
                createdAtMilliseconds: 1
            )
        )
        let branchSnapshot = try snapshot(
            day: branchDay ?? "2026-07-22",
            title: "Concurrent",
            body: "Concurrent",
            createdAt: branchCreatedAt ?? 1_000,
            provenance: .nativeManagedCreate,
            updatedAt: 2
        )
        let branchOperation = operationID(11)
        let branchEvent = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID,
            operationID: branchOperation,
            semanticCommandDigest: digest("2"),
            parentEventHashes: [],
            operationEntryIDs: nil,
            writerEvidence: writerEvidence,
            snapshot: branchSnapshot
        )
        let branchBytes = try branchEvent.canonicalJSONData()
        let heads = [
            initial.revisions[0].selectedHeadHash,
            branchEvent.selfHash,
        ].sorted()
        _ = try await store.applyCanonicalManaged(
            JournalManagedStoreMutation(
                namespaceID: namespaceID,
                operationID: branchOperation.uuidString.lowercased(),
                semanticDigest: digest("2"),
                canonicalManifest: branchBytes,
                members: [
                    JournalManagedStoreMutation.Member(
                        entryID: entryID.description,
                        eventHash: branchEvent.selfHash,
                        canonicalEvent: branchBytes,
                        parentHashes: [],
                        completeHeadSetDigest: headSetDigest(heads),
                        title: branchSnapshot.title,
                        body: branchSnapshot.body,
                        createdAtMilliseconds: branchSnapshot.createdAtMilliseconds,
                        createdAtProvenance: branchSnapshot.createdAtProvenance,
                        updatedAtMilliseconds: branchSnapshot.updatedAtMilliseconds,
                        isStarred: branchSnapshot.isStarred,
                        lifecycleState: 0,
                        conflictState: 1,
                        projectionGeneration: 2,
                        exportTargetDigest: hash("export")
                    ),
                ],
                syncChangeID: "conflict-branch",
                syncLogicalKind: 0,
                syncLogicalDigest: hash("conflict-sync"),
                createdAtMilliseconds: 2
            )
        )
        return ManagedConflictFixtureState(
            repository: repository,
            store: store,
            heads: heads,
            resolvedSnapshot: try snapshot(
                title: "Resolved",
                body: "Resolved",
                createdAt: 1_000,
                provenance: .nativeManagedCreate,
                updatedAt: 3
            )
        )
    }

    func snapshot(
        day: String = "2026-07-22",
        title: String,
        body: String,
        createdAt: Int64,
        provenance: JournalManagedCreatedAtProvenance,
        updatedAt: Int64
    ) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: day,
            title: title,
            body: body,
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: createdAt,
            createdAtProvenance: provenance,
            updatedAtMilliseconds: updatedAt,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
    }

    func permanentDeleteCommand(
        revision: ManagedHeadRevision,
        operationIndex: Int
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: namespaceID,
            operationID: operationID(operationIndex),
            semanticCommandDigest: digest("3"),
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

    func resolveCommand(
        heads: [String],
        headSetDigest: String,
        snapshot: JournalManagedSnapshotV1,
        operationIndex: Int
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: namespaceID,
            operationID: operationID(operationIndex),
            semanticCommandDigest: digest("4"),
            changes: [
                .resolveSnapshot(
                    entryID: entryID,
                    expectedHeadHashes: heads,
                    expectedHeadSetDigest: headSetDigest,
                    snapshot: snapshot
                ),
            ],
            createdAtMilliseconds: Int64(operationIndex)
        )
    }

    func mediaPurgeState() throws -> ManagedMediaPurgeState {
        let database = try ManagedSafetyRawDatabase(url: databaseURL)
        defer { database.close() }
        return ManagedMediaPurgeState(
            operations: try database.integer("SELECT COUNT(*) FROM operations"),
            events: try database.integer("SELECT COUNT(*) FROM event_nodes"),
            operationMembers: try database.integer("SELECT COUNT(*) FROM operation_members"),
            heads: try database.integer("SELECT COUNT(*) FROM entry_head_candidates"),
            projections: try database.integer("SELECT COUNT(*) FROM entry_projection"),
            syncOutbox: try database.integer("SELECT COUNT(*) FROM sync_outbox"),
            exportOutbox: try database.integer("SELECT COUNT(*) FROM export_outbox"),
            purgeFences: try database.integer("SELECT COUNT(*) FROM purge_fences"),
            redactionManifests: try database.integer("SELECT COUNT(*) FROM redaction_manifests"),
            purgeReachability: try database.integer("SELECT COUNT(*) FROM purge_reachability"),
            deviceBindings: try database.integer("SELECT COUNT(*) FROM device_media_bindings"),
            protectedPayloadHex: try database.text(
                "SELECT COALESCE(hex(MAX(protected_local_payload)), '') FROM device_media_bindings"
            )
        )
    }

    func bindingCount() throws -> Int {
        let database = try ManagedSafetyRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer(
            "SELECT COUNT(*) FROM device_media_bindings WHERE portable_media_id = '\(portableMediaID.rawValue)'"
        )
    }

    func protectedBindingByteCount() throws -> Int {
        let database = try ManagedSafetyRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer(
            "SELECT COALESCE(SUM(length(protected_local_payload)), 0) FROM device_media_bindings WHERE portable_media_id = '\(portableMediaID.rawValue)'"
        )
    }

    func tableCount(_ table: String) throws -> Int {
        let allowed = ["operations", "operation_members"]
        precondition(allowed.contains(table))
        let database = try ManagedSafetyRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer("SELECT COUNT(*) FROM \(table)")
    }

    func operationMemberCount(operationID: UUID) throws -> Int {
        let database = try ManagedSafetyRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer(
            "SELECT COUNT(*) FROM operation_members WHERE operation_id = '\(operationID.uuidString.lowercased())'"
        )
    }

    func parentHashes(eventHash: String) throws -> [String] {
        let database = try ManagedSafetyRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.textRows(
            "SELECT parent_hash FROM event_parents WHERE event_hash = '\(eventHash)' ORDER BY ordinal"
        )
    }

    func operationID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "97000000-0000-4000-8000-%012d", value))!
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
        var payload = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { payload.append(contentsOf: $0) }
            payload.append(Data(hash.utf8))
        }
        var scoped = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        scoped.append(0)
        scoped.append(payload)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private func assertConflictResolutionRejected(
    file: StaticString = #filePath,
    line: UInt = #line,
    operation: () async throws -> SQLiteManagedRepositoryCommit
) async {
    do {
        _ = try await operation()
        XCTFail("Expected conflict resolution to fail closed", file: file, line: line)
    } catch {
        // Rejection type is deliberately not coupled to UI error mapping.
    }
}

private final class ManagedSafetyRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else {
            throw NSError(domain: "FoundationManagedMediaPurgeConflictSafetyTests", code: 1)
        }
        sqlite3_extended_result_codes(database, 1)
        guard sqlite3_exec(database, "PRAGMA foreign_keys = ON", nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "FoundationManagedMediaPurgeConflictSafetyTests", code: 2)
        }
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedMediaPurgeConflictSafetyTests", code: 3)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationManagedMediaPurgeConflictSafetyTests", code: 4)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        try textRows(sql).first ?? ""
    }

    func textRows(_ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedMediaPurgeConflictSafetyTests", code: 5)
        }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return values }
            guard result == SQLITE_ROW,
                  let value = sqlite3_column_text(statement, 0) else {
                throw NSError(domain: "FoundationManagedMediaPurgeConflictSafetyTests", code: 6)
            }
            values.append(String(cString: value))
        }
    }

    func close() {
        guard let database else { return }
        sqlite3_close_v2(database)
        self.database = nil
    }

    deinit { close() }
}
