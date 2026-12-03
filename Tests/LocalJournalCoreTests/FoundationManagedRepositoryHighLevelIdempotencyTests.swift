import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedRepositoryHighLevelIdempotencyTests: XCTestCase {
    func testCreateExactRetryIsAlreadyAppliedWithoutGeneratedTimeDriftAndMismatchFailsClosed()
        async throws
    {
        let fixture = try ManagedHighLevelIdempotencyFixture(label: "create")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let operationID = fixture.operationID(1)
        let command = try fixture.createCommand(
            operationID: operationID,
            entryID: entryID,
            day: "2026-07-22",
            title: "Create",
            body: "Stable create"
        )

        let first = await repository.create(command)
        try await assertExactRetry(
            first: first,
            fixture: fixture,
            retry: { await repository.create(command) }
        )
        let mismatch = try fixture.createCommand(
            operationID: operationID,
            entryID: entryID,
            day: "2026-07-22",
            title: "Create changed",
            body: "Different semantic payload"
        )
        try await assertPayloadMismatch(
            fixture: fixture,
            operation: { await repository.create(mismatch) }
        )
        await repository.close()
    }

    func testSaveExactRetryIsAlreadyAppliedWithoutGeneratedTimeDriftAndMismatchFailsClosed()
        async throws
    {
        let fixture = try ManagedHighLevelIdempotencyFixture(label: "save")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try appliedValue(
            await repository.create(
                try fixture.createCommand(
                    operationID: fixture.operationID(1),
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Before",
                    body: "Before"
                )
            )
        )
        let operationID = fixture.operationID(2)
        let command = SaveEntryCommand(
            operationID: operationID,
            entryID: entryID,
            expectedVersionToken: created.versionToken,
            title: "Saved",
            body: "Stable save"
        )

        let first = await repository.save(command)
        try await assertExactRetry(
            first: first,
            fixture: fixture,
            retry: { await repository.save(command) }
        )
        try await assertPayloadMismatch(
            fixture: fixture,
            operation: {
                await repository.save(
                    SaveEntryCommand(
                        operationID: operationID,
                        entryID: entryID,
                        expectedVersionToken: created.versionToken,
                        title: "Saved",
                        body: "Different semantic payload"
                    )
                )
            }
        )
        await repository.close()
    }

    func testMediaExactRetryIsAlreadyAppliedWithoutGeneratedUUIDOrTimeDriftAndMismatchFailsClosed()
        async throws
    {
        let fixture = try ManagedHighLevelIdempotencyFixture(label: "media")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try appliedValue(
            await repository.create(
                try fixture.createCommand(
                    operationID: fixture.operationID(1),
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Media",
                    body: "Media"
                )
            )
        )
        let operationID = fixture.operationID(2)
        let media = fixture.mediaRef(index: 1)
        let command = MediaMutationCommand(
            operationID: operationID,
            entryID: entryID,
            expectedVersionToken: created.versionToken,
            mutation: .add(refs: [media])
        )

        let first = await repository.applyMedia(command)
        try await assertExactRetry(
            first: first,
            fixture: fixture,
            retry: { await repository.applyMedia(command) }
        )
        try await assertPayloadMismatch(
            fixture: fixture,
            operation: {
                await repository.applyMedia(
                    MediaMutationCommand(
                        operationID: operationID,
                        entryID: entryID,
                        expectedVersionToken: created.versionToken,
                        mutation: .add(refs: [fixture.mediaRef(index: 2)])
                    )
                )
            }
        )
        await repository.close()
    }

    func testLifecycleExactRetryIsAlreadyAppliedWithoutGeneratedTimeDriftAndMismatchFailsClosed()
        async throws
    {
        let fixture = try ManagedHighLevelIdempotencyFixture(label: "lifecycle")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try appliedValue(
            await repository.create(
                try fixture.createCommand(
                    operationID: fixture.operationID(1),
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Lifecycle",
                    body: "Lifecycle"
                )
            )
        )
        let operationID = fixture.operationID(2)
        let command = LifecycleCommand(
            operationID: operationID,
            entryID: entryID,
            expectedVersionToken: created.versionToken,
            action: .moveToTrash
        )

        let first = await repository.lifecycle(command)
        try await assertExactRetry(
            first: first,
            fixture: fixture,
            retry: { await repository.lifecycle(command) }
        )
        try await assertPayloadMismatch(
            fixture: fixture,
            operation: {
                await repository.lifecycle(
                    LifecycleCommand(
                        operationID: operationID,
                        entryID: entryID,
                        expectedVersionToken: created.versionToken,
                        action: .move(
                            to: try! StorageLocator.current(
                                entryID: entryID,
                                dateString: "2026-07-23"
                            )
                        )
                    )
                )
            }
        )
        await repository.close()
    }

    func testBatchExactRetryIsAlreadyAppliedWithoutGeneratedTimeDriftAndMismatchFailsClosed()
        async throws
    {
        let fixture = try ManagedHighLevelIdempotencyFixture(label: "batch")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let firstEntry = try appliedValue(
            await repository.create(
                try fixture.createCommand(
                    operationID: fixture.operationID(1),
                    entryID: fixture.entryID(1),
                    day: "2026-07-22",
                    title: "First",
                    body: "First"
                )
            )
        )
        let secondEntry = try appliedValue(
            await repository.create(
                try fixture.createCommand(
                    operationID: fixture.operationID(2),
                    entryID: fixture.entryID(2),
                    day: "2026-07-23",
                    title: "Second",
                    body: "Second"
                )
            )
        )
        let targets = [firstEntry, secondEntry].map {
            LifecycleTarget(
                entryID: $0.id,
                expectedVersionToken: $0.versionToken
            )
        }
        let operationID = fixture.operationID(3)
        let command = BatchLifecycleCommand(
            operationID: operationID,
            targets: targets,
            action: .moveToTrash
        )

        let first = await repository.batch(command)
        try await assertExactRetry(
            first: first,
            fixture: fixture,
            retry: { await repository.batch(command) }
        )
        try await assertPayloadMismatch(
            fixture: fixture,
            operation: {
                await repository.batch(
                    BatchLifecycleCommand(
                        operationID: operationID,
                        targets: targets,
                        action: .restoreFromTrash
                    )
                )
            }
        )
        await repository.close()
    }

    func testResolveExactRetryIsAlreadyAppliedWithoutGeneratedTimeDriftAndMismatchFailsClosed()
        async throws
    {
        let fixture = try ManagedHighLevelIdempotencyFixture(label: "resolve")
        defer { fixture.remove() }
        var repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try appliedValue(
            await repository.create(
                try fixture.createCommand(
                    operationID: fixture.operationID(1),
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Initial",
                    body: "Initial"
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
            resolution: .snapshot(
                fixture.resolution(
                    locator: locator,
                    title: "Resolved",
                    body: "Stable resolution"
                )
            )
        )

        let first = await repository.resolveBranchConflict(command)
        try await assertExactRetry(
            first: first,
            fixture: fixture,
            retry: { await repository.resolveBranchConflict(command) }
        )
        try await assertPayloadMismatch(
            fixture: fixture,
            operation: {
                await repository.resolveBranchConflict(
                    ResolveBranchConflictCommand(
                        operationID: operationID,
                        entryID: entryID,
                        expectedHeadHashes: heads,
                        expectedLocators: [locator],
                        resolution: .snapshot(
                            fixture.resolution(
                                locator: locator,
                                title: "Resolved",
                                body: "Different semantic resolution"
                            )
                        )
                    )
                )
            }
        )
        await repository.close()
    }

    func testIncompleteOperationAtHighLevelFailsWithRecoveryRequired() async throws {
        let fixture = try ManagedHighLevelIdempotencyFixture(label: "incomplete")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let operationID = fixture.operationID(1)
        try fixture.insertIncompleteOperation(operationID: operationID)
        let before = try fixture.evidence()

        let result = await repository.create(
            try fixture.createCommand(
                operationID: operationID,
                entryID: fixture.entryID(1),
                day: "2026-07-22",
                title: "Blocked",
                body: "Requires recovery"
            )
        )

        assertRejected(result, code: .recoveryRequired)
        XCTAssertEqual(try fixture.evidence(), before)
        await repository.close()
    }
}

private struct ManagedHighLevelIdempotencyFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-high-level-idempotency-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "idempotency-fixture-\(UUID().uuidString.lowercased())",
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
        return SQLiteJournalRepository(
            store: store,
            writerEvidence: writerEvidence
        )
    }

    func openRepository() async throws -> SQLiteJournalRepository {
        let store = try await JournalManagedStore.open(at: databaseURL)
        return SQLiteJournalRepository(
            store: store,
            writerEvidence: writerEvidence
        )
    }

    func createCommand(
        operationID: UUID,
        entryID: EntryID,
        day: String,
        title: String,
        body: String
    ) throws -> CreateEntryCommand {
        CreateEntryCommand(
            operationID: operationID,
            entryID: entryID,
            locator: try StorageLocator.current(
                entryID: entryID,
                dateString: day
            ),
            title: title,
            body: body,
            creationMetadata: JournalEntryCreationMetadata(
                createdAt: Date(timeIntervalSince1970: 0.001)
            )
        )
    }

    func resolution(
        locator: StorageLocator,
        title: String,
        body: String
    ) -> JournalBranchResolutionContent {
        JournalBranchResolutionContent(
            locator: locator,
            title: title,
            body: body,
            isStarred: true,
            pinnedMedia: [],
            hiddenMedia: [],
            mediaRefs: [],
            isTrashed: false
        )
    }

    func mediaRef(index: Int) -> MediaRef {
        MediaRef(
            globalKey: "portable-global-key-\(index)",
            localIdentifier: "task-owned-local-identifier-\(index)",
            originDeviceID: "task-owned-device",
            creationDate: Date(timeIntervalSince1970: TimeInterval(index)),
            mediaType: .photo,
            filename: "fixture-\(index).jpg",
            pixelWidth: 100,
            pixelHeight: 100
        )
    }

    func addConcurrentBranch(
        entryID: EntryID,
        initialRevision: ManagedHeadRevision
    ) async throws -> [String] {
        let operationID = self.operationID(2)
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Concurrent",
            body: "Concurrent",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 2,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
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
                syncChangeID: "fixture-idempotency-conflict",
                syncLogicalKind: 0,
                syncLogicalDigest: digest("f"),
                createdAtMilliseconds: 2
            )
        )
        await store.close()
        return heads
    }

    func evidence() throws -> ManagedHighLevelIdempotencyEvidence {
        let database = try ManagedHighLevelIdempotencyDatabase(
            url: databaseURL,
            readOnly: true
        )
        defer { database.close() }
        return try database.evidence()
    }

    func insertIncompleteOperation(operationID: UUID) throws {
        let database = try ManagedHighLevelIdempotencyDatabase(
            url: databaseURL,
            readOnly: false
        )
        defer { database.close() }
        try database.execute(
            """
            INSERT INTO operations (
                namespace_id, operation_id, expected_member_count,
                canonical_manifest, semantic_digest, completeness_state,
                first_seen_at_ms, completed_at_ms
            ) VALUES (
                '\(scope.namespaceID)',
                '\(operationID.uuidString.lowercased())',
                1, X'00', '\(digest("9"))', 0, 1, NULL
            )
            """
        )
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(String(format: "97000000-0000-4000-8000-%012d", value))
    }

    func operationID(_ value: Int) -> UUID {
        UUID(
            uuidString: String(
                format: "98000000-0000-4000-8000-%012d",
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

private struct ManagedHighLevelIdempotencyEvidence: Equatable {
    let operations: String
    let events: String
    let members: String
    let projections: String
    let syncOutbox: String
    let exportOutbox: String
    let mediaBindings: String
}

private final class ManagedHighLevelIdempotencyDatabase {
    private var database: OpaquePointer?

    init(url: URL, readOnly: Bool) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(
            url.path,
            &database,
            flags | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw ManagedHighLevelIdempotencyDatabaseError.open
        }
    }

    deinit {
        close()
    }

    func evidence() throws -> ManagedHighLevelIdempotencyEvidence {
        try ManagedHighLevelIdempotencyEvidence(
            operations: text(
                """
                SELECT COALESCE(group_concat(piece, '|'), '') FROM (
                    SELECT operation_id || ':' || hex(canonical_manifest) || ':' ||
                           semantic_digest || ':' || completeness_state AS piece
                    FROM operations ORDER BY operation_id
                )
                """
            ),
            events: text(
                """
                SELECT COALESCE(group_concat(piece, '|'), '') FROM (
                    SELECT event_hash || ':' || hex(canonical_event) AS piece
                    FROM event_nodes ORDER BY event_hash
                )
                """
            ),
            members: text(
                """
                SELECT COALESCE(group_concat(piece, '|'), '') FROM (
                    SELECT operation_id || ':' || entry_id || ':' || event_hash AS piece
                    FROM operation_members ORDER BY operation_id, entry_id
                )
                """
            ),
            projections: text(
                """
                SELECT COALESCE(group_concat(piece, '|'), '') FROM (
                    SELECT entry_id || ':' || COALESCE(selected_event_hash, '') || ':' ||
                           updated_at_ms || ':' || projection_generation AS piece
                    FROM entry_projection ORDER BY entry_id
                )
                """
            ),
            syncOutbox: text(
                """
                SELECT COALESCE(group_concat(piece, '|'), '') FROM (
                    SELECT change_id || ':' || operation_id || ':' || logical_digest AS piece
                    FROM sync_outbox ORDER BY change_id
                )
                """
            ),
            exportOutbox: text(
                """
                SELECT COALESCE(group_concat(piece, '|'), '') FROM (
                    SELECT entry_id || ':' || complete_head_set_digest || ':' ||
                           created_at_ms AS piece
                    FROM export_outbox ORDER BY entry_id, complete_head_set_digest
                )
                """
            ),
            mediaBindings: text(
                """
                SELECT COALESCE(group_concat(piece, '|'), '') FROM (
                    SELECT portable_media_id || ':' || hex(protected_local_payload) || ':' ||
                           updated_at_ms AS piece
                    FROM device_media_bindings ORDER BY portable_media_id, binding_kind
                )
                """
            )
        )
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ManagedHighLevelIdempotencyDatabaseError.query
        }
    }

    private func text(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedHighLevelIdempotencyDatabaseError.query
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw ManagedHighLevelIdempotencyDatabaseError.query
        }
        return String(cString: value)
    }

    func close() {
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
    }
}

private enum ManagedHighLevelIdempotencyDatabaseError: Error {
    case open
    case query
}

private func assertExactRetry<Value: Equatable & Sendable>(
    first: RepositoryResult<Value>,
    fixture: ManagedHighLevelIdempotencyFixture,
    retry: () async -> RepositoryResult<Value>,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    guard case .applied(_, let firstValue) = first else {
        return XCTFail("Initial command was not applied: \(first)", file: file, line: line)
    }
    let before = try fixture.evidence()
    try await Task.sleep(for: .milliseconds(20))
    let retried = await retry()
    guard case .alreadyApplied(_, let retryValue) = retried else {
        return XCTFail("Exact retry was not alreadyApplied: \(retried)", file: file, line: line)
    }
    XCTAssertEqual(retryValue, firstValue, file: file, line: line)
    XCTAssertEqual(try fixture.evidence(), before, file: file, line: line)
}

private func assertPayloadMismatch<Value: Sendable>(
    fixture: ManagedHighLevelIdempotencyFixture,
    operation: () async -> RepositoryResult<Value>,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    let before = try fixture.evidence()
    let result = await operation()
    assertRejected(
        result,
        code: .operationIDPayloadMismatch,
        file: file,
        line: line
    )
    XCTAssertEqual(try fixture.evidence(), before, file: file, line: line)
}

private func appliedValue<Value: Sendable>(
    _ result: RepositoryResult<Value>
) throws -> Value {
    guard case .applied(_, let value) = result else {
        throw ManagedHighLevelIdempotencyAssertionError.expectedApplied
    }
    return value
}

private func assertRejected<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    code: RepositoryRejection.Code,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .rejected(_, let error) = result else {
        return XCTFail("Expected rejected result: \(result)", file: file, line: line)
    }
    XCTAssertEqual(error.code, code, file: file, line: line)
}

private enum ManagedHighLevelIdempotencyAssertionError: Error {
    case expectedApplied
}
