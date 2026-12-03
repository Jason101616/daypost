import Foundation
import XCTest
@testable import LocalJournalCore

final class JournalWritingSetupRetryPolicyTests: XCTestCase {
    private typealias Policy = JournalWritingSetupRetryPolicy

    func testRetryLadderStepsThroughTheDelaysAndThenStops() {
        var attempt = 0
        var delays: [UInt64] = []
        while let retry = Policy.nextRetry(
            attempt: attempt,
            isWaitingForICloud: false,
            isWriterBuildPending: false
        ) {
            delays.append(retry.delaySeconds)
            attempt = retry.nextAttempt
            XCTAssertLessThan(delays.count, 20, "ladder never ended")
        }
        XCTAssertEqual(delays, [15, 30, 60, 120, 300])
    }

    func testICloudWaitAndPendingWriterBuildKeepRetryingAtTheSlowestStep() {
        for (waiting, pending) in [(true, false), (false, true), (true, true)] {
            for attempt in [5, 6, 50] {
                let retry = Policy.nextRetry(
                    attempt: attempt,
                    isWaitingForICloud: waiting,
                    isWriterBuildPending: pending
                )
                XCTAssertEqual(retry?.delaySeconds, 300)
                XCTAssertEqual(retry?.nextAttempt, 5)
            }
        }
    }

    func testNegativeAttemptIsTreatedAsTheFirstStep() {
        let retry = Policy.nextRetry(
            attempt: -3,
            isWaitingForICloud: false,
            isWriterBuildPending: false
        )
        XCTAssertEqual(retry, Policy.Retry(delaySeconds: 15, nextAttempt: 1))
    }

    private func stalledInputs() -> Policy.WatchdogInputs {
        Policy.WatchdogInputs(
            canMutateJournal: false,
            isLoadingJournal: false,
            isICloudJournalUnavailable: false,
            hasProductionAccessController: true,
            isPreparationPassRunning: false,
            isRetryScheduled: false,
            isUpdatingProductionAccess: false,
            hasBlockers: false
        )
    }

    func testWatchdogStartsAPassWhenWritingIsOffAndNothingIsWorkingOnIt() {
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(
            Policy.watchdogShouldStartPass(stalledInputs(), lastStart: nil, now: now)
        )
    }

    func testWatchdogStaysQuietWhenAnyReasonExplainsOrCoversTheStall() {
        let now = Date(timeIntervalSince1970: 1_000)
        let mutations: [(String, (inout Policy.WatchdogInputs) -> Void)] = [
            ("writing already on", { $0.canMutateJournal = true }),
            ("journal loading", { $0.isLoadingJournal = true }),
            ("icloud unavailable", { $0.isICloudJournalUnavailable = true }),
            ("no controller", { $0.hasProductionAccessController = false }),
            ("pass running", { $0.isPreparationPassRunning = true }),
            ("retry scheduled", { $0.isRetryScheduled = true }),
            ("access updating", { $0.isUpdatingProductionAccess = true }),
            ("blocker explains it", { $0.hasBlockers = true }),
        ]
        for (name, mutate) in mutations {
            var inputs = stalledInputs()
            mutate(&inputs)
            XCTAssertFalse(
                Policy.watchdogShouldStartPass(inputs, lastStart: nil, now: now),
                name
            )
        }
    }

    func testWatchdogStartsAtMostOncePerInterval() {
        let start = Date(timeIntervalSince1970: 1_000)
        let inputs = stalledInputs()
        XCTAssertFalse(Policy.watchdogShouldStartPass(
            inputs, lastStart: start, now: start.addingTimeInterval(59)
        ))
        XCTAssertTrue(Policy.watchdogShouldStartPass(
            inputs, lastStart: start, now: start.addingTimeInterval(60)
        ))
    }
}
