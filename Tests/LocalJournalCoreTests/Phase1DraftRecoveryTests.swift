import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1DraftRecoveryTests: XCTestCase {
    func testRoundTripRelaunchMonotonicGenerationDeterministicOrderAndBoundedRemove() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editorA = UUID(uuidString: "00000000-0000-0000-0000-00000000000a")!
        let editorB = UUID(uuidString: "00000000-0000-0000-0000-00000000000b")!
        let editorC = UUID(uuidString: "00000000-0000-0000-0000-00000000000c")!
        let sameUpdatedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let newestUpdatedAt = sameUpdatedAt.addingTimeInterval(1)

        let firstA = fixture.record(
            editor: editorA,
            generation: 1,
            body: "first A",
            updatedAt: sameUpdatedAt
        )
        XCTAssertEqual(try fixture.store.save(firstA), .saved)
        XCTAssertEqual(try fixture.store.save(firstA), .unchanged)
        XCTAssertEqual(try fixture.store.nextGeneration(for: editorA), 2)

        // A new store instance models relaunch. It must derive generation from
        // durable state rather than restarting from one.
        let relaunched = fixture.makeStore()
        XCTAssertEqual(try relaunched.load(editorInstanceID: editorA), firstA)
        XCTAssertEqual(try relaunched.nextGeneration(for: editorA), 2)

        let secondA = fixture.record(
            editor: editorA,
            generation: 2,
            body: "second A",
            updatedAt: sameUpdatedAt
        )
        let firstB = fixture.record(
            editor: editorB,
            generation: 1,
            body: "first B",
            updatedAt: sameUpdatedAt
        )
        let firstC = fixture.record(
            editor: editorC,
            generation: 1,
            body: "first C",
            updatedAt: newestUpdatedAt
        )
        XCTAssertEqual(try relaunched.save(secondA), .saved)
        XCTAssertEqual(try relaunched.save(firstB), .saved)
        XCTAssertEqual(try relaunched.save(firstC), .saved)

        XCTAssertEqual(
            try relaunched.loadAll().map(\.editorInstanceID),
            [editorC, editorA, editorB]
        )
        XCTAssertEqual(try relaunched.load(editorInstanceID: editorA), secondA)
        XCTAssertEqual(fixture.canonicalFiles(for: editorA).count, 1)
        XCTAssertTrue(fixture.canonicalFiles(for: editorA)[0].lastPathComponent.contains("00000000000000000002"))

        XCTAssertFalse(try relaunched.remove(editorInstanceID: editorA, throughGeneration: 1))
        XCTAssertEqual(try relaunched.load(editorInstanceID: editorA), secondA)
        XCTAssertTrue(try relaunched.remove(editorInstanceID: editorA, throughGeneration: 2))
        XCTAssertFalse(try relaunched.remove(editorInstanceID: editorA, throughGeneration: 2))
        XCTAssertNil(try relaunched.load(editorInstanceID: editorA))
    }

    func testStaleWriterNeverOverwritesLatestAndEqualGenerationMustBeIdentical() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()
        let latest = fixture.record(editor: editor, generation: 9, body: "latest")
        XCTAssertEqual(try fixture.store.save(latest), .saved)

        let stale = fixture.record(editor: editor, generation: 8, body: "stale overwrite")
        XCTAssertEqual(
            try fixture.store.save(stale),
            .ignoredStale(latestGeneration: 9)
        )
        XCTAssertEqual(try fixture.store.load(editorInstanceID: editor), latest)

        var conflicting = latest
        conflicting.body = "same generation, different payload"
        XCTAssertThrowsError(try fixture.store.save(conflicting)) { error in
            XCTAssertEqual(error as? JournalDraftRecoveryError, .generationConflict)
        }
        XCTAssertEqual(try fixture.store.load(editorInstanceID: editor), latest)
    }

    func testRemoveFloorRejectsLateSaveAcrossStoreInstancesEvenWithoutCandidate() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let savedEditor = UUID()
        let saved = fixture.record(editor: savedEditor, generation: 7, body: "durable")
        let firstStore = fixture.makeStore()
        let removingStore = fixture.makeStore()
        let lateStore = fixture.makeStore()

        XCTAssertEqual(try firstStore.save(saved), .saved)
        XCTAssertTrue(
            try removingStore.remove(
                editorInstanceID: savedEditor,
                throughGeneration: 7
            )
        )
        var late = saved
        late.body = "late stale draft"
        XCTAssertEqual(
            try lateStore.save(late),
            .discarded(latestGeneration: 7)
        )
        XCTAssertNil(try lateStore.load(editorInstanceID: savedEditor))

        let missingEditor = UUID()
        XCTAssertFalse(
            try firstStore.remove(
                editorInstanceID: missingEditor,
                throughGeneration: 11
            )
        )
        XCTAssertEqual(
            try removingStore.save(
                fixture.record(
                    editor: missingEditor,
                    generation: 11,
                    body: "must remain removed"
                )
            ),
            .discarded(latestGeneration: 11)
        )
        XCTAssertNil(try lateStore.load(editorInstanceID: missingEditor))
    }

    func testNextGenerationUsesProcessWideRemovedFloorAcrossStoreInstances() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()

        XCTAssertFalse(
            try fixture.store.remove(
                editorInstanceID: editor,
                throughGeneration: 42
            )
        )
        XCTAssertEqual(try fixture.makeStore().nextGeneration(for: editor), 43)
        XCTAssertEqual(
            try fixture.makeStore().save(
                fixture.record(editor: editor, generation: 42, body: "late")
            ),
            .discarded(latestGeneration: 42)
        )
        XCTAssertEqual(
            try fixture.makeStore().save(
                fixture.record(editor: editor, generation: 43, body: "next")
            ),
            .saved
        )
    }

    func testDurableRemovalFloorRejectsStaleSaveWithIndependentProcessState() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()
        let seed = fixture.makeStore(
            processGenerationHighWater: .init()
        )
        // Construct the stale writer before removal and give it independent
        // process memory. Its only knowledge of the discard will be on disk.
        let stale = fixture.makeStore(
            processGenerationHighWater: .init()
        )
        let remover = fixture.makeStore(
            processGenerationHighWater: .init()
        )
        let verifier = fixture.makeStore(
            processGenerationHighWater: .init()
        )
        let generationSeven = fixture.record(
            editor: editor,
            generation: 7,
            body: "seed"
        )
        XCTAssertEqual(try seed.save(generationSeven), .saved)
        XCTAssertTrue(
            try remover.remove(editorInstanceID: editor, throughGeneration: 7)
        )
        var delayed = generationSeven
        delayed.body = "must not resurrect"
        XCTAssertEqual(
            try stale.save(delayed),
            .discarded(latestGeneration: 7)
        )
        XCTAssertNil(try verifier.load(editorInstanceID: editor))
        XCTAssertEqual(try verifier.nextGeneration(for: editor), 8)
    }

    func testJournalMutationReadinessRechecksDurableFloorAndNewerGeneration() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()
        let staleWindow = fixture.makeStore(
            processGenerationHighWater: .init()
        )
        let newerWindow = fixture.makeStore(
            processGenerationHighWater: .init()
        )
        let discardingWindow = fixture.makeStore(
            processGenerationHighWater: .init()
        )
        let generationOne = fixture.record(
            editor: editor,
            generation: 1,
            body: "generation one"
        )

        XCTAssertEqual(
            try staleWindow.mutationReadinessSnapshotForTesting(generationOne),
            .ready
        )
        XCTAssertEqual(
            try staleWindow.mutationReadinessSnapshotForTesting(generationOne),
            .ready
        )

        let generationTwo = fixture.record(
            editor: editor,
            generation: 2,
            body: "generation two"
        )
        XCTAssertEqual(try newerWindow.save(generationTwo), .saved)
        XCTAssertEqual(
            try staleWindow.mutationReadinessSnapshotForTesting(generationOne),
            .superseded(latestGeneration: 2)
        )

        XCTAssertTrue(
            try discardingWindow.remove(
                editorInstanceID: editor,
                throughGeneration: 2
            )
        )
        XCTAssertEqual(
            try staleWindow.mutationReadinessSnapshotForTesting(generationTwo),
            .discarded(latestGeneration: 2)
        )
        XCTAssertNil(try staleWindow.load(editorInstanceID: editor))
    }

    func testJournalMutationLeaseBlocksSameRootRemoveUntilRelease() async throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()
        let record = fixture.record(
            editor: editor,
            generation: 1,
            body: "lease-protected"
        )
        let holderEntered = DraftRecoveryAsyncLatch()
        let releaseHolder = DraftRecoveryAsyncLatch()
        let holder = Task.detached {
            try await fixture.store.withConfirmedJournalMutation(record) {
                holderEntered.signal()
                await releaseHolder.wait()
                return true
            }
        }
        await holderEntered.wait()

        let started = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        let result = DraftRecoveryLeaseOperationResult()
        let removingStore = fixture.makeStore()
        DispatchQueue.global(qos: .userInitiated).async {
            started.signal()
            do {
                result.record(
                    removed: try removingStore.remove(
                        editorInstanceID: editor,
                        throughGeneration: 1
                    )
                )
            } catch {
                result.record(error: error)
            }
            completed.signal()
        }

        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(
            completed.wait(timeout: .now() + 0.25),
            .timedOut,
            "A same-root discard must not linearize while the journal mutation lease is held."
        )
        releaseHolder.signal()
        let holderOutcome = try await holder.value
        XCTAssertEqual(
            holderOutcome,
            .performed(value: true, release: .clean)
        )
        XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(result.removed)
        XCTAssertNil(result.error)
        XCTAssertNil(try fixture.store.load(editorInstanceID: editor))
    }

    func testJournalMutationLeaseDoesNotBlockDifferentRootRecoveryStore() async throws {
        let first = try DraftRecoveryFixture()
        let second = try DraftRecoveryFixture()
        defer {
            first.cleanup()
            second.cleanup()
        }
        let firstRecord = first.record(
            editor: UUID(),
            generation: 1,
            body: "first root"
        )
        let holderEntered = DraftRecoveryAsyncLatch()
        let releaseHolder = DraftRecoveryAsyncLatch()
        let holder = Task.detached {
            try await first.store.withConfirmedJournalMutation(firstRecord) {
                holderEntered.signal()
                await releaseHolder.wait()
                return true
            }
        }
        await holderEntered.wait()

        let secondRecord = second.record(
            editor: UUID(),
            generation: 1,
            body: "second root"
        )
        let completed = DispatchSemaphore(value: 0)
        let result = DraftRecoveryLeaseOperationResult()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                result.record(disposition: try second.store.save(secondRecord))
            } catch {
                result.record(error: error)
            }
            completed.signal()
        }

        XCTAssertEqual(
            completed.wait(timeout: .now() + 5),
            .success,
            "A slow journal mutation for one root must not block another root's recovery checkpoint."
        )
        XCTAssertEqual(result.disposition, .saved)
        XCTAssertNil(result.error)
        releaseHolder.signal()
        let holderOutcome = try await holder.value
        XCTAssertEqual(
            holderOutcome,
            .performed(value: true, release: .clean)
        )
    }

    func testCancelledMutationScopeBeforeAdmissionDoesNotInvokeCallbackOrLeakLease() async throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()
        let record = fixture.record(
            editor: editor,
            generation: 1,
            body: "lease cancellation"
        )
        let holderEntered = DraftRecoveryAsyncLatch()
        let releaseHolder = DraftRecoveryAsyncLatch()
        let cancelledCallbackInvoked = DraftRecoveryLockedFlag()

        let holder = Task.detached {
            try await fixture.store.withConfirmedJournalMutation(record) {
                holderEntered.signal()
                await releaseHolder.wait()
                return true
            }
        }
        await holderEntered.wait()

        let cancelled = Task.detached {
            try await fixture.makeStore().withConfirmedJournalMutation(record) {
                cancelledCallbackInvoked.setTrue()
                return true
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        releaseHolder.signal()

        let holderOutcome = try await holder.value
        XCTAssertEqual(
            holderOutcome,
            .performed(value: true, release: .clean)
        )
        do {
            _ = try await cancelled.value
            XCTFail("A task cancelled before admission unexpectedly entered its callback.")
        } catch is CancellationError {
            // Expected: acquisition may finish, but the callback must stay closed.
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
        XCTAssertFalse(cancelledCallbackInvoked.value)

        let next = fixture.record(
            editor: editor,
            generation: 2,
            body: "lease remained available"
        )
        XCTAssertEqual(
            try fixture.makeStore().save(next),
            .saved,
            "Cancellation leaked the process permit or kernel flock."
        )
    }

    func testPostValidationFailurePoisonsRootAcrossStoresAndStoreDestruction() async throws {
        let container = try DraftRecoveryFixture.makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let repositories = container.appendingPathComponent("repositories", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repositories,
            withIntermediateDirectories: false
        )
        let rootID = JournalRootID(identityMaterial: "post-validation-poison-\(UUID())")
        let location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )
        var first: JournalDraftRecoveryStore? = JournalDraftRecoveryStore(
            supportLocation: location
        )
        var peer: JournalDraftRecoveryStore? = JournalDraftRecoveryStore(
            supportLocation: location
        )
        weak var releasedFirst: JournalDraftRecoveryStore?
        weak var releasedPeer: JournalDraftRecoveryStore?
        releasedFirst = first
        releasedPeer = peer
        let editor = UUID()
        let record = JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: editor,
            generation: 1,
            entryID: nil,
            date: Date(timeIntervalSince1970: 1_750_000_000),
            title: "poison",
            body: "post-validation replacement",
            baseRevision: nil,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_001)
        )
        let recoveryDirectory = location.recoveryRootURL.appendingPathComponent(
            "draft-recovery-v1",
            isDirectory: true
        )
        let retainedDirectory = location.recoveryRootURL.appendingPathComponent(
            "draft-recovery-retained",
            isDirectory: true
        )
        let replacementSucceeded = DraftRecoveryLockedFlag()

        let outcome = try await first!.withConfirmedJournalMutation(record) {
            do {
                try FileManager.default.moveItem(
                    at: recoveryDirectory,
                    to: retainedDirectory
                )
                try FileManager.default.createDirectory(
                    at: recoveryDirectory,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: NSNumber(value: 0o700)]
                )
                replacementSucceeded.setTrue()
                return true
            } catch {
                return false
            }
        }
        XCTAssertTrue(replacementSucceeded.value)
        XCTAssertEqual(
            outcome,
            .performed(value: true, release: .indeterminate),
            "A replaced lock namespace must make post-callback release indeterminate."
        )
        assertDraftRecoveryStoreIsPoisoned(first)
        assertDraftRecoveryStoreIsPoisoned(peer)

        first = nil
        peer = nil
        XCTAssertNil(releasedFirst)
        XCTAssertNil(releasedPeer)

        let reconstructed = JournalDraftRecoveryStore(supportLocation: location)
        assertDraftRecoveryStoreIsPoisoned(reconstructed)
    }

    func testPreAdmissionDirectorySubstitutionPoisonsRootWithoutInvokingCallback() async throws {
        let container = try DraftRecoveryFixture.makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let repositories = container.appendingPathComponent("repositories", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repositories,
            withIntermediateDirectories: false
        )
        let rootID = JournalRootID(identityMaterial: "pre-admission-poison-\(UUID())")
        let location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )
        let recoveryDirectory = location.recoveryRootURL.appendingPathComponent(
            "draft-recovery-v1",
            isDirectory: true
        )
        let retainedDirectory = location.recoveryRootURL.appendingPathComponent(
            "draft-recovery-retained",
            isDirectory: true
        )
        let hook = JournalDraftRecoveryHooks {
            try! FileManager.default.moveItem(
                at: recoveryDirectory,
                to: retainedDirectory
            )
            try! FileManager.default.createDirectory(
                at: recoveryDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
        let store = JournalDraftRecoveryStore(
            supportLocation: location,
            hooks: hook
        )
        let callbackInvoked = DraftRecoveryLockedFlag()
        let record = JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: UUID(),
            generation: 1,
            entryID: nil,
            date: Date(timeIntervalSince1970: 1_750_000_000),
            title: "poison",
            body: "must not enter callback",
            baseRevision: nil,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_001)
        )

        do {
            _ = try await store.withConfirmedJournalMutation(record) {
                callbackInvoked.setTrue()
                return true
            }
            XCTFail("An orphaned checkpoint namespace unexpectedly admitted a journal mutation.")
        } catch {
            XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
        }
        XCTAssertFalse(callbackInvoked.value)

        let reconstructed = JournalDraftRecoveryStore(supportLocation: location)
        assertDraftRecoveryStoreIsPoisoned(reconstructed)
    }

    func testJournalMutationLeaseBlocksCrossProcessRemoveUntilCallbackReturns() throws {
        #if os(macOS)
        let home = try makeDraftRecoveryHelperHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let helper = try draftRecoveryHelperExecutable()
        let rootID = JournalRootID(identityMaterial: UUID().uuidString)
        let editor = UUID()
        let ready = home.appendingPathComponent("lease.ready")
        let release = home.appendingPathComponent("lease.release")
        let attempted = home.appendingPathComponent("remove.attempted")
        let completed = home.appendingPathComponent("remove.completed")

        try runDraftRecoveryHelper(
            helper,
            operation: "seed",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        let holder = try launchDraftRecoveryHelper(
            helper,
            operation: "scoped-hold",
            rootID: rootID,
            editor: editor,
            generation: 7,
            extraArguments: [ready.path, release.path],
            home: home
        )
        defer { forceTerminateDraftRecoveryProcessIfNeeded(holder) }
        XCTAssertTrue(
            waitForDraftRecoveryFile(ready, timeout: 5),
            "The holder never entered its lease-protected callback."
        )

        let remover = try launchDraftRecoveryHelper(
            helper,
            operation: "remove-attempt",
            rootID: rootID,
            editor: editor,
            generation: 7,
            extraArguments: [attempted.path, completed.path],
            home: home
        )
        defer { forceTerminateDraftRecoveryProcessIfNeeded(remover) }
        XCTAssertTrue(
            waitForDraftRecoveryFile(attempted, timeout: 5),
            "The remove contender never reached the recovery store."
        )
        XCTAssertFalse(
            waitForDraftRecoveryFile(completed, timeout: 0.35),
            "A cross-process discard completed before the protected callback returned."
        )
        XCTAssertTrue(remover.isRunning)

        XCTAssertTrue(
            FileManager.default.createFile(atPath: release.path, contents: Data())
        )
        XCTAssertTrue(waitForDraftRecoveryProcess(holder, timeout: 10))
        XCTAssertEqual(holder.terminationStatus, 0)
        XCTAssertTrue(waitForDraftRecoveryProcess(remover, timeout: 10))
        XCTAssertEqual(remover.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completed.path))
        try runDraftRecoveryHelper(
            helper,
            operation: "verify",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        #else
        throw XCTSkip("Cross-process flock regression requires macOS.")
        #endif
    }

    func testJournalMutationLeaseBlocksCrossProcessNewerSaveUntilCallbackReturns() throws {
        #if os(macOS)
        let home = try makeDraftRecoveryHelperHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let helper = try draftRecoveryHelperExecutable()
        let rootID = JournalRootID(identityMaterial: UUID().uuidString)
        let editor = UUID()
        let ready = home.appendingPathComponent("lease.ready")
        let release = home.appendingPathComponent("lease.release")
        let attempted = home.appendingPathComponent("save.attempted")
        let completed = home.appendingPathComponent("save.completed")

        try runDraftRecoveryHelper(
            helper,
            operation: "seed",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        let holder = try launchDraftRecoveryHelper(
            helper,
            operation: "scoped-hold",
            rootID: rootID,
            editor: editor,
            generation: 7,
            extraArguments: [ready.path, release.path],
            home: home
        )
        defer { forceTerminateDraftRecoveryProcessIfNeeded(holder) }
        XCTAssertTrue(
            waitForDraftRecoveryFile(ready, timeout: 5),
            "The holder never entered its lease-protected callback."
        )

        let saver = try launchDraftRecoveryHelper(
            helper,
            operation: "save-attempt",
            rootID: rootID,
            editor: editor,
            generation: 8,
            extraArguments: [attempted.path, completed.path],
            home: home
        )
        defer { forceTerminateDraftRecoveryProcessIfNeeded(saver) }
        XCTAssertTrue(
            waitForDraftRecoveryFile(attempted, timeout: 5),
            "The save contender never reached the recovery store."
        )
        XCTAssertFalse(
            waitForDraftRecoveryFile(completed, timeout: 0.35),
            "A cross-process newer checkpoint completed before the protected callback returned."
        )
        XCTAssertTrue(saver.isRunning)

        XCTAssertTrue(
            FileManager.default.createFile(atPath: release.path, contents: Data())
        )
        XCTAssertTrue(waitForDraftRecoveryProcess(holder, timeout: 10))
        XCTAssertEqual(holder.terminationStatus, 0)
        XCTAssertTrue(waitForDraftRecoveryProcess(saver, timeout: 10))
        XCTAssertEqual(saver.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completed.path))
        try runDraftRecoveryHelper(
            helper,
            operation: "verify-saved",
            rootID: rootID,
            editor: editor,
            generation: 8,
            home: home
        )
        #else
        throw XCTSkip("Cross-process flock regression requires macOS.")
        #endif
    }

    func testJournalMutationLeaseHolderCrashReleasesCrossProcessKernelLock() throws {
        #if os(macOS)
        let home = try makeDraftRecoveryHelperHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let helper = try draftRecoveryHelperExecutable()
        let rootID = JournalRootID(identityMaterial: UUID().uuidString)
        let editor = UUID()
        let ready = home.appendingPathComponent("lease.ready")
        let neverRelease = home.appendingPathComponent("lease.never-release")
        let attempted = home.appendingPathComponent("remove.attempted")
        let completed = home.appendingPathComponent("remove.completed")

        try runDraftRecoveryHelper(
            helper,
            operation: "seed",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        let holder = try launchDraftRecoveryHelper(
            helper,
            operation: "scoped-hold",
            rootID: rootID,
            editor: editor,
            generation: 7,
            extraArguments: [ready.path, neverRelease.path],
            home: home
        )
        defer { forceTerminateDraftRecoveryProcessIfNeeded(holder) }
        XCTAssertTrue(waitForDraftRecoveryFile(ready, timeout: 5))

        let remover = try launchDraftRecoveryHelper(
            helper,
            operation: "remove-attempt",
            rootID: rootID,
            editor: editor,
            generation: 7,
            extraArguments: [attempted.path, completed.path],
            home: home
        )
        defer { forceTerminateDraftRecoveryProcessIfNeeded(remover) }
        XCTAssertTrue(waitForDraftRecoveryFile(attempted, timeout: 5))
        XCTAssertFalse(
            waitForDraftRecoveryFile(completed, timeout: 0.35),
            "The contender was not blocked before the holder crash."
        )

        XCTAssertEqual(Darwin.kill(holder.processIdentifier, SIGKILL), 0)
        XCTAssertTrue(waitForDraftRecoveryProcess(holder, timeout: 5))
        XCTAssertTrue(
            waitForDraftRecoveryProcess(remover, timeout: 10),
            "The kernel did not release flock after the holder process died."
        )
        XCTAssertEqual(remover.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completed.path))
        try runDraftRecoveryHelper(
            helper,
            operation: "verify",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        #else
        throw XCTSkip("Cross-process flock regression requires macOS.")
        #endif
    }

    func testCrossProcessRemovedGenerationCannotResurrect() throws {
        #if os(macOS)
        let home = try DraftRecoveryFixture.makeContainer()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(
            at: home
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true),
            withIntermediateDirectories: true
        )
        let helper = try draftRecoveryHelperExecutable()
        let rootID = JournalRootID(identityMaterial: UUID().uuidString)
        let editor = UUID()
        let ready = home.appendingPathComponent("stale.ready")
        let release = home.appendingPathComponent("stale.release")

        try runDraftRecoveryHelper(
            helper,
            operation: "seed",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        let stale = try launchDraftRecoveryHelper(
            helper,
            operation: "stale-wait",
            rootID: rootID,
            editor: editor,
            generation: 7,
            extraArguments: [ready.path, release.path],
            home: home
        )
        defer {
            if stale.isRunning {
                _ = FileManager.default.createFile(atPath: release.path, contents: Data())
                stale.terminate()
            }
        }
        XCTAssertTrue(waitForDraftRecoveryFile(ready, timeout: 5))
        try runDraftRecoveryHelper(
            helper,
            operation: "remove",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        XCTAssertTrue(
            FileManager.default.createFile(atPath: release.path, contents: Data())
        )
        XCTAssertTrue(waitForDraftRecoveryProcess(stale, timeout: 10))
        XCTAssertEqual(stale.terminationStatus, 0)
        try runDraftRecoveryHelper(
            helper,
            operation: "verify",
            rootID: rootID,
            editor: editor,
            generation: 7,
            home: home
        )
        #else
        // iOS cannot launch subprocesses. The adjacent independent-process-
        // state test exercises the same disk-only invariant without sharing
        // the production process high-water map.
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()
        let stale = fixture.makeStore(processGenerationHighWater: .init())
        let remover = fixture.makeStore(processGenerationHighWater: .init())
        XCTAssertFalse(
            try remover.remove(editorInstanceID: editor, throughGeneration: 7)
        )
        XCTAssertEqual(
            try stale.save(fixture.record(editor: editor, generation: 7, body: "stale")),
            .discarded(latestGeneration: 7)
        )
        #endif
    }

    func testGenerationFloorLedgerAdvancesExistingEditorAtEntryCapacity() throws {
        let limits = JournalDraftRecoveryLimits(
            maximumEncodedBytes: 8_000,
            maximumTitleBytes: 64,
            maximumBodyBytes: 64,
            maximumRecords: 2,
            maximumCanonicalArtifacts: 8,
            maximumGenerationFloorEntries: 2,
            maximumGenerationFloorLedgerBytes: 8_000
        )
        let fixture = try DraftRecoveryFixture(limits: limits)
        defer { fixture.cleanup() }
        let first = UUID()
        let second = UUID()
        let third = UUID()

        XCTAssertFalse(
            try fixture.store.remove(editorInstanceID: first, throughGeneration: 1)
        )
        XCTAssertFalse(
            try fixture.store.remove(editorInstanceID: second, throughGeneration: 1)
        )
        XCTAssertFalse(
            try fixture.store.remove(editorInstanceID: first, throughGeneration: 2),
            "Advancing an existing floor must remain possible at entry capacity."
        )
        XCTAssertEqual(
            try fixture.makeStore(processGenerationHighWater: .init()).save(
                fixture.record(editor: first, generation: 2, body: "stale")
            ),
            .discarded(latestGeneration: 2)
        )
        XCTAssertThrowsError(
            try fixture.store.remove(editorInstanceID: third, throughGeneration: 1)
        ) { error in
            XCTAssertEqual(error as? JournalDraftRecoveryError, .capacityExceeded)
        }
    }

    func testCleanBaselineMarkerRoundTripsAndOldSchemaV1WithoutMarkerDecodesFalse() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let cleanEditor = UUID()
        let clean = fixture.record(
            editor: cleanEditor,
            generation: 1,
            body: "clean body",
            marksCleanBaseline: true
        )

        XCTAssertTrue(clean.marksCleanBaseline)
        XCTAssertEqual(try fixture.store.save(clean), .saved)
        let recovered = try fixture.makeStore().load(editorInstanceID: cleanEditor)
        XCTAssertEqual(recovered, clean)
        XCTAssertEqual(recovered?.marksCleanBaseline, true)
        let cleanBytes = try Data(contentsOf: fixture.canonicalURL(editor: cleanEditor, generation: 1))
        XCTAssertNotNil(cleanBytes.range(of: Data("\"marksCleanBaseline\":true".utf8)))

        let legacyEditor = UUID()
        let legacy = fixture.record(
            editor: legacyEditor,
            generation: 1,
            body: "legacy body"
        )
        let encoder = JSONEncoder()
        let encodedRecord = try encoder.encode(legacy)
        guard var recordObject = try JSONSerialization.jsonObject(with: encodedRecord)
                as? [String: Any] else {
            return XCTFail("Expected a JSON object")
        }
        recordObject.removeValue(forKey: "marksCleanBaseline")
        let legacyEnvelope = try JSONSerialization.data(
            withJSONObject: ["schemaVersion": 1, "record": recordObject],
            options: [.sortedKeys]
        )
        try fixture.prepare()
        try fixture.createPrivateFile(
            legacyEnvelope,
            at: fixture.canonicalURL(editor: legacyEditor, generation: 1)
        )

        let decodedLegacy = try fixture.makeStore().load(editorInstanceID: legacyEditor)
        XCTAssertEqual(decodedLegacy, legacy)
        XCTAssertEqual(decodedLegacy?.marksCleanBaseline, false)
    }

    func testBaseRevisionRoundTripsAndMismatchedLogicalIdentityIsRejected() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let entryID = EntryID()
        let locator = try StorageLocator.current(entryID: entryID, dateString: "2025-06-15")
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 7,
                writerID: "writer-opaque-test",
                operationID: UUID(),
                observedDigest: String(repeating: "a", count: 64)
            ),
            observedDigest: String(repeating: "b", count: 64)
        )
        var record = JournalDraftRecoveryRecord(
            rootID: fixture.rootID,
            editorInstanceID: UUID(),
            generation: 1,
            entryID: entryID,
            date: Date(timeIntervalSince1970: 1_749_945_600),
            title: "revision",
            body: "revision-bound draft",
            baseRevision: revision,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        XCTAssertEqual(try fixture.store.save(record), .saved)
        XCTAssertEqual(
            try fixture.store.load(editorInstanceID: record.editorInstanceID),
            record
        )

        record.editorInstanceID = UUID()
        record.entryID = EntryID()
        XCTAssertThrowsError(try fixture.store.save(record)) { error in
            XCTAssertEqual(error as? JournalDraftRecoveryError, .invalidRecord)
        }
    }

    func testConcurrentStoreInstancesConvergeOnHighestGeneration() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let editor = UUID()
        let results = DraftRecoveryConcurrentResults()
        let group = DispatchGroup()

        for generation in 1...24 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do {
                    let store = fixture.makeStore()
                    let result = try store.save(
                        fixture.record(
                            editor: editor,
                            generation: UInt64(generation),
                            body: "generation-\(generation)",
                            updatedAt: Date(timeIntervalSince1970: TimeInterval(generation))
                        )
                    )
                    results.append(result)
                } catch {
                    results.append(error)
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(results.errors.isEmpty, "Unexpected redacted errors: \(results.errors)")
        XCTAssertEqual(results.dispositions.count, 24)
        let recovered = try fixture.makeStore().load(editorInstanceID: editor)
        XCTAssertEqual(recovered?.generation, 24)
        XCTAssertEqual(recovered?.body, "generation-24")
        XCTAssertEqual(fixture.canonicalFiles(for: editor).count, 1)
    }

    func testRegularCrashTempIsIgnoredAndRetainedWithoutMaskingCanonicalRecord() throws {
        let fixture = try DraftRecoveryFixture()
        defer { fixture.cleanup() }
        let record = fixture.record(editor: UUID(), generation: 1, body: "durable")
        XCTAssertEqual(try fixture.store.save(record), .saved)
        let crashTemp = fixture.recoveryDirectory
            .appendingPathComponent(".draft-tmp-crashed-writer")
        XCTAssertTrue(
            FileManager.default.createFile(
                atPath: crashTemp.path,
                contents: Data("{partial".utf8),
                attributes: [.posixPermissions: NSNumber(value: 0o600)]
            )
        )

        XCTAssertEqual(try fixture.makeStore().loadAll(), [record])
        XCTAssertTrue(FileManager.default.fileExists(atPath: crashTemp.path))
    }

    func testMalformedAndUnsupportedCanonicalFilesFailClosedWithoutDeletion() throws {
        do {
            let fixture = try DraftRecoveryFixture()
            defer { fixture.cleanup() }
            try fixture.prepare()
            let malformed = fixture.canonicalURL(editor: UUID(), generation: 1)
            try fixture.createPrivateFile(Data("{partial".utf8), at: malformed)
            XCTAssertThrowsError(try fixture.store.loadAll()) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .corruptStorage)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: malformed.path))
        }

        do {
            let fixture = try DraftRecoveryFixture()
            defer { fixture.cleanup() }
            try fixture.prepare()
            let unsupported = fixture.canonicalURL(editor: UUID(), generation: 1)
            try fixture.createPrivateFile(
                Data(#"{"schemaVersion":99,"record":{}}"#.utf8),
                at: unsupported
            )
            XCTAssertThrowsError(try fixture.store.loadAll()) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .unsupportedSchema)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: unsupported.path))
        }
    }

    func testSymlinkDirectoryAndHardLinkCanonicalArtifactsFailClosedAndRemain() throws {
        do {
            let fixture = try DraftRecoveryFixture()
            defer { fixture.cleanup() }
            try fixture.prepare()
            let outside = fixture.container.appendingPathComponent("outside-sentinel")
            try Data("outside".utf8).write(to: outside)
            let link = fixture.canonicalURL(editor: UUID(), generation: 1)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertThrowsError(try fixture.store.loadAll()) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
            }
            XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
            XCTAssertTrue(try isSymbolicLink(link))
        }

        do {
            let fixture = try DraftRecoveryFixture()
            defer { fixture.cleanup() }
            try fixture.prepare()
            let directory = fixture.canonicalURL(editor: UUID(), generation: 1)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            XCTAssertThrowsError(try fixture.store.loadAll()) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
            }
            XCTAssertTrue(try isDirectory(directory))
        }

        do {
            let fixture = try DraftRecoveryFixture()
            defer { fixture.cleanup() }
            try fixture.prepare()
            let source = fixture.recoveryDirectory.appendingPathComponent("hard-link-source")
            try fixture.createPrivateFile(Data("{}".utf8), at: source)
            let linked = fixture.canonicalURL(editor: UUID(), generation: 1)
            try FileManager.default.linkItem(at: source, to: linked)
            XCTAssertThrowsError(try fixture.store.loadAll()) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: linked.path))
        }
    }

    func testPrivatePermissionsBackupExclusionOpaqueRootAndRedactedErrors() throws {
        let rawIdentity = "root=/Volumes/Private Device/Alice Personal Journal;device=Alice MacBook"
        let rootID = JournalRootID(identityMaterial: rawIdentity)
        let fixture = try DraftRecoveryFixture(rootID: rootID)
        defer { fixture.cleanup() }
        let editor = UUID()
        let record = fixture.record(
            editor: editor,
            generation: 1,
            title: "ordinary title",
            body: "ordinary sensitive journal body"
        )
        XCTAssertEqual(try fixture.store.save(record), .saved)

        XCTAssertEqual(try permissions(fixture.repositoriesRoot), mode_t(0o700))
        XCTAssertEqual(try permissions(fixture.location.recoveryRootURL), mode_t(0o700))
        XCTAssertEqual(try permissions(fixture.recoveryDirectory), mode_t(0o700))
        XCTAssertEqual(
            try fixture.recoveryDirectory
                .resourceValues(forKeys: [.isExcludedFromBackupKey])
                .isExcludedFromBackup,
            true
        )
        for file in try FileManager.default.contentsOfDirectory(
            at: fixture.recoveryDirectory,
            includingPropertiesForKeys: nil
        ) {
            XCTAssertEqual(try permissions(file), mode_t(0o600))
            XCTAssertFalse(file.lastPathComponent.contains("Private Device"))
            XCTAssertFalse(file.lastPathComponent.contains("Alice"))
            if try isRegularFile(file) {
                let bytes = try Data(contentsOf: file)
                XCTAssertFalse(bytes.range(of: Data(rawIdentity.utf8)) != nil)
            }
        }
        XCTAssertEqual(fixture.location.recoveryRootURL.lastPathComponent, rootID.opaqueValue)

        var conflicting = record
        conflicting.title = "ULTRA-SECRET-TITLE"
        conflicting.body = "ULTRA-SECRET-BODY"
        XCTAssertThrowsError(try fixture.store.save(conflicting)) { error in
            XCTAssertEqual(error as? JournalDraftRecoveryError, .generationConflict)
            XCTAssertFalse(String(describing: error).contains("ULTRA-SECRET"))
            XCTAssertFalse(error.localizedDescription.contains("ULTRA-SECRET"))
        }
    }

    func testRecordSizeAndCountBoundsNeverEvictHealthyDrafts() throws {
        let limits = JournalDraftRecoveryLimits(
            maximumEncodedBytes: 8_000,
            maximumTitleBytes: 16,
            maximumBodyBytes: 8,
            maximumRecords: 2,
            maximumCanonicalArtifacts: 8
        )
        let fixture = try DraftRecoveryFixture(limits: limits)
        defer { fixture.cleanup() }
        let first = fixture.record(editor: UUID(), generation: 1, body: "12345678")
        let second = fixture.record(editor: UUID(), generation: 1, body: "second")
        XCTAssertEqual(try fixture.store.save(first), .saved)
        XCTAssertEqual(try fixture.store.save(second), .saved)

        let oversized = fixture.record(editor: UUID(), generation: 1, body: "123456789")
        XCTAssertThrowsError(try fixture.store.save(oversized)) { error in
            XCTAssertEqual(error as? JournalDraftRecoveryError, .recordTooLarge)
        }
        let third = fixture.record(editor: UUID(), generation: 1, body: "third")
        XCTAssertThrowsError(try fixture.store.save(third)) { error in
            XCTAssertEqual(error as? JournalDraftRecoveryError, .capacityExceeded)
        }
        let remaining = try fixture.store.loadAll()
        XCTAssertEqual(Set(remaining.map(\.editorInstanceID)), Set([first.editorInstanceID, second.editorInstanceID]))
        XCTAssertTrue(remaining.contains(first))
        XCTAssertTrue(remaining.contains(second))
    }

    func testPreexistingRecoveryDirectoryAndLockSymlinksAreRejectedWithoutFollowing() throws {
        do {
            let fixture = try DraftRecoveryFixture()
            defer { fixture.cleanup() }
            _ = try fixture.location.prepare()
            let outside = fixture.container.appendingPathComponent("outside-directory", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(
                at: fixture.recoveryDirectory,
                withDestinationURL: outside
            )
            XCTAssertThrowsError(try fixture.store.loadAll()) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
            }
            XCTAssertTrue(try isSymbolicLink(fixture.recoveryDirectory))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        }

        do {
            let fixture = try DraftRecoveryFixture()
            defer { fixture.cleanup() }
            try fixture.prepare()
            let lock = fixture.recoveryDirectory.appendingPathComponent(".draft-recovery.lock")
            try FileManager.default.removeItem(at: lock)
            let outside = fixture.container.appendingPathComponent("outside-lock")
            try Data("sentinel".utf8).write(to: outside)
            try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: outside)
            XCTAssertThrowsError(try fixture.store.loadAll()) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
            }
            XCTAssertEqual(try Data(contentsOf: outside), Data("sentinel".utf8))
            XCTAssertTrue(try isSymbolicLink(lock))
        }
    }

    func testMidOperationDirectorySubstitutionIsDetectedBeforeReportingSuccess() throws {
        let container = try DraftRecoveryFixture.makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let repositories = container.appendingPathComponent("repositories", isDirectory: true)
        try FileManager.default.createDirectory(at: repositories, withIntermediateDirectories: false)
        let rootID = JournalRootID(identityMaterial: "mid-operation-substitution")
        let location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )
        let recoveryDirectory = location.recoveryRootURL
            .appendingPathComponent("draft-recovery-v1", isDirectory: true)
        let retainedDirectory = location.recoveryRootURL
            .appendingPathComponent("draft-recovery-retained", isDirectory: true)
        let hook = JournalDraftRecoveryHooks {
            let manager = FileManager.default
            try! manager.moveItem(at: recoveryDirectory, to: retainedDirectory)
            try! manager.createDirectory(
                at: recoveryDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
        let record = JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: UUID(),
            generation: 1,
            entryID: nil,
            date: Date(timeIntervalSince1970: 1_750_000_000),
            title: "substitution",
            body: "must not report success",
            baseRevision: nil,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_001)
        )

        do {
            let store = JournalDraftRecoveryStore(
                supportLocation: location,
                hooks: hook
            )
            XCTAssertThrowsError(try store.save(record)) { error in
                XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recoveryDirectory.path))

        // Poison is process-lifetime and root-scoped, not store-instance state.
        // Reconstructing a store in the same process must remain fail-closed.
        let reconstructed = JournalDraftRecoveryStore(supportLocation: location)
        XCTAssertThrowsError(try reconstructed.loadAll()) { error in
            XCTAssertEqual(error as? JournalDraftRecoveryError, .unsafeStorage)
        }
    }
}

private final class DraftRecoveryFixture: @unchecked Sendable {
    let container: URL
    let repositoriesRoot: URL
    let rootID: JournalRootID
    let location: JournalRepositorySupportLocation
    let store: JournalDraftRecoveryStore
    let limits: JournalDraftRecoveryLimits

    var recoveryDirectory: URL { store.recoveryDirectoryURL }

    init(
        rootID: JournalRootID = JournalRootID(identityMaterial: UUID().uuidString),
        limits: JournalDraftRecoveryLimits = JournalDraftRecoveryLimits()
    ) throws {
        self.container = try Self.makeContainer()
        self.repositoriesRoot = container.appendingPathComponent("repositories", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repositoriesRoot,
            withIntermediateDirectories: false
        )
        self.rootID = rootID
        self.location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositoriesRoot
        )
        self.limits = limits
        self.store = JournalDraftRecoveryStore(
            supportLocation: location,
            limits: limits
        )
    }

    static func makeContainer() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalDraftRecovery-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: container)
    }

    func makeStore(
        processGenerationHighWater: JournalDraftRecoveryStore.ProcessGenerationHighWater? = nil
    ) -> JournalDraftRecoveryStore {
        JournalDraftRecoveryStore(
            supportLocation: location,
            limits: limits,
            processGenerationHighWater: processGenerationHighWater
        )
    }

    func prepare() throws {
        _ = try store.loadAll()
    }

    func record(
        editor: UUID,
        generation: UInt64,
        title: String = "title",
        body: String,
        updatedAt: Date = Date(timeIntervalSince1970: 1_750_000_000),
        marksCleanBaseline: Bool = false
    ) -> JournalDraftRecoveryRecord {
        JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: editor,
            generation: generation,
            entryID: nil,
            date: Date(timeIntervalSince1970: 1_749_916_800),
            title: title,
            body: body,
            baseRevision: nil,
            updatedAt: updatedAt,
            marksCleanBaseline: marksCleanBaseline
        )
    }

    func canonicalURL(editor: UUID, generation: UInt64) -> URL {
        let text = String(generation)
        let padded = String(repeating: "0", count: 20 - text.count) + text
        return recoveryDirectory.appendingPathComponent(
            "draft-\(editor.uuidString.lowercased())-\(padded).json"
        )
    }

    func canonicalFiles(for editor: UUID) -> [URL] {
        let prefix = "draft-\(editor.uuidString.lowercased())-"
        return (try? FileManager.default.contentsOfDirectory(
            at: recoveryDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix(prefix) }) ?? []
    }

    func createPrivateFile(_ data: Data, at url: URL) throws {
        guard FileManager.default.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        ) else {
            throw POSIXError(.EIO)
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path
        )
    }
}

private final class DraftRecoveryConcurrentResults: @unchecked Sendable {
    private let lock = NSLock()
    private var dispositionsStorage: [JournalDraftRecoverySaveDisposition] = []
    private var errorsStorage: [JournalDraftRecoveryError] = []

    var dispositions: [JournalDraftRecoverySaveDisposition] {
        lock.withLock { dispositionsStorage }
    }

    var errors: [JournalDraftRecoveryError] {
        lock.withLock { errorsStorage }
    }

    func append(_ disposition: JournalDraftRecoverySaveDisposition) {
        lock.withLock { dispositionsStorage.append(disposition) }
    }

    func append(_ error: Error) {
        lock.withLock {
            errorsStorage.append(error as? JournalDraftRecoveryError ?? .corruptStorage)
        }
    }
}

private final class DraftRecoveryLeaseOperationResult: @unchecked Sendable {
    private let lock = NSLock()
    private var removedStorage = false
    private var dispositionStorage: JournalDraftRecoverySaveDisposition?
    private var errorStorage: JournalDraftRecoveryError?

    var removed: Bool {
        lock.withLock { removedStorage }
    }

    var disposition: JournalDraftRecoverySaveDisposition? {
        lock.withLock { dispositionStorage }
    }

    var error: JournalDraftRecoveryError? {
        lock.withLock { errorStorage }
    }

    func record(removed: Bool) {
        lock.withLock { removedStorage = removed }
    }

    func record(disposition: JournalDraftRecoverySaveDisposition) {
        lock.withLock { dispositionStorage = disposition }
    }

    func record(error: Error) {
        lock.withLock {
            errorStorage = error as? JournalDraftRecoveryError ?? .corruptStorage
        }
    }
}

private final class DraftRecoveryLockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.withLock { storage }
    }

    func setTrue() {
        lock.withLock { storage = true }
    }
}

private final class DraftRecoveryAsyncLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var isSignaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { () -> Bool in
                guard !isSignaled else { return true }
                waiters.append(continuation)
                return false
            }
            if resumeImmediately {
                continuation.resume()
            }
        }
    }

    func signal() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !isSignaled else { return [] }
            isSignaled = true
            defer { waiters.removeAll() }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

private func assertDraftRecoveryStoreIsPoisoned(
    _ store: JournalDraftRecoveryStore?,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard let store else {
        return XCTFail("Expected a live recovery store.", file: file, line: line)
    }
    XCTAssertThrowsError(try store.loadAll(), file: file, line: line) { error in
        XCTAssertEqual(
            error as? JournalDraftRecoveryError,
            .unsafeStorage,
            file: file,
            line: line
        )
    }
}

private func permissions(_ url: URL) throws -> mode_t {
    var information = stat()
    let result = url.path.withCString { Darwin.lstat($0, &information) }
    guard result == 0 else { throw POSIXError(.EIO) }
    return information.st_mode & mode_t(0o777)
}

private func isSymbolicLink(_ url: URL) throws -> Bool {
    try itemMode(url) & S_IFMT == S_IFLNK
}

private func isDirectory(_ url: URL) throws -> Bool {
    try itemMode(url) & S_IFMT == S_IFDIR
}

private func isRegularFile(_ url: URL) throws -> Bool {
    try itemMode(url) & S_IFMT == S_IFREG
}

private func itemMode(_ url: URL) throws -> mode_t {
    var information = stat()
    let result = url.path.withCString { Darwin.lstat($0, &information) }
    guard result == 0 else { throw POSIXError(.EIO) }
    return information.st_mode
}

#if os(macOS)
private func makeDraftRecoveryHelperHome() throws -> URL {
    let home = try DraftRecoveryFixture.makeContainer()
    do {
        try FileManager.default.createDirectory(
            at: home
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true),
            withIntermediateDirectories: true
        )
        return home
    } catch {
        try? FileManager.default.removeItem(at: home)
        throw error
    }
}

private func forceTerminateDraftRecoveryProcessIfNeeded(_ process: Process) {
    guard process.isRunning else { return }
    _ = Darwin.kill(process.processIdentifier, SIGKILL)
    let deadline = Date().addingTimeInterval(2)
    while process.isRunning, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
}

private func draftRecoveryHelperExecutable() throws -> URL {
    let testBundle = Bundle(for: Phase1DraftRecoveryTests.self).bundleURL
    let commandURL = URL(fileURLWithPath: CommandLine.arguments[0])
    let candidates = [
        testBundle.deletingLastPathComponent().appendingPathComponent(
            "LocalJournalCoreChecks"
        ),
        commandURL.deletingLastPathComponent().appendingPathComponent(
            "LocalJournalCoreChecks"
        ),
        commandURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("LocalJournalCoreChecks"),
    ]
    guard let helper = candidates.first(where: {
        FileManager.default.isExecutableFile(atPath: $0.path)
    }) else {
        throw POSIXError(.ENOENT)
    }
    return helper
}

private func launchDraftRecoveryHelper(
    _ executable: URL,
    operation: String,
    rootID: JournalRootID,
    editor: UUID,
    generation: UInt64,
    extraArguments: [String] = [],
    home: URL
) throws -> Process {
    let process = Process()
    process.executableURL = executable
    process.arguments = [
        "--draft-recovery-helper",
        operation,
        rootID.opaqueValue,
        editor.uuidString.lowercased(),
        String(generation),
    ] + extraArguments
    var environment = ProcessInfo.processInfo.environment
    environment["CFFIXED_USER_HOME"] = home.path
    environment["HOME"] = home.path
    environment["LLVM_PROFILE_FILE"] = home
        .appendingPathComponent("draft-helper-%p.profraw").path
    environment.removeValue(forKey: "XCInjectBundleInto")
    environment.removeValue(forKey: "XCTestConfigurationFilePath")
    process.environment = environment
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try process.run()
    return process
}

private func runDraftRecoveryHelper(
    _ executable: URL,
    operation: String,
    rootID: JournalRootID,
    editor: UUID,
    generation: UInt64,
    home: URL
) throws {
    let process = try launchDraftRecoveryHelper(
        executable,
        operation: operation,
        rootID: rootID,
        editor: editor,
        generation: generation,
        home: home
    )
    guard waitForDraftRecoveryProcess(process, timeout: 10),
          process.terminationStatus == 0 else {
        if process.isRunning { process.terminate() }
        throw POSIXError(.EIO)
    }
}

private func waitForDraftRecoveryFile(_ url: URL, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return FileManager.default.fileExists(atPath: url.path)
}

private func waitForDraftRecoveryProcess(
    _ process: Process,
    timeout: TimeInterval
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    return !process.isRunning
}
#endif
