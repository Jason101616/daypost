import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationSyncOutboxTests: XCTestCase {
    func testExactBindingSuccessBeforePrepareBatchCannotAcknowledge() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let unsent = RemoteRecordResult(
            binding: fixture.bindings[0],
            callbackAccountGeneration: fixture.generation,
            attempt: 1,
            leaseToken: SyncAttemptLeaseToken(
                UUID(uuidString: "20000000-0000-4000-8000-000000000001")!
            ),
            outcome: .success
        )

        let applications = outbox.apply(
            results: [unsent],
            currentTick: 1,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(
            applications,
            [.rejectedStaleAttempt(recordName: fixture.bindings[0].opaqueRecordName)]
        )
        XCTAssertEqual(
            outbox.status(operationID: fixture.envelope.operationID),
            .queued
        )
        XCTAssertTrue(
            outbox.acknowledgedComponents(operationID: fixture.envelope.operationID).isEmpty
        )
    }

    func testExpiredAttemptCallbacksCannotMutateNewerInFlightOrRetryState() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let first = try XCTUnwrap(
            outbox.prepareBatch(
                currentTick: 10,
                accountGeneration: fixture.generation,
                limit: 1
            ).first
        )
        let second = try XCTUnwrap(
            outbox.prepareBatch(
                currentTick: 11,
                accountGeneration: fixture.generation,
                limit: 1
            ).first
        )
        let newerInFlight = outbox.operations[0].components[0].state

        XCTAssertEqual(
            outbox.apply(
                results: [result(for: first, outcome: .success)],
                currentTick: 11,
                accountGeneration: fixture.generation
            ),
            [.rejectedStaleAttempt(recordName: fixture.bindings[0].opaqueRecordName)]
        )
        XCTAssertEqual(outbox.operations[0].components[0].state, newerInFlight)

        XCTAssertEqual(
            outbox.apply(
                results: [
                    result(
                        for: second,
                        outcome: .failure(.networkUnavailable)
                    )
                ],
                currentTick: 11,
                accountGeneration: fixture.generation
            ),
            [.retryScheduled(fixture.components[0], notBeforeTick: 13)]
        )
        let newerRetry = outbox.operations[0].components[0].state

        XCTAssertEqual(
            outbox.apply(
                results: [
                    result(
                        for: first,
                        outcome: .failure(.notAuthenticated)
                    )
                ],
                currentTick: 12,
                accountGeneration: fixture.generation
            ),
            [.rejectedStaleAttempt(recordName: fixture.bindings[0].opaqueRecordName)]
        )
        XCTAssertEqual(outbox.operations[0].components[0].state, newerRetry)
    }

    func testDuplicateAcceptedSuccessRequiresExactAttemptAndGeneration() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let first = try XCTUnwrap(
            outbox.prepareBatch(
                currentTick: 20,
                accountGeneration: fixture.generation,
                limit: 1
            ).first
        )
        let second = try XCTUnwrap(
            outbox.prepareBatch(
                currentTick: 21,
                accountGeneration: fixture.generation,
                limit: 1
            ).first
        )
        _ = outbox.apply(
            results: [result(for: second, outcome: .success)],
            currentTick: 21,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(
            outbox.apply(
                results: [result(for: second, outcome: .success)],
                currentTick: 22,
                accountGeneration: fixture.generation
            ),
            [.duplicateAcknowledgement(fixture.components[0])]
        )
        XCTAssertEqual(
            outbox.apply(
                results: [result(for: first, outcome: .success)],
                currentTick: 22,
                accountGeneration: fixture.generation
            ),
            [.rejectedStaleAttempt(recordName: fixture.bindings[0].opaqueRecordName)]
        )

        let neverSent = RemoteRecordResult(
            binding: first.binding,
            callbackAccountGeneration: fixture.generation,
            attempt: first.attempt,
            leaseToken: SyncAttemptLeaseToken(
                UUID(uuidString: "20000000-0000-4000-8000-000000000002")!
            ),
            outcome: .success
        )
        XCTAssertEqual(
            outbox.apply(
                results: [neverSent],
                currentTick: 22,
                accountGeneration: fixture.generation
            ),
            [.rejectedStaleAttempt(recordName: fixture.bindings[0].opaqueRecordName)]
        )

        let staleGeneration = try SyncAccountGeneration(
            fixture.generation.rawValue + 1
        )
        XCTAssertEqual(
            outbox.apply(
                results: [
                    result(
                        for: second,
                        callbackAccountGeneration: staleGeneration,
                        outcome: .success
                    )
                ],
                currentTick: 22,
                accountGeneration: fixture.generation
            ),
            [.rejectedStaleGeneration(recordName: fixture.bindings[0].opaqueRecordName)]
        )
    }

    func testAttemptLeaseIdentitySurvivesCodableRestart() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let pending = try XCTUnwrap(
            outbox.prepareBatch(
                currentTick: 30,
                accountGeneration: fixture.generation,
                limit: 1
            ).first
        )
        let result = result(for: pending, outcome: .success)

        let restoredPending = try JSONDecoder().decode(
            PendingRemoteChange.self,
            from: JSONEncoder().encode(pending)
        )
        let restoredResult = try JSONDecoder().decode(
            RemoteRecordResult.self,
            from: JSONEncoder().encode(result)
        )
        var restoredOutbox = try JSONDecoder().decode(
            JournalSyncOutbox.self,
            from: JSONEncoder().encode(outbox)
        )

        XCTAssertEqual(restoredPending, pending)
        XCTAssertEqual(restoredResult, result)
        XCTAssertEqual(
            restoredOutbox.apply(
                results: [restoredResult],
                currentTick: 30,
                accountGeneration: fixture.generation
            ),
            [.acknowledged(fixture.components[0])]
        )
    }

    func testAttemptLeaseStateRemainsBoundedAcrossOneThousandRetries() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let first = try XCTUnwrap(
            outbox.prepareBatch(
                currentTick: 0,
                accountGeneration: fixture.generation,
                limit: 1
            ).first
        )
        let oneAttemptSize = try JSONEncoder().encode(outbox).count
        var latest = first

        for tick in 1..<1_000 {
            latest = try XCTUnwrap(
                outbox.prepareBatch(
                    currentTick: UInt64(tick),
                    accountGeneration: fixture.generation,
                    limit: 1
                ).first
            )
        }

        XCTAssertEqual(latest.attempt, 1_000)
        XCTAssertEqual(
            outbox.operations[0].components[0].retainedAttemptIdentityCount,
            1
        )
        let encoded = try JSONEncoder().encode(outbox)
        XCTAssertLessThanOrEqual(encoded.count, oneAttemptSize + 32)

        var restored = try JSONDecoder().decode(JournalSyncOutbox.self, from: encoded)
        XCTAssertEqual(restored, outbox)
        XCTAssertEqual(
            restored.apply(
                results: [result(for: first, outcome: .success)],
                currentTick: 1_000,
                accountGeneration: fixture.generation
            ),
            [.rejectedStaleAttempt(recordName: fixture.bindings[0].opaqueRecordName)]
        )
        XCTAssertEqual(
            restored.apply(
                results: [result(for: latest, outcome: .success)],
                currentTick: 1_000,
                accountGeneration: fixture.generation
            ),
            [.acknowledged(fixture.components[0])]
        )
    }

    func testOperationDoesNotAcknowledgeBeforeExactRequiredComponentSet() throws {
        let fixture = try makeFixture(componentCount: 3)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(
            envelope: fixture.envelope,
            bindings: fixture.bindings
        )

        let batch = outbox.prepareBatch(
            currentTick: 10,
            accountGeneration: fixture.generation,
            limit: 10
        )
        XCTAssertEqual(batch.map(\.binding), fixture.bindings)

        _ = outbox.apply(
            results: batch.prefix(2).map {
                result(for: $0, outcome: .success)
            },
            currentTick: 10,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(
            outbox.status(operationID: fixture.envelope.operationID),
            .sending
        )
        XCTAssertEqual(
            outbox.acknowledgedComponents(operationID: fixture.envelope.operationID),
            Set(fixture.components.prefix(2))
        )

        _ = outbox.apply(
            results: [
                result(for: batch[2], outcome: .success)
            ],
            currentTick: 10,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(
            outbox.status(operationID: fixture.envelope.operationID),
            .acknowledged
        )
    }

    func testAcknowledgementWithWrongRecordNameIsRejectedEvenWhenComponentMatches() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let batch = outbox.prepareBatch(
            currentTick: 1,
            accountGeneration: fixture.generation,
            limit: 1
        )
        let misbound = try SyncRecordBinding(
            component: fixture.components[0],
            opaqueRecordName: "record-wrong",
            accountGeneration: fixture.generation
        )

        let applications = outbox.apply(
            results: [
                RemoteRecordResult(
                    binding: misbound,
                    callbackAccountGeneration: fixture.generation,
                    attempt: batch[0].attempt,
                    leaseToken: batch[0].leaseToken,
                    outcome: .success
                )
            ],
            currentTick: 1,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(
            applications,
            [.rejectedRecordBinding(recordName: "record-wrong")]
        )
        XCTAssertTrue(
            outbox.acknowledgedComponents(operationID: fixture.envelope.operationID).isEmpty
        )
        XCTAssertNotEqual(
            outbox.status(operationID: fixture.envelope.operationID),
            .acknowledged
        )
    }

    func testPartialReorderedWeakNetworkResultsPersistAcrossRestartAndDrain() throws {
        let fixture = try makeFixture(componentCount: 3)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        var transport = JournalFakeSyncTransport(steps: [
            JournalFakeSyncStep(
                order: .reversed,
                outcomesByRecordName: [
                    fixture.bindings[0].opaqueRecordName: .success,
                    fixture.bindings[1].opaqueRecordName: .failure(
                        .requestRateLimited(retryAfterTicks: 4)
                    ),
                    fixture.bindings[2].opaqueRecordName: .failure(.networkUnavailable)
                ]
            ),
            JournalFakeSyncStep(order: .reversed, defaultOutcome: .success)
        ])

        let firstBatch = outbox.prepareBatch(
            currentTick: 20,
            accountGeneration: fixture.generation,
            limit: 10
        )
        let firstResults = transport.send(firstBatch)
        XCTAssertEqual(
            firstResults.map(\.binding.opaqueRecordName),
            fixture.bindings.reversed().map(\.opaqueRecordName)
        )
        _ = outbox.apply(
            results: firstResults,
            currentTick: 20,
            accountGeneration: fixture.generation
        )

        let persistedOutbox = try JSONEncoder().encode(outbox)
        let persistedTransport = try JSONEncoder().encode(transport)
        var restartedOutbox = try JSONDecoder().decode(
            JournalSyncOutbox.self,
            from: persistedOutbox
        )
        var restartedTransport = try JSONDecoder().decode(
            JournalFakeSyncTransport.self,
            from: persistedTransport
        )
        XCTAssertEqual(restartedOutbox, outbox)
        XCTAssertEqual(restartedTransport, transport)
        XCTAssertEqual(restartedTransport.consumedStepCount, 1)
        XCTAssertEqual(
            restartedOutbox.acknowledgedComponents(
                operationID: fixture.envelope.operationID
            ),
            [fixture.components[0]]
        )

        XCTAssertTrue(
            restartedOutbox.prepareBatch(
                currentTick: 20,
                accountGeneration: fixture.generation,
                limit: 10
            ).isEmpty
        )
        let finalBatch = restartedOutbox.prepareBatch(
            currentTick: 24,
            accountGeneration: fixture.generation,
            limit: 10
        )
        XCTAssertEqual(Set(finalBatch.map(\.binding.component)), Set(fixture.components.dropFirst()))
        _ = restartedOutbox.apply(
            results: restartedTransport.send(finalBatch),
            currentTick: 24,
            accountGeneration: fixture.generation
        )
        XCTAssertEqual(
            restartedOutbox.status(operationID: fixture.envelope.operationID),
            .acknowledged
        )
    }

    func testRetrySchedulingAndTerminalFaultsCannotBusyLoop() throws {
        let fixture = try makeFixture(componentCount: 2)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let batch = outbox.prepareBatch(
            currentTick: 100,
            accountGeneration: fixture.generation,
            limit: 2
        )
        _ = outbox.apply(
            results: [
                result(for: batch[0], outcome: .failure(.networkUnavailable)),
                result(for: batch[1], outcome: .failure(.notAuthenticated))
            ],
            currentTick: 100,
            accountGeneration: fixture.generation
        )

        XCTAssertTrue(
            outbox.prepareBatch(
                currentTick: 100,
                accountGeneration: fixture.generation,
                limit: 2
            ).isEmpty
        )
        XCTAssertEqual(
            outbox.prepareBatch(
                currentTick: 101,
                accountGeneration: fixture.generation,
                limit: 2
            ).map(\.binding.component),
            [fixture.components[0]]
        )
        XCTAssertFalse(
            outbox.prepareBatch(
                currentTick: UInt64.max - 1,
                accountGeneration: fixture.generation,
                limit: 2
            ).map(\.binding.component).contains(fixture.components[1])
        )
    }

    func testRateLimitRespectsRetryAfterAndClampsZeroDelay() throws {
        let fixture = try makeFixture(componentCount: 2)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let batch = outbox.prepareBatch(
            currentTick: 50,
            accountGeneration: fixture.generation,
            limit: 2
        )
        let applications = outbox.apply(
            results: [
                result(
                    for: batch[0],
                    outcome: .failure(.requestRateLimited(retryAfterTicks: 9))
                ),
                result(
                    for: batch[1],
                    outcome: .failure(.requestRateLimited(retryAfterTicks: 0))
                )
            ],
            currentTick: 50,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(
            applications,
            [
                .retryScheduled(fixture.components[0], notBeforeTick: 59),
                .retryScheduled(fixture.components[1], notBeforeTick: 51)
            ]
        )
        XCTAssertEqual(
            outbox.prepareBatch(
                currentTick: 51,
                accountGeneration: fixture.generation,
                limit: 2
            ).map(\.binding.component),
            [fixture.components[1]]
        )
        XCTAssertEqual(
            outbox.prepareBatch(
                currentTick: 59,
                accountGeneration: fixture.generation,
                limit: 2
            ).map(\.binding.component),
            [fixture.components[0], fixture.components[1]]
        )
    }

    func testNetworkBackoffIsBoundedAndClockSaturationCannotBusyLoop() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        var tick: UInt64 = 0
        let expectedDelays: [UInt64] = [1, 2, 4, 8, 16, 32, 64, 64, 64]

        for expectedDelay in expectedDelays {
            let batch = outbox.prepareBatch(
                currentTick: tick,
                accountGeneration: fixture.generation,
                limit: 1
            )
            XCTAssertEqual(batch.count, 1)
            let applications = outbox.apply(
                results: [
                    result(
                        for: batch[0],
                        outcome: .failure(.networkUnavailable)
                    )
                ],
                currentTick: tick,
                accountGeneration: fixture.generation
            )
            tick += expectedDelay
            XCTAssertEqual(
                applications,
                [
                    .retryScheduled(
                        fixture.components[0],
                        notBeforeTick: tick
                    )
                ]
            )
            XCTAssertTrue(
                outbox.prepareBatch(
                    currentTick: tick - 1,
                    accountGeneration: fixture.generation,
                    limit: 1
                ).isEmpty
            )
        }

        var saturated = JournalSyncOutbox()
        try saturated.enqueue(
            envelope: fixture.envelope,
            bindings: fixture.bindings
        )
        let finalBatch = saturated.prepareBatch(
            currentTick: UInt64.max - 1,
            accountGeneration: fixture.generation,
            limit: 1
        )
        let applications = saturated.apply(
            results: [
                result(
                    for: finalBatch[0],
                    outcome: .failure(.networkUnavailable)
                )
            ],
            currentTick: UInt64.max - 1,
            accountGeneration: fixture.generation
        )
        XCTAssertEqual(
            applications,
            [
                .retryScheduled(
                    fixture.components[0],
                    notBeforeTick: UInt64.max
                )
            ]
        )
        XCTAssertTrue(
            saturated.prepareBatch(
                currentTick: UInt64.max,
                accountGeneration: fixture.generation,
                limit: 1
            ).isEmpty
        )
    }

    func testRestartRejectsCorruptDuplicateRecordBinding() throws {
        let fixture = try makeFixture(componentCount: 2)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let encoded = try JSONEncoder().encode(outbox)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        let corrupted = Data(
            json.replacingOccurrences(
                of: fixture.bindings[1].opaqueRecordName,
                with: fixture.bindings[0].opaqueRecordName
            ).utf8
        )

        XCTAssertThrowsError(
            try JSONDecoder().decode(JournalSyncOutbox.self, from: corrupted)
        )
    }

    func testStaleAccountGenerationCallbackCannotAcknowledgeOrChangeRetryState() throws {
        let fixture = try makeFixture(componentCount: 1)
        let staleGeneration = try SyncAccountGeneration(fixture.generation.rawValue + 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let batch = outbox.prepareBatch(
            currentTick: 7,
            accountGeneration: fixture.generation,
            limit: 1
        )
        var transport = JournalFakeSyncTransport(steps: [
            JournalFakeSyncStep(
                defaultOutcome: .success,
                callbackAccountGenerationOverride: staleGeneration
            )
        ])

        let applications = outbox.apply(
            results: transport.send(batch),
            currentTick: 7,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(
            applications,
            [.rejectedStaleGeneration(recordName: fixture.bindings[0].opaqueRecordName)]
        )
        XCTAssertTrue(
            outbox.acknowledgedComponents(operationID: fixture.envelope.operationID).isEmpty
        )
        XCTAssertTrue(
            outbox.prepareBatch(
                currentTick: 7,
                accountGeneration: fixture.generation,
                limit: 1
            ).isEmpty
        )
        XCTAssertEqual(
            outbox.prepareBatch(
                currentTick: 8,
                accountGeneration: fixture.generation,
                limit: 1
            ).map(\.binding),
            fixture.bindings
        )
    }

    func testDuplicateAcknowledgementIsIdempotentAndSemanticMismatchFailsClosed() throws {
        let fixture = try makeFixture(componentCount: 1)
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: fixture.envelope, bindings: fixture.bindings)
        let batch = outbox.prepareBatch(
            currentTick: 1,
            accountGeneration: fixture.generation,
            limit: 1
        )
        let result = result(for: batch[0], outcome: .success)
        _ = outbox.apply(
            results: [result],
            currentTick: 1,
            accountGeneration: fixture.generation
        )
        let duplicate = outbox.apply(
            results: [result],
            currentTick: 2,
            accountGeneration: fixture.generation
        )

        XCTAssertEqual(duplicate, [.duplicateAcknowledgement(fixture.components[0])])
        XCTAssertEqual(
            outbox.acknowledgedComponents(operationID: fixture.envelope.operationID).count,
            1
        )

        let conflictingEnvelope = try SyncOperationEnvelope(
            operationID: fixture.envelope.operationID,
            namespaceDigest: fixture.envelope.namespaceDigest,
            semanticDigest: digest("f"),
            accountGeneration: fixture.generation,
            requiredComponents: fixture.components
        )
        XCTAssertThrowsError(
            try outbox.enqueue(
                envelope: conflictingEnvelope,
                bindings: fixture.bindings
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalSyncContractError,
                .operationSemanticMismatch
            )
        }
    }

    private func makeFixture(componentCount: Int) throws -> SyncFixture {
        let generation = try SyncAccountGeneration(7)
        let kinds: [SyncComponentKind] = [
            .namespace,
            .operationRoot,
            .eventEnvelope,
            .textManifest
        ]
        let components = try (0..<componentCount).map { index in
            try SyncComponentID(
                kind: kinds[index % kinds.count],
                logicalDigest: digest(String(format: "%x", index + 1))
            )
        }.sorted()
        let envelope = try SyncOperationEnvelope(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000001")!,
            namespaceDigest: digest("a"),
            semanticDigest: digest("b"),
            accountGeneration: generation,
            requiredComponents: components
        )
        let bindings = try components.enumerated().map { index, component in
            try SyncRecordBinding(
                component: component,
                opaqueRecordName: "record-\(index)",
                accountGeneration: generation
            )
        }
        return SyncFixture(
            generation: generation,
            components: components,
            envelope: envelope,
            bindings: bindings
        )
    }

    private func digest(_ character: String) -> String {
        String(repeating: character, count: 64)
    }

    private func result(
        for change: PendingRemoteChange,
        callbackAccountGeneration: SyncAccountGeneration? = nil,
        outcome: RemoteRecordOutcome
    ) -> RemoteRecordResult {
        RemoteRecordResult(
            binding: change.binding,
            callbackAccountGeneration: callbackAccountGeneration
                ?? change.binding.accountGeneration,
            attempt: change.attempt,
            leaseToken: change.leaseToken,
            outcome: outcome
        )
    }
}

private struct SyncFixture {
    var generation: SyncAccountGeneration
    var components: [SyncComponentID]
    var envelope: SyncOperationEnvelope
    var bindings: [SyncRecordBinding]
}
