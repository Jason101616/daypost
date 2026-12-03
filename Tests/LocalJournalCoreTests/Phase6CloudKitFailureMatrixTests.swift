import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase6CloudKitFailureMatrixTests: XCTestCase {
    func testTransientFailuresScheduleBoundedBackoffAndCannotBusyLoop() {
        let failures: [SyncTransportFailure] = [
            .networkUnavailable,
            .networkFailure,
            .serviceUnavailable,
            .zoneBusy,
            .partialFailure,
        ]

        for failure in failures {
            let decision = JournalCloudKitFailurePolicy.decision(
                for: failure,
                currentTick: 100,
                attempt: 4,
                requestedJitterTicks: 99
            )

            XCTAssertEqual(
                decision.disposition,
                .retryScheduled(notBeforeTick: 116),
                "Unexpected retry policy for \(failure)"
            )
            XCTAssertEqual(decision.outboxAction, .retain)
            XCTAssertTrue(decision.preservesLocalCommit)
            XCTAssertFalse(decision.acknowledgementAllowed)
            XCTAssertEqual(decision.generationAction, .continueCurrent)
            XCTAssertEqual(decision.userStatus, .retryScheduled)
            XCTAssertFalse(decision.permitsImmediateRetry(at: 100))
            XCTAssertTrue(decision.permitsImmediateRetry(at: 116))
        }
    }

    func testRateLimitRespectsRetryAfterAndAddsOnlyBoundedJitter() {
        let decision = JournalCloudKitFailurePolicy.decision(
            for: .requestRateLimited(retryAfterTicks: 37),
            currentTick: 500,
            attempt: 1,
            requestedJitterTicks: 1_000
        )

        XCTAssertEqual(
            decision.disposition,
            .retryScheduled(notBeforeTick: 545)
        )
        XCTAssertFalse(decision.permitsImmediateRetry(at: 544))
        XCTAssertTrue(decision.permitsImmediateRetry(at: 545))
        XCTAssertEqual(decision.outboxAction, .retain)
        XCTAssertFalse(decision.acknowledgementAllowed)
    }

    func testTokenExpirationRequiresDelayedRefetchWithoutDiscardingLocalState() {
        let decision = JournalCloudKitFailurePolicy.decision(
            for: .changeTokenExpired,
            currentTick: 80,
            attempt: 2,
            requestedJitterTicks: 3
        )

        XCTAssertEqual(
            decision.disposition,
            .tokenRefetchRequired(notBeforeTick: 84)
        )
        XCTAssertEqual(decision.outboxAction, .retain)
        XCTAssertTrue(decision.preservesLocalCommit)
        XCTAssertFalse(decision.acknowledgementAllowed)
        XCTAssertEqual(decision.generationAction, .continueCurrent)
        XCTAssertEqual(decision.userStatus, .retryScheduled)
        XCTAssertFalse(decision.permitsImmediateRetry(at: 83))
    }

    func testTerminalFailureMatrixRetainsOutboxAndMapsTruthfulState() {
        let cases: [(
            failure: SyncTransportFailure,
            disposition: SyncRetryDisposition,
            generation: JournalCloudKitGenerationAction,
            status: JournalRemoteDurabilityStatus
        )] = [
            (.quotaExceeded, .quotaBlocked, .continueCurrent, .quotaBlocked),
            (.notAuthenticated, .accountActionRequired, .stopCurrent, .accountActionRequired),
            (.accountTemporarilyUnavailable, .accountActionRequired, .stopCurrent, .accountActionRequired),
            (.restricted, .accountActionRequired, .stopCurrent, .accountActionRequired),
            (.zoneNotFound, .remoteResetRequired, .continueCurrent, .remoteResetRequired),
            (.userDeletedZone, .remoteResetRequired, .continueCurrent, .remoteResetRequired),
            (.serverRecordChanged, .quarantined, .continueCurrent, .quarantined),
            (.limitExceeded, .quarantined, .continueCurrent, .quarantined),
            (.assetNotAvailable, .quarantined, .continueCurrent, .quarantined),
            (.missingStagedFile, .quarantined, .continueCurrent, .quarantined),
            (.unknown(code: "ckError.424242"), .quarantined, .continueCurrent, .quarantined),
        ]

        for testCase in cases {
            let decision = JournalCloudKitFailurePolicy.decision(
                for: testCase.failure,
                currentTick: 700,
                attempt: 1,
                requestedJitterTicks: 4
            )

            XCTAssertEqual(decision.disposition, testCase.disposition)
            XCTAssertEqual(decision.generationAction, testCase.generation)
            XCTAssertEqual(decision.userStatus, testCase.status)
            XCTAssertEqual(decision.outboxAction, .retain)
            XCTAssertTrue(decision.preservesLocalCommit)
            XCTAssertFalse(decision.acknowledgementAllowed)
            XCTAssertFalse(decision.permitsImmediateRetry(at: UInt64.max))
        }
    }

    func testEveryFailureCallbackRetainsOutboxAndNeverCreatesAnEarlyACK() throws {
        let fixture = try makeFixture()
        let failures: [SyncTransportFailure] = [
            .networkUnavailable,
            .networkFailure,
            .serviceUnavailable,
            .requestRateLimited(retryAfterTicks: 9),
            .zoneBusy,
            .partialFailure,
            .changeTokenExpired,
            .serverRecordChanged,
            .quotaExceeded,
            .notAuthenticated,
            .accountTemporarilyUnavailable,
            .restricted,
            .zoneNotFound,
            .userDeletedZone,
            .limitExceeded,
            .assetNotAvailable,
            .missingStagedFile,
            .unknown(code: "ckError.999"),
        ]

        for failure in failures {
            let result = RemoteRecordResult(
                binding: fixture.binding,
                callbackAccountGeneration: fixture.generation,
                attempt: fixture.attempt.attempt,
                leaseToken: fixture.attempt.leaseToken,
                outcome: .failure(failure)
            )
            let callback = JournalCloudKitFailurePolicy.callbackDecision(
                for: result,
                expectedBinding: fixture.binding,
                expectedAttempt: fixture.attempt,
                currentGeneration: fixture.generation,
                currentTick: 1_000,
                requestedJitterTicks: 0
            )

            guard case .failure(let decision) = callback else {
                return XCTFail("Failure callback produced \(callback)")
            }
            XCTAssertEqual(decision.failure, failure)
            XCTAssertEqual(decision.outboxAction, .retain)
            XCTAssertTrue(decision.preservesLocalCommit)
            XCTAssertFalse(decision.acknowledgementAllowed)
        }
    }

    func testSuccessRequiresPreparedExactAttemptAndExactRecordBinding() throws {
        let fixture = try makeFixture()
        let success = RemoteRecordResult(
            binding: fixture.binding,
            callbackAccountGeneration: fixture.generation,
            attempt: fixture.attempt.attempt,
            leaseToken: fixture.attempt.leaseToken,
            outcome: .success
        )

        XCTAssertEqual(
            JournalCloudKitFailurePolicy.callbackDecision(
                for: success,
                expectedBinding: fixture.binding,
                expectedAttempt: nil,
                currentGeneration: fixture.generation,
                currentTick: 1,
                requestedJitterTicks: 0
            ),
            .rejected(.noActiveAttempt)
        )

        let wrongBinding = try SyncRecordBinding(
            component: fixture.binding.component,
            opaqueRecordName: "opaque-record-wrong-name",
            accountGeneration: fixture.generation
        )
        let wrongRecordResult = RemoteRecordResult(
            binding: wrongBinding,
            callbackAccountGeneration: fixture.generation,
            attempt: fixture.attempt.attempt,
            leaseToken: fixture.attempt.leaseToken,
            outcome: .success
        )
        XCTAssertEqual(
            JournalCloudKitFailurePolicy.callbackDecision(
                for: wrongRecordResult,
                expectedBinding: fixture.binding,
                expectedAttempt: fixture.attempt,
                currentGeneration: fixture.generation,
                currentTick: 1,
                requestedJitterTicks: 0
            ),
            .rejected(.recordBindingMismatch)
        )

        let wrongAttemptResult = RemoteRecordResult(
            binding: fixture.binding,
            callbackAccountGeneration: fixture.generation,
            attempt: fixture.attempt.attempt + 1,
            leaseToken: fixture.attempt.leaseToken,
            outcome: .success
        )
        XCTAssertEqual(
            JournalCloudKitFailurePolicy.callbackDecision(
                for: wrongAttemptResult,
                expectedBinding: fixture.binding,
                expectedAttempt: fixture.attempt,
                currentGeneration: fixture.generation,
                currentTick: 1,
                requestedJitterTicks: 0
            ),
            .rejected(.staleAttempt)
        )

        XCTAssertEqual(
            JournalCloudKitFailurePolicy.callbackDecision(
                for: success,
                expectedBinding: fixture.binding,
                expectedAttempt: fixture.attempt,
                currentGeneration: fixture.generation,
                currentTick: 1,
                requestedJitterTicks: 0
            ),
            .acknowledge(fixture.binding.component)
        )
    }

    func testAccountGenerationFenceRejectsSuccessAndFailureBeforeMutation() throws {
        let fixture = try makeFixture()
        let staleGeneration = try SyncAccountGeneration(
            fixture.generation.rawValue + 1
        )

        for outcome: RemoteRecordOutcome in [
            .success,
            .failure(.accountTemporarilyUnavailable),
        ] {
            let stale = RemoteRecordResult(
                binding: fixture.binding,
                callbackAccountGeneration: staleGeneration,
                attempt: fixture.attempt.attempt,
                leaseToken: fixture.attempt.leaseToken,
                outcome: outcome
            )

            XCTAssertEqual(
                JournalCloudKitFailurePolicy.callbackDecision(
                    for: stale,
                    expectedBinding: fixture.binding,
                    expectedAttempt: fixture.attempt,
                    currentGeneration: fixture.generation,
                    currentTick: 1,
                    requestedJitterTicks: 0
                ),
                .rejected(.staleAccountGeneration)
            )
        }
    }

    func testFailureDecisionSurvivesRestartWithoutChangingItsSchedule() throws {
        let original = JournalCloudKitFailurePolicy.decision(
            for: .requestRateLimited(retryAfterTicks: 25),
            currentTick: 10_000,
            attempt: 3,
            requestedJitterTicks: 7
        )

        let encoded = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(
            JournalCloudKitFailureDecision.self,
            from: encoded
        )

        XCTAssertEqual(restored, original)
        XCTAssertFalse(restored.permitsImmediateRetry(at: 10_031))
        XCTAssertTrue(restored.permitsImmediateRetry(at: 10_032))
    }

    func testRetryTickOverflowSaturatesInsteadOfWrappingIntoABusyLoop() {
        let decision = JournalCloudKitFailurePolicy.decision(
            for: .requestRateLimited(retryAfterTicks: 50),
            currentTick: UInt64.max - 10,
            attempt: UInt32.max,
            requestedJitterTicks: 8
        )

        XCTAssertEqual(
            decision.disposition,
            .retryScheduled(notBeforeTick: UInt64.max)
        )
        XCTAssertFalse(decision.permitsImmediateRetry(at: UInt64.max - 1))
        XCTAssertFalse(decision.permitsImmediateRetry(at: UInt64.max))
    }

    private func makeFixture() throws -> (
        generation: SyncAccountGeneration,
        binding: SyncRecordBinding,
        attempt: SyncSendAttemptIdentity
    ) {
        let generation = try SyncAccountGeneration(9)
        let component = try SyncComponentID(
            kind: .eventEnvelope,
            logicalDigest: String(repeating: "a", count: 64)
        )
        let binding = try SyncRecordBinding(
            component: component,
            opaqueRecordName: "opaque-record-exact",
            accountGeneration: generation
        )
        let attempt = SyncSendAttemptIdentity(
            attempt: 3,
            leaseToken: SyncAttemptLeaseToken(
                UUID(uuidString: "60000000-0000-4000-8000-000000000001")!
            )
        )
        return (generation, binding, attempt)
    }
}
