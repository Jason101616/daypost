import Foundation
import XCTest
@testable import LocalJournalCore

private actor Phase1RootGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private enum Phase1RootTestError: Error {
    case expected
}

private final class Phase1FakeRootLease: JournalRootLease, @unchecked Sendable {
    let label: String
    private let lock = NSLock()
    private var releaseStorage = 0

    init(_ label: String) {
        self.label = label
    }

    func release() {
        lock.withLock { releaseStorage += 1 }
    }

    var releaseCount: Int {
        lock.withLock { releaseStorage }
    }
}

private final class Phase1RootPrecommitProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var didLoadStorage = false

    func markLoaded() {
        lock.withLock { didLoadStorage = true }
    }

    var didLoad: Bool {
        lock.withLock { didLoadStorage }
    }
}

private struct Phase1PreparedRoot: Equatable, Sendable {
    let value: String
}

@MainActor
final class Phase1RootSessionTests: XCTestCase {
    private func rootID(_ value: String) -> JournalRootID {
        JournalRootID(identityMaterial: "phase1-root:\(value)")
    }

    private func waitUntil(
        _ predicate: @escaping @MainActor () -> Bool,
        iterations: Int = 1_000
    ) async -> Bool {
        for _ in 0..<iterations {
            if predicate() { return true }
            await Task.yield()
        }
        return predicate()
    }

    func testRootIdentityIsOpaqueAndFailuresAreTyped() async throws {
        let privateMaterial = "/Volumes/Private Journal/Alice"
        let identity = JournalRootID(identityMaterial: privateMaterial)
        XCTAssertEqual(identity.opaqueValue.count, 64)
        XCTAssertFalse(identity.opaqueValue.contains("Private Journal"))
        XCTAssertFalse(identity.description.contains("Alice"))
        XCTAssertEqual(
            try JSONDecoder().decode(
                JournalRootID.self,
                from: JSONEncoder().encode(identity)
            ),
            identity
        )
        XCTAssertThrowsError(try JournalRootID(opaqueValue: privateMaterial)) { error in
            XCTAssertEqual(error as? JournalRootIdentityError, .invalidOpaqueIdentity)
        }

        let coordinator = JournalRootCoordinator()
        var didAcquire = false
        var didApply = false
        let outcome = await coordinator.transition(
            to: identity,
            validate: { () async throws -> String in
                throw Phase1RootTestError.expected
            },
            acquireLease: { _ in
                didAcquire = true
                return Phase1FakeRootLease("unexpected")
            },
            loadSnapshot: { _, _ in Phase1PreparedRoot(value: "unexpected") },
            apply: { _, _ in didApply = true }
        )
        XCTAssertEqual(outcome, .failed(.validation))
        XCTAssertFalse(didAcquire)
        XCTAssertFalse(didApply)
        XCTAssertNil(coordinator.snapshot().currentSession)
    }

    func testReversedPreparationCommitsOnlyBAndHandoffHasNoApplyGap() async {
        let oldLease = Phase1FakeRootLease("old")
        let leaseA = Phase1FakeRootLease("a")
        let leaseB = Phase1FakeRootLease("b")
        let oldID = rootID("old")
        let coordinator = JournalRootCoordinator(
            initialRootID: oldID,
            initialLease: oldLease
        )
        let aSnapshotEntered = Phase1RootGate()
        let finishASnapshot = Phase1RootGate()
        var applied: [String] = []
        var atomicApplyObserved = false

        let taskA = Task { @MainActor in
            await coordinator.transition(
                to: self.rootID("a"),
                validate: { "validated-a" },
                acquireLease: { _ in leaseA },
                loadSnapshot: { _, _ in
                    await aSnapshotEntered.open()
                    await finishASnapshot.wait()
                    return Phase1PreparedRoot(value: "A")
                },
                apply: { payload, _ in applied.append(payload.value) }
            )
        }
        await aSnapshotEntered.wait()

        let idB = rootID("b")
        let outcomeB = await coordinator.transition(
            to: idB,
            validate: { "validated-b" },
            acquireLease: { _ in leaseB },
            loadSnapshot: { _, _ in Phase1PreparedRoot(value: "B") },
            apply: { payload, session in
                // The coordinator state and new lease are already installed, but
                // the old lease remains valid until synchronous UI/store apply ends.
                atomicApplyObserved = coordinator.snapshot().currentSession == session
                    && coordinator.snapshot().hasCurrentLease
                    && oldLease.releaseCount == 0
                    && leaseB.releaseCount == 0
                applied.append(payload.value)
            }
        )

        XCTAssertEqual(
            outcomeB,
            .committed(JournalRootSessionIdentity(rootID: idB, rootGeneration: 1))
        )
        XCTAssertTrue(atomicApplyObserved)
        XCTAssertEqual(applied, ["B"])
        XCTAssertEqual(
            leaseA.releaseCount,
            0,
            "Superseding B must retain A's lease until A exits its suspended accessor."
        )
        XCTAssertEqual(oldLease.releaseCount, 1)
        XCTAssertEqual(leaseB.releaseCount, 0)

        await finishASnapshot.open()
        let outcomeA = await taskA.value
        XCTAssertEqual(outcomeA, .stale)
        XCTAssertEqual(applied, ["B"])
        XCTAssertEqual(leaseA.releaseCount, 1)
    }

    func testDifferentReloadPurposesShareOneGlobalGeneration() throws {
        let lease = Phase1FakeRootLease("current")
        let id = rootID("reload-root")
        let coordinator = JournalRootCoordinator(initialRootID: id, initialLease: lease)
        let oldReload = try XCTUnwrap(coordinator.beginSnapshotReload(purpose: .reload))
        let newerExternal = try XCTUnwrap(
            coordinator.beginSnapshotReload(purpose: .externalChange)
        )
        XCTAssertEqual(oldReload.loadGeneration + 1, newerExternal.loadGeneration)

        var applied: [String] = []
        let newDisposition = coordinator.publishSnapshotIfCurrent(
            newerExternal,
            value: "new",
            apply: { value, _ in applied.append(value) }
        )
        let oldDisposition = coordinator.publishSnapshotIfCurrent(
            oldReload,
            value: "old",
            apply: { value, _ in applied.append(value) }
        )

        XCTAssertTrue(newDisposition.didApply)
        XCTAssertEqual(newDisposition.outcome, .committed(newerExternal.session))
        XCTAssertFalse(oldDisposition.didApply)
        XCTAssertEqual(oldDisposition.outcome, .stale)
        XCTAssertEqual(applied, ["new"])
    }

    func testClosingCurrentSessionPinsLeaseUntilStructuredReloadAccessorReturns() async {
        let lease = Phase1FakeRootLease("reload-pinned")
        let coordinator = JournalRootCoordinator(
            initialRootID: rootID("reload-pinned"),
            initialLease: lease
        )
        let entered = Phase1RootGate()
        let finish = Phase1RootGate()
        var applyCount = 0
        let reload = Task { @MainActor in
            await coordinator.reloadSnapshot(
                purpose: .reload,
                load: { _ in
                    await entered.open()
                    await finish.wait()
                    return "late snapshot"
                },
                apply: { _, _ in applyCount += 1 }
            )
        }
        await entered.wait()

        _ = coordinator.closeCurrentSession(reason: .rootDisconnected) { _ in }
        XCTAssertEqual(
            lease.releaseCount,
            0,
            "Closing must not revoke security scope inside a suspended reload accessor."
        )
        await finish.open()
        let outcome = await reload.value
        XCTAssertEqual(outcome, .invalidated)
        XCTAssertEqual(lease.releaseCount, 1)
        XCTAssertEqual(applyCount, 0)
    }

    func testRootHandoffPinsPreviousLeaseUntilStructuredReloadAccessorReturns() async {
        let previousLease = Phase1FakeRootLease("reload-handoff-previous")
        let nextLease = Phase1FakeRootLease("reload-handoff-next")
        let coordinator = JournalRootCoordinator(
            initialRootID: rootID("reload-handoff-previous"),
            initialLease: previousLease
        )
        let entered = Phase1RootGate()
        let finish = Phase1RootGate()
        let reload = Task { @MainActor in
            await coordinator.reloadSnapshot(
                purpose: .externalChange,
                load: { _ in
                    await entered.open()
                    await finish.wait()
                    return "stale snapshot"
                },
                apply: { _, _ in XCTFail("Superseded reload applied") }
            )
        }
        await entered.wait()

        let nextID = rootID("reload-handoff-next")
        let transition = await coordinator.transition(
            to: nextID,
            validate: { "next" },
            acquireLease: { _ in nextLease },
            loadSnapshot: { _, _ in Phase1PreparedRoot(value: "next") },
            apply: { _, _ in }
        )
        XCTAssertEqual(
            transition,
            .committed(
                JournalRootSessionIdentity(rootID: nextID, rootGeneration: 1)
            )
        )
        XCTAssertEqual(
            previousLease.releaseCount,
            0,
            "Root handoff must defer physical release while the old reload accessor is pinned."
        )
        await finish.open()
        let outcome = await reload.value
        XCTAssertEqual(outcome, .invalidated)
        XCTAssertEqual(previousLease.releaseCount, 1)
        XCTAssertEqual(nextLease.releaseCount, 0)
    }

    func testCancellationAtValidationAndSnapshotBoundariesReleasesExactlyOnce() async {
        let coordinator = JournalRootCoordinator()
        let validationEntered = Phase1RootGate()
        let finishValidation = Phase1RootGate()
        var validationAcquireCount = 0

        let validationTask = Task { @MainActor in
            await coordinator.transition(
                to: self.rootID("validation-cancel"),
                validate: {
                    await validationEntered.open()
                    await finishValidation.wait()
                    return "validated"
                },
                acquireLease: { _ in
                    validationAcquireCount += 1
                    return Phase1FakeRootLease("must-not-acquire")
                },
                loadSnapshot: { _, _ in Phase1PreparedRoot(value: "unused") },
                apply: { _, _ in XCTFail("Cancelled validation applied") }
            )
        }
        await validationEntered.wait()
        validationTask.cancel()
        let validationWasCancelled = await waitUntil {
            coordinator.snapshot().activeCandidateRootID == nil
        }
        XCTAssertTrue(validationWasCancelled)
        await finishValidation.open()
        let validationOutcome = await validationTask.value
        XCTAssertEqual(validationOutcome, .cancelled)
        XCTAssertEqual(validationAcquireCount, 0)

        let snapshotLease = Phase1FakeRootLease("snapshot-cancel")
        let snapshotEntered = Phase1RootGate()
        let finishSnapshot = Phase1RootGate()
        var snapshotApplyCount = 0
        let snapshotTask = Task { @MainActor in
            await coordinator.transition(
                to: self.rootID("snapshot-cancel"),
                validate: { "validated" },
                acquireLease: { _ in snapshotLease },
                loadSnapshot: { _, _ in
                    await snapshotEntered.open()
                    await finishSnapshot.wait()
                    return Phase1PreparedRoot(value: "cancelled")
                },
                apply: { _, _ in snapshotApplyCount += 1 }
            )
        }
        await snapshotEntered.wait()
        snapshotTask.cancel()
        let snapshotWasCancelled = await waitUntil {
            coordinator.snapshot().activeCandidateRootID == nil
        }
        XCTAssertTrue(snapshotWasCancelled)
        XCTAssertEqual(
            snapshotLease.releaseCount,
            0,
            "Cancellation must not revoke security scope inside a suspended accessor."
        )
        XCTAssertNil(coordinator.snapshot().currentSession)
        await finishSnapshot.open()
        let snapshotOutcome = await snapshotTask.value
        XCTAssertEqual(snapshotOutcome, .cancelled)
        XCTAssertEqual(snapshotLease.releaseCount, 1)
        XCTAssertEqual(snapshotApplyCount, 0)

        let failedSnapshotLease = Phase1FakeRootLease("snapshot-failure")
        let failed = await coordinator.transition(
            to: rootID("snapshot-failure"),
            validate: { "validated" },
            acquireLease: { _ in failedSnapshotLease },
            loadSnapshot: { _, _ -> Phase1PreparedRoot in
                throw Phase1RootTestError.expected
            },
            apply: { _, _ in XCTFail("Failed snapshot applied") }
        )
        XCTAssertEqual(failed, .failed(.snapshot))
        XCTAssertEqual(failedSnapshotLease.releaseCount, 1)
    }

    func testFailedCandidatePreservesCurrentRootLeaseAndDefaultsUntilApply() async {
        let oldID = rootID("defaults-old")
        let oldLease = Phase1FakeRootLease("defaults-old")
        let candidateLease = Phase1FakeRootLease("defaults-candidate")
        let coordinator = JournalRootCoordinator(
            initialRootID: oldID,
            initialLease: oldLease,
            initialRootGeneration: 11
        )
        var persistedDefaults = ["journalRootBookmark": "old-bookmark"]

        let outcome = await coordinator.transition(
            to: rootID("defaults-candidate"),
            validate: { "validated" },
            acquireLease: { _ in candidateLease },
            loadSnapshot: { _, _ -> Phase1PreparedRoot in
                throw Phase1RootTestError.expected
            },
            apply: { _, _ in
                persistedDefaults["journalRootBookmark"] = "refreshed-bookmark"
            }
        )

        XCTAssertEqual(outcome, .failed(.snapshot))
        XCTAssertEqual(persistedDefaults["journalRootBookmark"], "old-bookmark")
        XCTAssertEqual(
            coordinator.snapshot().currentSession,
            JournalRootSessionIdentity(rootID: oldID, rootGeneration: 11)
        )
        XCTAssertTrue(coordinator.snapshot().hasCurrentLease)
        XCTAssertEqual(oldLease.releaseCount, 0)
        XCTAssertEqual(candidateLease.releaseCount, 1)
    }

    func testPrecommitVetoCancelsCandidateWithoutMutatingCurrentRootOrAppliedState() async {
        let oldID = rootID("precommit-old")
        let candidateID = rootID("precommit-candidate")
        let oldLease = Phase1FakeRootLease("precommit-old")
        let candidateLease = Phase1FakeRootLease("precommit-candidate")
        let coordinator = JournalRootCoordinator(
            initialRootID: oldID,
            initialLease: oldLease,
            initialRootGeneration: 17
        )
        let oldSession = JournalRootSessionIdentity(
            rootID: oldID,
            rootGeneration: 17
        )
        var appliedState = "old-state"
        let loadProbe = Phase1RootPrecommitProbe()
        var canCommitCallCount = 0
        var applyCallCount = 0
        var snapshotObservedByVeto: JournalRootCoordinatorSnapshot?

        let outcome = await coordinator.transition(
            to: candidateID,
            validate: { "validated" },
            acquireLease: { _ in candidateLease },
            loadSnapshot: { _, _ in
                loadProbe.markLoaded()
                return Phase1PreparedRoot(value: "candidate-state")
            },
            canCommit: { payload, proposedSession in
                canCommitCallCount += 1
                snapshotObservedByVeto = coordinator.snapshot()
                XCTAssertTrue(loadProbe.didLoad)
                XCTAssertEqual(payload.value, "candidate-state")
                XCTAssertEqual(
                    proposedSession,
                    JournalRootSessionIdentity(
                        rootID: candidateID,
                        rootGeneration: 18
                    )
                )
                XCTAssertEqual(appliedState, "old-state")
                XCTAssertEqual(oldLease.releaseCount, 0)
                XCTAssertEqual(candidateLease.releaseCount, 0)
                return false
            },
            apply: { payload, _ in
                applyCallCount += 1
                appliedState = payload.value
            }
        )

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(canCommitCallCount, 1)
        XCTAssertEqual(applyCallCount, 0)
        XCTAssertEqual(appliedState, "old-state")
        XCTAssertEqual(snapshotObservedByVeto?.currentSession, oldSession)
        XCTAssertEqual(snapshotObservedByVeto?.rootGeneration, 17)
        XCTAssertTrue(snapshotObservedByVeto?.hasCurrentLease == true)

        let finalSnapshot = coordinator.snapshot()
        XCTAssertEqual(finalSnapshot.currentSession, oldSession)
        XCTAssertEqual(finalSnapshot.rootGeneration, 17)
        XCTAssertTrue(finalSnapshot.hasCurrentLease)
        XCTAssertNil(finalSnapshot.activeCandidateRootID)
        XCTAssertEqual(oldLease.releaseCount, 0)
        XCTAssertEqual(candidateLease.releaseCount, 1)
    }

    func testPayloadAwarePrecommitCommitsAdmissionBeforeRootApply() async throws {
        let oldID = rootID("cross-commit-old")
        let candidateID = rootID("cross-commit-candidate")
        let oldLease = Phase1FakeRootLease("cross-commit-old")
        let candidateLease = Phase1FakeRootLease("cross-commit-candidate")
        let coordinator = JournalRootCoordinator(
            initialRootID: oldID,
            initialLease: oldLease,
            initialRootGeneration: 31
        )
        let oldRepositorySession = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: oldID.opaqueValue,
            repositoryInstanceID: UUID(
                uuidString: "11111111-1111-4111-8111-111111111111"
            )!,
            generation: 31
        )
        let candidateRepositorySession = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: candidateID.opaqueValue,
            repositoryInstanceID: UUID(
                uuidString: "22222222-2222-4222-8222-222222222222"
            )!,
            generation: 32
        )
        let gate = JournalSessionMutationGate(
            currentSession: oldRepositorySession
        )
        let transition = try XCTUnwrap(
            gate.closeAdmission(for: oldRepositorySession)
        )
        XCTAssertTrue(gate.claimAfterDrain(transition))

        var didApply = false
        var admissionWasCommittedBeforeApply = false
        let outcome = await coordinator.transition(
            to: candidateID,
            validate: { "validated" },
            acquireLease: { _ in candidateLease },
            loadSnapshot: { _, _ in
                Phase1PreparedRoot(value: "candidate-payload")
            },
            canCommit: { payload, proposedSession in
                XCTAssertEqual(payload.value, "candidate-payload")
                XCTAssertEqual(
                    proposedSession,
                    JournalRootSessionIdentity(
                        rootID: candidateID,
                        rootGeneration: 32
                    )
                )
                return gate.finishTransition(
                    transition,
                    currentSession: candidateRepositorySession
                )
            },
            apply: { payload, _ in
                didApply = true
                let gateSnapshot = gate.snapshot()
                admissionWasCommittedBeforeApply =
                    payload.value == "candidate-payload"
                    && gateSnapshot.session == candidateRepositorySession
                    && gateSnapshot.isOpen
                    && gateSnapshot.activeCount == 0
            }
        )

        XCTAssertEqual(
            outcome,
            .committed(
                JournalRootSessionIdentity(
                    rootID: candidateID,
                    rootGeneration: 32
                )
            )
        )
        XCTAssertTrue(didApply)
        XCTAssertTrue(admissionWasCommittedBeforeApply)
        XCTAssertEqual(oldLease.releaseCount, 1)
        XCTAssertEqual(candidateLease.releaseCount, 0)
    }

    func testStaleAdmissionCommitVetoKeepsOldRootAndSkipsApply() async throws {
        let oldID = rootID("stale-cross-commit-old")
        let candidateID = rootID("stale-cross-commit-candidate")
        let oldLease = Phase1FakeRootLease("stale-cross-commit-old")
        let candidateLease = Phase1FakeRootLease("stale-cross-commit-candidate")
        let coordinator = JournalRootCoordinator(
            initialRootID: oldID,
            initialLease: oldLease,
            initialRootGeneration: 41
        )
        let oldRepositorySession = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: oldID.opaqueValue,
            repositoryInstanceID: UUID(
                uuidString: "33333333-3333-4333-8333-333333333333"
            )!,
            generation: 41
        )
        let candidateRepositorySession = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: candidateID.opaqueValue,
            repositoryInstanceID: UUID(
                uuidString: "44444444-4444-4444-8444-444444444444"
            )!,
            generation: 42
        )
        let gate = JournalSessionMutationGate(
            currentSession: oldRepositorySession
        )
        let staleTransition = try XCTUnwrap(
            gate.closeAdmission(for: oldRepositorySession)
        )
        XCTAssertTrue(gate.claimAfterDrain(staleTransition))
        let currentTransition = try XCTUnwrap(
            gate.closeAdmission(for: oldRepositorySession)
        )

        var didApply = false
        let outcome = await coordinator.transition(
            to: candidateID,
            validate: { "validated" },
            acquireLease: { _ in candidateLease },
            loadSnapshot: { _, _ in
                Phase1PreparedRoot(value: "must-not-apply")
            },
            canCommit: { payload, _ in
                XCTAssertEqual(payload.value, "must-not-apply")
                return gate.finishTransition(
                    staleTransition,
                    currentSession: candidateRepositorySession
                )
            },
            apply: { _, _ in didApply = true }
        )

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(didApply)
        XCTAssertEqual(
            coordinator.snapshot().currentSession,
            JournalRootSessionIdentity(rootID: oldID, rootGeneration: 41)
        )
        let closedSnapshot = gate.snapshot()
        XCTAssertEqual(closedSnapshot.session, oldRepositorySession)
        XCTAssertFalse(closedSnapshot.isOpen)
        XCTAssertEqual(closedSnapshot.activeCount, 0)
        XCTAssertEqual(oldLease.releaseCount, 0)
        XCTAssertEqual(candidateLease.releaseCount, 1)
        XCTAssertTrue(
            gate.finishTransition(
                currentTransition,
                currentSession: oldRepositorySession
            )
        )
    }

    func testCloseDisconnectClearsAndReleasesCurrentCandidateAndLoadOnce() async throws {
        let currentLease = Phase1FakeRootLease("current")
        let candidateLease = Phase1FakeRootLease("candidate")
        let currentID = rootID("current")
        let coordinator = JournalRootCoordinator(
            initialRootID: currentID,
            initialLease: currentLease,
            initialRootGeneration: 7
        )
        let oldLoad = try XCTUnwrap(coordinator.beginSnapshotReload(purpose: .reload))
        let snapshotEntered = Phase1RootGate()
        let finishSnapshot = Phase1RootGate()
        let candidateTask = Task { @MainActor in
            await coordinator.transition(
                to: self.rootID("candidate"),
                validate: { "validated" },
                acquireLease: { _ in candidateLease },
                loadSnapshot: { _, _ in
                    await snapshotEntered.open()
                    await finishSnapshot.wait()
                    return Phase1PreparedRoot(value: "candidate")
                },
                apply: { _, _ in XCTFail("Disconnected candidate applied") }
            )
        }
        await snapshotEntered.wait()

        var clears: [JournalRootSessionIdentity?] = []
        let close = coordinator.closeCurrentSession(reason: .rootDisconnected) { previous in
            XCTAssertNil(coordinator.snapshot().currentSession)
            XCTAssertEqual(coordinator.snapshot().rootGeneration, 8)
            XCTAssertTrue(
                coordinator.snapshot().hasCurrentLease,
                "Current scope must remain valid until synchronous UI clear finishes"
            )
            XCTAssertNil(coordinator.snapshot().activeCandidateRootID)
            XCTAssertNil(coordinator.snapshot().activeLoadPurpose)
            clears.append(previous)
        }
        XCTAssertEqual(
            close,
            .closed(
                previous: JournalRootSessionIdentity(rootID: currentID, rootGeneration: 7),
                reason: .rootDisconnected
            )
        )
        XCTAssertEqual(clears.count, 1)
        XCTAssertEqual(currentLease.releaseCount, 1)
        XCTAssertEqual(
            candidateLease.releaseCount,
            0,
            "Disconnect must not revoke a lease still used by the candidate accessor."
        )
        XCTAssertNil(coordinator.snapshot().currentSession)
        XCTAssertFalse(coordinator.snapshot().hasCurrentLease)
        XCTAssertNil(coordinator.snapshot().activeCandidateRootID)
        XCTAssertNil(coordinator.snapshot().activeLoadPurpose)
        XCTAssertEqual(coordinator.snapshot().rootGeneration, 8)

        let lateLoad = coordinator.publishSnapshotIfCurrent(
            oldLoad,
            value: "late",
            apply: { _, _ in XCTFail("Disconnected load applied") }
        )
        XCTAssertFalse(lateLoad.didApply)
        XCTAssertEqual(lateLoad.outcome, .invalidated)

        let duplicate = coordinator.closeCurrentSession(reason: .rootDisconnected) { _ in
            XCTFail("Duplicate close cleared twice")
        }
        XCTAssertEqual(duplicate, .alreadyClosed(reason: .rootDisconnected))
        XCTAssertEqual(currentLease.releaseCount, 1)
        XCTAssertEqual(candidateLease.releaseCount, 0)

        await finishSnapshot.open()
        let candidateOutcome = await candidateTask.value
        XCTAssertEqual(candidateOutcome, .invalidated)
        XCTAssertEqual(candidateLease.releaseCount, 1)
    }

    func testOneHundredReversedCandidateRacesKeepLeaseBalance() async {
        for iteration in 0..<100 {
            let oldLease = Phase1FakeRootLease("old-\(iteration)")
            let leaseA = Phase1FakeRootLease("a-\(iteration)")
            let leaseB = Phase1FakeRootLease("b-\(iteration)")
            let coordinator = JournalRootCoordinator(
                initialRootID: rootID("old-\(iteration)"),
                initialLease: oldLease
            )
            let entered = Phase1RootGate()
            let finish = Phase1RootGate()
            var applied: [String] = []

            let taskA = Task { @MainActor in
                await coordinator.transition(
                    to: self.rootID("a-\(iteration)"),
                    validate: { iteration },
                    acquireLease: { _ in leaseA },
                    loadSnapshot: { _, _ in
                        await entered.open()
                        await finish.wait()
                        return "A"
                    },
                    apply: { value, _ in applied.append(value) }
                )
            }
            await entered.wait()
            let idB = rootID("b-\(iteration)")
            let resultB = await coordinator.transition(
                to: idB,
                validate: { iteration },
                acquireLease: { _ in leaseB },
                loadSnapshot: { _, _ in "B" },
                apply: { value, _ in applied.append(value) }
            )
            await finish.open()
            let resultA = await taskA.value

            XCTAssertEqual(resultA, .stale, "iteration \(iteration)")
            XCTAssertEqual(
                resultB,
                .committed(JournalRootSessionIdentity(rootID: idB, rootGeneration: 1)),
                "iteration \(iteration)"
            )
            XCTAssertEqual(applied, ["B"], "iteration \(iteration)")
            XCTAssertEqual(leaseA.releaseCount, 1, "iteration \(iteration)")
            XCTAssertEqual(oldLease.releaseCount, 1, "iteration \(iteration)")
            XCTAssertEqual(leaseB.releaseCount, 0, "iteration \(iteration)")

            _ = coordinator.closeCurrentSession(reason: .shutdown) { _ in }
            XCTAssertEqual(leaseB.releaseCount, 1, "iteration \(iteration)")
        }
    }

    func testTerminalStateRemainsBoundedAcrossCandidatesAndGlobalLoads() async throws {
        let currentLease = Phase1FakeRootLease("bounded-current")
        let coordinator = JournalRootCoordinator(
            initialRootID: rootID("bounded-current"),
            initialLease: currentLease,
            rememberedCandidateTerminalLimit: 4,
            rememberedLoadTerminalLimit: 5
        )

        for iteration in 0..<100 {
            let outcome = await coordinator.transition(
                to: rootID("invalid-\(iteration)"),
                validate: { () async throws -> Int in
                    throw Phase1RootTestError.expected
                },
                acquireLease: { _ in Phase1FakeRootLease("unused") },
                loadSnapshot: { _, _ in iteration },
                apply: { _, _ in XCTFail("Invalid candidate applied") }
            )
            XCTAssertEqual(outcome, .failed(.validation))
        }

        for iteration in 0..<100 {
            let token = try XCTUnwrap(
                coordinator.beginSnapshotReload(
                    purpose: JournalRootLoadPurpose("purpose-\(iteration % 4)")
                )
            )
            let disposition = coordinator.publishSnapshotIfCurrent(
                token,
                value: iteration,
                apply: { _, _ in }
            )
            XCTAssertTrue(disposition.didApply)
        }

        let snapshot = coordinator.snapshot()
        XCTAssertLessThanOrEqual(snapshot.rememberedCandidateTerminalCount, 4)
        XCTAssertLessThanOrEqual(snapshot.rememberedLoadTerminalCount, 5)
        XCTAssertEqual(snapshot.candidateGeneration, 100)
        XCTAssertEqual(snapshot.snapshotLoadGeneration, 100)
        XCTAssertEqual(snapshot.currentSession?.rootID, rootID("bounded-current"))
        XCTAssertEqual(currentLease.releaseCount, 0)
    }
}
