import XCTest
@testable import LocalJournalCore

@MainActor
final class Phase1SessionMutationGateTests: XCTestCase {
    func testTransitionDrainWaitsForAdmittedMutationBeforeOpeningNewSession() async throws {
        let sessionA = makeSession(seed: "A", generation: 1)
        let sessionB = makeSession(seed: "B", generation: 2)
        let gate = JournalSessionMutationGate(currentSession: sessionA)
        let acquiredAdmission = gate.acquire(for: sessionA)
        let admission = try XCTUnwrap(acquiredAdmission)
        let closedTransition = gate.closeAdmission(for: sessionA)
        let transition = try XCTUnwrap(closedTransition)
        let rejectedDuringTransition = gate.acquire(for: sessionA)
        XCTAssertNil(rejectedDuringTransition)

        let flag = GateDrainFlag()
        let waiter = Task {
            await gate.waitUntilDrained()
            await flag.markDrained()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let drainedBeforeRelease = await flag.isDrained
        XCTAssertFalse(drainedBeforeRelease)
        gate.release(admission)
        await waiter.value
        let drainedAfterRelease = await flag.isDrained
        XCTAssertTrue(drainedAfterRelease)
        let didOpenB = gate.finishTransition(transition, currentSession: sessionB)
        XCTAssertTrue(didOpenB)
        let admissionB = gate.acquire(for: sessionB)
        XCTAssertNotNil(admissionB)
    }

    func testOverlappingTransitionCannotBeReopenedByStaleCandidate() async throws {
        let sessionA = makeSession(seed: "A", generation: 7)
        let sessionB = makeSession(seed: "B", generation: 8)
        let gate = JournalSessionMutationGate(currentSession: sessionA)

        let staleBValue = gate.closeAdmission(for: sessionA)
        let staleB = try XCTUnwrap(staleBValue)
        let currentCValue = gate.closeAdmission(for: sessionA)
        let currentC = try XCTUnwrap(currentCValue)
        let staleMayStart = gate.claimAfterDrain(staleB)
        let currentMayStart = gate.claimAfterDrain(currentC)
        XCTAssertFalse(staleMayStart)
        XCTAssertTrue(currentMayStart)
        let staleDidOpen = gate.finishTransition(staleB, currentSession: sessionB)
        XCTAssertFalse(staleDidOpen)
        let admissionAWhileClosed = gate.acquire(for: sessionA)
        let admissionBWhileClosed = gate.acquire(for: sessionB)
        XCTAssertNil(admissionAWhileClosed)
        XCTAssertNil(admissionBWhileClosed)

        let currentDidReopen = gate.finishTransition(currentC, currentSession: sessionA)
        XCTAssertTrue(currentDidReopen)
        let reopenedValue = gate.acquire(for: sessionA)
        let reopened = try XCTUnwrap(reopenedValue)
        gate.release(reopened)
    }

    func testInvalidationRejectsAllFutureAdmissions() async throws {
        let session = makeSession(seed: "root", generation: 3)
        let gate = JournalSessionMutationGate(currentSession: session)
        gate.invalidate()
        let admission = gate.acquire(for: session)
        XCTAssertNil(admission)
    }

    func testDrainWaitCancellationResumesWithoutLeakingWaiter() async throws {
        let session = makeSession(seed: "cancel", generation: 4)
        let gate = JournalSessionMutationGate(currentSession: session)
        let acquiredAdmission = gate.acquire(for: session)
        let admission = try XCTUnwrap(acquiredAdmission)
        let closedTransition = gate.closeAdmission(for: session)
        let transition = try XCTUnwrap(closedTransition)

        let waiter = Task {
            await gate.waitUntilDrained(for: transition, timeout: .seconds(30))
        }
        await Task.yield()
        waiter.cancel()
        let waitOutcome = await waiter.value
        XCTAssertEqual(waitOutcome, .cancelled)

        gate.release(admission)
        let didCancel = gate.cancelTransition(transition)
        let reopened = gate.acquire(for: session)
        XCTAssertTrue(didCancel)
        XCTAssertNotNil(reopened)
        if let reopened { gate.release(reopened) }
    }

    func testAlreadyCancelledDrainOnEmptyGateDoesNotReportDrained() async throws {
        let session = makeSession(seed: "cancel-before-empty-drain", generation: 5)
        let gate = JournalSessionMutationGate(currentSession: session)
        let closedTransition = gate.closeAdmission(for: session)
        let transition = try XCTUnwrap(closedTransition)
        let entryBarrier = GateWaitEntryBarrier()

        let waiter = Task { @MainActor in
            await entryBarrier.wait()
            return await gate.waitUntilDrained(
                for: transition,
                timeout: .seconds(30)
            )
        }
        while !(await entryBarrier.hasWaiter) {
            await Task.yield()
        }
        waiter.cancel()
        await entryBarrier.release()

        let waitOutcome = await waiter.value
        XCTAssertEqual(waitOutcome, .cancelled)
        XCTAssertTrue(gate.cancelTransition(transition))
        let reopened = gate.acquire(for: session)
        XCTAssertNotNil(reopened)
        if let reopened { gate.release(reopened) }
    }

    func testDrainTimeoutCanSafelyReopenExactPreviousSession() async throws {
        let session = makeSession(seed: "timeout", generation: 5)
        let gate = JournalSessionMutationGate(currentSession: session)
        let acquiredAdmission = gate.acquire(for: session)
        let admission = try XCTUnwrap(acquiredAdmission)
        let closedTransition = gate.closeAdmission(for: session)
        let transition = try XCTUnwrap(closedTransition)

        let waitOutcome = await gate.waitUntilDrained(
            for: transition,
            timeout: .milliseconds(20)
        )
        let didCancel = gate.cancelTransition(transition)
        let reopened = gate.acquire(for: session)
        XCTAssertEqual(waitOutcome, .timedOut)
        XCTAssertTrue(didCancel)
        XCTAssertNotNil(reopened)

        if let reopened { gate.release(reopened) }
        gate.release(admission)
    }

    func testStaleTransitionCancellationCannotReopenNewerClosedGate() async throws {
        let session = makeSession(seed: "stale-cancel", generation: 6)
        let gate = JournalSessionMutationGate(currentSession: session)
        let staleValue = gate.closeAdmission(for: session)
        let stale = try XCTUnwrap(staleValue)
        let currentValue = gate.closeAdmission(for: session)
        let current = try XCTUnwrap(currentValue)

        let staleDidCancel = gate.cancelTransition(stale)
        let admissionWhileClosed = gate.acquire(for: session)
        let currentDidCancel = gate.cancelTransition(current)
        let reopened = gate.acquire(for: session)
        XCTAssertFalse(staleDidCancel)
        XCTAssertNil(admissionWhileClosed)
        XCTAssertTrue(currentDidCancel)
        XCTAssertNotNil(reopened)
        if let reopened { gate.release(reopened) }
    }

    private func makeSession(seed: String, generation: UInt64) -> JournalRepositorySessionID {
        let rootID = JournalRootID(identityMaterial: seed)
        return try! JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: rootID.opaqueValue,
            repositoryInstanceID: UUID(),
            generation: generation
        )
    }
}

private actor GateDrainFlag {
    private(set) var isDrained = false

    func markDrained() {
        isDrained = true
    }
}

private actor GateWaitEntryBarrier {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var hasWaiter = false

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            hasWaiter = true
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}
