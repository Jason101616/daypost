import Foundation
import XCTest
@testable import LocalJournalCore

@MainActor
final class Phase1RepositoryMutationServiceTests: XCTestCase {
    func testExternalMediaRaceRetriesTextWithoutDroppingMedia() async throws {
        let base = try makeVersionedEntry(date: "2026-07-08", title: "Base", body: "Draft")
        let repository = MutationServiceFakeRepository(entries: [base])
        let externalRef = MediaRef(globalKey: "race:external-media")
        await repository.mutateBeforeNextSave(.media(externalRef))
        let service = JournalRepositoryMutationService(repository: repository)

        let result = await service.saveText(
            base: base,
            title: "Saved",
            body: "Edited draft"
        )
        let changes = try committed(result)
        let saved = try XCTUnwrap(changes.upserts.first)
        XCTAssertEqual(saved.entry.sidecar.title, "Saved")
        XCTAssertEqual(saved.entry.body, "Edited draft")
        XCTAssertTrue(
            saved.entry.sidecar.mediaRefs.contains { $0.stableKey == externalRef.stableKey }
        )
        let saveCallCount = await repository.saveCallCount
        let operationCount = await repository.seenOperationIDs.count
        XCTAssertEqual(saveCallCount, 2)
        XCTAssertEqual(operationCount, 2)
    }

    func testExternalTextConflictPreservesCanonicalAndDoesNotRetry() async throws {
        let base = try makeVersionedEntry(date: "2026-07-09", title: "Base", body: "Original")
        let repository = MutationServiceFakeRepository(entries: [base])
        await repository.mutateBeforeNextSave(
            .text(title: "External", body: "External edit")
        )
        let service = JournalRepositoryMutationService(repository: repository)

        let result = await service.saveText(
            base: base,
            title: "Draft",
            body: "Local edit"
        )
        guard case .conflict(let current) = result else {
            return XCTFail("Expected a text conflict, got \(result)")
        }
        XCTAssertEqual(current.entry.sidecar.title, "External")
        XCTAssertEqual(current.entry.body, "External edit")
        let saveCallCount = await repository.saveCallCount
        let persisted = try await repository.entry(id: base.id)
        XCTAssertEqual(saveCallCount, 1)
        XCTAssertEqual(persisted.entry.body, "External edit")
    }

    func testConflictCopyCreatesOneVisibleSameDayEntryWithoutOverwritingCanonical() async throws {
        let canonical = try makeVersionedEntry(
            date: "2026-07-10",
            title: "Canonical external",
            body: "External canonical"
        )
        let repository = MutationServiceFakeRepository(entries: [canonical])
        let service = JournalRepositoryMutationService(repository: repository)

        let result = await service.create(
            dateString: canonical.locator.dateString,
            title: "Local conflict copy",
            body: "Preserved local draft"
        )
        let changes = try committed(result)
        XCTAssertEqual(changes.upserts.count, 1)
        let copy = try XCTUnwrap(changes.upserts.first)
        XCTAssertNotEqual(copy.id, canonical.id)
        XCTAssertEqual(copy.entry.dateString, canonical.entry.dateString)
        XCTAssertEqual(copy.entry.body, "Preserved local draft")

        let firstReplacement = try committed(
            await service.saveText(
                base: copy,
                title: "Local conflict copy",
                body: "Replacement one"
            )
        )
        let replacedOnce = try XCTUnwrap(firstReplacement.upserts.first)
        XCTAssertEqual(replacedOnce.id, copy.id)
        let secondReplacement = try committed(
            await service.saveText(
                base: replacedOnce,
                title: "Local conflict copy",
                body: "Replacement two"
            )
        )
        let replacedTwice = try XCTUnwrap(secondReplacement.upserts.first)
        XCTAssertEqual(replacedTwice.id, copy.id)
        XCTAssertEqual(replacedTwice.entry.body, "Replacement two")

        let snapshot = try await repository.snapshot()
        XCTAssertEqual(snapshot.active.count, 2)
        let persistedCanonical = try await repository.entry(id: canonical.id)
        XCTAssertEqual(persistedCanonical.entry.body, "External canonical")
    }

    func testIncrementalProjectionOrderingLocatorCleanupAndCollisionFailClosed() throws {
        let first = try makeVersionedEntry(
            entryID: EntryID(rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!),
            date: "2026-07-11",
            title: "First",
            body: "First"
        )
        let second = try makeVersionedEntry(
            entryID: EntryID(rawValue: UUID(uuidString: "f0000000-0000-0000-0000-000000000002")!),
            date: "2026-07-11",
            title: "Second",
            body: "Second"
        )
        var state = VersionedJournalState(
            snapshot: JournalSnapshot(active: [first, second], trash: [])
        )
        XCTAssertEqual(
            state.active.map(\.locator.storageBasename),
            [first, second].sorted { $0.locator.storageBasename > $1.locator.storageBasename }
                .map(\.locator.storageBasename)
        )

        let oldStorageID = first.locator.storageBasename
        let moved = try movedEntry(first, to: "2026-07-12")
        XCTAssertTrue(state.upsert(moved))
        XCTAssertNil(state.entry(storageID: oldStorageID))
        XCTAssertEqual(state.entry(storageID: moved.locator.storageBasename)?.id, first.id)
        XCTAssertEqual(state.active.first?.id, first.id)

        var collision = second
        collision.locator = moved.locator
        collision.entry.entryID = moved.locator.storageBasename
        collision.entry.sidecar.entryID = moved.locator.storageBasename
        XCTAssertFalse(state.upsert(collision))
        XCTAssertEqual(state.entry(storageID: moved.locator.storageBasename)?.id, first.id)
        XCTAssertTrue(state.issues.contains { $0.kind == .identityMismatch })
    }

    func testStorageCollisionChangeSetDoesNotPartiallyApply() throws {
        let first = try makeVersionedEntry(
            date: "2026-07-19",
            title: "First",
            body: "First body"
        )
        let second = try makeVersionedEntry(
            date: "2026-07-20",
            title: "Second",
            body: "Second body"
        )
        var state = VersionedJournalState(
            snapshot: JournalSnapshot(active: [first, second], trash: [])
        )
        let original = state
        var colliding = try makeVersionedEntry(
            date: "2026-07-21",
            title: "Collision",
            body: "Must not apply"
        )
        colliding.locator = second.locator
        colliding.entry.entryID = second.locator.storageBasename
        colliding.entry.sidecar.entryID = second.locator.storageBasename

        XCTAssertFalse(
            state.apply(
                JournalMutationChangeSet(
                    upserts: [colliding],
                    deletions: [first.id]
                )
            )
        )
        XCTAssertEqual(state, original)
        XCTAssertNotNil(state.entry(logicalID: first.id))
        XCTAssertEqual(state.entry(storageID: second.locator.storageBasename)?.id, second.id)
        XCTAssertFalse(state.issues.contains { $0.entryID == colliding.id })
    }

    func testPendingMaterializationRequiresExactIdentityAndOperationRevision() throws {
        let operationID = UUID()
        var exact = try makeVersionedEntry(
            date: "2026-07-18",
            title: "Exact",
            body: "Exact"
        )
        exact.revision.sequence = 1
        exact.revision.writerID = "writer"
        exact.revision.operationID = operationID

        XCTAssertEqual(
            JournalPendingEntryMaterialization.evaluate(
                operationID: operationID,
                entryID: exact.id,
                current: exact
            ),
            .exact
        )
        XCTAssertEqual(
            JournalPendingEntryMaterialization.evaluate(
                operationID: operationID,
                entryID: exact.id,
                current: nil
            ),
            .missing
        )

        var later = exact
        later.revision.operationID = UUID()
        XCTAssertEqual(
            JournalPendingEntryMaterialization.evaluate(
                operationID: operationID,
                entryID: exact.id,
                current: later
            ),
            .superseded
        )
        XCTAssertEqual(
            JournalPendingEntryMaterialization.evaluate(
                operationID: operationID,
                entryID: EntryID(),
                current: exact
            ),
            .superseded
        )
    }

    func testBatchLifecycleReturnsOneIncrementalAtomicChangeSet() async throws {
        let first = try makeVersionedEntry(date: "2026-07-12", title: "A", body: "A")
        let second = try makeVersionedEntry(date: "2026-07-13", title: "B", body: "B")
        let repository = MutationServiceFakeRepository(entries: [first, second])
        let service = JournalRepositoryMutationService(repository: repository)

        let result = await service.batchLifecycle(
            bases: [first, second],
            action: .moveToTrash
        )
        let changes = try committed(result)
        XCTAssertEqual(changes.upserts.count, 2)
        XCTAssertTrue(changes.upserts.allSatisfy { $0.entry.sidecar.isTrashed })
        XCTAssertEqual(changes.deletions, [])

        var state = VersionedJournalState(
            snapshot: JournalSnapshot(active: [first, second], trash: [])
        )
        XCTAssertTrue(state.apply(changes))
        XCTAssertTrue(state.active.isEmpty)
        XCTAssertEqual(Set(state.trash.map(\.id)), Set([first.id, second.id]))
        let batchCallCount = await repository.batchCallCount
        XCTAssertEqual(batchCallCount, 1)
    }

    func testTrashAndRestoreRetryOnceWhenRevisionMovedOnUnderneath() async throws {
        let base = try makeVersionedEntry(date: "2026-07-15", title: "Base", body: "Body")
        let repository = MutationServiceFakeRepository(entries: [base])
        let service = JournalRepositoryMutationService(repository: repository)

        // Another device's edit lands after the UI captured `base`.
        await repository.supersedeText(entryID: base.id, title: "Remote", body: "Remote body")
        let trashed = try committed(
            await service.lifecycle(base: base, action: .moveToTrash)
        )
        let inTrash = try XCTUnwrap(trashed.upserts.first)
        XCTAssertTrue(inTrash.entry.sidecar.isTrashed)
        XCTAssertEqual(inTrash.entry.sidecar.title, "Remote")
        XCTAssertEqual(inTrash.entry.body, "Remote body")

        await repository.supersedeText(entryID: base.id, title: "Remote 2", body: "Remote body 2")
        let restored = try committed(
            await service.lifecycle(base: inTrash, action: .restoreFromTrash)
        )
        let active = try XCTUnwrap(restored.upserts.first)
        XCTAssertFalse(active.entry.sidecar.isTrashed)
        XCTAssertEqual(active.entry.body, "Remote body 2")
    }

    func testPermanentDeleteStillSurfacesConflictInsteadOfRetrying() async throws {
        let base = try makeVersionedEntry(date: "2026-07-16", title: "Base", body: "Body")
        let repository = MutationServiceFakeRepository(entries: [base])
        let service = JournalRepositoryMutationService(repository: repository)
        await repository.supersedeText(entryID: base.id, title: "Remote", body: "Remote body")

        let result = await service.lifecycle(base: base, action: .deletePermanently)
        guard case .conflict(let current) = result else {
            return XCTFail("Expected a conflict for a stale permanent delete, got \(result)")
        }
        XCTAssertEqual(current.entry.body, "Remote body")
        let stillThere = try await repository.entry(id: base.id)
        XCTAssertEqual(stillThere.entry.body, "Remote body")
    }

    func testBatchTrashRetriesWhenOneEntryMovedOnAndKeepsTheOthers() async throws {
        let first = try makeVersionedEntry(date: "2026-07-17", title: "A", body: "A")
        let second = try makeVersionedEntry(date: "2026-07-18", title: "B", body: "B")
        let repository = MutationServiceFakeRepository(entries: [first, second])
        let service = JournalRepositoryMutationService(repository: repository)
        await repository.supersedeText(entryID: second.id, title: "B2", body: "B remote")

        let changes = try committed(
            await service.batchLifecycle(bases: [first, second], action: .moveToTrash)
        )
        XCTAssertEqual(changes.upserts.count, 2)
        XCTAssertTrue(changes.upserts.allSatisfy { $0.entry.sidecar.isTrashed })
        let remote = try await repository.entry(id: second.id)
        XCTAssertEqual(remote.entry.body, "B remote")
        let batchCallCount = await repository.batchCallCount
        XCTAssertEqual(batchCallCount, 2)
    }

    func testPendingReceiptRemainsPendingUntilReconciliationCompletes() async throws {
        let base = try makeVersionedEntry(date: "2026-07-14", title: "Pending", body: "Draft")
        let repository = MutationServiceFakeRepository(entries: [base])
        await repository.makeNextSetStarredPending()
        let service = JournalRepositoryMutationService(repository: repository)

        let initial = await service.setStarred(base: base, isStarred: true)
        guard case .pending(let operation) = initial else {
            return XCTFail("Expected pending receipt")
        }
        let stillPending = await service.reconcile(operation)
        guard case .pending = stillPending else {
            return XCTFail("Unknown/pending reconciliation must not become a terminal failure")
        }
        let completed = try committed(await service.reconcile(operation))
        XCTAssertEqual(completed.upserts.first?.entry.sidecar.isStarred, true)
    }

    func testCompletedPendingSaveReturnsConflictInsteadOfSupersedingRevision() async throws {
        let base = try makeVersionedEntry(
            date: "2026-07-15",
            title: "Base",
            body: "Base body"
        )
        let repository = MutationServiceFakeRepository(entries: [base])
        await repository.makeNextSavePending()
        let service = JournalRepositoryMutationService(repository: repository)

        let initial = await service.saveText(
            base: base,
            title: "Pending A",
            body: "Pending body A"
        )
        guard case .pending(let operation) = initial else {
            return XCTFail("Expected pending save")
        }
        await repository.supersedeText(
            entryID: base.id,
            title: "External B",
            body: "External body B"
        )
        guard case .pending = await service.reconcile(operation) else {
            return XCTFail("First reconciliation should remain pending")
        }
        guard case .conflict(let current) = await service.reconcile(operation) else {
            return XCTFail("A later revision must not materialize as pending A")
        }
        XCTAssertEqual(current.entry.sidecar.title, "External B")
        XCTAssertEqual(current.entry.body, "External body B")
        XCTAssertNotEqual(current.revision.operationID, operation.operationID)
        let persisted = try await repository.entry(id: base.id)
        XCTAssertEqual(persisted.entry.body, "External body B")
    }

    func testCompletedPendingPermanentDeleteDoesNotDeleteLaterRecreatedEntry() async throws {
        let base = try makeVersionedEntry(
            date: "2026-07-16",
            title: "Delete me",
            body: "Original"
        )
        let repository = MutationServiceFakeRepository(entries: [base])
        await repository.makeNextLifecyclePending()
        let service = JournalRepositoryMutationService(repository: repository)

        let initial = await service.lifecycle(base: base, action: .deletePermanently)
        guard case .pending(let operation) = initial else {
            return XCTFail("Expected pending permanent delete")
        }
        let recreateOperationID = UUID()
        let recreate = await repository.create(
            CreateEntryCommand(
                operationID: recreateOperationID,
                entryID: base.id,
                locator: base.locator,
                title: "Recreated",
                body: "Later content"
            )
        )
        guard case .applied = recreate else {
            return XCTFail("Expected later recreation")
        }
        guard case .pending = await service.reconcile(operation) else {
            return XCTFail("First reconciliation should remain pending")
        }
        guard case .conflict(let current) = await service.reconcile(operation) else {
            return XCTFail("A recreated logical ID must survive the old delete")
        }
        XCTAssertEqual(current.entry.sidecar.title, "Recreated")
        XCTAssertEqual(current.entry.body, "Later content")
        XCTAssertEqual(current.revision.operationID, recreateOperationID)
    }

    func testCompletedPendingBatchRequiresSnapshotWhenOneEntryWasSuperseded() async throws {
        let first = try makeVersionedEntry(date: "2026-07-17", title: "A", body: "A")
        let second = try makeVersionedEntry(date: "2026-07-18", title: "B", body: "B")
        let repository = MutationServiceFakeRepository(entries: [first, second])
        await repository.makeNextBatchPending()
        let service = JournalRepositoryMutationService(repository: repository)

        let initial = await service.batchLifecycle(
            bases: [first, second],
            action: .moveToTrash
        )
        guard case .pending(let operation) = initial else {
            return XCTFail("Expected pending batch")
        }
        await repository.supersedeText(
            entryID: second.id,
            title: "Later B",
            body: "Later batch revision"
        )
        guard case .pending = await service.reconcile(operation) else {
            return XCTFail("First reconciliation should remain pending")
        }
        guard case .requiresSnapshot = await service.reconcile(operation) else {
            return XCTFail("A mixed exact/superseded batch needs a full snapshot")
        }
        let persistedFirst = try await repository.entry(id: first.id)
        let persistedSecond = try await repository.entry(id: second.id)
        XCTAssertTrue(persistedFirst.entry.sidecar.isTrashed)
        XCTAssertEqual(persistedFirst.revision.operationID, operation.operationID)
        XCTAssertEqual(persistedSecond.entry.body, "Later batch revision")
        XCTAssertNotEqual(persistedSecond.revision.operationID, operation.operationID)
    }

    private func committed(
        _ resolution: JournalRepositoryMutationResolution
    ) throws -> JournalMutationChangeSet {
        guard case .committed(let changes) = resolution else {
            throw MutationServiceTestError.unexpectedResolution
        }
        return changes
    }
}

private enum MutationServiceTestError: Error {
    case unexpectedResolution
}

private actor MutationServiceFakeRepository: JournalRepository {
    enum BeforeSave: Sendable {
        case media(MediaRef)
        case text(title: String, body: String)
    }

    private var entriesByID: [EntryID: VersionedEntry]
    private var beforeNextSave: BeforeSave?
    private var revisionCounter: UInt64 = 1
    private(set) var saveCallCount = 0
    private(set) var batchCallCount = 0
    private(set) var seenOperationIDs: Set<UUID> = []
    private var shouldPendNextSetStarred = false
    private var shouldPendNextSave = false
    private var shouldPendNextLifecycle = false
    private var shouldPendNextBatch = false
    private var pendingOperations: [UUID: JournalRepositoryOperation] = [:]
    private var reconciliationReads: [UUID: Int] = [:]

    init(entries: [VersionedEntry]) {
        entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    }

    func mutateBeforeNextSave(_ mutation: BeforeSave) {
        beforeNextSave = mutation
    }

    func makeNextSetStarredPending() {
        shouldPendNextSetStarred = true
    }

    func makeNextSavePending() {
        shouldPendNextSave = true
    }

    func makeNextLifecyclePending() {
        shouldPendNextLifecycle = true
    }

    func makeNextBatchPending() {
        shouldPendNextBatch = true
    }

    func supersedeText(entryID: EntryID, title: String, body: String) {
        guard var current = entriesByID[entryID] else { return }
        current.entry.sidecar.title = title
        current.entry.body = body
        current.revision = nextRevision(
            entryID: current.id,
            locator: current.locator,
            operationID: UUID()
        )
        entriesByID[current.id] = current
    }

    func snapshot() async throws -> JournalSnapshot {
        let values = entriesByID.values.sorted { $0.locator.storageBasename > $1.locator.storageBasename }
        return JournalSnapshot(
            active: values.filter { !$0.entry.sidecar.isTrashed },
            trash: values.filter { $0.entry.sidecar.isTrashed }
        )
    }

    func entry(id: EntryID) async throws -> VersionedEntry {
        guard let entry = entriesByID[id] else {
            throw JournalRepositoryError.entryNotFound(id)
        }
        return entry
    }

    func create(_ command: CreateEntryCommand) async -> RepositoryResult<VersionedEntry> {
        seenOperationIDs.insert(command.operationID)
        guard entriesByID[command.entryID] == nil,
              let date = DateFormatting.day(from: command.locator.dateString) else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .invalidCommand)
            )
        }
        var sidecar = JournalSidecar(
            entryID: command.locator.storageBasename,
            date: command.locator.dateString,
            title: command.title,
            pinnedMedia: command.mediaRefs,
            mediaRefs: command.mediaRefs
        )
        sidecar.isTrashed = false
        let journalEntry = JournalEntry(
            date: date,
            body: command.body,
            sidecar: sidecar,
            entryID: command.locator.storageBasename
        )
        let created = VersionedEntry(
            id: command.entryID,
            entry: journalEntry,
            revision: nextRevision(
                entryID: command.entryID,
                locator: command.locator,
                operationID: command.operationID
            ),
            locator: command.locator
        )
        entriesByID[created.id] = created
        return .applied(operationID: command.operationID, value: created)
    }

    func save(_ command: SaveEntryCommand) async -> RepositoryResult<VersionedEntry> {
        saveCallCount += 1
        seenOperationIDs.insert(command.operationID)
        guard var current = entriesByID[command.entryID] else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .entryNotFound)
            )
        }
        if let beforeNextSave {
            self.beforeNextSave = nil
            switch beforeNextSave {
            case .media(let ref):
                current.entry.sidecar.mediaRefs.append(ref)
            case .text(let title, let body):
                current.entry.sidecar.title = title
                current.entry.body = body
            }
            current.revision = nextRevision(
                entryID: current.id,
                locator: current.locator,
                operationID: UUID()
            )
            entriesByID[current.id] = current
        }
        guard current.revision == command.expectedRevision else {
            return .conflict(operationID: command.operationID, current: current)
        }
        current.entry.sidecar.title = command.title
        current.entry.body = command.body
        current.revision = nextRevision(
            entryID: current.id,
            locator: current.locator,
            operationID: command.operationID
        )
        entriesByID[current.id] = current
        if shouldPendNextSave {
            shouldPendNextSave = false
            let operation = JournalRepositoryOperation.save(command)
            pendingOperations[command.operationID] = operation
            reconciliationReads[command.operationID] = 0
            return .pending(
                PendingRepositoryOperation(
                    operationID: command.operationID,
                    entryIDs: [command.entryID]
                )
            )
        }
        return .applied(operationID: command.operationID, value: current)
    }

    func setStarred(_ command: SetStarredCommand) async -> RepositoryResult<VersionedEntry> {
        seenOperationIDs.insert(command.operationID)
        guard var current = entriesByID[command.entryID] else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .entryNotFound)
            )
        }
        guard current.revision == command.expectedRevision else {
            return .conflict(operationID: command.operationID, current: current)
        }
        current.entry.sidecar.isStarred = command.isStarred
        current.revision = nextRevision(
            entryID: current.id,
            locator: current.locator,
            operationID: command.operationID
        )
        entriesByID[current.id] = current
        if shouldPendNextSetStarred {
            shouldPendNextSetStarred = false
            let operation = JournalRepositoryOperation.setStarred(command)
            pendingOperations[command.operationID] = operation
            reconciliationReads[command.operationID] = 0
            return .pending(
                PendingRepositoryOperation(
                    operationID: command.operationID,
                    entryIDs: [command.entryID]
                )
            )
        }
        return .applied(operationID: command.operationID, value: current)
    }

    func applyMedia(_ command: MediaMutationCommand) async -> RepositoryResult<VersionedEntry> {
        seenOperationIDs.insert(command.operationID)
        guard var current = entriesByID[command.entryID] else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .entryNotFound)
            )
        }
        guard current.revision == command.expectedRevision else {
            return .conflict(operationID: command.operationID, current: current)
        }
        switch command.mutation {
        case .add(let refs), .refreshMetadata(let refs):
            current.entry.sidecar.mediaRefs.append(contentsOf: refs)
        case .remove(let refs):
            let keys = Set(refs.map(\.stableKey))
            current.entry.sidecar.mediaRefs.removeAll { keys.contains($0.stableKey) }
        case .restore(let refs):
            current.entry.sidecar.mediaRefs.append(contentsOf: refs)
        case .setPinned(let ref, let isPinned):
            if isPinned {
                current.entry.sidecar.pinnedMedia.append(ref)
            } else {
                current.entry.sidecar.pinnedMedia.removeAll { $0.stableKey == ref.stableKey }
            }
        case .setHidden(let ref, let isHidden):
            if isHidden {
                current.entry.sidecar.hiddenMedia.append(ref)
            } else {
                current.entry.sidecar.hiddenMedia.removeAll { $0.stableKey == ref.stableKey }
            }
        case .updateAvailability:
            break
        }
        current.revision = nextRevision(
            entryID: current.id,
            locator: current.locator,
            operationID: command.operationID
        )
        entriesByID[current.id] = current
        return .applied(operationID: command.operationID, value: current)
    }

    func lifecycle(_ command: LifecycleCommand) async -> RepositoryResult<LifecycleValue> {
        seenOperationIDs.insert(command.operationID)
        guard var current = entriesByID[command.entryID] else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .entryNotFound)
            )
        }
        guard current.revision == command.expectedRevision else {
            return .conflict(operationID: command.operationID, current: current)
        }
        switch command.action {
        case .move(let locator):
            current = try! movedEntry(current, to: locator.dateString)
        case .moveToTrash:
            current.entry.sidecar.isTrashed = true
        case .restoreFromTrash:
            current.entry.sidecar.isTrashed = false
        case .deletePermanently:
            entriesByID.removeValue(forKey: current.id)
            if shouldPendNextLifecycle {
                shouldPendNextLifecycle = false
                let operation = JournalRepositoryOperation.lifecycle(command)
                pendingOperations[command.operationID] = operation
                reconciliationReads[command.operationID] = 0
                return .pending(
                    PendingRepositoryOperation(
                        operationID: command.operationID,
                        entryIDs: [command.entryID]
                    )
                )
            }
            return .applied(operationID: command.operationID, value: .deleted(current.id))
        }
        current.revision = nextRevision(
            entryID: current.id,
            locator: current.locator,
            operationID: command.operationID
        )
        entriesByID[current.id] = current
        if shouldPendNextLifecycle {
            shouldPendNextLifecycle = false
            let operation = JournalRepositoryOperation.lifecycle(command)
            pendingOperations[command.operationID] = operation
            reconciliationReads[command.operationID] = 0
            return .pending(
                PendingRepositoryOperation(
                    operationID: command.operationID,
                    entryIDs: [command.entryID]
                )
            )
        }
        return .applied(operationID: command.operationID, value: .entry(current))
    }

    func batch(_ command: BatchLifecycleCommand) async -> RepositoryResult<[LifecycleValue]> {
        batchCallCount += 1
        seenOperationIDs.insert(command.operationID)
        for target in command.targets {
            guard let current = entriesByID[target.entryID] else {
                return .rejected(
                    operationID: command.operationID,
                    error: RepositoryRejection(code: .entryNotFound)
                )
            }
            guard current.revision == target.expectedRevision else {
                return .conflict(operationID: command.operationID, current: current)
            }
        }
        var values: [LifecycleValue] = []
        for target in command.targets {
            var current = entriesByID[target.entryID]!
            switch command.action {
            case .moveToTrash:
                current.entry.sidecar.isTrashed = true
            case .restoreFromTrash:
                current.entry.sidecar.isTrashed = false
            case .deletePermanently:
                entriesByID.removeValue(forKey: current.id)
                values.append(.deleted(current.id))
                continue
            }
            current.revision = nextRevision(
                entryID: current.id,
                locator: current.locator,
                operationID: command.operationID
            )
            entriesByID[current.id] = current
            values.append(.entry(current))
        }
        if shouldPendNextBatch {
            shouldPendNextBatch = false
            let operation = JournalRepositoryOperation.batch(command)
            pendingOperations[command.operationID] = operation
            reconciliationReads[command.operationID] = 0
            return .pending(
                PendingRepositoryOperation(
                    operationID: command.operationID,
                    entryIDs: command.targets.map(\.entryID)
                )
            )
        }
        return .applied(operationID: command.operationID, value: values)
    }

    func reconcileOperation(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        guard pendingOperations[operation.operationID] == operation else {
            return .unknown(operationID: operation.operationID)
        }
        let reads = reconciliationReads[operation.operationID, default: 0]
        reconciliationReads[operation.operationID] = reads + 1
        if reads == 0 {
            return .pending(
                PendingRepositoryOperation(
                    operationID: operation.operationID,
                    entryIDs: operation.entryIDs
                )
            )
        }
        pendingOperations.removeValue(forKey: operation.operationID)
        return .completed(operationID: operation.operationID, value: operation.entryIDs)
    }

    func operationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        .unknown(operationID: operation.operationID)
    }

    private func nextRevision(
        entryID: EntryID,
        locator: StorageLocator,
        operationID: UUID
    ) -> Revision {
        defer { revisionCounter += 1 }
        let digest = String(format: "%064llx", revisionCounter)
        return try! Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: revisionCounter,
                writerID: "mutation-service-test",
                operationID: operationID,
                observedDigest: digest
            ),
            observedDigest: digest
        )
    }
}

private func makeVersionedEntry(
    entryID: EntryID = EntryID(),
    date: String,
    title: String,
    body: String,
    isTrashed: Bool = false
) throws -> VersionedEntry {
    let locator = try StorageLocator.current(entryID: entryID, dateString: date)
    var sidecar = JournalSidecar(
        entryID: locator.storageBasename,
        date: date,
        title: title,
        isTrashed: isTrashed
    )
    sidecar.isTrashed = isTrashed
    let entry = JournalEntry(
        date: try XCTUnwrap(DateFormatting.day(from: date)),
        body: body,
        sidecar: sidecar,
        entryID: locator.storageBasename
    )
    return VersionedEntry(
        id: entryID,
        entry: entry,
        revision: try .legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: String(repeating: "a", count: 64)
        ),
        locator: locator
    )
}

private func movedEntry(_ source: VersionedEntry, to date: String) throws -> VersionedEntry {
    var moved = source
    let locator = try StorageLocator.current(entryID: source.id, dateString: date)
    moved.locator = locator
    moved.revision = try .legacy(
        entryID: source.id,
        locator: locator,
        observedDigest: String(repeating: "b", count: 64)
    )
    moved.entry = JournalEntry(
        date: try XCTUnwrap(DateFormatting.day(from: date)),
        body: source.entry.body,
        sidecar: source.entry.sidecar,
        entryID: locator.storageBasename
    )
    moved.entry.sidecar.entryID = locator.storageBasename
    moved.entry.sidecar.date = date
    return moved
}
