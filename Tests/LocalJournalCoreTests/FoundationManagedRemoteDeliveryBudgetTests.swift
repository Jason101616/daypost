import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationManagedRemoteDeliveryBudgetTests: XCTestCase {
    func testClaimBatchEnforcesRecordEncodedAndMediaBudgetsWithoutLeasingRemainder()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "three-budgets")
        defer { fixture.remove() }
        let specs = [
            fixture.spec(index: 0, kind: .text, encoded: 60, media: 0, at: 10),
            fixture.spec(index: 1, kind: .text, encoded: 60, media: 0, at: 20),
            fixture.spec(index: 2, kind: .media, encoded: 40, media: 30, at: 30),
            fixture.spec(index: 3, kind: .media, encoded: 40, media: 30, at: 40),
        ]
        let store = try await fixture.seed(specs)
        let batch = try await fixture.claim(
            store,
            now: 100,
            limits: .init(
                maximumRecordCount: 3,
                maximumEncodedBytes: 160,
                maximumMediaBytes: 30,
                maximumConsecutiveTextRecords: 2
            )
        )

        XCTAssertNil(batch.blocker)
        XCTAssertEqual(batch.changes.count, 3)
        XCTAssertEqual(
            batch.changes.reduce(0) {
                $0 + fixture.requiredSpec($1, in: specs).encodedByteCount
            },
            160
        )
        XCTAssertEqual(
            batch.changes.reduce(0) {
                $0 + fixture.requiredSpec($1, in: specs).mediaByteCount
            },
            30
        )
        XCTAssertEqual(batch.snapshot.pendingRecordCount, 1)
        XCTAssertEqual(batch.snapshot.leasedRecordCount, 3)
        XCTAssertEqual(batch.snapshot.acknowledgedRecordCount, 0)
        XCTAssertEqual(batch.snapshot.terminalRecordCount, 0)
        XCTAssertEqual(batch.snapshot.pendingEncodedBytes, 40)
        XCTAssertEqual(batch.snapshot.pendingMediaBytes, 30)
        XCTAssertEqual(batch.snapshot.totalClaimAttempts, 3)
        XCTAssertEqual(batch.snapshot.retryAttemptCount, 0)
        await store.close()
    }

    func testNewerTextPrecedesOlderMediaAndPersistentFairnessSurvivesRestart()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "text-fairness")
        defer { fixture.remove() }
        let media = fixture.spec(index: 0, kind: .media, encoded: 20, media: 10, at: 10)
        let texts = [
            fixture.spec(index: 1, kind: .text, encoded: 20, media: 0, at: 20),
            fixture.spec(index: 2, kind: .text, encoded: 20, media: 0, at: 30),
            fixture.spec(index: 3, kind: .text, encoded: 20, media: 0, at: 40),
        ]
        let specs = [media] + texts
        let limits = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 1,
            maximumEncodedBytes: 20,
            maximumMediaBytes: 10,
            maximumConsecutiveTextRecords: 2
        )
        var store = try await fixture.seed(specs)
        var order: [String] = []

        for index in 0..<4 {
            let batch = try await fixture.claim(store, now: 100 + Int64(index), limits: limits)
            XCTAssertNil(batch.blocker)
            let change = try XCTUnwrap(batch.changes.only)
            order.append(change.logicalDigest)
            _ = try await store.applyRemoteDeliveryResults([
                fixture.success(change, at: 200 + Int64(index)),
            ])
            if index == 1 {
                await store.close()
                store = try await JournalManagedStore.open(at: fixture.databaseURL)
            }
        }

        XCTAssertEqual(
            order,
            [texts[0].logicalDigest, texts[1].logicalDigest,
             media.logicalDigest, texts[2].logicalDigest]
        )
        let final = try await fixture.claim(store, now: 500, limits: limits)
        XCTAssertTrue(final.changes.isEmpty)
        XCTAssertEqual(final.snapshot.acknowledgedRecordCount, 4)
        XCTAssertEqual(final.snapshot.totalClaimAttempts, 4)
        XCTAssertEqual(final.snapshot.retryAttemptCount, 0)
        await store.close()
    }

    func testOversizedComponentBlocksHonestlyWithoutAttemptOrMetricDrift()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "oversized")
        defer { fixture.remove() }
        let oversized = fixture.spec(
            index: 0, kind: .media, encoded: 101, media: 81, at: 10
        )
        let limits = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 2,
            maximumEncodedBytes: 100,
            maximumMediaBytes: 80,
            maximumConsecutiveTextRecords: 2
        )
        var store = try await fixture.seed([oversized])

        for restart in [false, true] {
            if restart {
                await store.close()
                store = try await JournalManagedStore.open(at: fixture.databaseURL)
            }
            let batch = try await fixture.claim(store, now: 100, limits: limits)
            XCTAssertTrue(batch.changes.isEmpty)
            let blocker = try XCTUnwrap(batch.blocker)
            XCTAssertEqual(blocker.changeID, oversized.changeID)
            XCTAssertEqual(blocker.logicalDigest, oversized.logicalDigest)
            XCTAssertEqual(blocker.encodedByteCount, 101)
            XCTAssertEqual(blocker.mediaByteCount, 81)
            XCTAssertEqual(batch.snapshot.pendingRecordCount, 1)
            XCTAssertEqual(batch.snapshot.leasedRecordCount, 0)
            XCTAssertEqual(batch.snapshot.totalClaimAttempts, 0)
            XCTAssertEqual(batch.snapshot.retryAttemptCount, 0)
            XCTAssertEqual(batch.snapshot.acknowledgedEncodedBytes, 0)
            XCTAssertEqual(batch.snapshot.acknowledgedMediaBytes, 0)
        }
        await store.close()
    }

    func testSeventyTwoHourMixedBacklogRestartsAndDrainsExactlyOnceInBoundedBatches()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "72-hour")
        defer { fixture.remove() }
        let duration: Int64 = 259_200_000
        let specs = (0..<12).map { index in
            fixture.spec(
                index: index,
                kind: index.isMultiple(of: 2) ? .text : .media,
                encoded: index.isMultiple(of: 2) ? 60 : 70,
                media: index.isMultiple(of: 2) ? 0 : 50,
                at: Int64(index) * duration / 11
            )
        }
        let limits = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 3,
            maximumEncodedBytes: 210,
            maximumMediaBytes: 80,
            maximumConsecutiveTextRecords: 2
        )
        var store = try await fixture.seed(specs)
        await store.close()
        store = try await JournalManagedStore.open(at: fixture.databaseURL)

        var sent = Set<String>()
        var iteration: Int64 = 0
        while true {
            let batch = try await fixture.claim(
                store, now: duration + iteration, limits: limits
            )
            XCTAssertNil(batch.blocker)
            guard !batch.changes.isEmpty else {
                XCTAssertEqual(batch.snapshot.pendingRecordCount, 0)
                XCTAssertEqual(batch.snapshot.leasedRecordCount, 0)
                XCTAssertEqual(batch.snapshot.acknowledgedRecordCount, specs.count)
                XCTAssertEqual(
                    batch.snapshot.totalClaimAttempts,
                    Int64(specs.count)
                )
                XCTAssertEqual(batch.snapshot.retryAttemptCount, 0)
                XCTAssertEqual(
                    batch.snapshot.acknowledgedEncodedBytes,
                    specs.reduce(0) { $0 + $1.encodedByteCount }
                )
                XCTAssertEqual(
                    batch.snapshot.acknowledgedMediaBytes,
                    specs.reduce(0) { $0 + $1.mediaByteCount }
                )
                break
            }
            XCTAssertLessThanOrEqual(batch.changes.count, 3)
            XCTAssertLessThanOrEqual(
                batch.changes.reduce(0) {
                    $0 + fixture.requiredSpec($1, in: specs).encodedByteCount
                },
                210
            )
            XCTAssertLessThanOrEqual(
                batch.changes.reduce(0) {
                    $0 + fixture.requiredSpec($1, in: specs).mediaByteCount
                },
                80
            )
            for change in batch.changes {
                XCTAssertTrue(sent.insert(change.recordName).inserted)
            }
            if iteration == 1 {
                await store.close()
                store = try await JournalManagedStore.open(at: fixture.databaseURL)
            }
            _ = try await store.applyRemoteDeliveryResults(
                batch.changes.map { fixture.success($0, at: duration + 100 + iteration) }
            )
            iteration += 1
            XCTAssertLessThan(iteration, 20, "bounded drain must terminate")
        }
        XCTAssertEqual(sent, Set(specs.map(\.recordName)))
        await store.close()
    }

    func testClaimAndApplyKillPointsPreserveExactDepthAndNoDuplicates()
        async throws
    {
        do {
            let fixture = try ManagedRemoteBudgetFixture(label: "claim-kill")
            defer { fixture.remove() }
            let specs = fixture.twoTextSpecs
            let store = try await fixture.seed(specs)
            do {
                _ = try await fixture.claim(
                    store, now: 100, limits: fixture.roomyLimits,
                    failurePoint: .beforeCommit
                )
                XCTFail("claim kill point must roll back")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .injectedRemoteDeliveryClaimFailure(.beforeCommit)
                )
            }
            let claimed = try await fixture.claim(
                store, now: 100, limits: fixture.roomyLimits
            )
            XCTAssertEqual(claimed.changes.count, 2)
            XCTAssertEqual(Set(claimed.changes.map(\.recordName)).count, 2)
            XCTAssertEqual(Set(claimed.changes.map(\.lease.attemptCount)), [1])
            XCTAssertEqual(claimed.snapshot.totalClaimAttempts, 2)
            XCTAssertEqual(claimed.snapshot.retryAttemptCount, 0)
            await store.close()
        }

        let points: [JournalManagedRemoteDeliveryResultTransactionPoint] = [
            .afterAcknowledgementBeforeOutboxTransition, .beforeCommit,
        ]
        for (index, point) in points.enumerated() {
            let fixture = try ManagedRemoteBudgetFixture(label: "apply-kill-\(index)")
            defer { fixture.remove() }
            let specs = fixture.twoTextSpecs
            var store = try await fixture.seed(specs)
            let first = try await fixture.claim(store, now: 100, limits: fixture.roomyLimits)
            do {
                _ = try await store.applyRemoteDeliveryResults(
                    first.changes.map { fixture.success($0, at: 110) },
                    failurePoint: point
                )
                XCTFail("apply kill point must roll back")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .injectedRemoteDeliveryResultFailure(point)
                )
            }
            await store.close()
            store = try await JournalManagedStore.open(at: fixture.databaseURL)
            let retry = try await fixture.claim(store, now: 151, limits: fixture.roomyLimits)
            XCTAssertEqual(Set(retry.changes.map(\.recordName)), Set(specs.map(\.recordName)))
            XCTAssertEqual(Set(retry.changes.map(\.lease.attemptCount)), [2])
            XCTAssertEqual(retry.snapshot.acknowledgedRecordCount, 0)
            XCTAssertEqual(retry.snapshot.leasedRecordCount, 2)
            XCTAssertEqual(retry.snapshot.totalClaimAttempts, 4)
            XCTAssertEqual(retry.snapshot.retryAttemptCount, 2)
            _ = try await store.applyRemoteDeliveryResults(
                retry.changes.map { fixture.success($0, at: 160) }
            )
            let final = try await fixture.claim(store, now: 161, limits: fixture.roomyLimits)
            XCTAssertTrue(final.changes.isEmpty)
            XCTAssertEqual(final.snapshot.acknowledgedRecordCount, 2)
            XCTAssertEqual(final.snapshot.totalClaimAttempts, 4)
            XCTAssertEqual(final.snapshot.retryAttemptCount, 2)
            await store.close()
        }
    }

    func testPartialRetryMetricsAreExactAcrossRestartAndFinalAcknowledgement()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "partial-metrics")
        defer { fixture.remove() }
        let text = fixture.spec(index: 0, kind: .text, encoded: 100, media: 0, at: 10)
        let media = fixture.spec(index: 1, kind: .media, encoded: 150, media: 120, at: 20)
        var store = try await fixture.seed([text, media])
        let first = try await fixture.claim(store, now: 100, limits: fixture.roomyLimits)
        let textChange = try XCTUnwrap(first.changes.first { $0.logicalDigest == text.logicalDigest })
        let mediaChange = try XCTUnwrap(first.changes.first { $0.logicalDigest == media.logicalDigest })
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(textChange, at: 110),
            .init(
                change: mediaChange,
                disposition: .retryable(
                    failure: .networkUnavailable,
                    nextAttemptAtMilliseconds: 500
                ),
                observedAtMilliseconds: 111
            ),
        ])
        await store.close()
        store = try await JournalManagedStore.open(at: fixture.databaseURL)

        let beforeRetry = try await fixture.claim(store, now: 499, limits: fixture.roomyLimits)
        XCTAssertTrue(beforeRetry.changes.isEmpty)
        XCTAssertEqual(beforeRetry.snapshot.pendingRecordCount, 1)
        XCTAssertEqual(beforeRetry.snapshot.acknowledgedRecordCount, 1)
        XCTAssertEqual(beforeRetry.snapshot.pendingEncodedBytes, 150)
        XCTAssertEqual(beforeRetry.snapshot.pendingMediaBytes, 120)
        XCTAssertEqual(beforeRetry.snapshot.totalClaimAttempts, 2)
        XCTAssertEqual(beforeRetry.snapshot.retryAttemptCount, 1)
        XCTAssertEqual(beforeRetry.snapshot.acknowledgedEncodedBytes, 100)
        XCTAssertEqual(beforeRetry.snapshot.acknowledgedMediaBytes, 0)

        let retry = try await fixture.claim(store, now: 500, limits: fixture.roomyLimits)
        XCTAssertEqual(retry.changes.map(\.logicalDigest), [media.logicalDigest])
        XCTAssertEqual(retry.snapshot.totalClaimAttempts, 3)
        XCTAssertEqual(retry.snapshot.retryAttemptCount, 1)
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(try XCTUnwrap(retry.changes.only), at: 510),
        ])
        let final = try await fixture.claim(store, now: 511, limits: fixture.roomyLimits)
        XCTAssertEqual(final.snapshot.pendingRecordCount, 0)
        XCTAssertEqual(final.snapshot.acknowledgedRecordCount, 2)
        XCTAssertEqual(final.snapshot.totalClaimAttempts, 3)
        XCTAssertEqual(final.snapshot.retryAttemptCount, 1)
        XCTAssertEqual(final.snapshot.acknowledgedEncodedBytes, 250)
        XCTAssertEqual(final.snapshot.acknowledgedMediaBytes, 120)
        await store.close()
    }

    func testCanonicalSaveAndRequiredRemoteIntentCommitAtomicallyOrBothRollBack()
        async throws
    {
        for point in [JournalManagedTransactionPoint.afterSyncOutbox, .beforeCommit] {
            let fixture = try ManagedRemoteBudgetFixture(label: "atomic-red-\(point.rawValue)")
            defer { fixture.remove() }
            let spec = fixture.spec(index: 0, kind: .text, encoded: 64, media: 0, at: 10)
            let store = try await fixture.createStore()
            do {
                _ = try await store.apply(
                    fixture.mutation(for: spec),
                    failurePoint: point,
                    remoteRequirements: [fixture.requirement(for: spec)]
                )
                XCTFail("canonical save and remote intent must roll back together")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .injectedTransactionFailure(point)
                )
            }
            let counts = try await store.counts()
            XCTAssertEqual(counts.operations, 0)
            XCTAssertEqual(counts.syncOutboxItems, 0)
            let empty = try await fixture.claim(store, now: 100, limits: fixture.roomyLimits)
            XCTAssertTrue(empty.changes.isEmpty)
            XCTAssertEqual(empty.snapshot.pendingRecordCount, 0)
            XCTAssertEqual(empty.snapshot.totalClaimAttempts, 0)
            await store.close()
            XCTAssertEqual(try sqliteCount(fixture.databaseURL, "remote_required_components"), 0)
        }

        let fixture = try ManagedRemoteBudgetFixture(label: "atomic-green")
        defer { fixture.remove() }
        let spec = fixture.spec(index: 0, kind: .text, encoded: 64, media: 0, at: 10)
        var store = try await fixture.createStore()
        let requirement = fixture.requirement(for: spec)
        _ = try await store.apply(
            fixture.mutation(for: spec),
            failurePoint: nil,
            remoteRequirements: [requirement]
        )
        let counts = try await store.counts()
        XCTAssertEqual(counts.operations, 1)
        XCTAssertEqual(counts.syncOutboxItems, 1)
        await store.close()
        XCTAssertEqual(try sqliteCount(fixture.databaseURL, "remote_required_components"), 1)
        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let registration = try await store.registerRequiredRemoteComponents(
            [requirement]
        )
        XCTAssertEqual(
            registration,
            .alreadyCommitted,
            "post-save registration must not be needed to fill an intent hole"
        )
        let batch = try await fixture.claim(store, now: 100, limits: fixture.roomyLimits)
        XCTAssertEqual(batch.changes.map(\.logicalDigest), [spec.logicalDigest])
        XCTAssertEqual(batch.snapshot.leasedRecordCount, 1)
        await store.close()
    }

    func testSameOperationSubsetLeasesAcceptOlderFinalCallbackWithoutAggregateOverwrite()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "subset-lease")
        defer { fixture.remove() }
        let first = fixture.spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10)
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        let limits = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 1,
            maximumEncodedBytes: 1_024,
            maximumMediaBytes: 1_024,
            maximumConsecutiveTextRecords: 8
        )
        let store = try await fixture.seedSameOperation([first, second])
        let olderBatch = try await fixture.claim(store, now: 100, limits: limits)
        let older = try XCTUnwrap(olderBatch.changes.only)
        let newerBatch = try await fixture.claim(store, now: 101, limits: limits)
        let newer = try XCTUnwrap(newerBatch.changes.only)
        XCTAssertNotEqual(older.lease.token, newer.lease.token)

        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(newer, at: 110),
        ])
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(older, at: 111),
        ])

        let final = try await fixture.claim(store, now: 112, limits: limits)
        XCTAssertTrue(final.changes.isEmpty)
        XCTAssertEqual(final.snapshot.pendingRecordCount, 0)
        XCTAssertEqual(final.snapshot.leasedRecordCount, 0)
        XCTAssertEqual(final.snapshot.acknowledgedRecordCount, 2)
        await store.close()
    }

    func testSameOperationOlderSubsetRetryDoesNotDependOnNewerAggregateToken()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "subset-retry")
        defer { fixture.remove() }
        let first = fixture.spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10)
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        let limits = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 1,
            maximumEncodedBytes: 1_024,
            maximumMediaBytes: 1_024,
            maximumConsecutiveTextRecords: 8
        )
        let store = try await fixture.seedSameOperation([first, second])
        let olderBatch = try await fixture.claim(store, now: 100, limits: limits)
        let older = try XCTUnwrap(olderBatch.changes.only)
        let newerBatch = try await fixture.claim(store, now: 101, limits: limits)
        let newer = try XCTUnwrap(newerBatch.changes.only)

        _ = try await store.applyRemoteDeliveryResults([
            .init(
                change: older,
                disposition: .retryable(
                    failure: .networkUnavailable,
                    nextAttemptAtMilliseconds: 500
                ),
                observedAtMilliseconds: 110
            ),
        ])
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(newer, at: 111),
        ])
        let retryBatch = try await fixture.claim(store, now: 500, limits: limits)
        let retry = try XCTUnwrap(retryBatch.changes.only)
        XCTAssertEqual(retry.logicalDigest, older.logicalDigest)
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(retry, at: 501),
        ])
        let final = try await fixture.claim(store, now: 502, limits: limits)
        XCTAssertEqual(final.snapshot.acknowledgedRecordCount, 2)
        XCTAssertTrue(final.changes.isEmpty)
        await store.close()
    }

    func testBudgetMixedReadinessHandsOffToLegacyClaimWithoutCountMismatch()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "budget-legacy-interop")
        defer { fixture.remove() }
        let first = fixture.spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10)
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        let oneRecord = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 1,
            maximumEncodedBytes: 1_024,
            maximumMediaBytes: 1_024,
            maximumConsecutiveTextRecords: 8
        )
        let store = try await fixture.seedSameOperation([first, second])
        let firstBatch = try await fixture.claim(store, now: 100, limits: oneRecord)
        let deferred = try XCTUnwrap(firstBatch.changes.only)
        _ = try await store.applyRemoteDeliveryResults([
            .init(
                change: deferred,
                disposition: .retryable(
                    failure: .networkUnavailable,
                    nextAttemptAtMilliseconds: 500
                ),
                observedAtMilliseconds: 101
            ),
        ])

        let immediate = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: fixture.engineGeneration,
            nowMilliseconds: 102,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertEqual(immediate.count, 1)
        XCTAssertNotEqual(immediate.only?.logicalDigest, deferred.logicalDigest)
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(try XCTUnwrap(immediate.only), at: 103),
        ])

        let tooEarly = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: fixture.engineGeneration,
            nowMilliseconds: 499,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertTrue(tooEarly.isEmpty)
        let retry = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: fixture.engineGeneration,
            nowMilliseconds: 500,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertEqual(retry.map(\.logicalDigest), [deferred.logicalDigest])
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(try XCTUnwrap(retry.only), at: 501),
        ])
        let aggregate = try await store.remoteDeliveryStatus(
            changeID: first.changeID
        )
        XCTAssertEqual(aggregate?.state, .acknowledged)
        await store.close()
    }

    func testSameOperationMultiResultOrderCannotChooseAggregateLeaseAuthority()
        async throws
    {
        for reverse in [false, true] {
            let fixture = try ManagedRemoteBudgetFixture(
                label: "subset-result-order-\(reverse)"
            )
            defer { fixture.remove() }
            let first = fixture.spec(
                index: 0, kind: .text, encoded: 40, media: 0, at: 10
            )
            let second = fixture.sibling(
                of: first, index: 1, kind: .text, encoded: 50, media: 0
            )
            let limits = JournalManagedRemoteDeliveryLimits(
                maximumRecordCount: 1,
                maximumEncodedBytes: 1_024,
                maximumMediaBytes: 1_024,
                maximumConsecutiveTextRecords: 8
            )
            let store = try await fixture.seedSameOperation([first, second])
            let firstBatch = try await fixture.claim(store, now: 100, limits: limits)
            let firstChange = try XCTUnwrap(firstBatch.changes.only)
            let secondBatch = try await fixture.claim(store, now: 101, limits: limits)
            let secondChange = try XCTUnwrap(secondBatch.changes.only)
            let ordered = reverse
                ? [secondChange, firstChange]
                : [firstChange, secondChange]
            _ = try await store.applyRemoteDeliveryResults(
                ordered.map { fixture.success($0, at: 110) }
            )
            let final = try await fixture.claim(store, now: 111, limits: limits)
            XCTAssertEqual(final.snapshot.acknowledgedRecordCount, 2)
            XCTAssertTrue(final.changes.isEmpty)
            await store.close()
        }
    }

    func testTerminalSubsetDoesNotStrandOtherLeasedComponentCallback()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "terminal-subset")
        defer { fixture.remove() }
        let first = fixture.spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10)
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        let store = try await fixture.seedSameOperation([first, second])
        let batch = try await fixture.claim(
            store, now: 100, limits: fixture.roomyLimits
        )
        XCTAssertEqual(batch.changes.count, 2)
        let terminal = batch.changes[0]
        let success = batch.changes[1]

        _ = try await store.applyRemoteDeliveryResults([
            .init(
                change: terminal,
                disposition: .terminal(failure: .missingLocalAsset),
                observedAtMilliseconds: 110
            ),
        ])
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(success, at: 111),
        ])

        let final = try await fixture.claim(
            store, now: 112, limits: fixture.roomyLimits
        )
        XCTAssertTrue(final.changes.isEmpty)
        XCTAssertEqual(final.snapshot.terminalRecordCount, 1)
        XCTAssertEqual(final.snapshot.acknowledgedRecordCount, 1)
        await store.close()
    }

    func testForcedOversizedMediaReportsBlockerWithoutStarvingLaterText()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "oversized-fairness")
        defer { fixture.remove() }
        let firstText = fixture.spec(
            index: 0, kind: .text, encoded: 40, media: 0, at: 10
        )
        let oversizedMedia = fixture.spec(
            index: 1, kind: .media, encoded: 500, media: 400, at: 20
        )
        let laterText = fixture.spec(
            index: 2, kind: .text, encoded: 40, media: 0, at: 30
        )
        let limits = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 1,
            maximumEncodedBytes: 100,
            maximumMediaBytes: 100,
            maximumConsecutiveTextRecords: 1
        )
        let store = try await fixture.seed([firstText, oversizedMedia, laterText])
        let firstBatch = try await fixture.claim(store, now: 100, limits: limits)
        let first = try XCTUnwrap(firstBatch.changes.only)
        XCTAssertEqual(first.logicalDigest, firstText.logicalDigest)
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(first, at: 101),
        ])

        let next = try await fixture.claim(store, now: 102, limits: limits)
        XCTAssertEqual(next.blocker?.logicalDigest, oversizedMedia.logicalDigest)
        XCTAssertEqual(next.changes.map(\.logicalDigest), [laterText.logicalDigest])
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(try XCTUnwrap(next.changes.only), at: 103),
        ])
        let blocked = try await fixture.claim(store, now: 104, limits: limits)
        XCTAssertTrue(blocked.changes.isEmpty)
        XCTAssertEqual(blocked.blocker?.logicalDigest, oversizedMedia.logicalDigest)
        await store.close()
    }

    func testFixtureAcknowledgementTransitionsDeliveryMetricsExactly()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "fixture-ack-metrics")
        defer { fixture.remove() }
        let spec = fixture.spec(index: 0, kind: .text, encoded: 64, media: 0, at: 10)
        let store = try await fixture.seed([spec])
        _ = try await store.acknowledgeRemoteComponent(
            fixture.acknowledgement(for: spec, at: 100)
        )

        let batch = try await fixture.claim(
            store, now: 101, limits: fixture.roomyLimits
        )
        XCTAssertTrue(batch.changes.isEmpty)
        XCTAssertEqual(batch.snapshot.pendingRecordCount, 0)
        XCTAssertEqual(batch.snapshot.acknowledgedRecordCount, 1)
        XCTAssertEqual(batch.snapshot.acknowledgedEncodedBytes, 64)
        let aggregate = try await store.remoteDeliveryStatus(changeID: spec.changeID)
        XCTAssertEqual(aggregate?.state, .acknowledged)
        _ = try await store.verifyIntegrity()
        await store.close()
    }

    func testVersionSevenUnknownCostsFailClosedUntilExactReregistration()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "v7-unknown-cost")
        defer { fixture.remove() }
        let media = fixture.spec(
            index: 0, kind: .media, encoded: 500, media: 400, at: 10
        )
        var store = try await fixture.seed([media])
        await store.close()
        try downgradeRemoteDeliveryTablesToVersionSeven(fixture.databaseURL)
        store = try await JournalManagedStore.open(at: fixture.databaseURL)

        do {
            _ = try await fixture.claim(
                store,
                now: 100,
                limits: .init(
                    maximumRecordCount: 1,
                    maximumEncodedBytes: 1,
                    maximumMediaBytes: 0,
                    maximumConsecutiveTextRecords: 1
                )
            )
            XCTFail("unknown migrated delivery costs must fail closed")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .remoteRequirementMismatch
            )
        }

        let registration = try await store.registerRequiredRemoteComponents([
            fixture.requirement(for: media),
        ])
        XCTAssertEqual(registration, .committed)
        let claimed = try await fixture.claim(
            store, now: 101, limits: fixture.roomyLimits
        )
        XCTAssertEqual(claimed.changes.map(\.logicalDigest), [media.logicalDigest])
        XCTAssertEqual(claimed.changes.only?.deliveryClass, .media)
        XCTAssertEqual(claimed.changes.only?.encodedByteCount, 500)
        XCTAssertEqual(claimed.changes.only?.mediaByteCount, 400)
        await store.close()
    }

    func testVersionSevenPartialACKRetryMigrationNormalizesFinalComponentState()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "v7-partial-ack")
        defer { fixture.remove() }
        let first = fixture.spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10)
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        var store = try await fixture.seedSameOperation([first, second])
        _ = try await store.acknowledgeRemoteComponent(
            fixture.acknowledgement(for: first, at: 100)
        )
        await store.close()
        try downgradeRemoteDeliveryTablesToVersionSeven(fixture.databaseURL)
        try rawExecute(
            fixture.databaseURL,
            sql: """
            UPDATE sync_outbox
            SET state = 0, attempt_count = 1,
                next_attempt_at_ms = 200, last_error_class = 0,
                lease_account_scope_digest = '\(fixture.accountDigest)',
                lease_engine_generation = \(fixture.engineGeneration),
                lease_token = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
                lease_expires_at_ms = 150
            """
        )

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        _ = try await store.verifyIntegrity()
        let exactCosts = try await store.registerRequiredRemoteComponents([
            fixture.requirement(for: first),
            fixture.requirement(for: second),
        ])
        XCTAssertEqual(exactCosts, .committed)
        let batch = try await fixture.claim(
            store, now: 199, limits: fixture.roomyLimits
        )
        XCTAssertTrue(batch.changes.isEmpty)
        XCTAssertEqual(batch.snapshot.acknowledgedRecordCount, 1)
        XCTAssertEqual(batch.snapshot.pendingRecordCount, 1)
        await store.close()
    }

    func testVersionSevenMigrationReportsUnknownAttemptHistoryWithoutFabrication()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "v7-unknown-attempt-history")
        defer { fixture.remove() }
        let first = fixture.spec(
            index: 0, kind: .text, encoded: 40, media: 0, at: 10
        )
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        var store = try await fixture.seedSameOperation([first, second])
        let initial = try await fixture.claim(
            store, now: 100, limits: fixture.roomyLimits
        )
        XCTAssertEqual(initial.changes.count, 2)
        let firstChange = try XCTUnwrap(
            initial.changes.first { $0.logicalDigest == first.logicalDigest }
        )
        let secondChange = try XCTUnwrap(
            initial.changes.first { $0.logicalDigest == second.logicalDigest }
        )
        _ = try await store.applyRemoteDeliveryResults([
            fixture.success(firstChange, at: 101),
            .init(
                change: secondChange,
                disposition: .retryable(
                    failure: .networkUnavailable,
                    nextAttemptAtMilliseconds: 200
                ),
                observedAtMilliseconds: 101
            ),
        ])
        let secondAttempt = try await fixture.claim(
            store, now: 200, limits: fixture.roomyLimits
        )
        XCTAssertEqual(
            secondAttempt.changes.map(\.logicalDigest),
            [second.logicalDigest]
        )
        await store.close()

        try downgradeRemoteDeliveryTablesToVersionSeven(fixture.databaseURL)
        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let registration = try await store.registerRequiredRemoteComponents([
            fixture.requirement(for: first),
            fixture.requirement(for: second),
        ])
        XCTAssertEqual(registration, .committed)

        let postMigration = try await fixture.claim(
            store, now: 300, limits: fixture.roomyLimits
        )
        XCTAssertEqual(
            postMigration.changes.map(\.logicalDigest),
            [second.logicalDigest]
        )
        XCTAssertEqual(postMigration.snapshot.totalClaimAttempts, 1)
        XCTAssertEqual(postMigration.snapshot.retryAttemptCount, 1)
        XCTAssertEqual(
            postMigration.snapshot.unknownAttemptHistoryRecordCount,
            2
        )
        _ = try await store.verifyIntegrity()
        await store.close()
    }

    func testVersionSevenFullyAcknowledgedFixtureNormalizesAggregateAtMigration()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "v7-full-ack")
        defer { fixture.remove() }
        let first = fixture.spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10)
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        var store = try await fixture.seedSameOperation([first, second])
        _ = try await store.acknowledgeRemoteComponent(
            fixture.acknowledgement(for: first, at: 100)
        )
        _ = try await store.acknowledgeRemoteComponent(
            fixture.acknowledgement(for: second, at: 101)
        )
        await store.close()
        try downgradeRemoteDeliveryTablesToVersionSeven(fixture.databaseURL)
        try rawExecute(
            fixture.databaseURL,
            sql: """
            UPDATE sync_outbox
            SET state = 0, attempt_count = 0,
                next_attempt_at_ms = NULL, last_error_class = NULL,
                lease_account_scope_digest = NULL,
                lease_engine_generation = NULL, lease_token = NULL,
                lease_expires_at_ms = NULL
            """
        )

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        _ = try await store.verifyIntegrity()
        let aggregate = try await store.remoteDeliveryStatus(
            changeID: first.changeID
        )
        XCTAssertEqual(aggregate?.state, .acknowledged)
        let batch = try await fixture.claim(
            store, now: 200, limits: fixture.roomyLimits
        )
        XCTAssertTrue(batch.changes.isEmpty)
        XCTAssertEqual(batch.snapshot.acknowledgedRecordCount, 2)
        await store.close()
    }

    func testSchedulerAndCostRelationTamperingFailAtOpenBeforeClaimArithmetic()
        async throws
    {
        let cases: [(String, (ManagedRemoteBudgetFixture, BudgetSpec) -> String)] = [
            (
                "scheduler-overflow",
                { _, _ in
                    "UPDATE remote_delivery_scheduler SET consecutive_text_records = 9223372036854775807"
                }
            ),
            (
                "media-greater-than-encoded",
                { _, spec in
                    """
                    UPDATE remote_component_delivery
                    SET delivery_class = 1, encoded_byte_count = 10,
                        media_byte_count = 11
                    WHERE component_digest = '\(spec.logicalDigest)'
                    """
                }
            ),
        ]
        for (label, mutation) in cases {
            let fixture = try ManagedRemoteBudgetFixture(label: label)
            defer { fixture.remove() }
            let spec = fixture.spec(
                index: 0, kind: .text, encoded: 64, media: 0, at: 10
            )
            let store = try await fixture.seed([spec])
            await store.close()
            do {
                try rawExecute(fixture.databaseURL, sql: mutation(fixture, spec))
            } catch {
                // A schema-level rejection is stronger than the required
                // open-time integrity fence.
                continue
            }
            do {
                let reopened = try await JournalManagedStore.open(
                    at: fixture.databaseURL
                )
                await reopened.close()
                XCTFail("\(label) must fail before scheduling")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .integrityFailure(.operationOutboxCompleteness)
                )
            }
        }
    }

    func testAggregateRetryAndLeaseTamperingCannotDelayComponentTruth()
        async throws
    {
        for mode in ["retry", "lease"] {
            let fixture = try ManagedRemoteBudgetFixture(
                label: "aggregate-tamper-\(mode)"
            )
            defer { fixture.remove() }
            let first = fixture.spec(
                index: 0, kind: .text, encoded: 40, media: 0, at: 10
            )
            let second = fixture.sibling(
                of: first, index: 1, kind: .text, encoded: 50, media: 0
            )
            let oneRecord = JournalManagedRemoteDeliveryLimits(
                maximumRecordCount: 1,
                maximumEncodedBytes: 1_024,
                maximumMediaBytes: 1_024,
                maximumConsecutiveTextRecords: 8
            )
            let store = try await fixture.seedSameOperation([first, second])
            let batch = try await fixture.claim(
                store, now: 100, limits: oneRecord
            )
            let change = try XCTUnwrap(batch.changes.only)
            if mode == "retry" {
                _ = try await store.applyRemoteDeliveryResults([
                    .init(
                        change: change,
                        disposition: .retryable(
                            failure: .networkUnavailable,
                            nextAttemptAtMilliseconds: 500
                        ),
                        observedAtMilliseconds: 101
                    ),
                ])
            }
            await store.close()
            if mode == "retry" {
                try rawExecute(
                    fixture.databaseURL,
                    sql: "UPDATE sync_outbox SET next_attempt_at_ms = 999"
                )
            } else {
                try rawExecute(
                    fixture.databaseURL,
                    sql: """
                    UPDATE sync_outbox
                    SET lease_token = 'ffffffff-ffff-4fff-8fff-ffffffffffff'
                    """
                )
            }
            do {
                let reopened = try await JournalManagedStore.open(
                    at: fixture.databaseURL
                )
                await reopened.close()
                XCTFail("\(mode) aggregate tamper must fail exact open")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .integrityFailure(.operationOutboxCompleteness)
                )
            }
        }
    }

    func testUnknownCostTerminalHistoryDoesNotBlockUnrelatedKnownPendingWork()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "unknown-terminal")
        defer { fixture.remove() }
        let terminal = fixture.spec(
            index: 0, kind: .text, encoded: 40, media: 0, at: 10
        )
        let known = fixture.spec(
            index: 1, kind: .text, encoded: 50, media: 0, at: 20
        )
        var store = try await fixture.seed([terminal, known])
        await store.close()
        try downgradeRemoteDeliveryTablesToVersionSeven(fixture.databaseURL)
        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let registration = try await store.registerRequiredRemoteComponents([
            fixture.requirement(for: known),
        ])
        XCTAssertEqual(registration, .committed)
        await store.close()
        try rawExecute(
            fixture.databaseURL,
            sql: """
            UPDATE remote_component_delivery
            SET state = 3, claim_count = 1, attempt_count = 1,
                last_error_class = 9,
                lease_account_scope_digest = '\(fixture.accountDigest)',
                lease_engine_generation = \(fixture.engineGeneration),
                lease_token = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
                lease_expires_at_ms = 100
            WHERE component_digest = '\(terminal.logicalDigest)';
            UPDATE sync_outbox
            SET state = 3, attempt_count = 1, next_attempt_at_ms = NULL,
                last_error_class = 9,
                lease_account_scope_digest = '\(fixture.accountDigest)',
                lease_engine_generation = \(fixture.engineGeneration),
                lease_token = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
                lease_expires_at_ms = 100
            WHERE operation_id = '\(terminal.operationID.uuidString.lowercased())'
            """
        )
        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let batch = try await fixture.claim(
            store, now: 200, limits: fixture.roomyLimits
        )
        XCTAssertEqual(batch.changes.map(\.logicalDigest), [known.logicalDigest])
        await store.close()
    }

    func testMaximumConsecutiveTextLimitCannotOverflowPersistedScheduler()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "scheduler-limit")
        defer { fixture.remove() }
        let text = fixture.spec(
            index: 0, kind: .text, encoded: 40, media: 0, at: 10
        )
        var store = try await fixture.seed([text])
        await store.close()
        try rawExecute(
            fixture.databaseURL,
            sql: """
            UPDATE remote_delivery_scheduler
            SET consecutive_text_records = 4294967295
            """
        )
        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        do {
            _ = try await fixture.claim(
                store,
                now: 100,
                limits: .init(
                    maximumRecordCount: 1,
                    maximumEncodedBytes: 1_024,
                    maximumMediaBytes: 1_024,
                    maximumConsecutiveTextRecords: Int.max
                )
            )
            XCTFail("unpersistable scheduler limit must fail before claim")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .remoteDeliveryFenceMismatch
            )
        }
        _ = try await store.verifyIntegrity()
        await store.close()
    }

    func testLegacyClaimUsesEarliestDueComponentAcrossStaggeredBudgetLeases()
        async throws
    {
        let fixture = try ManagedRemoteBudgetFixture(label: "staggered-lease")
        defer { fixture.remove() }
        let first = fixture.spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10)
        let second = fixture.sibling(
            of: first, index: 1, kind: .text, encoded: 50, media: 0
        )
        let limits = JournalManagedRemoteDeliveryLimits(
            maximumRecordCount: 1,
            maximumEncodedBytes: 1_024,
            maximumMediaBytes: 1_024,
            maximumConsecutiveTextRecords: 8
        )
        let store = try await fixture.seedSameOperation([first, second])
        let early = try await store.claimDueRemoteChangeBatch(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: fixture.engineGeneration,
            nowMilliseconds: 100,
            leaseDurationMilliseconds: 50,
            limits: limits
        )
        let earlyChange = try XCTUnwrap(early.changes.only)
        let late = try await store.claimDueRemoteChangeBatch(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: fixture.engineGeneration,
            nowMilliseconds: 149,
            leaseDurationMilliseconds: 851,
            limits: limits
        )
        let lateChange = try XCTUnwrap(late.changes.only)
        XCTAssertNotEqual(earlyChange.logicalDigest, lateChange.logicalDigest)

        let legacyDue = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: fixture.engineGeneration,
            nowMilliseconds: 150,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertEqual(legacyDue.map(\.logicalDigest), [earlyChange.logicalDigest])
        XCTAssertEqual(legacyDue.only?.lease.attemptCount, 2)
        await store.close()
    }
}

private enum BudgetKind { case text, media }

private struct BudgetSpec {
    let index: Int
    let kind: BudgetKind
    let encodedByteCount: Int64
    let mediaByteCount: Int64
    let createdAtMilliseconds: Int64
    let operationID: UUID
    let entryID: EntryID
    let operationDigest: String
    let semanticDigest: String
    let logicalDigest: String
    let changeID: String
    let recordName: String
}

private struct ManagedRemoteBudgetFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let accountDigest = String(repeating: "b", count: 64)
    let engineGeneration: Int64 = 7

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-RemoteBudget-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    var roomyLimits: JournalManagedRemoteDeliveryLimits {
        .init(
            maximumRecordCount: 16,
            maximumEncodedBytes: 16_384,
            maximumMediaBytes: 16_384,
            maximumConsecutiveTextRecords: 2
        )
    }

    var twoTextSpecs: [BudgetSpec] {
        [
            spec(index: 0, kind: .text, encoded: 40, media: 0, at: 10),
            spec(index: 1, kind: .text, encoded: 50, media: 0, at: 20),
        ]
    }

    func spec(
        index: Int,
        kind: BudgetKind,
        encoded: Int64,
        media: Int64,
        at createdAt: Int64
    ) -> BudgetSpec {
        let ordinal = index + 1
        return BudgetSpec(
            index: index,
            kind: kind,
            encodedByteCount: encoded,
            mediaByteCount: media,
            createdAtMilliseconds: createdAt,
            operationID: UUID(uuidString: String(format: "b1000000-0000-4000-8000-%012d", ordinal))!,
            entryID: EntryID(rawValue: UUID(uuidString: String(format: "b2000000-0000-4000-8000-%012d", ordinal))!),
            operationDigest: digest(100 + ordinal),
            semanticDigest: digest(200 + ordinal),
            logicalDigest: digest(300 + ordinal),
            changeID: "budget-change-\(ordinal)",
            recordName: "budget-record-\(ordinal)"
        )
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(
            at: databaseURL,
            scope: .init(
                namespaceID: namespaceID,
                localStoreID: "task-owned-budget",
                migrationEpoch: "task-owned-budget-v1",
                createdAtMilliseconds: 0,
                accountScopeDigest: accountDigest
            )
        )
    }

    func seed(_ specs: [BudgetSpec]) async throws -> JournalManagedStore {
        let store = try await createStore()
        for spec in specs {
            _ = try await store.apply(mutation(for: spec))
            _ = try await store.registerRequiredRemoteComponents([requirement(for: spec)])
        }
        return store
    }

    func seedSameOperation(_ specs: [BudgetSpec]) async throws -> JournalManagedStore {
        guard let first = specs.first,
              specs.allSatisfy({
                  $0.operationID == first.operationID
                    && $0.operationDigest == first.operationDigest
                    && $0.semanticDigest == first.semanticDigest
                    && $0.changeID == first.changeID
              }) else {
            throw NSError(domain: "ManagedRemoteBudgetFixture", code: 20)
        }
        let store = try await createStore()
        _ = try await store.apply(mutation(for: first))
        _ = try await store.registerRequiredRemoteComponents(
            specs.map(requirement(for:))
        )
        return store
    }

    func sibling(
        of base: BudgetSpec,
        index: Int,
        kind: BudgetKind,
        encoded: Int64,
        media: Int64
    ) -> BudgetSpec {
        BudgetSpec(
            index: index,
            kind: kind,
            encodedByteCount: encoded,
            mediaByteCount: media,
            createdAtMilliseconds: base.createdAtMilliseconds,
            operationID: base.operationID,
            entryID: base.entryID,
            operationDigest: base.operationDigest,
            semanticDigest: base.semanticDigest,
            logicalDigest: digest(900 + index),
            changeID: base.changeID,
            recordName: "budget-sibling-record-\(index)"
        )
    }

    func requirement(for spec: BudgetSpec) -> JournalManagedRemoteRequiredComponent {
        JournalManagedRemoteRequiredComponent(
            namespaceID: namespaceID,
            ownerKind: .operation,
            ownerDigest: spec.operationDigest,
            logicalDigest: spec.logicalDigest,
            recordType: spec.kind == .text ? "LJEventEnvelopeV1" : "LJMediaBlobV1",
            recordName: spec.recordName,
            engineGeneration: engineGeneration,
            operationID: spec.operationID.uuidString.lowercased(),
            deliveryClass: spec.kind == .text ? .text : .media,
            encodedByteCount: spec.encodedByteCount,
            mediaByteCount: spec.mediaByteCount
        )
    }

    func acknowledgement(
        for spec: BudgetSpec,
        at milliseconds: Int64
    ) -> JournalManagedRemoteAcknowledgement {
        .init(
            namespaceID: namespaceID,
            ownerKind: .operation,
            ownerDigest: spec.operationDigest,
            logicalDigest: spec.logicalDigest,
            recordType: spec.kind == .text ? "LJEventEnvelopeV1" : "LJMediaBlobV1",
            recordName: spec.recordName,
            engineGeneration: engineGeneration,
            operationID: spec.operationID.uuidString.lowercased(),
            serverChangeTag: "fixture-ack-\(spec.recordName)",
            acknowledgedAtMilliseconds: milliseconds
        )
    }

    func claim(
        _ store: JournalManagedStore,
        now: Int64,
        limits: JournalManagedRemoteDeliveryLimits,
        failurePoint: JournalManagedRemoteDeliveryClaimTransactionPoint? = nil
    ) async throws -> JournalManagedRemoteDeliveryBatch {
        try await store.claimDueRemoteChangeBatch(
            accountScopeDigest: accountDigest,
            engineGeneration: engineGeneration,
            nowMilliseconds: now,
            leaseDurationMilliseconds: 50,
            limits: limits,
            failurePoint: failurePoint
        )
    }

    func success(
        _ change: JournalManagedPendingRemoteChange,
        at milliseconds: Int64
    ) -> JournalManagedRemoteRecordResult {
        .init(
            change: change,
            disposition: .success(serverChangeTag: "tag-\(change.recordName)"),
            observedAtMilliseconds: milliseconds
        )
    }

    func requiredSpec(
        _ change: JournalManagedPendingRemoteChange,
        in specs: [BudgetSpec]
    ) -> BudgetSpec {
        specs.first { $0.logicalDigest == change.logicalDigest }!
    }

    func mutation(for spec: BudgetSpec) -> JournalManagedStoreMutation {
        let snapshot = try! JournalManagedSnapshotV1(
            journalDay: "2026-07-24",
            title: "Budget \(spec.index)",
            body: "Task-owned budget fixture \(spec.index)",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: spec.createdAtMilliseconds,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: spec.createdAtMilliseconds,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let event = try! JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: spec.entryID,
            operationID: spec.operationID,
            semanticCommandDigest: spec.semanticDigest,
            parentEventHashes: [],
            writerEvidence: .managedWriter(
                .init(
                    managedLineageID: digest(400 + spec.index),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: digest(500 + spec.index),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: snapshot
        )
        return .init(
            namespaceID: namespaceID,
            operationID: spec.operationID.uuidString.lowercased(),
            semanticDigest: spec.semanticDigest,
            canonicalManifest: Data("budget-operation-\(spec.index)".utf8),
            members: [
                .init(
                    entryID: spec.entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: try! event.canonicalJSONData(),
                    parentHashes: [],
                    completeHeadSetDigest: digest(600 + spec.index),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: digest(700 + spec.index)
                ),
            ],
            syncChangeID: spec.changeID,
            syncLogicalKind: 0,
            syncLogicalDigest: spec.operationDigest,
            createdAtMilliseconds: spec.createdAtMilliseconds
        )
    }

    func remove() { try? FileManager.default.removeItem(at: rootURL) }

    private func digest(_ value: Int) -> String {
        String(format: "%064llx", Int64(value))
    }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}

private func sqliteCount(_ url: URL, _ table: String) throws -> Int {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationManagedRemoteDeliveryBudgetTests", code: 1)
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT COUNT(*) FROM \(table)", -1, &statement, nil)
            == SQLITE_OK,
          let statement else {
        throw NSError(domain: "FoundationManagedRemoteDeliveryBudgetTests", code: 2)
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw NSError(domain: "FoundationManagedRemoteDeliveryBudgetTests", code: 3)
    }
    return Int(sqlite3_column_int64(statement, 0))
}


private func downgradeRemoteDeliveryTablesToVersionSeven(_ url: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationManagedRemoteDeliveryBudgetTests", code: 30)
    }
    defer { sqlite3_close(database) }
    for sql in [
        "PRAGMA foreign_keys = OFF",
        "BEGIN IMMEDIATE",
        "DROP INDEX IF EXISTS readable_text_inbound_pending",
        "DROP TABLE IF EXISTS readable_text_inbound_redaction_receipt",
        "DROP TABLE IF EXISTS readable_text_inbound_publication_event_evidence",
        "DROP TABLE IF EXISTS readable_text_inbound_publication_entry_evidence",
        "DROP TABLE IF EXISTS readable_text_inbound_quarantine",
        "DROP TABLE IF EXISTS readable_text_inbound_transport_entry_membership",
        "DROP TABLE IF EXISTS readable_text_inbound_component_identity",
        "DROP TABLE IF EXISTS readable_text_inbound_materialization",
        "DROP TABLE IF EXISTS readable_text_inbound_component",
        "DROP TABLE IF EXISTS remote_component_delivery",
        "DROP TABLE IF EXISTS remote_delivery_scheduler",
        "ALTER TABLE purge_reachability RENAME TO purge_reachability_current",
        """
        CREATE TABLE purge_reachability (
            namespace_id TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            purge_id TEXT NOT NULL,
            copy_kind INTEGER NOT NULL,
            copy_digest TEXT NOT NULL,
            disposition INTEGER NOT NULL,
            observed_at_ms INTEGER NOT NULL,
            PRIMARY KEY (
                namespace_id, entry_id, purge_id, copy_kind, copy_digest
            ),
            FOREIGN KEY (namespace_id, entry_id, purge_id)
                REFERENCES purge_fences(namespace_id, entry_id, purge_id)
                ON DELETE RESTRICT
        ) WITHOUT ROWID
        """,
        """
        INSERT INTO purge_reachability (
            namespace_id, entry_id, purge_id, copy_kind, copy_digest,
            disposition, observed_at_ms
        )
        SELECT namespace_id, entry_id, purge_id, copy_kind, copy_digest,
               disposition, observed_at_ms
        FROM purge_reachability_current
        """,
        "DROP TABLE purge_reachability_current",
        "PRAGMA user_version = 7",
        "COMMIT",
        "PRAGMA foreign_keys = ON",
    ] {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationManagedRemoteDeliveryBudgetTests",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
    }
    try assertExactVersionSevenManagedSchema(at: url)
}

private let versionSevenManagedUserTables: Set<String> = [
    "store_meta",
    "journal_scope",
    "operations",
    "event_nodes",
    "event_parents",
    "operation_members",
    "entry_head_candidates",
    "entry_projection",
    "conflicts",
    "sync_outbox",
    "export_ledger",
    "export_outbox",
    "cloud_record_map",
    "remote_required_components",
    "remote_component_ack",
    "cloud_inbox",
    "sync_engine_state",
    "device_media_bindings",
    "purge_fences",
    "redaction_manifests",
    "purge_reachability",
    "protected_draft_generations",
    "protected_draft_state",
    "draft_promotions",
    "migration_ledger",
    "legacy_import_artifacts",
    "managed_entry_fts",
    "managed_entry_fts_data",
    "managed_entry_fts_idx",
    "managed_entry_fts_content",
    "managed_entry_fts_docsize",
    "managed_entry_fts_config",
    "search_index_state",
]

private let versionSevenSyncOutboxColumns: Set<String> = [
    "namespace_id", "change_id", "operation_id", "logical_kind",
    "logical_digest", "state", "attempt_count", "next_attempt_at_ms",
    "last_error_class", "created_at_ms", "updated_at_ms",
    "lease_account_scope_digest", "lease_engine_generation", "lease_token",
    "lease_expires_at_ms",
]

private let versionSevenPurgeReachabilityColumns: Set<String> = [
    "namespace_id", "entry_id", "purge_id", "copy_kind", "copy_digest",
    "disposition", "observed_at_ms",
]

private func assertExactVersionSevenManagedSchema(at url: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(
        url.path,
        &database,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
        nil
    ) == SQLITE_OK, let database else {
        throw NSError(
            domain: "FoundationManagedRemoteDeliveryBudgetTests",
            code: 32
        )
    }
    defer { sqlite3_close(database) }

    XCTAssertEqual(
        try remoteBudgetRawInteger(database, sql: "PRAGMA user_version"),
        7
    )
    XCTAssertEqual(
        try remoteBudgetUserTableNames(database),
        versionSevenManagedUserTables,
        "A synthetic v7 fixture must contain exactly the v7 user tables"
    )
    XCTAssertEqual(
        try remoteBudgetColumnNames(database, table: "sync_outbox"),
        versionSevenSyncOutboxColumns,
        "A synthetic v7 fixture must contain exactly the v7 outbox columns"
    )
    XCTAssertEqual(
        try remoteBudgetColumnNames(database, table: "purge_reachability"),
        versionSevenPurgeReachabilityColumns,
        "A synthetic v7 fixture may not retain v10 component_kind"
    )
    XCTAssertEqual(
        try remoteBudgetRawInteger(
            database,
            sql: """
            SELECT COUNT(*) FROM sqlite_master
            WHERE type = 'index' AND name = 'sync_outbox_due_delivery'
            """
        ),
        1,
        "A synthetic v7 fixture must retain the v7 due-delivery index"
    )
}

private func remoteBudgetUserTableNames(
    _ database: OpaquePointer
) throws -> Set<String> {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
        database,
        """
        SELECT name FROM sqlite_master
        WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
        """,
        -1,
        &statement,
        nil
    ) == SQLITE_OK, let statement else {
        throw NSError(
            domain: "FoundationManagedRemoteDeliveryBudgetTests",
            code: 33
        )
    }
    defer { sqlite3_finalize(statement) }
    var names = Set<String>()
    while sqlite3_step(statement) == SQLITE_ROW {
        guard let value = sqlite3_column_text(statement, 0) else {
            throw NSError(
                domain: "FoundationManagedRemoteDeliveryBudgetTests",
                code: 34
            )
        }
        names.insert(String(cString: value))
    }
    return names
}

private func remoteBudgetColumnNames(
    _ database: OpaquePointer,
    table: String
) throws -> Set<String> {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
        database,
        "PRAGMA table_info(\(table))",
        -1,
        &statement,
        nil
    ) == SQLITE_OK, let statement else {
        throw NSError(
            domain: "FoundationManagedRemoteDeliveryBudgetTests",
            code: 35
        )
    }
    defer { sqlite3_finalize(statement) }
    var names = Set<String>()
    while sqlite3_step(statement) == SQLITE_ROW {
        guard let value = sqlite3_column_text(statement, 1) else {
            throw NSError(
                domain: "FoundationManagedRemoteDeliveryBudgetTests",
                code: 36
            )
        }
        names.insert(String(cString: value))
    }
    return names
}

private func remoteBudgetRawInteger(
    _ database: OpaquePointer,
    sql: String
) throws -> Int {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw NSError(
            domain: "FoundationManagedRemoteDeliveryBudgetTests",
            code: 37
        )
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw NSError(
            domain: "FoundationManagedRemoteDeliveryBudgetTests",
            code: 38
        )
    }
    return Int(sqlite3_column_int64(statement, 0))
}

private func rawExecute(_ url: URL, sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationManagedRemoteDeliveryBudgetTests", code: 31)
    }
    defer { sqlite3_close(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(
            domain: "FoundationManagedRemoteDeliveryBudgetTests",
            code: Int(sqlite3_extended_errcode(database))
        )
    }
}
