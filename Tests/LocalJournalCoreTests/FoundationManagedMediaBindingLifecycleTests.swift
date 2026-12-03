import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedMediaBindingLifecycleTests: XCTestCase {
    func testMediaRemoveDeletesBindingWhenNoCurrentHeadReferencesPortableID() async throws {
        let fixture = try ManagedMediaBindingFixture(label: "last-reference-remove")
        defer { fixture.remove() }
        let seeded = try await fixture.seed(entries: [fixture.firstEntryID])

        let removed = await seeded.repository.applyMedia(
            MediaMutationCommand(
                operationID: fixture.operationID(2),
                entryID: fixture.firstEntryID,
                expectedVersionToken: .managedHead(
                    try XCTUnwrap(seeded.revisions[fixture.firstEntryID])
                ),
                mutation: .remove(refs: [fixture.localMediaRef])
            )
        )
        let updated = try appliedMediaEntry(removed)

        XCTAssertTrue(updated.entry.sidecar.mediaRefs.isEmpty)
        XCTAssertEqual(try fixture.bindingCount(), 0)
        XCTAssertEqual(try fixture.protectedPayloadByteCount(), 0)
        await seeded.repository.close()
    }

    func testMediaRemoveKeepsBindingWhileAnotherEntryCurrentHeadReferencesPortableID() async throws {
        let fixture = try ManagedMediaBindingFixture(label: "shared-reference-remove")
        defer { fixture.remove() }
        let seeded = try await fixture.seed(
            entries: [fixture.firstEntryID, fixture.secondEntryID]
        )

        let removed = await seeded.repository.applyMedia(
            MediaMutationCommand(
                operationID: fixture.operationID(3),
                entryID: fixture.firstEntryID,
                expectedVersionToken: .managedHead(
                    try XCTUnwrap(seeded.revisions[fixture.firstEntryID])
                ),
                mutation: .remove(refs: [fixture.localMediaRef])
            )
        )
        let updated = try appliedMediaEntry(removed)
        let other = try await seeded.store.canonicalManagedEvent(
            eventHash: try XCTUnwrap(
                seeded.revisions[fixture.secondEntryID]?.selectedHeadHash
            )
        )

        XCTAssertTrue(updated.entry.sidecar.mediaRefs.isEmpty)
        guard case .snapshot(let otherSnapshot)? = other?.payload else {
            return XCTFail("The other entry current head must remain a snapshot.")
        }
        XCTAssertEqual(
            otherSnapshot.portableMediaReferences.map(\.portableMediaID),
            [fixture.portableMediaID]
        )
        let expectedPayloadByteCount = try fixture.localPayload.count
        XCTAssertEqual(try fixture.bindingCount(), 1)
        XCTAssertEqual(
            try fixture.protectedPayloadByteCount(),
            expectedPayloadByteCount
        )
        await seeded.repository.close()
    }

    func testEveryMediaRemovalFailurePointRollsBackHeadBindingAndPayload() async throws {
        XCTAssertFalse(JournalManagedTransactionPoint.allCases.isEmpty)
        for point in JournalManagedTransactionPoint.allCases {
            let fixture = try ManagedMediaBindingFixture(
                label: "remove-rollback-\(point.rawValue)"
            )
            defer { fixture.remove() }
            let seeded = try await fixture.seed(entries: [fixture.firstEntryID])
            let exactPreState = try fixture.state()
            let revision = try XCTUnwrap(seeded.revisions[fixture.firstEntryID])

            do {
                _ = try await seeded.repository.commit(
                    fixture.directRemovalCommand(
                        entryID: fixture.firstEntryID,
                        revision: revision,
                        operationIndex: 10
                    ),
                    failurePoint: point
                )
                XCTFail("Expected media removal failure at \(point.rawValue).")
            } catch {
                // Exact SQLite state below is the atomicity contract.
            }

            XCTAssertEqual(
                try fixture.state(),
                exactPreState,
                "Failure at \(point.rawValue) exposed a head/binding split."
            )
            await seeded.repository.close()
        }
    }

    func testPermanentPurgeKeepsSharedBindingRequiredByAnotherEntryCurrentHead() async throws {
        let fixture = try ManagedMediaBindingFixture(label: "shared-binding-purge")
        defer { fixture.remove() }
        let seeded = try await fixture.seed(
            entries: [fixture.firstEntryID, fixture.secondEntryID]
        )
        let firstRevision = try XCTUnwrap(
            seeded.revisions[fixture.firstEntryID]
        )

        _ = try await seeded.repository.commit(
            fixture.permanentDeleteCommand(
                entryID: fixture.firstEntryID,
                revision: firstRevision,
                operationIndex: 20
            )
        )

        let otherHeads = try await seeded.store.headEventHashes(
            entryID: fixture.secondEntryID.description
        )
        XCTAssertEqual(otherHeads.count, 1)
        let otherEvent = try await seeded.store.canonicalManagedEvent(
            eventHash: try XCTUnwrap(otherHeads.first)
        )
        guard case .snapshot(let otherSnapshot)? = otherEvent?.payload else {
            return XCTFail("The surviving entry must retain its current snapshot.")
        }
        XCTAssertEqual(
            otherSnapshot.portableMediaReferences.map(\.portableMediaID),
            [fixture.portableMediaID]
        )
        let expectedPayloadByteCount = try fixture.localPayload.count
        XCTAssertEqual(try fixture.bindingCount(), 1)
        XCTAssertEqual(
            try fixture.protectedPayloadByteCount(),
            expectedPayloadByteCount
        )
        await seeded.repository.close()
    }
}

private struct ManagedMediaBindingSeed {
    let repository: SQLiteJournalRepository
    let store: JournalManagedStore
    let revisions: [EntryID: ManagedHeadRevision]
}

private struct ManagedMediaBindingState: Equatable {
    let operations: Int
    let events: Int
    let members: Int
    let parents: Int
    let heads: Int
    let projections: Int
    let syncOutbox: Int
    let exportOutbox: Int
    let bindings: Int
    let protectedPayloadHex: String
}

private struct ManagedMediaBindingFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let firstEntryID = try! EntryID("98000000-0000-4000-8000-000000000001")
    let secondEntryID = try! EntryID("98000000-0000-4000-8000-000000000002")
    let portableMediaID = try! JournalPortableMediaID(
        rawValue: String(repeating: "8", count: 64)
    )
    let localMediaRef = MediaRef(
        globalKey: "task-owned-shared-portable-media",
        localIdentifier: "TASK-OWNED-PHOTOS-LOCAL-ID",
        originDeviceID: "task-owned-device",
        creationDate: Date(timeIntervalSince1970: 500),
        mediaType: .photo,
        filename: "task-owned.jpg",
        pixelWidth: 4_032,
        pixelHeight: 3_024
    )

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-media-binding-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    var localPayload: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(localMediaRef)
        }
    }

    var portableReference: JournalPortableMediaReference {
        get throws {
            try JournalPortableMediaReference(
                id: portableMediaID,
                kind: .image,
                captureDateMilliseconds: 500_000,
                pixelWidth: 4_032,
                pixelHeight: 3_024
            )
        }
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

    func seed(entries: [EntryID]) async throws -> ManagedMediaBindingSeed {
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "task-owned-\(UUID().uuidString)",
                migrationEpoch: String(repeating: "d", count: 64),
                createdAtMilliseconds: 1
            )
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: writerEvidence
        )
        let commit = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                namespaceID: namespaceID,
                operationID: operationID(1),
                semanticCommandDigest: digest("1"),
                changes: try entries.map { entryID in
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: nil,
                        snapshot: try mediaSnapshot(entryID: entryID)
                    )
                },
                createdAtMilliseconds: 1,
                deviceMediaBindings: [
                    JournalManagedLegacyDeviceMediaBinding(
                        portableMediaID: portableMediaID,
                        bindingKind: 0,
                        protectedLocalPayload: try localPayload,
                        bindingState: 1,
                        updatedAtMilliseconds: 1
                    ),
                ]
            )
        )
        return ManagedMediaBindingSeed(
            repository: repository,
            store: store,
            revisions: Dictionary(
                uniqueKeysWithValues: commit.revisions.map { ($0.entryID, $0) }
            )
        )
    }

    func mediaSnapshot(entryID: EntryID) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: entryID == firstEntryID ? "2026-07-22" : "2026-07-23",
            title: "Media \(entryID.description.suffix(1))",
            body: "Shared portable media",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1,
            portableMediaReferences: [try portableReference],
            pinnedPortableMediaIDs: [portableMediaID],
            hiddenPortableMediaIDs: []
        )
    }

    func emptyMediaSnapshot(entryID: EntryID) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: entryID == firstEntryID ? "2026-07-22" : "2026-07-23",
            title: "Media \(entryID.description.suffix(1))",
            body: "Shared portable media",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 2,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
    }

    func directRemovalCommand(
        entryID: EntryID,
        revision: ManagedHeadRevision,
        operationIndex: Int
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: namespaceID,
            operationID: operationID(operationIndex),
            semanticCommandDigest: digest("2"),
            changes: [
                .snapshot(
                    entryID: entryID,
                    expectedRevision: revision,
                    snapshot: try! emptyMediaSnapshot(entryID: entryID)
                ),
            ],
            createdAtMilliseconds: Int64(operationIndex)
        )
    }

    func permanentDeleteCommand(
        entryID: EntryID,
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

    func state() throws -> ManagedMediaBindingState {
        let database = try ManagedBindingRawDatabase(url: databaseURL)
        defer { database.close() }
        return ManagedMediaBindingState(
            operations: try database.integer("SELECT COUNT(*) FROM operations"),
            events: try database.integer("SELECT COUNT(*) FROM event_nodes"),
            members: try database.integer("SELECT COUNT(*) FROM operation_members"),
            parents: try database.integer("SELECT COUNT(*) FROM event_parents"),
            heads: try database.integer("SELECT COUNT(*) FROM entry_head_candidates"),
            projections: try database.integer("SELECT COUNT(*) FROM entry_projection"),
            syncOutbox: try database.integer("SELECT COUNT(*) FROM sync_outbox"),
            exportOutbox: try database.integer("SELECT COUNT(*) FROM export_outbox"),
            bindings: try database.integer("SELECT COUNT(*) FROM device_media_bindings"),
            protectedPayloadHex: try database.text(
                "SELECT COALESCE(hex(MAX(protected_local_payload)), '') FROM device_media_bindings"
            )
        )
    }

    func bindingCount() throws -> Int {
        let database = try ManagedBindingRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer(
            "SELECT COUNT(*) FROM device_media_bindings WHERE portable_media_id = '\(portableMediaID.rawValue)'"
        )
    }

    func protectedPayloadByteCount() throws -> Int {
        let database = try ManagedBindingRawDatabase(url: databaseURL)
        defer { database.close() }
        return try database.integer(
            "SELECT COALESCE(SUM(length(protected_local_payload)), 0) FROM device_media_bindings WHERE portable_media_id = '\(portableMediaID.rawValue)'"
        )
    }

    func operationID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "99000000-0000-4000-8000-%012d", value))!
    }

    func digest(_ value: Character) -> String {
        String(repeating: value, count: 64)
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private func appliedMediaEntry(
    _ result: RepositoryResult<VersionedEntry>,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> VersionedEntry {
    switch result {
    case .applied(_, let value), .alreadyApplied(_, let value):
        return value
    case .conflict:
        XCTFail("Unexpected media conflict", file: file, line: line)
    case .pending:
        XCTFail("Unexpected pending media mutation", file: file, line: line)
    case .rejected(_, let error):
        XCTFail("Unexpected media rejection: \(error.code)", file: file, line: line)
    }
    throw NSError(domain: "FoundationManagedMediaBindingLifecycleTests", code: 1)
}

private final class ManagedBindingRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else {
            throw NSError(domain: "FoundationManagedMediaBindingLifecycleTests", code: 2)
        }
        sqlite3_extended_result_codes(database, 1)
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedMediaBindingLifecycleTests", code: 3)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationManagedMediaBindingLifecycleTests", code: 4)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedMediaBindingLifecycleTests", code: 5)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw NSError(domain: "FoundationManagedMediaBindingLifecycleTests", code: 6)
        }
        return String(cString: value)
    }

    func close() {
        guard let database else { return }
        sqlite3_close_v2(database)
        self.database = nil
    }

    deinit { close() }
}
