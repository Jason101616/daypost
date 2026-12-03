import Foundation
import Darwin
import XCTest
@testable import LocalJournalCore

final class Phase1RepositoryWriteTests: XCTestCase {
    func testReadOnlyCompatibilityRejectsImmediatelyWithoutTouchingDiskOrDependencies() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalWriterGate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let transaction = RecordingTransactionCoordinator()
        let exclusiveLock = RecordingExclusiveLock()
        let context = testContext(rootDigest: digest("root"))
        let fileSystem = POSIXJournalFileSystem()
        let repository = FileJournalRepository(
            rootURL: root,
            fileSystem: fileSystem,
            writerPolicy: .readOnlyCompatibility,
            writerContext: context,
            transactionCoordinator: transaction,
            exclusiveLock: exclusiveLock
        )
        let entryID = EntryID(rawValue: UUID())
        let command = CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(entryID: entryID, dateString: "2026-07-01"),
            title: "Must not write",
            body: "Must not write"
        )

        let result = await repository.create(command)

        assertRejected(result, code: .unsupportedSchema)
        XCTAssertEqual(transaction.callCount, 0)
        XCTAssertEqual(exclusiveLock.callCount, 0)
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty,
            "Default-off writer must not create journal or recovery artifacts"
        )
    }

    func testCreateAndLegacyUpgradeWriteOneMatchedRevisionPair() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()

        let createdID = EntryID(rawValue: UUID())
        let createdLocator = try StorageLocator.current(
            entryID: createdID,
            dateString: "2026-07-01"
        )
        let media = MediaRef(globalKey: "writer:create-media")
        let importedCreationTime = Date(timeIntervalSince1970: 1_700_000_123)
        let create = CreateEntryCommand(
            operationID: UUID(),
            entryID: createdID,
            locator: createdLocator,
            title: "  Created title  ",
            body: "Created body\n",
            mediaRefs: [media],
            creationMetadata: JournalEntryCreationMetadata(
                pinnedMedia: [media],
                createdAt: importedCreationTime
            )
        )
        let created = try appliedValue(await repository.create(create))
        XCTAssertEqual(created.id, createdID)
        XCTAssertEqual(created.locator, createdLocator)
        XCTAssertEqual(created.entry.sidecar.title, "Created title")
        XCTAssertEqual(created.entry.sidecar.revision.sequence, 1)
        XCTAssertEqual(created.entry.sidecar.pinnedMedia.map(\.stableKey), [media.stableKey])
        XCTAssertEqual(created.entry.sidecar.createdAt, importedCreationTime)
        try assertMatchedPair(created, fixture: fixture)

        let legacyLocator = try StorageLocator(legacyStorageBasename: "2026-07-02")
        try fixture.writeLegacyPair(
            locator: legacyLocator,
            title: "Legacy",
            body: "Legacy bytes\r\n"
        )
        let legacyID = try EntryID.deterministicLegacy(
            storageBasename: legacyLocator.storageBasename
        )
        let legacy = try await repository.entry(id: legacyID)
        XCTAssertTrue(legacy.revision.isLegacy)
        XCTAssertNil(legacy.entry.sidecar.createdAt)

        let save = SaveEntryCommand(
            operationID: UUID(),
            entryID: legacyID,
            expectedRevision: legacy.revision,
            title: "Upgraded",
            body: "Upgraded body\n"
        )
        let upgraded = try appliedValue(await repository.save(save))
        XCTAssertEqual(upgraded.entry.sidecar.revision.sequence, 1)
        XCTAssertEqual(upgraded.entry.sidecar.logicalEntryID, legacyID)
        XCTAssertNil(upgraded.entry.sidecar.createdAt)
        XCTAssertTrue(upgraded.revision.isVersioned)
        try assertMatchedPair(upgraded, fixture: fixture)

        let star = SetStarredCommand(
            operationID: UUID(),
            entryID: legacyID,
            expectedRevision: upgraded.revision,
            isStarred: true
        )
        let starred = try appliedValue(await repository.setStarred(star))
        XCTAssertEqual(starred.entry.body, upgraded.entry.body)
        XCTAssertEqual(starred.entry.sidecar.revision.sequence, 2)
        XCTAssertTrue(starred.entry.sidecar.isStarred)
        try assertMatchedPair(starred, fixture: fixture)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".localjournal").path
            ),
            "WAL, receipts, and lock state belong only in app-local support"
        )
    }

    func testStaleTextMediaAndStarCommandsConflictWithoutLostUpdates() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let firstRepository = fixture.repository()
        let secondRepository = fixture.repository()
        let entryID = EntryID(rawValue: UUID())
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-03"
        )
        let created = try appliedValue(
            await firstRepository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: locator,
                    title: "Race",
                    body: "Original"
                )
            )
        )
        let ref = MediaRef(globalKey: "writer:race-media")
        let save = SaveEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: created.revision,
            title: "Race",
            body: "Text won"
        )
        let media = MediaMutationCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: created.revision,
            mutation: .add(refs: [ref])
        )

        async let saveResult = firstRepository.save(save)
        async let mediaResult = secondRepository.applyMedia(media)
        let raced = await (saveResult, mediaResult)

        XCTAssertEqual([raced.0, raced.1].filter(isApplied).count, 1)
        XCTAssertEqual([raced.0, raced.1].filter(isConflict).count, 1)
        let afterFirstRace = try await firstRepository.entry(id: entryID)
        if afterFirstRace.entry.body == "Text won" {
            XCTAssertFalse(afterFirstRace.entry.sidecar.mediaRefs.contains { $0.stableKey == ref.stableKey })
        } else {
            XCTAssertEqual(afterFirstRace.entry.body, "Original")
            XCTAssertTrue(afterFirstRace.entry.sidecar.mediaRefs.contains { $0.stableKey == ref.stableKey })
        }

        let star = SetStarredCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: afterFirstRace.revision,
            isStarred: true
        )
        let secondSave = SaveEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: afterFirstRace.revision,
            title: "Race",
            body: "Second text"
        )
        async let starResult = firstRepository.setStarred(star)
        async let secondSaveResult = secondRepository.save(secondSave)
        let secondRace = await (starResult, secondSaveResult)
        XCTAssertEqual([secondRace.0, secondRace.1].filter(isApplied).count, 1)
        XCTAssertEqual([secondRace.0, secondRace.1].filter(isConflict).count, 1)
        try assertMatchedPair(try await firstRepository.entry(id: entryID), fixture: fixture)
    }

    func testSemanticRetryPrecedesCASAndClockAndReturnsCurrentLaterRevision() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let clock = CountingClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let repository = fixture.repository(clock: clock)
        let entryID = EntryID(rawValue: UUID())
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-04"
        )
        let operationID = UUID()
        let create = CreateEntryCommand(
            operationID: operationID,
            entryID: entryID,
            locator: locator,
            title: "Retry",
            body: "Stable semantic payload"
        )
        let before = await repository.operationStatus(.create(create))
        assertUnknown(before, operationID: operationID)

        let first = try appliedValue(await repository.create(create))
        let retry = try alreadyAppliedValue(await repository.create(create))
        XCTAssertEqual(retry.revision, first.revision)
        XCTAssertEqual(clock.callCount, 1)

        var conflictingPayload = create
        conflictingPayload.title = "Same operation, different payload"
        let mismatch = await repository.create(conflictingPayload)
        assertRejected(mismatch, code: .operationIDPayloadMismatch)
        XCTAssertEqual(clock.callCount, 1)

        let starred = try appliedValue(
            await repository.setStarred(
                SetStarredCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    expectedRevision: first.revision,
                    isStarred: true
                )
            )
        )
        let lateRetry = try alreadyAppliedValue(await repository.create(create))
        XCTAssertEqual(
            lateRetry.revision,
            starred.revision,
            "alreadyApplied exposes the current readable entry, not a fabricated original revision"
        )
        XCTAssertNotEqual(lateRetry.revision, first.revision)
        XCTAssertTrue(lateRetry.entry.sidecar.isStarred)
        XCTAssertEqual(clock.callCount, 2)

        let after = await repository.reconcileOperation(.create(create))
        assertCompleted(after, operationID: operationID, entryIDs: [entryID])
    }

    func testMoveTrashRestoreAndPermanentDeleteAreIncrementalAndRetryable() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let entryID = EntryID(rawValue: UUID())
        let source = try StorageLocator.current(entryID: entryID, dateString: "2026-07-05")
        let created = try appliedValue(
            await repository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: source,
                    title: "Lifecycle",
                    body: "Keep identity"
                )
            )
        )

        let target = try StorageLocator.current(entryID: entryID, dateString: "2026-07-06")
        let move = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: created.revision,
            action: .move(to: target)
        )
        let moved = try lifecycleEntry(try appliedValue(await repository.lifecycle(move)))
        XCTAssertEqual(moved.locator, target)
        XCTAssertEqual(moved.id, entryID)
        let movedRetry = try lifecycleEntry(
            try alreadyAppliedValue(await repository.lifecycle(move))
        )
        XCTAssertEqual(movedRetry.locator, target)

        let trash = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: moved.revision,
            action: .moveToTrash
        )
        let trashed = try lifecycleEntry(try appliedValue(await repository.lifecycle(trash)))
        XCTAssertTrue(trashed.entry.sidecar.isTrashed)
        _ = try alreadyAppliedValue(await repository.lifecycle(trash))

        let restore = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: trashed.revision,
            action: .restoreFromTrash
        )
        let restored = try lifecycleEntry(try appliedValue(await repository.lifecycle(restore)))
        XCTAssertFalse(restored.entry.sidecar.isTrashed)
        _ = try alreadyAppliedValue(await repository.lifecycle(restore))

        let trashAgain = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: restored.revision,
            action: .moveToTrash
        )
        let finalTrash = try lifecycleEntry(
            try appliedValue(await repository.lifecycle(trashAgain))
        )
        let delete = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: finalTrash.revision,
            action: .deletePermanently
        )
        let deleted = await repository.lifecycle(delete)
        XCTAssertEqual(try deletedID(try appliedValue(deleted)), entryID)
        let deletedRetry = await repository.lifecycle(delete)
        XCTAssertEqual(try deletedID(try alreadyAppliedValue(deletedRetry)), entryID)
        let snapshot = try await repository.snapshot()
        XCTAssertTrue(snapshot.active.isEmpty)
        XCTAssertTrue(snapshot.trash.isEmpty)
        let deletedIndexes = try decodedLegacyIndexes(fixture: fixture)
        XCTAssertTrue(deletedIndexes.entries.isEmpty)
        XCTAssertTrue(deletedIndexes.trash.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.markdownURL(target).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecarURL(target).path))
    }

    func testPermanentDeleteRetryConflictsWithLaterLogicalIDRecreation() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let entryID = EntryID()
        let created = try appliedValue(
            await repository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: try StorageLocator.current(
                        entryID: entryID,
                        dateString: "2026-09-01"
                    ),
                    title: "Original",
                    body: "Original"
                )
            )
        )
        let trashed = try lifecycleEntry(
            try appliedValue(
                await repository.lifecycle(
                    LifecycleCommand(
                        operationID: UUID(),
                        entryID: entryID,
                        expectedRevision: created.revision,
                        action: .moveToTrash
                    )
                )
            )
        )
        let delete = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: trashed.revision,
            action: .deletePermanently
        )
        _ = try appliedValue(await repository.lifecycle(delete))
        let recreated = try appliedValue(
            await repository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: try StorageLocator.current(
                        entryID: entryID,
                        dateString: "2026-09-02"
                    ),
                    title: "Recreated",
                    body: "Must stay visible"
                )
            )
        )

        let retry = await repository.lifecycle(delete)
        guard case .conflict(let operationID, let current) = retry else {
            return XCTFail("Delete retry hid a recreated logical ID: \(retry)")
        }
        XCTAssertEqual(operationID, delete.operationID)
        var authoritativeRecreated = recreated
        authoritativeRecreated.entry.sidecar.createdAt = nil
        XCTAssertEqual(current, authoritativeRecreated)
        let snapshot = try await repository.snapshot()
        XCTAssertEqual(snapshot.active, [authoritativeRecreated])
    }

    func testBatchPermanentDeleteRetryConflictsWhenAnyLogicalIDWasRecreated() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let first = try await fixture.createEntry(
            repository: repository,
            date: "2026-09-03",
            body: "First"
        )
        let second = try await fixture.createEntry(
            repository: repository,
            date: "2026-09-04",
            body: "Second"
        )
        let trash = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [first, second].map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .moveToTrash
        )
        let trashValues = try appliedValue(await repository.batch(trash))
        let trashed = try trashValues.map { try lifecycleEntry($0) }
        let delete = BatchLifecycleCommand(
            operationID: UUID(),
            targets: trashed.map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .deletePermanently
        )
        _ = try appliedValue(await repository.batch(delete))
        let recreated = try appliedValue(
            await repository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: first.id,
                    locator: try StorageLocator.current(
                        entryID: first.id,
                        dateString: "2026-09-05"
                    ),
                    title: "Recreated batch member",
                    body: "Must stay visible"
                )
            )
        )

        let retry = await repository.batch(delete)
        guard case .conflict(let operationID, let current) = retry else {
            return XCTFail("Batch retry hid a recreated logical ID: \(retry)")
        }
        XCTAssertEqual(operationID, delete.operationID)
        var authoritativeRecreated = recreated
        authoritativeRecreated.entry.sidecar.createdAt = nil
        XCTAssertEqual(current, authoritativeRecreated)
        let snapshot = try await repository.snapshot()
        XCTAssertEqual(snapshot.active, [authoritativeRecreated])
        XCTAssertTrue(snapshot.trash.isEmpty)
    }

    func testBatchFailureBeforeDecisionIsAllOrNothingAndRetryAppliesAll() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let first = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-07",
            body: "First"
        )
        let second = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-08",
            body: "Second"
        )
        let command = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [
                LifecycleTarget(entryID: second.id, expectedRevision: second.revision),
                LifecycleTarget(entryID: first.id, expectedRevision: first.revision),
            ],
            action: .moveToTrash
        )
        let fault = FailBeforeDecisionOnce()
        let faultingRepository = try fixture.faultingRepository(faultInjector: fault.inject)
        let trackedURLs = [
            fixture.markdownURL(first.locator),
            fixture.sidecarURL(first.locator),
            fixture.markdownURL(second.locator),
            fixture.sidecarURL(second.locator),
            fixture.root.appendingPathComponent("entries-index.json"),
            fixture.root.appendingPathComponent("trashed-entries-index.json"),
        ]
        let bytesBeforeTerminalRejection = trackedURLs.map { try? Data(contentsOf: $0) }

        let failed = await faultingRepository.batch(command)
        assertRejected(failed, code: .recoveryRequired)
        for _ in 0..<16 { await Task.yield() }
        let unchanged = try await repository.snapshot()
        _ = try await repository.snapshot()
        XCTAssertEqual(
            trackedURLs.map { try? Data(contentsOf: $0) },
            bytesBeforeTerminalRejection,
            "A terminal pre-decision rejection must have zero late canonical mutations"
        )
        XCTAssertEqual(Set(unchanged.active.map(\.id)), [first.id, second.id])
        XCTAssertTrue(unchanged.trash.isEmpty)
        let unchangedIndexes = try decodedLegacyIndexes(fixture: fixture)
        XCTAssertEqual(
            unchangedIndexes.entries,
            [first.locator.storageBasename, second.locator.storageBasename]
        )
        XCTAssertTrue(unchangedIndexes.trash.isEmpty)

        let applied = try appliedValue(await repository.batch(command))
        XCTAssertEqual(applied.count, 2)
        XCTAssertTrue(applied.allSatisfy { value in
            guard case .entry(let entry) = value else { return false }
            return entry.entry.sidecar.isTrashed
        })
        let retry = try alreadyAppliedValue(await repository.batch(command))
        XCTAssertEqual(retry.count, 2)
        let final = try await repository.snapshot()
        XCTAssertTrue(final.active.isEmpty)
        XCTAssertEqual(Set(final.trash.map(\.id)), [first.id, second.id])
        let finalIndexes = try decodedLegacyIndexes(fixture: fixture)
        XCTAssertEqual(
            finalIndexes.entries,
            [first.locator.storageBasename, second.locator.storageBasename]
        )
        XCTAssertEqual(finalIndexes.trash, finalIndexes.entries)
    }

    func testRecoverableCommittedWriteFinishesBeforeNextCommandObservesCAS() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let created = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-08",
            body: "Base before crash"
        )
        let operationA = UUID()
        let interrupted = SaveEntryCommand(
            operationID: operationA,
            entryID: created.id,
            expectedRevision: created.revision,
            title: "Recovered A",
            body: "Committed A"
        )
        let crash = FailBeforeCanonicalReplaceOnce()
        let faultingRepository = try fixture.faultingRepository(
            faultInjector: crash.inject
        )
        let pending = await faultingRepository.save(interrupted)
        assertPending(
            pending,
            operationID: operationA,
            entryIDs: [created.id]
        )

        let mutationService = JournalRepositoryMutationService(repository: repository)
        let reconciled = await mutationService.reconcile(.save(interrupted))
        guard case .committed(let changes) = reconciled else {
            return XCTFail("Committed A did not converge through reconciliation: \(reconciled)")
        }
        XCTAssertEqual(changes.upserts.map(\.id), [created.id])
        XCTAssertEqual(changes.upserts.first?.entry.body, "Committed A")

        let operationB = UUID()
        let resultB = await repository.save(
            SaveEntryCommand(
                operationID: operationB,
                entryID: created.id,
                expectedRevision: created.revision,
                title: "Must conflict",
                body: "Must not replace committed A"
            )
        )
        guard case .conflict(_, let current) = resultB else {
            return XCTFail("B must observe recovered A before CAS: \(resultB)")
        }
        XCTAssertEqual(current.entry.sidecar.title, "Recovered A")
        XCTAssertEqual(current.entry.body, "Committed A")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.supportLocation.recoveryRootURL
                    .appendingPathComponent("transactions", isDirectory: true)
                    .appendingPathComponent(operationA.uuidString, isDirectory: true)
                    .path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.supportLocation.recoveryRootURL
                    .appendingPathComponent("transactions", isDirectory: true)
                    .appendingPathComponent(operationB.uuidString, isDirectory: true)
                    .path
            )
        )
    }

    func testEveryWriterKindMapsAmbiguousExecuteToPendingWithOriginalIdentity()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let seedRepository = fixture.repository()
        let first = try await fixture.createEntry(
            repository: seedRepository,
            date: "2026-07-23",
            body: "First pending base"
        )
        let second = try await fixture.createEntry(
            repository: seedRepository,
            date: "2026-07-24",
            body: "Second pending base"
        )
        let snapshotBefore = try await seedRepository.snapshot()
        let transaction = PendingExecutionTransactionCoordinator()
        let pendingRepository = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
            writerPolicy: fixture.writerPolicy,
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence,
            transactionCoordinator: transaction,
            exclusiveLock: RecordingExclusiveLock()
        )

        let createdID = EntryID()
        let create = CreateEntryCommand(
            operationID: UUID(),
            entryID: createdID,
            locator: try StorageLocator.current(
                entryID: createdID,
                dateString: "2026-07-25"
            ),
            title: "Pending create",
            body: "Pending create"
        )
        assertPending(
            await pendingRepository.create(create),
            operationID: create.operationID,
            entryIDs: [createdID]
        )

        let save = SaveEntryCommand(
            operationID: UUID(),
            entryID: first.id,
            expectedRevision: first.revision,
            title: "Pending save",
            body: "Pending save"
        )
        assertPending(
            await pendingRepository.save(save),
            operationID: save.operationID,
            entryIDs: [first.id]
        )

        let star = SetStarredCommand(
            operationID: UUID(),
            entryID: first.id,
            expectedRevision: first.revision,
            isStarred: true
        )
        assertPending(
            await pendingRepository.setStarred(star),
            operationID: star.operationID,
            entryIDs: [first.id]
        )

        let media = MediaMutationCommand(
            operationID: UUID(),
            entryID: first.id,
            expectedRevision: first.revision,
            mutation: .add(refs: [MediaRef(globalKey: "pending:media")])
        )
        assertPending(
            await pendingRepository.applyMedia(media),
            operationID: media.operationID,
            entryIDs: [first.id]
        )

        let lifecycle = LifecycleCommand(
            operationID: UUID(),
            entryID: first.id,
            expectedRevision: first.revision,
            action: .moveToTrash
        )
        assertPending(
            await pendingRepository.lifecycle(lifecycle),
            operationID: lifecycle.operationID,
            entryIDs: [first.id]
        )

        let batch = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [
                LifecycleTarget(entryID: first.id, expectedRevision: first.revision),
                LifecycleTarget(entryID: second.id, expectedRevision: second.revision),
            ],
            action: .moveToTrash
        )
        assertPending(
            await pendingRepository.batch(batch),
            operationID: batch.operationID,
            entryIDs: [first.id, second.id].sorted(by: { $0.description < $1.description })
        )

        XCTAssertEqual(
            transaction.executedOperationIDs,
            Set([
                create.operationID,
                save.operationID,
                star.operationID,
                media.operationID,
                lifecycle.operationID,
                batch.operationID,
            ])
        )
        let snapshotAfter = try await seedRepository.snapshot()
        XCTAssertEqual(snapshotAfter, snapshotBefore)
    }

    func testStatusDiscardsSameIDUncommittedStagingThenRetrySafelyApplies()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let base = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-25",
            body: "Status base"
        )
        let command = SaveEntryCommand(
            operationID: UUID(),
            entryID: base.id,
            expectedRevision: base.revision,
            title: "Status retry",
            body: "Safely applied after discard"
        )
        let recoveryRoot = try fixture.supportLocation.prepare()
        let crash = FailBeforeDecisionOnce()
        let stagingEngine = JournalTransactionEngine(
            rootURL: fixture.root,
            recoveryRootURL: recoveryRoot,
            canonicalFileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
            recoveryFileSystem: try POSIXJournalFileSystem(rootURL: recoveryRoot),
            faultInjector: crash.inject
        )
        XCTAssertThrowsError(
            try stagingEngine.execute(
                operationID: command.operationID,
                mutations: [
                    JournalFileMutation(
                        relativePath: "entries/uncommitted-status-sentinel",
                        newData: Data("must never install".utf8)
                    ),
                ],
                semanticCommand: .payload(Data("staged status probe".utf8)),
                failureMode: .simulatedCrash
            )
        )

        let status = await repository.operationStatus(.save(command))
        guard case .rejected(let observedID, let rejection) = status else {
            return XCTFail("Discarded staging must be terminal not-applied: \(status)")
        }
        XCTAssertEqual(observedID, command.operationID)
        XCTAssertEqual(rejection.code, .recoveryRequired)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root
                    .appendingPathComponent("entries/uncommitted-status-sentinel")
                    .path
            )
        )

        let applied = try appliedValue(await repository.save(command))
        XCTAssertEqual(applied.id, base.id)
        XCTAssertEqual(applied.entry.body, "Safely applied after discard")
    }

    func testPendingStatusSurvivesTransientReconciliationFailureThenCompletes()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let seedRepository = fixture.repository()
        let base = try await fixture.createEntry(
            repository: seedRepository,
            date: "2026-07-26",
            body: "Pending reconciliation base"
        )
        let transaction = PendingThenTransientReconciliationCoordinator()
        let repository = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
            writerPolicy: fixture.writerPolicy,
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence,
            transactionCoordinator: transaction,
            exclusiveLock: RecordingExclusiveLock()
        )
        let command = SaveEntryCommand(
            operationID: UUID(),
            entryID: base.id,
            expectedRevision: base.revision,
            title: "Pending reconciliation",
            body: "Committed behind a transient status error"
        )
        let operation = JournalRepositoryOperation.save(command)

        assertPending(
            await repository.save(command),
            operationID: command.operationID,
            entryIDs: [base.id]
        )
        let transient = await repository.operationStatus(operation)
        guard case .pending(let pending) = transient else {
            return XCTFail("Transient reconciliation became terminal: \(transient)")
        }
        XCTAssertEqual(pending.operationID, command.operationID)
        XCTAssertEqual(pending.entryIDs, [base.id])

        assertCompleted(
            await repository.operationStatus(operation),
            operationID: command.operationID,
            entryIDs: [base.id]
        )
    }

    func testAlreadyAppliedMaterializationFailureRemainsPending() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let seedRepository = fixture.repository()
        let base = try await fixture.createEntry(
            repository: seedRepository,
            date: "2026-07-27",
            body: "Materialization base"
        )
        let markdownBefore = try Data(contentsOf: fixture.markdownURL(base.locator))
        let sidecarBefore = try Data(contentsOf: fixture.sidecarURL(base.locator))
        let fileSystem = try ToggleSnapshotFailureFileSystem(rootURL: fixture.root)
        let transaction = AlreadyAppliedThenFailMaterializationCoordinator(
            fileSystem: fileSystem
        )
        let repository = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: fileSystem,
            writerPolicy: fixture.writerPolicy,
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence,
            transactionCoordinator: transaction,
            exclusiveLock: RecordingExclusiveLock()
        )
        let command = SaveEntryCommand(
            operationID: UUID(),
            entryID: base.id,
            expectedRevision: base.revision,
            title: "Already applied",
            body: "Value requires a second snapshot"
        )

        assertPending(
            await repository.save(command),
            operationID: command.operationID,
            entryIDs: [base.id]
        )
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(try Data(contentsOf: fixture.markdownURL(base.locator)), markdownBefore)
        XCTAssertEqual(try Data(contentsOf: fixture.sidecarURL(base.locator)), sidecarBefore)
    }

    func testCompositionSnapshotRecoversOneCommitAndRejectsBlockedWAL() async throws {
        let recoverableFixture = try WriterFixture()
        defer { recoverableFixture.remove() }
        let recoverableRepository = recoverableFixture.repository()
        let recoverableBase = try await recoverableFixture.createEntry(
            repository: recoverableRepository,
            date: "2026-07-09",
            body: "Snapshot base"
        )
        let recoverableOperation = UUID()
        let recoverableCrash = FailBeforeCanonicalReplaceOnce()
        let recoverableWriter = try recoverableFixture.faultingRepository(
            faultInjector: recoverableCrash.inject
        )
        assertPending(
            await recoverableWriter.save(
                SaveEntryCommand(
                    operationID: recoverableOperation,
                    entryID: recoverableBase.id,
                    expectedRevision: recoverableBase.revision,
                    title: "Snapshot recovered",
                    body: "Snapshot sees complete A"
                )
            ),
            operationID: recoverableOperation,
            entryIDs: [recoverableBase.id]
        )

        let recoveredSnapshot = try await recoverableRepository.snapshot()
        let recovered = try XCTUnwrap(
            recoveredSnapshot.active.first { $0.id == recoverableBase.id }
        )
        XCTAssertEqual(recovered.entry.body, "Snapshot sees complete A")
        try assertMatchedPair(recovered, fixture: recoverableFixture)

        let blockedFixture = try WriterFixture()
        defer { blockedFixture.remove() }
        let blockedRepository = blockedFixture.repository()
        let blockedBase = try await blockedFixture.createEntry(
            repository: blockedRepository,
            date: "2026-07-10",
            body: "Blocked snapshot base"
        )
        let blockedOperation = UUID()
        let blockedCrash = FailBeforeCanonicalReplaceOnce()
        let blockedWriter = try blockedFixture.faultingRepository(
            faultInjector: blockedCrash.inject
        )
        assertPending(
            await blockedWriter.save(
                SaveEntryCommand(
                    operationID: blockedOperation,
                    entryID: blockedBase.id,
                    expectedRevision: blockedBase.revision,
                    title: "Blocked",
                    body: "Must remain behind WAL barrier"
                )
            ),
            operationID: blockedOperation,
            entryIDs: [blockedBase.id]
        )
        let blockedTransaction = blockedFixture.supportLocation.recoveryRootURL
            .appendingPathComponent("transactions", isDirectory: true)
            .appendingPathComponent(blockedOperation.uuidString, isDirectory: true)
        let stagedPayload = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: blockedTransaction.appendingPathComponent("new", isDirectory: true),
                includingPropertiesForKeys: nil
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }.first
        )
        try Data("corrupt committed WAL".utf8).write(to: stagedPayload)
        let markdownBefore = try Data(contentsOf: blockedFixture.markdownURL(blockedBase.locator))
        let sidecarBefore = try Data(contentsOf: blockedFixture.sidecarURL(blockedBase.locator))

        do {
            _ = try await blockedRepository.snapshot()
            XCTFail("Blocked WAL must prevent a partial snapshot")
        } catch {
            XCTAssertEqual(error as? JournalRepositoryError, .recoveryRequired)
        }
        XCTAssertEqual(
            try Data(contentsOf: blockedFixture.markdownURL(blockedBase.locator)),
            markdownBefore
        )
        XCTAssertEqual(
            try Data(contentsOf: blockedFixture.sidecarURL(blockedBase.locator)),
            sidecarBefore
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: blockedTransaction.path))
    }

    func testActivatedReaderUsesActualLockAndCannotObserveMidCommitPair() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let current = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-09",
            body: "Reader consistency"
        )
        let gate = BlockingCanonicalReplaceGate(targetReplacement: 2)
        let writer = try fixture.faultingRepository(faultInjector: gate.inject)
        let reader = fixture.repository()
        let command = SetStarredCommand(
            operationID: UUID(),
            entryID: current.id,
            expectedRevision: current.revision,
            isStarred: true
        )

        let writerTask = Task.detached(priority: .userInitiated) {
            await writer.setStarred(command)
        }
        let writerReachedGate = await Task.detached(priority: .medium) {
            gate.waitUntilBlocked(timeout: 5)
        }.value
        XCTAssertTrue(writerReachedGate)
        let readerCompleted = LockedFlag()
        let readerTask = Task.detached(priority: .userInitiated) { () throws -> JournalSnapshot in
            let snapshot = try await reader.snapshot()
            readerCompleted.setTrue()
            return snapshot
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(
            readerCompleted.value,
            "Activated reads must wait on the same actual repository lock"
        )
        gate.release()

        let writeResult = await writerTask.value
        _ = try appliedValue(writeResult)
        let readSnapshot = try await readerTask.value
        XCTAssertTrue(readerCompleted.value)
        let visible = try XCTUnwrap(
            (readSnapshot.active + readSnapshot.trash).first { $0.id == current.id }
        )
        XCTAssertTrue(visible.entry.sidecar.isStarred)
        try assertMatchedPair(visible, fixture: fixture)
    }

    func testMetadataRefreshThatOnlyMovesVolatileStateWritesNoRevision() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let created = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-11",
            body: "Volatile body"
        )
        let ref = MediaRef(globalKey: "writer:volatile-state")
        let added = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: created.revision,
                    mutation: .add(refs: [ref])
                )
            )
        )

        // The first look at the media on this device records it (origin device,
        // availability): a real change.
        let firstLook = ref.withAvailability(
            MediaAvailabilityResult(
                status: .iCloud,
                progress: 0,
                checkedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )
        let recorded = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: added.revision,
                    mutation: .refreshMetadata(refs: [firstLook])
                )
            )
        )

        // Same media again, only "when it was checked" and its availability moved.
        let seenAgain = ref.withAvailability(
            MediaAvailabilityResult(
                status: .localOriginal,
                progress: 1,
                checkedAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
        )
        let refreshed = await repository.applyMedia(
            MediaMutationCommand(
                operationID: UUID(),
                entryID: created.id,
                expectedRevision: recorded.revision,
                mutation: .refreshMetadata(refs: [seenAgain])
            )
        )
        guard case .alreadyApplied(_, let value) = refreshed else {
            return XCTFail("A volatile-only refresh must not write a revision: \(refreshed)")
        }
        XCTAssertEqual(value.revision, recorded.revision)

        // A real change (new filename) still writes.
        var renamed = ref
        renamed.filename = "RENAMED.HEIC"
        _ = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: recorded.revision,
                    mutation: .refreshMetadata(refs: [renamed])
                )
            )
        )
    }

    func testMediaMutationsRewriteMarkerAndPreserveBody() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let created = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-10",
            body: "Media body"
        )
        let ref = MediaRef(globalKey: "writer:media-lifecycle")
        let added = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: created.revision,
                    mutation: .add(refs: [ref])
                )
            )
        )
        XCTAssertEqual(added.entry.body, created.entry.body)
        XCTAssertTrue(added.entry.sidecar.pinnedMedia.contains { $0.stableKey == ref.stableKey })
        try assertMatchedPair(added, fixture: fixture)

        let removed = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: added.revision,
                    mutation: .remove(refs: [ref])
                )
            )
        )
        XCTAssertTrue(removed.entry.sidecar.hiddenMedia.contains { $0.stableKey == ref.stableKey })
        XCTAssertFalse(removed.entry.sidecar.pinnedMedia.contains { $0.stableKey == ref.stableKey })

        var enriched = ref
        enriched.filename = "REFRESHED.HEIC"
        enriched.pixelWidth = 4032
        enriched = enriched.withAvailability(
            MediaAvailabilityResult(
                status: .localOriginal,
                progress: 1,
                checkedAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
        )
        let refreshedHidden = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: removed.revision,
                    mutation: .refreshMetadata(refs: [enriched])
                )
            )
        )
        XCTAssertTrue(refreshedHidden.entry.sidecar.pinnedMedia.isEmpty)
        XCTAssertEqual(refreshedHidden.entry.sidecar.hiddenMedia.count, 1)
        XCTAssertEqual(refreshedHidden.entry.sidecar.hiddenMedia.first?.filename, "REFRESHED.HEIC")
        XCTAssertEqual(
            refreshedHidden.entry.sidecar.hiddenMedia.first?.resolvedAvailabilityStatus,
            .localOriginal,
            "Metadata refresh must update hidden refs without resurrecting them"
        )

        let restored = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: refreshedHidden.revision,
                    mutation: .restore(refs: [ref])
                )
            )
        )
        XCTAssertFalse(restored.entry.sidecar.hiddenMedia.contains { $0.stableKey == ref.stableKey })
        XCTAssertTrue(restored.entry.sidecar.pinnedMedia.isEmpty)
        XCTAssertEqual(restored.entry.body, created.entry.body)

        var secondRefresh = enriched
        secondRefresh.pixelHeight = 3024
        let refreshedUnpinned = try appliedValue(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: restored.revision,
                    mutation: .refreshMetadata(refs: [secondRefresh])
                )
            )
        )
        XCTAssertTrue(refreshedUnpinned.entry.sidecar.pinnedMedia.isEmpty)
        XCTAssertTrue(refreshedUnpinned.entry.sidecar.hiddenMedia.isEmpty)
        XCTAssertEqual(refreshedUnpinned.entry.sidecar.mediaRefs.first?.pixelHeight, 3024)
        try assertMatchedPair(refreshedUnpinned, fixture: fixture)
    }

    func testFutureSchemaAndCorruptNeighborsArePreservedDuringHealthyMutation() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository()
        let healthy = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-11",
            body: "Healthy"
        )
        let future = try StorageLocator(legacyStorageBasename: "2026-07-12-future")
        let corrupt = try StorageLocator(legacyStorageBasename: "2026-07-13-corrupt")
        try fixture.writeRawPair(
            locator: future,
            markdown: Data("Future".utf8),
            sidecar: Data(
                #"{"schemaVersion":999,"entryID":"2026-07-12-future","date":"2026-07-12"}"#.utf8
            )
        )
        try fixture.writeRawPair(
            locator: corrupt,
            markdown: Data("Corrupt".utf8),
            sidecar: Data("{not-json".utf8)
        )
        let before = try [
            fixture.markdownURL(future): Data(contentsOf: fixture.markdownURL(future)),
            fixture.sidecarURL(future): Data(contentsOf: fixture.sidecarURL(future)),
            fixture.markdownURL(corrupt): Data(contentsOf: fixture.markdownURL(corrupt)),
            fixture.sidecarURL(corrupt): Data(contentsOf: fixture.sidecarURL(corrupt)),
        ]

        let starred = try appliedValue(
            await repository.setStarred(
                SetStarredCommand(
                    operationID: UUID(),
                    entryID: healthy.id,
                    expectedRevision: healthy.revision,
                    isStarred: true
                )
            )
        )
        XCTAssertTrue(starred.entry.sidecar.isStarred)
        for (url, data) in before {
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
        let snapshot = try await repository.snapshot()
        XCTAssertTrue(snapshot.issues.contains { $0.kind == .unsupportedSidecarSchema })
        XCTAssertTrue(snapshot.issues.contains { $0.kind == .malformedSidecar })
        XCTAssertEqual(snapshot.active.map(\.id), [healthy.id])
    }

    func testLegacyCompatibleCreateSaveAndOldReaderRoundTripRemainSchemaV2() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository(writerPolicy: .legacyCompatibleWrites)
        let entryID = EntryID(
            rawValue: UUID(uuidString: "A0A81815-4C64-49A8-B393-E9A006B9F9A8")!
        )
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-14"
        )
        let operationID = UUID()
        let body = "  Legacy-compatible body\r\nNo marker  \n"
        let command = CreateEntryCommand(
            operationID: operationID,
            entryID: entryID,
            locator: locator,
            title: " Legacy-compatible ",
            body: body,
            mediaRefs: [MediaRef(globalKey: "writer:legacy-compatible")]
        )

        let created = try appliedValue(await repository.create(command))
        XCTAssertEqual(created.id, entryID)
        XCTAssertEqual(created.locator, locator)
        XCTAssertTrue(created.revision.isLegacy)
        XCTAssertEqual(
            try EntryID.legacyCompatible(storageBasename: locator.storageBasename),
            entryID
        )
        XCTAssertNotEqual(
            try EntryID.deterministicLegacy(storageBasename: locator.storageBasename),
            entryID,
            "Only the explicit date-lj-UUID form bypasses historical UUIDv5 identity"
        )
        try assertLegacyCompatiblePair(created, fixture: fixture)

        let retry = try alreadyAppliedValue(await repository.create(command))
        XCTAssertEqual(retry.revision, created.revision)
        let reread = try await repository.entry(id: entryID)
        XCTAssertEqual(reread.id, entryID)
        XCTAssertEqual(reread.revision, created.revision)
        let createdVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertEqual(createdVisibility.active, [locator.storageBasename])
        XCTAssertTrue(createdVisibility.trash.isEmpty)

        let saved = try appliedValue(
            await repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    expectedRevision: created.revision,
                    title: "Saved",
                    body: "Saved without v3 metadata\n"
                )
            )
        )
        XCTAssertEqual(saved.locator, locator, "Save must not rename a legacy-compatible pair")
        XCTAssertTrue(saved.revision.isLegacy)
        XCTAssertNotEqual(saved.revision, created.revision, "Raw pair digest remains the CAS token")
        try assertLegacyCompatiblePair(saved, fixture: fixture)

        let stale = await repository.setStarred(
            SetStarredCommand(
                operationID: UUID(),
                entryID: entryID,
                expectedRevision: created.revision,
                isStarred: true
            )
        )
        XCTAssertTrue(isConflict(stale))

        let markdownData = try Data(contentsOf: fixture.markdownURL(locator))
        XCTAssertEqual(markdownData, Data(saved.entry.body.utf8))
        XCTAssertFalse(markdownData.starts(with: Data(JournalMarkdownCodec.markerPrefix.utf8)))
        let frozenDecoder = JSONDecoder()
        frozenDecoder.dateDecodingStrategy = .iso8601
        let frozen = try frozenDecoder.decode(
            FrozenV2Sidecar.self,
            from: Data(contentsOf: fixture.sidecarURL(locator))
        )
        XCTAssertEqual(frozen.schemaVersion, 2)
        XCTAssertEqual(frozen.entryID, locator.storageBasename)
        XCTAssertEqual(frozen.title, "Saved")
        let savedVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertEqual(savedVisibility.active, [locator.storageBasename])
        XCTAssertTrue(savedVisibility.trash.isEmpty)

        let frozenEncoder = JSONEncoder()
        frozenEncoder.dateEncodingStrategy = .iso8601
        let oldWriterRoundTrip = try frozenEncoder.encode(frozen)
        let decodedRoundTrip = try frozenDecoder.decode(
            JournalSidecar.self,
            from: oldWriterRoundTrip
        )
        XCTAssertEqual(decodedRoundTrip.schemaVersion, 2)
        XCTAssertNil(decodedRoundTrip.logicalEntryID)
        XCTAssertTrue(decodedRoundTrip.revision.isLegacy)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".localjournal").path
            )
        )
    }

    func testLegacyCompatibleHistoricalSaveStaysPutAndMoveCarriesEmbeddedIdentity() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository(writerPolicy: .legacyCompatibleWrites)
        let source = try StorageLocator(
            legacyStorageBasename: "2026-07-15-12000000-AAAAAAAA"
        )
        try fixture.writeLegacyPair(
            locator: source,
            title: "Historical",
            body: "Historical body\n"
        )
        let entryID = try EntryID.deterministicLegacy(
            storageBasename: source.storageBasename
        )
        XCTAssertEqual(
            try EntryID.legacyCompatible(storageBasename: source.storageBasename),
            entryID,
            "Ordinary historical basenames must retain UUIDv5 identity"
        )
        let original = try await repository.entry(id: entryID)

        let saved = try appliedValue(
            await repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    expectedRevision: original.revision,
                    title: "Historical saved",
                    body: "Historical saved in place\n"
                )
            )
        )
        XCTAssertEqual(saved.locator, source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.markdownURL(source).path))
        let sameDayCurrent = try StorageLocator.current(
            entryID: entryID,
            dateString: source.dateString
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.markdownURL(sameDayCurrent).path),
            "Saving an historical locator must not silently create a renamed duplicate"
        )
        try assertLegacyCompatiblePair(saved, fixture: fixture)
        let savedVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertEqual(savedVisibility.active, [source.storageBasename])

        let target = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-16"
        )
        let moved = try lifecycleEntry(
            try appliedValue(
                await repository.lifecycle(
                    LifecycleCommand(
                        operationID: UUID(),
                        entryID: entryID,
                        expectedRevision: saved.revision,
                        action: .move(to: target)
                    )
                )
            )
        )
        XCTAssertEqual(moved.id, entryID)
        XCTAssertEqual(moved.locator, target)
        XCTAssertTrue(moved.revision.isLegacy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.markdownURL(source).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecarURL(source).path))
        try assertLegacyCompatiblePair(moved, fixture: fixture)
        let reread = try await repository.entry(id: entryID)
        XCTAssertEqual(reread, moved)
        let movedVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertEqual(movedVisibility.active, [target.storageBasename])
        XCTAssertTrue(movedVisibility.trash.isEmpty)
    }

    func testLegacyIndexOnlyReaderSeesCrashRetryAsEntireOldOrNewState() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository(writerPolicy: .legacyCompatibleWrites)
        let created = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-17",
            body: "Index-only reader"
        )
        let trash = LifecycleCommand(
            operationID: UUID(),
            entryID: created.id,
            expectedRevision: created.revision,
            action: .moveToTrash
        )
        let fault = FailBeforeCanonicalReplaceOnce()
        let crashingRepository = try fixture.faultingRepository(
            faultInjector: fault.inject,
            writerPolicy: .legacyCompatibleWrites
        )

        let interrupted = await crashingRepository.lifecycle(trash)
        assertPending(
            interrupted,
            operationID: trash.operationID,
            entryIDs: [created.id]
        )
        let oldVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertEqual(oldVisibility.active, [created.locator.storageBasename])
        XCTAssertTrue(oldVisibility.trash.isEmpty)

        let retried = try lifecycleEntry(
            try alreadyAppliedValue(await repository.lifecycle(trash))
        )
        XCTAssertTrue(retried.entry.sidecar.isTrashed)
        let newVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertTrue(newVisibility.active.isEmpty)
        XCTAssertEqual(newVisibility.trash, [created.locator.storageBasename])

        let restored = try lifecycleEntry(
            try appliedValue(
                await repository.lifecycle(
                    LifecycleCommand(
                        operationID: UUID(),
                        entryID: created.id,
                        expectedRevision: retried.revision,
                        action: .restoreFromTrash
                    )
                )
            )
        )
        let restoredVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertEqual(restoredVisibility.active, [created.locator.storageBasename])
        XCTAssertTrue(restoredVisibility.trash.isEmpty)

        let trashedAgain = try lifecycleEntry(
            try appliedValue(
                await repository.lifecycle(
                    LifecycleCommand(
                        operationID: UUID(),
                        entryID: created.id,
                        expectedRevision: restored.revision,
                        action: .moveToTrash
                    )
                )
            )
        )
        _ = try appliedValue(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: trashedAgain.revision,
                    action: .deletePermanently
                )
            )
        )
        let deletedVisibility = try frozenIndexOnlyVisibility(fixture: fixture)
        XCTAssertTrue(deletedVisibility.active.isEmpty)
        XCTAssertTrue(deletedVisibility.trash.isEmpty)
    }

    func testUnknownLegacyIndexIsDiagnosedAndPreservedWhileHealthyPairSaves() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.repository(writerPolicy: .legacyCompatibleWrites)
        let created = try await fixture.createEntry(
            repository: repository,
            date: "2026-07-18",
            body: "Preserve me"
        )
        let entriesIndexURL = fixture.root.appendingPathComponent("entries-index.json")
        let unknownIndex = Data(
            #"{"dates":["2026-07-18"],"schemaVersion":99}"#.utf8
        )
        try unknownIndex.write(to: entriesIndexURL)
        let markdownBefore = try Data(contentsOf: fixture.markdownURL(created.locator))
        let sidecarBefore = try Data(contentsOf: fixture.sidecarURL(created.locator))
        let indexBefore = try Data(contentsOf: entriesIndexURL)
        let trashIndexURL = fixture.root.appendingPathComponent("trashed-entries-index.json")
        try Data(#"{"dates":[]}"#.utf8).write(to: trashIndexURL)
        let trashIndexBefore = try Data(contentsOf: trashIndexURL)

        let snapshot = try await repository.snapshot()
        XCTAssertTrue(snapshot.issues.contains { $0.kind == .corruptIndex })
        let saved = try appliedValue(
            await repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: created.revision,
                    title: "Healthy save",
                    body: "Healthy source-of-truth write"
                )
            )
        )
        XCTAssertEqual(saved.entry.body, "Healthy source-of-truth write")
        XCTAssertNotEqual(
            try Data(contentsOf: fixture.markdownURL(created.locator)),
            markdownBefore
        )
        XCTAssertNotEqual(
            try Data(contentsOf: fixture.sidecarURL(created.locator)),
            sidecarBefore
        )
        XCTAssertEqual(try Data(contentsOf: entriesIndexURL), indexBefore)
        XCTAssertEqual(try Data(contentsOf: trashIndexURL), trashIndexBefore)
        let after = try await repository.snapshot()
        XCTAssertTrue(after.issues.contains { $0.kind == .corruptIndex })
    }

    func testOrdinarySaveOmitsAlreadyCanonicalUnchangedIndexes() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let production = fixture.repository(writerPolicy: .legacyCompatibleWrites)
        let created = try await fixture.createEntry(
            repository: production,
            date: "2026-07-19",
            body: "Before"
        )
        let entriesIndexURL = fixture.root.appendingPathComponent("entries-index.json")
        let trashIndexURL = fixture.root.appendingPathComponent("trashed-entries-index.json")
        let prettyEntries = try JSONSerialization.data(
            withJSONObject: ["dates": [created.locator.storageBasename]],
            options: [.prettyPrinted, .sortedKeys]
        )
        let prettyTrash = try JSONSerialization.data(
            withJSONObject: ["dates": []],
            options: [.prettyPrinted, .sortedKeys]
        )
        try prettyEntries.write(to: entriesIndexURL)
        try prettyTrash.write(to: trashIndexURL)
        let transaction = RecordingTransactionCoordinator()
        let lock = RecordingExclusiveLock()
        let fileSystem = try POSIXJournalFileSystem(rootURL: fixture.root)
        let observingRepository = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: fileSystem,
            writerPolicy: .legacyCompatibleWrites,
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            transactionCoordinator: transaction,
            exclusiveLock: lock
        )

        _ = try appliedValue(
            await observingRepository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: created.revision,
                    title: "After",
                    body: "After"
                )
            )
        )
        XCTAssertEqual(
            Set(transaction.lastMutationPaths),
            [
                "entries/2026/07/\(created.locator.storageBasename).md",
                "entries/2026/07/\(created.locator.storageBasename).json",
            ],
            "Autosave must not full-sync unchanged derived indexes"
        )

        let entriesModifiedBefore = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: entriesIndexURL.path)[.modificationDate]
                as? Date
        )
        let trashModifiedBefore = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: trashIndexURL.path)[.modificationDate]
                as? Date
        )
        usleep(20_000)
        _ = try appliedValue(
            await production.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: created.revision,
                    title: "Actually after",
                    body: "Actually after"
                )
            )
        )
        XCTAssertEqual(try Data(contentsOf: entriesIndexURL), prettyEntries)
        XCTAssertEqual(try Data(contentsOf: trashIndexURL), prettyTrash)
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(
                atPath: entriesIndexURL.path
            )[.modificationDate] as? Date,
            entriesModifiedBefore
        )
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(
                atPath: trashIndexURL.path
            )[.modificationDate] as? Date,
            trashModifiedBefore
        )
    }

    func testLegacyCompatibilityOnlyWriterDemonstratesCrossDevicePartialPairIsUndetectable()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let legacyWriter = fixture.repository(writerPolicy: .legacyCompatibleWrites)
        let created = try await fixture.createEntry(
            repository: legacyWriter,
            date: "2026-07-21",
            body: "Old body from the complete pair"
        )
        let fault = FailBeforeCanonicalReplacement(targetReplacement: 2)
        let crashingWriter = try fixture.faultingRepository(
            faultInjector: fault.inject,
            writerPolicy: .legacyCompatibleWrites
        )

        let interrupted = await crashingWriter.save(
            SaveEntryCommand(
                operationID: UUID(),
                entryID: created.id,
                expectedRevision: created.revision,
                title: "New title from the partial pair",
                body: "New body that was never installed"
            )
        )
        assertPending(
            interrupted,
            operationID: interrupted.operationID,
            entryIDs: [created.id]
        )

        // Model another device/install: it shares canonical journal bytes but
        // has a disjoint app-local support root and therefore cannot see the
        // first writer's committed WAL. Sorted transaction installation puts
        // JSON before Markdown, so the injected failure leaves a valid-looking
        // schema-v2 sidecar beside the old raw Markdown.
        let otherComposition = try fixture.separateDeviceCompositionFromCanonicalBytes()
        let otherDeviceReader = otherComposition.makeRepository()
        let observed = try await otherDeviceReader.snapshot()
        let mixed = try XCTUnwrap(
            observed.active.first(where: { $0.id == created.id })
        )

        XCTAssertEqual(mixed.entry.sidecar.title, "New title from the partial pair")
        XCTAssertEqual(mixed.entry.body, "Old body from the complete pair")
        XCTAssertFalse(
            observed.issues.contains(where: { $0.entryID == created.id }),
            "Schema v2 has no in-band shared revision with which device B could reject the mix"
        )
    }

    func testActivatedV3ReaderOnSeparateDeviceRejectsCrossDevicePartialPair()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let writer = fixture.repository()
        let created = try await fixture.createEntry(
            repository: writer,
            date: "2026-07-22",
            body: "Old revisioned body"
        )
        let fault = FailBeforeCanonicalReplacement(targetReplacement: 2)
        let crashingWriter = try fixture.faultingRepository(
            faultInjector: fault.inject
        )

        let interrupted = await crashingWriter.save(
            SaveEntryCommand(
                operationID: UUID(),
                entryID: created.id,
                expectedRevision: created.revision,
                title: "New revisioned title",
                body: "New revisioned body"
            )
        )
        assertPending(
            interrupted,
            operationID: interrupted.operationID,
            entryIDs: [created.id]
        )

        let otherComposition = try fixture.separateDeviceCompositionFromCanonicalBytes()
        let observed = try await otherComposition.makeRepository().snapshot()
        XCTAssertFalse(observed.active.contains(where: { $0.id == created.id }))
        XCTAssertTrue(
            observed.issues.contains(where: {
                $0.entryID == created.id && $0.kind == .revisionMismatch
            }),
            "The v3 marker and sidecar revision must diagnose a mixed pair without local WAL"
        )
    }

    func testRevocationDoesNotStrandAnAlreadyCommittedPendingWAL() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let seed = fixture.repository()
        let created = try await fixture.createEntry(
            repository: seed,
            date: "2026-07-28",
            body: "Before durable decision"
        )
        let lineage = JournalWriterCapabilityLineage(
            lineageID: String(repeating: "a", count: 64),
            headEventHash: String(repeating: "b", count: 64),
            generation: 1
        )
        let expectation = JournalWriterCapabilityFenceExpectation(
            lineage: lineage,
                currentWriter: JournalWriterDeviceAcknowledgement(
                    deviceIdentityDigest: String(repeating: "d", count: 64),
                    appBuild: 100,
                    protocolVersion: .branchSnapshotV4
                )
        )
        let fence = MutableWriterCapabilityFence(rootURL: fixture.root)
        let fault = FailBeforeCanonicalReplaceOnce()
        let writer = try fixture.faultingRepository(
            faultInjector: fault.inject,
            writerPolicy: fixture.liveWriterPolicy(lineage: lineage),
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: expectation
            )
        )
        let command = SaveEntryCommand(
            operationID: UUID(),
            entryID: created.id,
            expectedRevision: created.revision,
            title: "Committed while active",
            body: "After durable decision"
        )
        assertPending(
            await writer.save(command),
            operationID: command.operationID,
            entryIDs: [created.id]
        )

        fence.reject(with: .writerNoLongerAuthorized)
        assertCompleted(
            await writer.operationStatus(.save(command)),
            operationID: command.operationID,
            entryIDs: [created.id]
        )
        let recovered = try await seed.entry(id: created.id)
        XCTAssertEqual(recovered.entry.body, "After durable decision")
        XCTAssertEqual(
            fence.validationCount,
            1,
            "Reconciliation must roll forward the durable decision without revalidating or re-executing it."
        )
    }

    func testMutationRetryRecoveryFailureRemainsPendingUntilStatusCompletes()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let seed = fixture.repository()
        let base = try await fixture.createEntry(
            repository: seed,
            date: "2026-07-29",
            body: "Before two-stage recovery"
        )
        let command = SaveEntryCommand(
            operationID: UUID(),
            entryID: base.id,
            expectedRevision: base.revision,
            title: "Committed retry",
            body: "After two-stage recovery"
        )

        let firstFault = FailBeforeCanonicalReplaceOnce()
        let firstWriter = try fixture.faultingRepository(
            faultInjector: firstFault.inject
        )
        assertPending(
            await firstWriter.save(command),
            operationID: command.operationID,
            entryIDs: [base.id]
        )

        // The retry enters committed-WAL reconciliation, installs the first
        // canonical file, then fails before the second replacement. That error
        // must not become terminal because the same WAL can still roll forward.
        let secondFault = FailBeforeCanonicalReplacement(targetReplacement: 2)
        let retryWriter = try fixture.faultingRepository(
            faultInjector: secondFault.inject
        )
        assertPending(
            await retryWriter.save(command),
            operationID: command.operationID,
            entryIDs: [base.id]
        )

        let readOnlyAfterRelaunch = fixture.composition.makeRepository()
        assertCompleted(
            await readOnlyAfterRelaunch.operationStatus(.save(command)),
            operationID: command.operationID,
            entryIDs: [base.id]
        )
        let recovered = try await readOnlyAfterRelaunch.entry(id: base.id)
        XCTAssertEqual(recovered.entry.body, "After two-stage recovery")
    }

    func testReadOnlyRepositoryReconcilesUncommittedAndUnknownWithoutExecuting()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let seed = fixture.repository()
        let base = try await fixture.createEntry(
            repository: seed,
            date: "2026-07-30",
            body: "Read-only status base"
        )
        let command = SaveEntryCommand(
            operationID: UUID(),
            entryID: base.id,
            expectedRevision: base.revision,
            title: "Must not execute",
            body: "Must not be installed from uncommitted staging"
        )
        let recoveryRoot = try fixture.supportLocation.prepare()
        let crash = FailBeforeDecisionOnce()
        let stagingEngine = JournalTransactionEngine(
            rootURL: fixture.root,
            recoveryRootURL: recoveryRoot,
            canonicalFileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
            recoveryFileSystem: try POSIXJournalFileSystem(rootURL: recoveryRoot),
            faultInjector: crash.inject
        )
        XCTAssertThrowsError(
            try stagingEngine.execute(
                operationID: command.operationID,
                mutations: [
                    JournalFileMutation(
                        relativePath: "entries/read-only-status-sentinel",
                        newData: Data("must never install".utf8)
                    ),
                ],
                semanticCommand: .payload(Data("uncommitted status-only command".utf8)),
                failureMode: .simulatedCrash
            )
        )

        let readOnly = fixture.composition.makeRepository()
        let discarded = await readOnly.operationStatus(.save(command))
        guard case .rejected(let operationID, let rejection) = discarded else {
            return XCTFail("Read-only status did not report discarded staging: \(discarded)")
        }
        XCTAssertEqual(operationID, command.operationID)
        XCTAssertEqual(rejection.code, .recoveryRequired)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root
                    .appendingPathComponent("entries/read-only-status-sentinel")
                    .path
            )
        )
        let unchanged = try await readOnly.entry(id: base.id)
        XCTAssertEqual(unchanged.entry.body, "Read-only status base")

        var unknown = command
        unknown.operationID = UUID()
        let unknownStatus = await readOnly.operationStatus(.save(unknown))
        XCTAssertEqual(
            unknownStatus,
            .unknown(operationID: unknown.operationID)
        )
    }

    func testPostBodyLockFailureCannotEraseAppliedOrPendingOutcome() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }

        func repository(
            transaction: any JournalRepositoryTransactionCoordinating
        ) throws -> FileJournalRepository {
            FileJournalRepository(
                rootURL: fixture.root,
                fileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
                writerPolicy: fixture.writerPolicy,
                writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
                writerCapabilityBinding: .isolatedTestingWithoutFence,
                transactionCoordinator: transaction,
                exclusiveLock: PostBodyIndeterminateExclusiveLock()
            )
        }

        let appliedID = EntryID()
        let applied = CreateEntryCommand(
            operationID: UUID(),
            entryID: appliedID,
            locator: try StorageLocator.current(
                entryID: appliedID,
                dateString: "2026-07-31"
            ),
            title: "Applied before unlock failure",
            body: "Applied before unlock failure"
        )
        assertPending(
            try await repository(
                transaction: AppliedExecutionTransactionCoordinator()
            ).create(applied),
            operationID: applied.operationID,
            entryIDs: [appliedID]
        )

        let pendingID = EntryID()
        let pending = CreateEntryCommand(
            operationID: UUID(),
            entryID: pendingID,
            locator: try StorageLocator.current(
                entryID: pendingID,
                dateString: "2026-08-01"
            ),
            title: "Pending before unlock failure",
            body: "Pending before unlock failure"
        )
        assertPending(
            try await repository(
                transaction: PendingExecutionTransactionCoordinator()
            ).create(pending),
            operationID: pending.operationID,
            entryIDs: [pendingID]
        )
    }

    func testV4BranchEventSurvivesProjectionFaultRelaunchAndExactRetry()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let policy = fixture.branchWriterPolicy()
        let seed = fixture.composition.makeRepository(
            writerPolicy: policy,
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        let created = try await fixture.createEntry(
            repository: seed,
            date: "2026-08-02",
            body: "Before authoritative branch save"
        )
        let command = SaveEntryCommand(
            operationID: UUID(),
            entryID: created.id,
            expectedRevision: created.revision,
            title: "Durable branch title",
            body: "After authoritative branch save"
        )
        let fault = FailBeforeCanonicalReplaceOnce()
        let interrupted = try fixture.faultingRepository(
            faultInjector: fault.inject,
            writerPolicy: policy
        )
        let canonicalBefore = try Data(contentsOf: fixture.markdownURL(created.locator))

        assertPending(
            await interrupted.save(command),
            operationID: command.operationID,
            entryIDs: [created.id]
        )
        XCTAssertEqual(
            try Data(contentsOf: fixture.markdownURL(created.locator)),
            canonicalBefore,
            "The injected failure must occur after branch durability but before projection."
        )

        let afterFault = try await interrupted.branchSnapshot()
        let matching = afterFault.events.filter {
            $0.operationID == command.operationID
        }
        XCTAssertEqual(matching.count, 1)
        XCTAssertEqual(
            try afterFault.reconstructedVersionedEntry(for: created.id)?.entry.body,
            command.body,
            "The durable branch head, not the interrupted projection, is authoritative."
        )
        let relaunched = try fixture.faultingRepository(
            faultInjector: nil,
            writerPolicy: policy
        )
        assertCompleted(
            await relaunched.operationStatus(.save(command)),
            operationID: command.operationID,
            entryIDs: [created.id]
        )
        let recovered = try await relaunched.entry(id: created.id)
        XCTAssertEqual(recovered.entry.body, command.body)
        let exactRetry = await relaunched.save(command)
        XCTAssertEqual(
            try alreadyAppliedValue(exactRetry).entry.body,
            command.body
        )
        let afterExactRetry = try await relaunched.branchSnapshot()
        XCTAssertEqual(
            afterExactRetry.events.filter {
                $0.operationID == command.operationID
            }.count,
            1,
            "An exact retry must not append a duplicate branch event."
        )

        var mismatched = command
        mismatched.body = "Same operation ID, different payload"
        assertRejected(
            await relaunched.save(mismatched),
            code: .operationIDPayloadMismatch
        )
        let afterMismatch = try await relaunched.branchSnapshot()
        XCTAssertEqual(
            afterMismatch.events.filter {
                $0.operationID == command.operationID
            }.count,
            1
        )
    }

    func testV4CrashPartialBatchResumesAfterRelaunchWithoutUIReplay()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let policy = fixture.branchWriterPolicy()
        let seed = fixture.composition.makeRepository(
            writerPolicy: policy,
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        let first = try await fixture.createEntry(
            repository: seed,
            date: "2026-08-03",
            body: "First batch member"
        )
        let second = try await fixture.createEntry(
            repository: seed,
            date: "2026-08-04",
            body: "Second batch member"
        )
        let command = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [first, second].map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .moveToTrash
        )
        let branchFault = FailAfterBranchParentSyncOnce()
        let faultingLog = try JournalEntryBranchLog(
            testingRootURL: fixture.root,
            faultInjector: branchFault.inject
        )
        let interrupted = try fixture.faultingRepository(
            faultInjector: nil,
            writerPolicy: policy,
            branchLog: faultingLog
        )

        assertPending(
            await interrupted.batch(command),
            operationID: command.operationID,
            entryIDs: command.targets.map(\.entryID).sorted {
                $0.description < $1.description
            }
        )
        let partial = try JournalEntryBranchLog(rootURL: fixture.root).load()
        XCTAssertEqual(partial.incompleteOperationIDs, [command.operationID])
        XCTAssertEqual(
            partial.events.filter { $0.operationID == command.operationID }.count,
            1
        )
        XCTAssertEqual(
            partial.heads.filter {
                $0.entryID == first.id || $0.entryID == second.id
            }.filter {
                guard case .snapshot(let content) = $0.event.payload,
                      let entry = try? content.reconstructedVersionedEntry(
                          entryID: $0.entryID
                      ) else { return false }
                return !entry.entry.sidecar.isTrashed
            }.count,
            2,
            "A partial batch must not replace either prior authoritative head."
        )
        let relaunched = try fixture.faultingRepository(
            faultInjector: nil,
            writerPolicy: policy
        )
        let recovered = try await relaunched.snapshot()
        XCTAssertTrue(recovered.active.isEmpty)
        XCTAssertEqual(
            Set(recovered.trash.map(\.id)),
            Set([first.id, second.id])
        )
        let completed = try await relaunched.branchSnapshot()
        XCTAssertTrue(completed.incompleteOperationIDs.isEmpty)
        XCTAssertEqual(
            completed.events.filter { $0.operationID == command.operationID }.count,
            2
        )
        for entryID in [first.id, second.id] {
            XCTAssertEqual(
                try completed.reconstructedVersionedEntry(for: entryID)?
                    .entry.sidecar.isTrashed,
                true
            )
        }
        let recoveredIndexes = try decodedLegacyIndexes(fixture: fixture)
        XCTAssertEqual(
            Set(recoveredIndexes.entries),
            Set([first.locator.storageBasename, second.locator.storageBasename])
        )
        XCTAssertEqual(
            Set(recoveredIndexes.trash),
            Set([first.locator.storageBasename, second.locator.storageBasename])
        )
        let recoveryRoot = try fixture.supportLocation.prepare()
        let outbox = JournalEntryBranchOutboxStore(
            recoveryRootURL: recoveryRoot,
            fileSystem: try POSIXJournalFileSystem(rootURL: recoveryRoot)
        )
        XCTAssertTrue(try outbox.load().isEmpty)
        _ = try alreadyAppliedValue(await relaunched.batch(command))
        let afterExactRetry = try await relaunched.branchSnapshot()
        XCTAssertEqual(
            afterExactRetry.events.filter {
                $0.operationID == command.operationID
            }.count,
            2
        )
    }

    func testV4EveryWriterKindProducesAnAuthoritativeSnapshotOrTombstone()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let policy = fixture.branchWriterPolicy()
        let repository = fixture.composition.makeRepository(
            writerPolicy: policy,
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )

        let entryID = EntryID()
        let create = CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(
                entryID: entryID,
                dateString: "2026-08-05"
            ),
            title: "Create",
            body: "Create body"
        )
        var current = try appliedValue(await repository.create(create))

        let save = SaveEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            title: "Saved",
            body: "Saved body"
        )
        current = try appliedValue(await repository.save(save))

        let star = SetStarredCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            isStarred: true
        )
        current = try appliedValue(await repository.setStarred(star))

        let mediaRef = MediaRef(globalKey: "v4:writer-kind")
        let mediaAdd = MediaMutationCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            mutation: .add(refs: [mediaRef])
        )
        current = try appliedValue(await repository.applyMedia(mediaAdd))
        let mediaAddRetry = try alreadyAppliedValue(
            await repository.applyMedia(mediaAdd)
        )
        XCTAssertEqual(mediaAddRetry.revision, current.revision)

        var availableMediaRef = mediaRef
        availableMediaRef.filename = "V4-AVAILABLE.HEIC"
        availableMediaRef = availableMediaRef.withAvailability(
            MediaAvailabilityResult(
                status: .localOriginal,
                progress: 1,
                checkedAt: Date(timeIntervalSince1970: 1_800_000_100)
            )
        )
        let mediaRefresh = MediaMutationCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            mutation: .refreshMetadata(refs: [availableMediaRef])
        )
        current = try appliedValue(await repository.applyMedia(mediaRefresh))
        let mediaRefreshRetry = try alreadyAppliedValue(
            await repository.applyMedia(mediaRefresh)
        )
        XCTAssertEqual(mediaRefreshRetry.revision, current.revision)
        XCTAssertEqual(
            current.entry.sidecar.pinnedMedia.first?.resolvedAvailabilityStatus,
            .localOriginal
        )

        let mediaRemove = MediaMutationCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            mutation: .remove(refs: [mediaRef])
        )
        current = try appliedValue(await repository.applyMedia(mediaRemove))
        let mediaRemoveRetry = try alreadyAppliedValue(
            await repository.applyMedia(mediaRemove)
        )
        XCTAssertEqual(mediaRemoveRetry.revision, current.revision)
        XCTAssertEqual(current.entry.sidecar.hiddenMedia.map(\.stableKey), [mediaRef.stableKey])

        var hiddenRefresh = availableMediaRef
        hiddenRefresh.pixelWidth = 4_032
        let mediaRefreshHidden = MediaMutationCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            mutation: .refreshMetadata(refs: [hiddenRefresh])
        )
        current = try appliedValue(await repository.applyMedia(mediaRefreshHidden))
        let mediaRefreshHiddenRetry = try alreadyAppliedValue(
            await repository.applyMedia(mediaRefreshHidden)
        )
        XCTAssertEqual(mediaRefreshHiddenRetry.revision, current.revision)
        XCTAssertEqual(current.entry.sidecar.hiddenMedia.first?.pixelWidth, 4_032)

        let mediaRestore = MediaMutationCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            mutation: .restore(refs: [mediaRef])
        )
        current = try appliedValue(await repository.applyMedia(mediaRestore))
        let mediaRestoreRetry = try alreadyAppliedValue(
            await repository.applyMedia(mediaRestore)
        )
        XCTAssertEqual(mediaRestoreRetry.revision, current.revision)
        XCTAssertTrue(current.entry.sidecar.hiddenMedia.isEmpty)

        let movedLocator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-08-06"
        )
        let move = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            action: .move(to: movedLocator)
        )
        current = try lifecycleEntryValue(await repository.lifecycle(move))

        let trash = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            action: .moveToTrash
        )
        current = try lifecycleEntryValue(await repository.lifecycle(trash))

        let restore = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            action: .restoreFromTrash
        )
        current = try lifecycleEntryValue(await repository.lifecycle(restore))

        let trashAgain = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            action: .moveToTrash
        )
        current = try lifecycleEntryValue(await repository.lifecycle(trashAgain))

        let delete = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: current.revision,
            action: .deletePermanently
        )
        guard case .deleted(let deletedID) = try appliedValue(
            await repository.lifecycle(delete)
        ) else {
            return XCTFail("Permanent delete did not return a tombstone value.")
        }
        XCTAssertEqual(deletedID, entryID)

        let batchFirst = try await fixture.createEntry(
            repository: repository,
            date: "2026-08-07",
            body: "Batch first"
        )
        let batchSecond = try await fixture.createEntry(
            repository: repository,
            date: "2026-08-08",
            body: "Batch second"
        )
        let batchTrash = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [batchFirst, batchSecond].map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .moveToTrash
        )
        let batchTrashValues = try appliedValue(
            await repository.batch(batchTrash)
        )
        _ = try alreadyAppliedValue(await repository.batch(batchTrash))
        let batchTrashed = try batchTrashValues.map { try lifecycleEntry($0) }
        let batchRestore = BatchLifecycleCommand(
            operationID: UUID(),
            targets: batchTrashed.map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .restoreFromTrash
        )
        let batchRestoreValues = try appliedValue(
            await repository.batch(batchRestore)
        )
        _ = try alreadyAppliedValue(await repository.batch(batchRestore))
        let batchRestored = try batchRestoreValues.map { try lifecycleEntry($0) }
        let batchTrashAgain = BatchLifecycleCommand(
            operationID: UUID(),
            targets: batchRestored.map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .moveToTrash
        )
        let batchTrashAgainValues = try appliedValue(
            await repository.batch(batchTrashAgain)
        )
        _ = try alreadyAppliedValue(await repository.batch(batchTrashAgain))
        let batchTrashedAgain = try batchTrashAgainValues.map {
            try lifecycleEntry($0)
        }
        let batchDelete = BatchLifecycleCommand(
            operationID: UUID(),
            targets: batchTrashedAgain.map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .deletePermanently
        )
        let batchDeleteValues = try appliedValue(
            await repository.batch(batchDelete)
        )
        _ = try alreadyAppliedValue(await repository.batch(batchDelete))
        XCTAssertTrue(batchDeleteValues.allSatisfy {
            guard case .deleted = $0 else { return false }
            return true
        })

        let branches = try await repository.branchSnapshot()
        for operationID in [
            create.operationID,
            save.operationID,
            star.operationID,
            mediaAdd.operationID,
            mediaRefresh.operationID,
            mediaRemove.operationID,
            mediaRefreshHidden.operationID,
            mediaRestore.operationID,
            move.operationID,
            trash.operationID,
            restore.operationID,
            trashAgain.operationID,
            delete.operationID,
        ] {
            let events = branches.events.filter { $0.operationID == operationID }
            XCTAssertEqual(events.count, 1)
            let event = try XCTUnwrap(events.first)
            XCTAssertNotNil(event.projection)
            XCTAssertEqual(
                event.writerAcknowledgement.protocolVersion,
                .branchSnapshotV4
            )
        }
        XCTAssertTrue(
            [batchTrash, batchRestore, batchTrashAgain, batchDelete]
                .map(\.operationID)
                .allSatisfy { operationID in
                    branches.events.filter {
                        $0.operationID == operationID
                    }.count == 2
                }
        )
        XCTAssertNil(try branches.reconstructedVersionedEntry(for: entryID))
        let deleteEvent = try XCTUnwrap(
            branches.events.first { $0.operationID == delete.operationID }
        )
        guard case .tombstone(let tombstone) = deleteEvent.payload else {
            return XCTFail("Permanent delete branch event was not a tombstone.")
        }
        XCTAssertEqual(tombstone.deletedLocators, [movedLocator])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.markdownURL(movedLocator).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecarURL(movedLocator).path))
        for entry in [batchFirst, batchSecond] {
            XCTAssertNil(try branches.reconstructedVersionedEntry(for: entry.id))
        }
    }

    func testV4FirstEmptyCreateCanonicalizesFractionalTimestampBeforeSnapshot()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let fractionalNow = Date(timeIntervalSince1970: 1_800_000_000.875)
        let repository = fixture.composition.makeRepository(
            writerPolicy: fixture.branchWriterPolicy(),
            writerContext: testContext(
                rootDigest: fixture.rootID.opaqueValue,
                clock: FixedClock(value: fractionalNow)
            ),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        let entryID = EntryID()
        let command = CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(
                entryID: entryID,
                dateString: "2026-08-06"
            ),
            title: "",
            body: ""
        )

        let created = try appliedValue(await repository.create(command))
        XCTAssertEqual(created.entry.sidecar.updatedAt.timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(created.entry.sidecar.createdAt?.timeIntervalSince1970, 1_800_000_000)

        let laterRepository = fixture.composition.makeRepository(
            writerPolicy: fixture.branchWriterPolicy(),
            writerContext: testContext(
                rootDigest: fixture.rootID.opaqueValue,
                clock: FixedClock(
                    value: Date(timeIntervalSince1970: 1_800_000_120)
                )
            ),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        let starred = try appliedValue(
            await laterRepository.setStarred(
                SetStarredCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    expectedRevision: created.revision,
                    isStarred: true
                )
            )
        )
        XCTAssertEqual(starred.entry.sidecar.createdAt, created.entry.sidecar.createdAt)
        XCTAssertEqual(starred.entry.sidecar.updatedAt.timeIntervalSince1970, 1_800_000_120)
        let reloaded = try await laterRepository.entry(id: entryID)
        XCTAssertEqual(
            reloaded.entry.sidecar.createdAt?.timeIntervalSince1970,
            1_800_000_000
        )
        let branches = try await repository.branchSnapshot()
        XCTAssertEqual(branches.events.count, 2)
        XCTAssertEqual(
            branches.verifiedCreationDate(for: entryID)?.timeIntervalSince1970,
            1_800_000_000
        )
        guard let createEvent = branches.events.first(where: {
            $0.operationID == command.operationID
        }), case .snapshot(let content) = createEvent.payload else {
            return XCTFail("First create did not produce a branch snapshot")
        }
        var canonicalCreatedSidecar = created.entry.sidecar
        canonicalCreatedSidecar.createdAt = nil
        XCTAssertEqual(
            try content.reconstructedVersionedEntry(entryID: entryID).entry.sidecar,
            canonicalCreatedSidecar
        )
    }

    func testV4ExternalCanonicalReplacementFailsClosedAndSurvivesRelaunch()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let policy = fixture.branchWriterPolicy()
        func repository() -> FileJournalRepository {
            fixture.composition.makeRepository(
                writerPolicy: policy,
                writerContext: testContext(
                    rootDigest: fixture.rootID.opaqueValue
                ),
                writerCapabilityBinding: .isolatedTestingWithoutFence
            )
        }

        let first = repository()
        let created = try await fixture.createEntry(
            repository: first,
            date: "2026-08-13",
            body: "Authoritative private body"
        )
        let before = try await first.branchSnapshot()
        XCTAssertNotNil(
            before.projectionReceipt(
                for: try XCTUnwrap(created.revision.operationID)
            )
        )
        let externalBytes = Data("external legacy writer replacement".utf8)
        try FileManager.default.removeItem(at: fixture.markdownURL(created.locator))
        try externalBytes.write(to: fixture.markdownURL(created.locator))

        // The journal still reads: the entry shows its last authenticated
        // version under a per-entry hold, never the external bytes.
        let held = try await first.snapshot()
        XCTAssertEqual(held.active.map(\.id), [created.id])
        XCTAssertEqual(held.active.first?.entry.body, created.entry.body)
        XCTAssertTrue(held.issues.contains(
            JournalIssue(
                entryID: created.id,
                kind: .canonicalDivergence,
                component: .revision
            )
        ))
        do {
            _ = try await first.entry(id: created.id)
            XCTFail("A branch-managed external replacement was hidden.")
        } catch {
            XCTAssertEqual(
                error as? JournalRepositoryError,
                .canonicalDivergence
            )
            let description = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertFalse(description.contains(created.id.description))
            XCTAssertFalse(description.contains(created.entry.body))
            XCTAssertFalse(description.contains(fixture.root.path))
        }
        let diagnostic = try await first.branchSnapshot()
        let divergence = try XCTUnwrap(
            diagnostic.canonicalDivergences.first
        )
        XCTAssertEqual(divergence.entryID, created.id)
        XCTAssertEqual(divergence.artifact, .markdown)
        XCTAssertEqual(divergence.expectation, .active)
        XCTAssertEqual(divergence.kind, .contentMismatch)

        let save = SaveEntryCommand(
            operationID: UUID(),
            entryID: created.id,
            expectedRevision: created.revision,
            title: "Must not overwrite",
            body: "Must not overwrite"
        )
        assertRejected(await first.save(save), code: .canonicalDivergence)
        XCTAssertEqual(
            try Data(contentsOf: fixture.markdownURL(created.locator)),
            externalBytes
        )

        let relaunched = repository()
        do {
            _ = try await relaunched.entry(id: created.id)
            XCTFail("Relaunch hid an external replacement.")
        } catch {
            XCTAssertEqual(error as? JournalRepositoryError, .canonicalDivergence)
        }

        let expected = try branchProjectionData(
            snapshot: diagnostic,
            operationID: try XCTUnwrap(created.revision.operationID),
            locator: created.locator,
            pathExtension: "md"
        )
        try expected.write(to: fixture.markdownURL(created.locator))
        let restoredEntry = try await relaunched.entry(id: created.id)
        XCTAssertEqual(restoredEntry.entry.body, created.entry.body)
        let restoredBranches = try await relaunched.branchSnapshot()
        XCTAssertTrue(restoredBranches.canonicalDivergences.isEmpty)
    }

    func testV4DivergenceAuditCoversTrashMoveAndPermanentDelete()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.composition.makeRepository(
            writerPolicy: fixture.branchWriterPolicy(),
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        var current = try await fixture.createEntry(
            repository: repository,
            date: "2026-08-14",
            body: "Lifecycle body"
        )
        let originalLocator = current.locator

        let trash = LifecycleCommand(
            operationID: UUID(),
            entryID: current.id,
            expectedRevision: current.revision,
            action: .moveToTrash
        )
        current = try lifecycleEntryValue(await repository.lifecycle(trash))
        var branches = try await repository.branchSnapshot()
        let trashSidecar = try branchProjectionData(
            snapshot: branches,
            operationID: trash.operationID,
            locator: current.locator,
            pathExtension: "json"
        )
        try FileManager.default.removeItem(at: fixture.sidecarURL(current.locator))
        try await assertHeldByDivergence(
            repository,
            entryID: current.id,
            "A missing trash sidecar was hidden."
        )
        let trashBranches = try await repository.branchSnapshot()
        let trashRecord = try XCTUnwrap(
            trashBranches.canonicalDivergences.first {
                $0.artifact == .sidecar
            }
        )
        XCTAssertEqual(trashRecord.expectation, .trash)
        XCTAssertEqual(trashRecord.kind, .expectedFileMissing)
        try trashSidecar.write(to: fixture.sidecarURL(current.locator))

        let restore = LifecycleCommand(
            operationID: UUID(),
            entryID: current.id,
            expectedRevision: current.revision,
            action: .restoreFromTrash
        )
        current = try lifecycleEntryValue(await repository.lifecycle(restore))
        branches = try await repository.branchSnapshot()
        let oldMarkdown = try branchProjectionData(
            snapshot: branches,
            operationID: restore.operationID,
            locator: originalLocator,
            pathExtension: "md"
        )
        let oldSidecar = try branchProjectionData(
            snapshot: branches,
            operationID: restore.operationID,
            locator: originalLocator,
            pathExtension: "json"
        )

        let movedLocator = try StorageLocator.current(
            entryID: current.id,
            dateString: "2026-08-15"
        )
        let move = LifecycleCommand(
            operationID: UUID(),
            entryID: current.id,
            expectedRevision: current.revision,
            action: .move(to: movedLocator)
        )
        current = try lifecycleEntryValue(await repository.lifecycle(move))
        try FileManager.default.createDirectory(
            at: fixture.markdownURL(originalLocator).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try oldMarkdown.write(to: fixture.markdownURL(originalLocator))
        try oldSidecar.write(to: fixture.sidecarURL(originalLocator))
        try await assertHeldByDivergence(
            repository,
            entryID: current.id,
            "A recreated pre-move pair was hidden."
        )
        let moveRecords = try await repository.branchSnapshot()
            .canonicalDivergences
            .filter { $0.locator == originalLocator }
        XCTAssertEqual(Set(moveRecords.map(\.expectation)), [.absent])
        XCTAssertEqual(Set(moveRecords.map(\.kind)), [.unexpectedFile])
        try FileManager.default.removeItem(at: fixture.markdownURL(originalLocator))
        try FileManager.default.removeItem(at: fixture.sidecarURL(originalLocator))

        let trashAgain = LifecycleCommand(
            operationID: UUID(),
            entryID: current.id,
            expectedRevision: current.revision,
            action: .moveToTrash
        )
        current = try lifecycleEntryValue(
            await repository.lifecycle(trashAgain)
        )
        branches = try await repository.branchSnapshot()
        let deletedMarkdown = try branchProjectionData(
            snapshot: branches,
            operationID: trashAgain.operationID,
            locator: movedLocator,
            pathExtension: "md"
        )
        let deletedSidecar = try branchProjectionData(
            snapshot: branches,
            operationID: trashAgain.operationID,
            locator: movedLocator,
            pathExtension: "json"
        )
        let delete = LifecycleCommand(
            operationID: UUID(),
            entryID: current.id,
            expectedRevision: current.revision,
            action: .deletePermanently
        )
        _ = try appliedValue(await repository.lifecycle(delete))
        try deletedMarkdown.write(to: fixture.markdownURL(movedLocator))
        try deletedSidecar.write(to: fixture.sidecarURL(movedLocator))
        try await assertHeldByDivergence(
            repository,
            entryID: current.id,
            "A recreated permanently deleted pair was hidden."
        )
        let deleteRecords = try await repository.branchSnapshot()
            .canonicalDivergences
            .filter { $0.locator == movedLocator }
        XCTAssertEqual(Set(deleteRecords.map(\.expectation)), [.absent])
        XCTAssertEqual(Set(deleteRecords.map(\.kind)), [.unexpectedFile])
        try FileManager.default.removeItem(at: fixture.markdownURL(movedLocator))
        try FileManager.default.removeItem(at: fixture.sidecarURL(movedLocator))
        let repairedSnapshot = try await repository.snapshot()
        XCTAssertTrue(repairedSnapshot.active.isEmpty)
        XCTAssertTrue(repairedSnapshot.trash.isEmpty)
    }

    func testV4BranchConflictResolutionJoinsEveryOfflineHeadAndIsIdempotent()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let conflict = try await makeOfflineBranchConflict(fixture: fixture)

        // A fork holds only its entry: the journal reads, showing the
        // version whose files are on disk, and the fork is a typed issue.
        let forked = try await conflict.repository.snapshot()
        XCTAssertEqual(forked.active.map(\.id), [conflict.created.id])
        XCTAssertEqual(forked.active.first?.entry.body, conflict.local.entry.body)
        XCTAssertTrue(forked.issues.contains(
            JournalIssue(
                entryID: conflict.created.id,
                kind: .branchConflict,
                component: .revision
            )
        ))
        do {
            _ = try await conflict.repository.entry(id: conflict.created.id)
            XCTFail("A two-device offline fork was exposed as a normal entry.")
        } catch {
            guard case .branchConflict(let entryID) = error as? JournalRepositoryError else {
                return XCTFail("Expected branch conflict, got \(error)")
            }
            XCTAssertEqual(entryID, conflict.created.id)
        }

        let stale = ResolveBranchConflictCommand(
            operationID: UUID(),
            entryID: conflict.created.id,
            expectedHeadHashes: [
                conflict.headHashes[0],
                String(repeating: "f", count: 64),
            ].sorted(),
            expectedLocators: conflict.locators,
            resolution: .snapshot(
                JournalBranchResolutionContent(
                    locator: conflict.created.locator,
                    title: "Must not resolve stale heads",
                    body: "Must not resolve stale heads",
                    isStarred: false,
                    pinnedMedia: [],
                    hiddenMedia: [],
                    mediaRefs: [],
                    isTrashed: false
                )
            )
        )
        assertRejected(
            await conflict.repository.resolveBranchConflict(stale),
            code: .branchConflict
        )
        let afterStale = try await conflict.repository.branchSnapshot()
        XCTAssertEqual(afterStale.conflicts.count, 1)
        XCTAssertFalse(afterStale.events.contains { $0.operationID == stale.operationID })

        let mergedBody = """
        Local offline edit:
        \(conflict.local.entry.body)

        Remote offline edit:
        \(conflict.remote.entry.body)
        """
        let command = ResolveBranchConflictCommand(
            operationID: UUID(),
            entryID: conflict.created.id,
            expectedHeadHashes: conflict.headHashes,
            expectedLocators: conflict.locators,
            resolution: .snapshot(
                JournalBranchResolutionContent(
                    locator: conflict.created.locator,
                    title: "Merged offline edits",
                    body: mergedBody,
                    isStarred: true,
                    pinnedMedia: [],
                    hiddenMedia: [],
                    mediaRefs: [],
                    isTrashed: false
                )
            )
        )
        let resolved = try lifecycleEntryValue(
            await conflict.repository.resolveBranchConflict(command)
        )
        XCTAssertEqual(resolved.entry.body, mergedBody)
        XCTAssertEqual(resolved.entry.sidecar.title, "Merged offline edits")
        XCTAssertTrue(resolved.entry.sidecar.isStarred)
        XCTAssertEqual(
            resolved.entry.sidecar.revision.sequence,
            max(
                conflict.local.entry.sidecar.revision.sequence,
                conflict.remote.entry.sidecar.revision.sequence
            ) + 1
        )

        let branches = try await conflict.repository.branchSnapshot()
        XCTAssertTrue(branches.conflicts.isEmpty)
        let mergeEvent = try XCTUnwrap(
            branches.events.first { $0.operationID == command.operationID }
        )
        XCTAssertEqual(mergeEvent.parentEventHashes, conflict.headHashes)
        XCTAssertEqual(branches.heads(for: conflict.created.id).count, 1)
        XCTAssertEqual(
            branches.heads(for: conflict.created.id).first?.eventHash,
            mergeEvent.selfHash
        )
        XCTAssertNotNil(branches.projectionReceipt(for: command.operationID))
        try assertMatchedPair(resolved, fixture: fixture)

        let exactRetry = await conflict.repository.resolveBranchConflict(command)
        XCTAssertEqual(
            try lifecycleEntry(alreadyAppliedValue(exactRetry)),
            resolved
        )
        let afterExactRetry = try await conflict.repository.branchSnapshot()
        XCTAssertEqual(
            afterExactRetry.events.filter { $0.operationID == command.operationID }.count,
            1
        )

        var mismatched = command
        mismatched.resolution = .tombstone
        assertRejected(
            await conflict.repository.resolveBranchConflict(mismatched),
            code: .operationIDPayloadMismatch
        )
        let afterMismatch = try await conflict.repository.branchSnapshot()
        XCTAssertEqual(
            afterMismatch.events.filter { $0.operationID == command.operationID }.count,
            1
        )
    }

    func testV4BranchConflictTombstoneRecoversAfterProjectionCrash()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let conflict = try await makeOfflineBranchConflict(fixture: fixture)
        let command = ResolveBranchConflictCommand(
            operationID: UUID(),
            entryID: conflict.created.id,
            expectedHeadHashes: conflict.headHashes,
            expectedLocators: conflict.locators,
            resolution: .tombstone
        )
        let fault = FailBeforeCanonicalReplaceOnce()
        let interrupted = try fixture.faultingRepository(
            faultInjector: fault.inject,
            writerPolicy: fixture.branchWriterPolicy()
        )

        assertPending(
            await interrupted.resolveBranchConflict(command),
            operationID: command.operationID,
            entryIDs: [command.entryID]
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: fixture.markdownURL(conflict.created.locator).path
            ),
            "The injected failure must occur before canonical deletion."
        )
        let durable = try await interrupted.branchSnapshot()
        let tombstone = try XCTUnwrap(
            durable.events.first { $0.operationID == command.operationID }
        )
        XCTAssertEqual(tombstone.parentEventHashes, conflict.headHashes)
        XCTAssertNil(durable.projectionReceipt(for: command.operationID))

        let relaunched = try fixture.faultingRepository(
            faultInjector: nil,
            writerPolicy: fixture.branchWriterPolicy()
        )
        assertCompleted(
            await relaunched.operationStatus(.resolveBranchConflict(command)),
            operationID: command.operationID,
            entryIDs: [command.entryID]
        )
        let recovered = try await relaunched.snapshot()
        XCTAssertFalse(recovered.active.contains { $0.id == command.entryID })
        XCTAssertFalse(recovered.trash.contains { $0.id == command.entryID })
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.markdownURL(conflict.created.locator).path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.sidecarURL(conflict.created.locator).path
            )
        )
        let completed = try await relaunched.branchSnapshot()
        XCTAssertTrue(completed.conflicts.isEmpty)
        XCTAssertNotNil(completed.projectionReceipt(for: command.operationID))
        XCTAssertNil(try completed.reconstructedVersionedEntry(for: command.entryID))
        _ = try alreadyAppliedValue(
            await relaunched.resolveBranchConflict(command)
        )
        let afterExactRetry = try await relaunched.branchSnapshot()
        XCTAssertEqual(
            afterExactRetry.events.filter { $0.operationID == command.operationID }.count,
            1
        )
    }

    func testV4ForkOnOneEntryLeavesEveryOtherEntryWritable() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let conflict = try await makeOfflineBranchConflict(fixture: fixture)
        let other = try await fixture.createEntry(
            repository: conflict.repository,
            date: "2026-08-17",
            body: "Created beside a fork"
        )
        let saved = try appliedValue(
            await conflict.repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: other.id,
                    expectedRevision: other.revision,
                    title: "Still writable",
                    body: "Edited beside a fork"
                )
            )
        )
        XCTAssertEqual(saved.entry.body, "Edited beside a fork")

        assertRejected(
            await conflict.repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: conflict.created.id,
                    expectedRevision: conflict.local.revision,
                    title: "Must wait for the merge",
                    body: "Must wait for the merge"
                )
            ),
            code: .branchConflict
        )
        assertRejected(
            await conflict.repository.batch(
                BatchLifecycleCommand(
                    operationID: UUID(),
                    targets: [conflict.local, saved].map {
                        LifecycleTarget(
                            entryID: $0.id,
                            expectedRevision: $0.revision
                        )
                    },
                    action: .moveToTrash
                )
            ),
            code: .branchConflict
        )

        let snapshot = try await conflict.repository.snapshot()
        XCTAssertEqual(
            Set(snapshot.active.map(\.id)),
            Set([conflict.created.id, other.id])
        )
        XCTAssertEqual(
            snapshot.active.first { $0.id == other.id }?.entry.body,
            "Edited beside a fork"
        )
        XCTAssertEqual(
            snapshot.issues.filter { $0.kind == .branchConflict }
                .compactMap(\.entryID),
            [conflict.created.id]
        )
        let branches = try await conflict.repository.branchSnapshot()
        XCTAssertEqual(branches.conflicts.map(\.entryID), [conflict.created.id])
    }

    func testV4DivergentEntryHoldsOnlyItselfAndKeepsTheJournalReadable()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let repository = fixture.composition.makeRepository(
            writerPolicy: fixture.branchWriterPolicy(),
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        let held = try await fixture.createEntry(
            repository: repository,
            date: "2026-08-20",
            body: "Authenticated body"
        )
        let other = try await fixture.createEntry(
            repository: repository,
            date: "2026-08-21",
            body: "Healthy neighbor"
        )
        let externalBytes = Data("external writer replacement".utf8)
        try FileManager.default.removeItem(at: fixture.markdownURL(held.locator))
        try externalBytes.write(to: fixture.markdownURL(held.locator))

        let snapshot = try await repository.snapshot()
        XCTAssertEqual(
            Set(snapshot.active.map(\.id)),
            Set([held.id, other.id])
        )
        XCTAssertEqual(
            snapshot.active.first { $0.id == held.id }?.entry.body,
            "Authenticated body"
        )
        XCTAssertEqual(
            snapshot.issues.filter { $0.kind == .canonicalDivergence }
                .compactMap(\.entryID),
            [held.id]
        )

        _ = try appliedValue(
            await repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: other.id,
                    expectedRevision: other.revision,
                    title: "Neighbor",
                    body: "Neighbor edited beside divergence"
                )
            )
        )
        _ = try await fixture.createEntry(
            repository: repository,
            date: "2026-08-22",
            body: "New entry beside divergence"
        )
        assertRejected(
            await repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: held.id,
                    expectedRevision: held.revision,
                    title: "Must not overwrite",
                    body: "Must not overwrite"
                )
            ),
            code: .canonicalDivergence
        )
        XCTAssertEqual(
            try Data(contentsOf: fixture.markdownURL(held.locator)),
            externalBytes
        )
    }

    func testV4AnotherWritersInFlightEditIsNotReplayedUntilAbandoned()
        async throws
    {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let local = fixture.composition.makeRepository(
            writerPolicy: fixture.branchWriterPolicy(),
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        let created = try await fixture.createEntry(
            repository: local,
            date: "2026-08-23",
            body: "Before the other device's edit"
        )
        let remote = try fixture.foreignDeviceBranchRepository(named: "mac")
        let remoteEdit = try appliedValue(
            await remote.repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: created.revision,
                    title: "Edited on the Mac",
                    body: "Edited on the Mac"
                )
            )
        )
        let remoteOperation = try XCTUnwrap(remoteEdit.revision.operationID)
        // iCloud delivered the other device's event; its pair and receipt
        // are still on the way.
        let deliveredEvent = try fixture.copyBranchEvent(
            entryID: created.id,
            operationID: remoteOperation,
            from: remote.root
        )
        let canonicalBefore = try Data(
            contentsOf: fixture.markdownURL(created.locator)
        )

        let arriving = try await local.snapshot()
        XCTAssertEqual(
            arriving.active.first { $0.id == created.id }?.entry.body,
            "Edited on the Mac",
            "Readers show the authenticated newest version."
        )
        XCTAssertEqual(
            arriving.issues.filter { $0.kind == .syncPending }
                .compactMap(\.entryID),
            [created.id]
        )
        XCTAssertEqual(
            try Data(contentsOf: fixture.markdownURL(created.locator)),
            canonicalBefore,
            "Another writer's fresh operation must not be replayed here."
        )
        let arrivingBranches = try await local.branchSnapshot()
        XCTAssertNil(arrivingBranches.projectionReceipt(for: remoteOperation))
        assertRejected(
            await local.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: remoteEdit.revision,
                    title: "Must wait",
                    body: "Must wait"
                )
            ),
            code: .temporarilyUnavailable
        )
        _ = try await fixture.createEntry(
            repository: local,
            date: "2026-08-24",
            body: "Writable beside an arriving edit"
        )

        // Abandoned long enough: this device finishes the exact projection.
        try FileManager.default.setAttributes(
            [
                .modificationDate: Date(
                    timeIntervalSince1970: 1_750_000_000
                        - FileJournalRepositoryWriter
                            .foreignOperationAdoptionDelay - 60
                ),
            ],
            ofItemAtPath: deliveredEvent.path
        )
        let adopted = try await local.snapshot()
        XCTAssertFalse(adopted.issues.contains { $0.entryID == created.id })
        XCTAssertEqual(
            try Data(contentsOf: fixture.markdownURL(created.locator)),
            try Data(contentsOf: remote.markdownURL(created.locator))
        )
        let adoptedBranches = try await local.branchSnapshot()
        XCTAssertNotNil(adoptedBranches.projectionReceipt(for: remoteOperation))
        _ = try appliedValue(
            await local.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: created.id,
                    expectedRevision: remoteEdit.revision,
                    title: "After adoption",
                    body: "After adoption"
                )
            )
        )
    }

    func testV4ForeignCrashPartialBatchHoldsOnlyItsMembers() async throws {
        let fixture = try WriterFixture()
        defer { fixture.remove() }
        let local = fixture.composition.makeRepository(
            writerPolicy: fixture.branchWriterPolicy(),
            writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        let first = try await fixture.createEntry(
            repository: local,
            date: "2026-08-25",
            body: "First member"
        )
        let second = try await fixture.createEntry(
            repository: local,
            date: "2026-08-26",
            body: "Second member"
        )
        let bystander = try await fixture.createEntry(
            repository: local,
            date: "2026-08-27",
            body: "Not in the batch"
        )
        let remote = try fixture.foreignDeviceBranchRepository(named: "ipad")
        let batch = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [first, second].map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .moveToTrash
        )
        _ = try appliedValue(await remote.repository.batch(batch))
        _ = try fixture.copyBranchEvent(
            entryID: first.id,
            operationID: batch.operationID,
            from: remote.root
        )

        let partial = try await local.branchSnapshot()
        XCTAssertEqual(partial.incompleteOperationIDs, [batch.operationID])
        let snapshot = try await local.snapshot()
        XCTAssertEqual(
            Set(snapshot.active.map(\.id)),
            Set([first.id, second.id, bystander.id]),
            "A partial batch never replaces its members' prior heads."
        )
        XCTAssertEqual(
            Set(snapshot.issues.filter { $0.kind == .syncPending }
                .compactMap(\.entryID)),
            Set([first.id, second.id])
        )
        assertRejected(
            await local.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: second.id,
                    expectedRevision: second.revision,
                    title: "Must wait for the batch",
                    body: "Must wait for the batch"
                )
            ),
            code: .temporarilyUnavailable
        )
        _ = try appliedValue(
            await local.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: bystander.id,
                    expectedRevision: bystander.revision,
                    title: "Bystander",
                    body: "Bystander stays writable"
                )
            )
        )
    }
}

/// A divergent entry must stay visible as a typed hold without blocking the
/// journal read, while its single-entry read stays closed.
private func assertHeldByDivergence(
    _ repository: FileJournalRepository,
    entryID: EntryID,
    _ message: String,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    let snapshot = try await repository.snapshot()
    XCTAssertTrue(
        snapshot.issues.contains(
            JournalIssue(
                entryID: entryID,
                kind: .canonicalDivergence,
                component: .revision
            )
        ),
        message,
        file: file,
        line: line
    )
    do {
        _ = try await repository.entry(id: entryID)
        XCTFail(message, file: file, line: line)
    } catch {
        XCTAssertEqual(
            error as? JournalRepositoryError,
            .canonicalDivergence,
            file: file,
            line: line
        )
    }
}

private struct ForeignDeviceRepository {
    var repository: FileJournalRepository
    var root: URL

    func markdownURL(_ locator: StorageLocator) -> URL {
        let parts = locator.dateString.split(separator: "-")
        return root.appendingPathComponent(
            "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename).md"
        )
    }
}

private struct OfflineBranchConflictFixture {
    var repository: FileJournalRepository
    var created: VersionedEntry
    var local: VersionedEntry
    var remote: VersionedEntry
    var headHashes: [String]
    var locators: [StorageLocator]
}

private func makeOfflineBranchConflict(
    fixture: WriterFixture
) async throws -> OfflineBranchConflictFixture {
    let policy = fixture.branchWriterPolicy()
    let local = fixture.composition.makeRepository(
        writerPolicy: policy,
        writerContext: testContext(rootDigest: fixture.rootID.opaqueValue),
        writerCapabilityBinding: .isolatedTestingWithoutFence
    )
    let created = try await fixture.createEntry(
        repository: local,
        date: "2026-08-16",
        body: "Shared online baseline"
    )
    let remote = try fixture.clonedBranchRepository(named: "offline-remote")

    let localCommand = SaveEntryCommand(
        operationID: UUID(),
        entryID: created.id,
        expectedRevision: created.revision,
        title: "Local offline title",
        body: "Body authored while the local device was offline"
    )
    let remoteCommand = SaveEntryCommand(
        operationID: UUID(),
        entryID: created.id,
        expectedRevision: created.revision,
        title: "Remote offline title",
        body: "Body authored while the remote device was offline"
    )
    let localEntry = try appliedValue(await local.save(localCommand))
    let remoteEntry = try appliedValue(await remote.save(remoteCommand))
    let remoteBranches = try await remote.branchSnapshot()
    let remoteEvent = try XCTUnwrap(
        remoteBranches.events.first { $0.operationID == remoteCommand.operationID }
    )

    let localLog = try JournalEntryBranchLog(rootURL: fixture.root)
    XCTAssertEqual(try localLog.append(remoteEvent), .appended)
    _ = try localLog.recordProjectionComplete(events: [remoteEvent])

    let conflicted = try await local.branchSnapshot()
    let conflict = try XCTUnwrap(
        conflicted.conflicts.first { $0.entryID == created.id }
    )
    let headHashes = conflict.heads.map(\.eventHash).sorted()
    XCTAssertEqual(headHashes.count, 2)
    XCTAssertEqual(
        Set(conflict.heads.map { $0.event.operationID }),
        Set([localCommand.operationID, remoteCommand.operationID])
    )
    XCTAssertTrue(conflicted.canonicalDivergences.isEmpty)
    return OfflineBranchConflictFixture(
        repository: local,
        created: created,
        local: localEntry,
        remote: remoteEntry,
        headHashes: headHashes,
        locators: [created.locator]
    )
}

private final class WriterFixture {
    let container: URL
    let root: URL
    let supportLocation: JournalRepositorySupportLocation
    let composition: JournalRepositoryComposition
    let rootID: JournalRootID
    let activation: JournalVersionedWriterActivation
    let writerPolicy: JournalRepositoryWriterPolicy

    private let deviceDigest = String(repeating: "d", count: 64)

    init() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalWriter-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("journal", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent("support", isDirectory: true),
            withIntermediateDirectories: false
        )
        let rootID = JournalRootID(identityMaterial: UUID().uuidString)
        let supportLocation = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: container.appendingPathComponent("support", isDirectory: true)
        )
        let composition = try JournalRepositoryComposition(
            journalRootURL: root,
            supportLocation: supportLocation
        )
        let activation = JournalVersionedWriterActivation(
            rootIdentityDigest: rootID.opaqueValue,
            minimumCompatibleBuild: 100,
            requiredDeviceIdentityDigests: [deviceDigest],
            acknowledgements: [
                JournalWriterDeviceAcknowledgement(
                    deviceIdentityDigest: deviceDigest,
                    appBuild: 100,
                    protocolVersion: .revisionedPairV3
                ),
            ],
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        self.container = container
        self.root = root
        self.rootID = rootID
        self.supportLocation = supportLocation
        self.composition = composition
        self.activation = activation
        self.writerPolicy = .activated(activation)
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }

    func repository(
        writerPolicy overridePolicy: JournalRepositoryWriterPolicy? = nil,
        clock: any JournalRepositoryClock = FixedClock(
            value: Date(timeIntervalSince1970: 1_750_000_000)
        )
    ) -> FileJournalRepository {
        composition.makeRepository(
            writerPolicy: overridePolicy ?? writerPolicy,
            writerContext: testContext(
                rootDigest: rootID.opaqueValue,
                clock: clock
            ),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
    }

    func faultingRepository(
        faultInjector: JournalTransactionFaultInjector?,
        writerPolicy overridePolicy: JournalRepositoryWriterPolicy? = nil,
        writerCapabilityBinding: JournalRepositoryWriterCapabilityBinding =
            .isolatedTestingWithoutFence,
        branchLog injectedBranchLog: JournalEntryBranchLog? = nil
    ) throws -> FileJournalRepository {
        let recoveryRoot = try supportLocation.prepare()
        let canonicalFileSystem = try POSIXJournalFileSystem(rootURL: root)
        let recoveryFileSystem = try POSIXJournalFileSystem(rootURL: recoveryRoot)
        let lock = try JournalRepositoryLock(
            rootURL: root,
            recoveryRootURL: recoveryRoot
        )
        let transaction = JournalTransactionEngine(
            rootURL: root,
            recoveryRootURL: recoveryRoot,
            canonicalFileSystem: canonicalFileSystem,
            recoveryFileSystem: recoveryFileSystem,
            faultInjector: faultInjector
        )
        return FileJournalRepository(
            rootURL: root,
            fileSystem: canonicalFileSystem,
            writerPolicy: overridePolicy ?? writerPolicy,
            writerContext: testContext(rootDigest: rootID.opaqueValue),
            writerCapabilityBinding: writerCapabilityBinding,
            transactionCoordinator: transaction,
            exclusiveLock: lock,
            branchLog: try injectedBranchLog ?? JournalEntryBranchLog(rootURL: root),
            branchOutbox: JournalEntryBranchOutboxStore(
                recoveryRootURL: recoveryRoot,
                fileSystem: recoveryFileSystem
            )
        )
    }

    func liveWriterPolicy(
        lineage: JournalWriterCapabilityLineage
    ) -> JournalRepositoryWriterPolicy {
        branchWriterPolicy(lineage: lineage)
    }

    func branchWriterPolicy(
        lineage: JournalWriterCapabilityLineage? = nil
    ) -> JournalRepositoryWriterPolicy {
        var branch = activation
        branch.capabilityLineage = lineage
        branch.acknowledgements = branch.acknowledgements.map {
            JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: $0.deviceIdentityDigest,
                appBuild: $0.appBuild,
                protocolVersion: .branchSnapshotV4
            )
        }
        return .activated(branch)
    }

    func separateDeviceCompositionFromCanonicalBytes() throws
        -> JournalRepositoryComposition
    {
        // A second device has a distinct mounted root identity and app-local
        // support directory. Copy only the canonical bytes iCloud delivered;
        // never copy the first installation's WAL or receipts.
        let otherJournalRoot = container.appendingPathComponent(
            "journal-other-device",
            isDirectory: true
        )
        try FileManager.default.copyItem(at: root, to: otherJournalRoot)
        let otherRootID = JournalRootID(identityMaterial: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "support-other-device",
                isDirectory: true
            ),
            withIntermediateDirectories: false
        )
        let otherSupport = try JournalRepositorySupportLocation(
            rootID: otherRootID,
            repositoriesRootURL: container.appendingPathComponent(
                "support-other-device",
                isDirectory: true
            )
        )
        return try JournalRepositoryComposition(
            journalRootURL: otherJournalRoot,
            supportLocation: otherSupport
        )
    }

    /// A second writer with its own device identity on a copy of this
    /// journal, so its operations are foreign to this fixture's writer.
    func foreignDeviceBranchRepository(
        named name: String
    ) throws -> ForeignDeviceRepository {
        let otherJournalRoot = container.appendingPathComponent(
            "journal-\(name)",
            isDirectory: true
        )
        try FileManager.default.copyItem(at: root, to: otherJournalRoot)
        let otherRootID = JournalRootID(identityMaterial: UUID().uuidString)
        let supportRoot = container.appendingPathComponent(
            "support-\(name)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: supportRoot,
            withIntermediateDirectories: false
        )
        let otherComposition = try JournalRepositoryComposition(
            journalRootURL: otherJournalRoot,
            supportLocation: try JournalRepositorySupportLocation(
                rootID: otherRootID,
                repositoriesRootURL: supportRoot
            )
        )
        let foreignDevice = String(repeating: "e", count: 64)
        var otherActivation = activation
        otherActivation.rootIdentityDigest = otherRootID.opaqueValue
        otherActivation.requiredDeviceIdentityDigests = [foreignDevice]
        otherActivation.acknowledgements = [
            JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: foreignDevice,
                appBuild: 100,
                protocolVersion: .branchSnapshotV4
            ),
        ]
        otherActivation.capabilityLineage = nil
        let repository = otherComposition.makeRepository(
            writerPolicy: .activated(otherActivation),
            writerContext: JournalRepositoryWriterContext(
                writerID: "opaque-foreign-writer",
                currentBuild: 100,
                deviceIdentityDigest: foreignDevice,
                rootIdentityDigest: otherRootID.opaqueValue,
                clock: FixedClock(value: Date(timeIntervalSince1970: 1_750_000_000))
            ),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        return ForeignDeviceRepository(
            repository: repository,
            root: otherJournalRoot
        )
    }

    /// Delivers only one branch event file, the way iCloud may deliver an
    /// event before its pair and receipt.
    @discardableResult
    func copyBranchEvent(
        entryID: EntryID,
        operationID: UUID,
        from otherRoot: URL
    ) throws -> URL {
        let relative = ".localjournal/entry-branches/v1/events/\(entryID.description)/\(operationID.uuidString.lowercased()).json"
        let destination = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(
            at: otherRoot.appendingPathComponent(relative),
            to: destination
        )
        return destination
    }

    func clonedBranchRepository(named name: String) throws
        -> FileJournalRepository
    {
        let otherJournalRoot = container.appendingPathComponent(
            "journal-\(name)",
            isDirectory: true
        )
        try FileManager.default.copyItem(at: root, to: otherJournalRoot)
        let otherRootID = JournalRootID(identityMaterial: UUID().uuidString)
        let supportRoot = container.appendingPathComponent(
            "support-\(name)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: supportRoot,
            withIntermediateDirectories: false
        )
        let otherSupport = try JournalRepositorySupportLocation(
            rootID: otherRootID,
            repositoriesRootURL: supportRoot
        )
        let otherComposition = try JournalRepositoryComposition(
            journalRootURL: otherJournalRoot,
            supportLocation: otherSupport
        )
        var otherActivation = activation
        otherActivation.rootIdentityDigest = otherRootID.opaqueValue
        otherActivation.acknowledgements = otherActivation.acknowledgements.map {
            JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: $0.deviceIdentityDigest,
                appBuild: $0.appBuild,
                protocolVersion: .branchSnapshotV4
            )
        }
        otherActivation.capabilityLineage = nil
        return otherComposition.makeRepository(
            writerPolicy: .activated(otherActivation),
            writerContext: testContext(rootDigest: otherRootID.opaqueValue),
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
    }

    func createEntry(
        repository: FileJournalRepository,
        date: String,
        body: String
    ) async throws -> VersionedEntry {
        let entryID = EntryID(rawValue: UUID())
        return try appliedValue(
            await repository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: try StorageLocator.current(entryID: entryID, dateString: date),
                    title: date,
                    body: body
                )
            )
        )
    }

    func markdownURL(_ locator: StorageLocator) -> URL {
        monthURL(locator)
            .appendingPathComponent(locator.storageBasename)
            .appendingPathExtension("md")
    }

    func sidecarURL(_ locator: StorageLocator) -> URL {
        monthURL(locator)
            .appendingPathComponent(locator.storageBasename)
            .appendingPathExtension("json")
    }

    func writeLegacyPair(locator: StorageLocator, title: String, body: String) throws {
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: title,
            lastEditedDevice: "legacy-test",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try writeRawPair(
            locator: locator,
            markdown: Data(body.utf8),
            sidecar: encoder.encode(sidecar)
        )
    }

    func writeRawPair(locator: StorageLocator, markdown: Data, sidecar: Data) throws {
        try FileManager.default.createDirectory(
            at: monthURL(locator),
            withIntermediateDirectories: true
        )
        try markdown.write(to: markdownURL(locator))
        try sidecar.write(to: sidecarURL(locator))
    }

    private func monthURL(_ locator: StorageLocator) -> URL {
        let parts = locator.dateString.split(separator: "-")
        return root.appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(String(parts[0]), isDirectory: true)
            .appendingPathComponent(String(parts[1]), isDirectory: true)
    }
}

private struct FixedClock: JournalRepositoryClock, Sendable {
    var value: Date
    func now() -> Date { value }
}

private final class CountingClock: JournalRepositoryClock, @unchecked Sendable {
    private let lock = NSLock()
    private let start: Date
    private var count = 0

    init(start: Date) {
        self.start = start
    }

    var callCount: Int { lock.withLock { count } }

    func now() -> Date {
        lock.withLock {
            defer { count += 1 }
            return start.addingTimeInterval(TimeInterval(count))
        }
    }
}

private final class RecordingTransactionCoordinator: JournalRepositoryTransactionCoordinating, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var mutationPaths: [String] = []
    var callCount: Int { lock.withLock { calls } }
    var lastMutationPaths: [String] { lock.withLock { mutationPaths } }

    func prepareForRead() throws {}

    func prepareForMutation(operationID: UUID) throws {}

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        lock.withLock {
            calls += 1
            mutationPaths = mutations.map(\.relativePath)
        }
        return .applied
    }

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        lock.withLock { calls += 1 }
        return .unknown
    }
}

private final class PendingExecutionTransactionCoordinator:
    JournalRepositoryTransactionCoordinating,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var executed: Set<UUID> = []

    var executedOperationIDs: Set<UUID> { lock.withLock { executed } }

    func prepareForRead() throws {}
    func prepareForMutation(operationID: UUID) throws {}

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        _ = lock.withLock { executed.insert(operationID) }
        throw JournalTransactionError.operationOutcomePending
    }

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        .unknown
    }
}

private final class AppliedExecutionTransactionCoordinator:
    JournalRepositoryTransactionCoordinating,
    @unchecked Sendable
{
    func prepareForRead() throws {}
    func prepareForMutation(operationID: UUID) throws {}

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        .applied
    }

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        .unknown
    }
}

private final class PostBodyIndeterminateExclusiveLock:
    JournalRepositoryExclusiveLock,
    @unchecked Sendable
{
    func withLock<T>(_ operation: () throws -> T) throws -> T {
        do {
            _ = try operation()
        } catch {
            // An unlock failure makes the accessor outcome indeterminate even
            // when the accessor itself was already pending.
        }
        throw JournalRepositoryLockOutcomeIndeterminate()
    }
}

private final class PendingThenTransientReconciliationCoordinator:
    JournalRepositoryTransactionCoordinating,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var reconciliationCount = 0

    func prepareForRead() throws {}
    func prepareForMutation(operationID: UUID) throws {}

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        throw JournalTransactionError.operationOutcomePending
    }

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        let attempt = lock.withLock { () -> Int in
            defer { reconciliationCount += 1 }
            return reconciliationCount
        }
        if attempt == 0 {
            return .unknown
        }
        if attempt == 1 {
            throw JournalTransactionError.recoveryBlocked(
                operationID: operationID,
                reason: "injected transient status failure"
            )
        }
        return .recoveredAndApplied
    }
}

private final class ToggleSnapshotFailureFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let lock = NSLock()
    private var readsFail = false

    init(rootURL: URL) throws {
        base = try POSIXJournalFileSystem(rootURL: rootURL)
    }

    func failSnapshotReads() {
        lock.withLock { readsFail = true }
    }

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        try base.itemType(at: url)
    }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] {
        if lock.withLock({ readsFail }) {
            throw JournalFileSystemError.posix(
                operation: "injected materialization read",
                path: "redacted",
                code: EIO
            )
        }
        return try base.contentsOfDirectory(at: url)
    }
    func readRegularFile(at url: URL) throws -> Data { try base.readRegularFile(at: url) }
    func writeNewRegularFile(_ data: Data, to url: URL) throws {
        try base.writeNewRegularFile(data, to: url)
    }
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        try base.moveReplacingRegularFile(at: sourceURL, to: destinationURL)
    }
    func removeRegularFile(at url: URL) throws { try base.removeRegularFile(at: url) }
    func removeEmptyDirectory(at url: URL) throws { try base.removeEmptyDirectory(at: url) }
    func synchronizeRegularFile(at url: URL) throws {
        try base.synchronizeRegularFile(at: url)
    }
    func synchronizeDirectory(at url: URL) throws { try base.synchronizeDirectory(at: url) }
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }
}

private final class AlreadyAppliedThenFailMaterializationCoordinator:
    JournalRepositoryTransactionCoordinating,
    @unchecked Sendable
{
    private let fileSystem: ToggleSnapshotFailureFileSystem

    init(fileSystem: ToggleSnapshotFailureFileSystem) {
        self.fileSystem = fileSystem
    }

    func prepareForRead() throws {}
    func prepareForMutation(operationID: UUID) throws {}

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        fileSystem.failSnapshotReads()
        return .alreadyApplied
    }

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        .unknown
    }
}

private final class RecordingExclusiveLock: JournalRepositoryExclusiveLock, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let countLock = NSLock()
    private var calls = 0
    var callCount: Int { countLock.withLock { calls } }

    func withLock<T>(_ operation: () throws -> T) throws -> T {
        countLock.withLock { calls += 1 }
        return try lock.withLock(operation)
    }
}

private final class MutableWriterCapabilityFence:
    JournalWriterCapabilityFencing,
    @unchecked Sendable
{
    let canonicalReadIntents: [JournalCanonicalAccessIntent]
    private let lock = NSLock()
    private var rejection: JournalWriterCapabilityFenceError?
    private var validations = 0

    init(rootURL: URL) {
        canonicalReadIntents = [
            JournalCanonicalAccessIntent(url: rootURL, access: .read),
        ]
    }

    var validationCount: Int { lock.withLock { validations } }

    func reject(with error: JournalWriterCapabilityFenceError) {
        lock.withLock { rejection = error }
    }

    func validate(_ expectation: JournalWriterCapabilityFenceExpectation) throws {
        _ = expectation
        let error = lock.withLock { () -> JournalWriterCapabilityFenceError? in
            validations += 1
            return rejection
        }
        if let error { throw error }
    }
}

private enum InjectedWriterFault: Error {
    case beforeDecision
}

private final class FailBeforeDecisionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didFail = false

    func inject(_ point: JournalTransactionFaultPoint) throws {
        guard case .beforeCommitDecision = point else { return }
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail else { return false }
            didFail = true
            return true
        }
        if shouldFail { throw InjectedWriterFault.beforeDecision }
    }
}

private final class FailBeforeCanonicalReplaceOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didFail = false

    func inject(_ point: JournalTransactionFaultPoint) throws {
        guard case .beforeCanonicalReplace = point else { return }
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail else { return false }
            didFail = true
            return true
        }
        if shouldFail { throw InjectedWriterFault.beforeDecision }
    }
}

private final class FailAfterBranchParentSyncOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didFail = false

    func inject(_ point: JournalEntryBranchLogFaultPoint) throws {
        guard point == .afterParentDirectorySync else { return }
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail else { return false }
            didFail = true
            return true
        }
        if shouldFail { throw InjectedWriterFault.beforeDecision }
    }
}

private final class FailBeforeCanonicalReplacement: @unchecked Sendable {
    private let lock = NSLock()
    private let targetReplacement: Int
    private var replacementCount = 0

    init(targetReplacement: Int) {
        self.targetReplacement = targetReplacement
    }

    func inject(_ point: JournalTransactionFaultPoint) throws {
        guard case .beforeCanonicalReplace = point else { return }
        let shouldFail = lock.withLock { () -> Bool in
            replacementCount += 1
            return replacementCount == targetReplacement
        }
        if shouldFail { throw InjectedWriterFault.beforeDecision }
    }
}

private final class BlockingCanonicalReplaceGate: @unchecked Sendable {
    private let condition = NSCondition()
    private let targetReplacement: Int
    private var replacementCount = 0
    private var isBlocked = false
    private var isReleased = false

    init(targetReplacement: Int) {
        self.targetReplacement = targetReplacement
    }

    func inject(_ point: JournalTransactionFaultPoint) throws {
        guard case .beforeCanonicalReplace = point else { return }
        condition.lock()
        replacementCount += 1
        guard replacementCount == targetReplacement else {
            condition.unlock()
            return
        }
        isBlocked = true
        condition.broadcast()
        while !isReleased {
            condition.wait()
        }
        condition.unlock()
    }

    func waitUntilBlocked(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !isBlocked {
            guard condition.wait(until: deadline) else { return false }
        }
        return true
    }

    func release() {
        condition.lock()
        isReleased = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.withLock { storage } }
    func setTrue() { lock.withLock { storage = true } }
}

private enum WriterTestError: Error {
    case unexpectedResult
}

/// Frozen shape representing the complete sidecar understood before v3
/// identity/revision keys existed. Unknown future keys would be ignored by
/// decode and then dropped on encode, so legacy-compatible output must contain
/// no information that depends on them.
private struct FrozenV2Sidecar: Codable {
    var schemaVersion: Int
    var entryID: String
    var date: String
    var title: String
    var isStarred: Bool
    var pinnedMedia: [MediaRef]
    var hiddenMedia: [MediaRef]
    var mediaRefs: [MediaRef]
    var isTrashed: Bool
    var lastEditedDevice: String
    var updatedAt: Date
}

private struct FrozenV2EntriesIndex: Codable {
    var dates: [String]
}

private struct DecodedLegacyIndexes {
    var entries: Set<String>
    var trash: Set<String>
}

private struct FrozenIndexVisibility {
    var active: Set<String>
    var trash: Set<String>
}

private func testContext(
    rootDigest: String,
    clock: any JournalRepositoryClock = FixedClock(
        value: Date(timeIntervalSince1970: 1_750_000_000)
    )
) -> JournalRepositoryWriterContext {
    JournalRepositoryWriterContext(
        writerID: "opaque-writer-test",
        currentBuild: 100,
        deviceIdentityDigest: String(repeating: "d", count: 64),
        rootIdentityDigest: rootDigest,
        clock: clock
    )
}

private func digest(_ seed: String) -> String {
    JournalMarkdownCodec.bodyDigest(for: seed)
}

private func appliedValue<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> Value {
    guard case .applied(_, let value) = result else {
        XCTFail("Expected applied, got \(String(describing: result))", file: file, line: line)
        throw WriterTestError.unexpectedResult
    }
    return value
}

private func alreadyAppliedValue<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> Value {
    guard case .alreadyApplied(_, let value) = result else {
        XCTFail("Expected alreadyApplied, got \(String(describing: result))", file: file, line: line)
        throw WriterTestError.unexpectedResult
    }
    return value
}

private func lifecycleEntryValue(
    _ result: RepositoryResult<LifecycleValue>,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> VersionedEntry {
    try lifecycleEntry(try appliedValue(result, file: file, line: line))
}

private func branchProjectionData(
    snapshot: JournalEntryBranchSnapshot,
    operationID: UUID,
    locator: StorageLocator,
    pathExtension: String
) throws -> Data {
    let parts = locator.dateString.split(separator: "-")
    let path = "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename).\(pathExtension)"
    let event = try XCTUnwrap(
        snapshot.events.first { $0.operationID == operationID }
    )
    let mutation = try XCTUnwrap(
        event.projection?.mutations.first { $0.relativePath == path }
    )
    return try XCTUnwrap(mutation.newData)
}

private func isApplied<Value: Sendable>(_ result: RepositoryResult<Value>) -> Bool {
    if case .applied = result { return true }
    return false
}

private func isConflict<Value: Sendable>(_ result: RepositoryResult<Value>) -> Bool {
    if case .conflict = result { return true }
    return false
}

private func assertRejected<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    code: RepositoryRejection.Code,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .rejected(_, let rejection) = result else {
        return XCTFail("Expected rejected, got \(String(describing: result))", file: file, line: line)
    }
    XCTAssertEqual(rejection.code, code, file: file, line: line)
}

private func assertPending<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    operationID: UUID,
    entryIDs: [EntryID],
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .pending(let pending) = result else {
        return XCTFail(
            "Expected pending, got \(String(describing: result))",
            file: file,
            line: line
        )
    }
    XCTAssertEqual(pending.operationID, operationID, file: file, line: line)
    XCTAssertEqual(pending.entryIDs, entryIDs, file: file, line: line)
}

private func assertUnknown<Value: Sendable>(
    _ status: RepositoryOperationStatus<Value>,
    operationID: UUID,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .unknown(let observedID) = status else {
        return XCTFail("Expected unknown, got \(String(describing: status))", file: file, line: line)
    }
    XCTAssertEqual(observedID, operationID, file: file, line: line)
}

private func assertCompleted<Value: Equatable & Sendable>(
    _ status: RepositoryOperationStatus<Value>,
    operationID: UUID,
    entryIDs: Value,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .completed(let observedID, let value) = status else {
        return XCTFail("Expected completed, got \(String(describing: status))", file: file, line: line)
    }
    XCTAssertEqual(observedID, operationID, file: file, line: line)
    XCTAssertEqual(value, entryIDs, file: file, line: line)
}

private func lifecycleEntry(_ value: LifecycleValue) throws -> VersionedEntry {
    guard case .entry(let entry) = value else {
        throw WriterTestError.unexpectedResult
    }
    return entry
}

private func deletedID(_ value: LifecycleValue) throws -> EntryID {
    guard case .deleted(let entryID) = value else {
        throw WriterTestError.unexpectedResult
    }
    return entryID
}

private func decodedLegacyIndexes(
    fixture: WriterFixture
) throws -> DecodedLegacyIndexes {
    let decoder = JSONDecoder()
    func values(named filename: String) throws -> Set<String> {
        let url = fixture.root.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(
            try decoder.decode(
                FrozenV2EntriesIndex.self,
                from: Data(contentsOf: url)
            ).dates
        )
    }
    return DecodedLegacyIndexes(
        entries: try values(named: "entries-index.json"),
        trash: try values(named: "trashed-entries-index.json")
    )
}

/// Models the old iCloud path that trusts resident indexes and defers a full
/// entries-directory scan. It intentionally knows only the v2 sidecar shape.
private func frozenIndexOnlyVisibility(
    fixture: WriterFixture
) throws -> FrozenIndexVisibility {
    let indexes = try decodedLegacyIndexes(fixture: fixture)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    func frozenSidecar(_ basename: String) throws -> FrozenV2Sidecar {
        let locator = try StorageLocator(legacyStorageBasename: basename)
        let markdown = try Data(contentsOf: fixture.markdownURL(locator))
        guard String(data: markdown, encoding: .utf8) != nil else {
            throw WriterTestError.unexpectedResult
        }
        return try decoder.decode(
            FrozenV2Sidecar.self,
            from: Data(contentsOf: fixture.sidecarURL(locator))
        )
    }

    var active: Set<String> = []
    for basename in indexes.entries {
        if try frozenSidecar(basename).isTrashed == false {
            active.insert(basename)
        }
    }
    var trash: Set<String> = []
    for basename in indexes.trash {
        if try frozenSidecar(basename).isTrashed {
            trash.insert(basename)
        }
    }
    return FrozenIndexVisibility(active: active, trash: trash)
}

private func assertLegacyCompatiblePair(
    _ entry: VersionedEntry,
    fixture: WriterFixture,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    let markdown = try Data(contentsOf: fixture.markdownURL(entry.locator))
    let sidecarData = try Data(contentsOf: fixture.sidecarURL(entry.locator))
    XCTAssertEqual(markdown, Data(entry.entry.body.utf8), file: file, line: line)
    XCTAssertFalse(
        markdown.starts(with: Data(JournalMarkdownCodec.markerPrefix.utf8)),
        file: file,
        line: line
    )
    let object = try XCTUnwrap(
        JSONSerialization.jsonObject(with: sidecarData) as? [String: Any],
        file: file,
        line: line
    )
    XCTAssertEqual(object["schemaVersion"] as? Int, 2, file: file, line: line)
    XCTAssertNil(object["logicalEntryID"], file: file, line: line)
    XCTAssertNil(object["revision"], file: file, line: line)
    XCTAssertNil(object["markdownBodyDigest"], file: file, line: line)

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let sidecar = try decoder.decode(JournalSidecar.self, from: sidecarData)
    var canonicalInMemorySidecar = entry.entry.sidecar
    canonicalInMemorySidecar.createdAt = nil
    XCTAssertEqual(sidecar, canonicalInMemorySidecar, file: file, line: line)
    XCTAssertTrue(sidecar.revision.isLegacy, file: file, line: line)
    XCTAssertTrue(entry.revision.isLegacy, file: file, line: line)
    XCTAssertEqual(
        try sidecar.resolvedLogicalEntryID(for: entry.locator),
        entry.id,
        file: file,
        line: line
    )
}

private func assertMatchedPair(
    _ entry: VersionedEntry,
    fixture: WriterFixture,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    let markdown = try Data(contentsOf: fixture.markdownURL(entry.locator))
    let sidecarData = try Data(contentsOf: fixture.sidecarURL(entry.locator))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let sidecar = try decoder.decode(JournalSidecar.self, from: sidecarData)
    let decoded = try JournalMarkdownCodec.decode(
        markdown,
        expectedEntryID: entry.id,
        expectedRevision: sidecar.revision,
        expectedBodyDigest: sidecar.markdownBodyDigest
    )
    XCTAssertEqual(decoded.body, entry.entry.body, file: file, line: line)
    var canonicalInMemorySidecar = entry.entry.sidecar
    canonicalInMemorySidecar.createdAt = nil
    XCTAssertEqual(sidecar, canonicalInMemorySidecar, file: file, line: line)
    XCTAssertEqual(sidecar.revision.sequence, entry.revision.sequence, file: file, line: line)
    XCTAssertEqual(sidecar.revision.operationID, entry.revision.operationID, file: file, line: line)
}
