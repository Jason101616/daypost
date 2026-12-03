import Foundation
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport
@testable import LocalJournalCore
import XCTest

final class Phase6CloudKitManagedStoreDeliveryBridgeTests: XCTestCase {
    func testOneTransportSendExpandsToEveryExactManagedOwnerACK() async throws {
        let fixture = try ManagedDeliveryBridgeFixture()
        let first = fixture.managedChange(ownerKind: .operation)
        let second = fixture.managedChange(ownerKind: .event)
        let recorder = ManagedDeliveryBridgeRecorder(claimed: [first, second])
        let bridge = fixture.makeBridge(recorder: recorder)

        let due = try await bridge.duePendingChanges(
            callbackScope: fixture.scope
        )
        XCTAssertEqual(due.count, 1)
        let pending = try XCTUnwrap(due.first?.change)
        XCTAssertEqual(pending.operationID, fixture.operationID)
        XCTAssertEqual(pending.semanticDigest, fixture.semanticDigest)
        XCTAssertEqual(pending.binding.component.kind, .eventEnvelope)
        XCTAssertEqual(pending.binding.component.logicalDigest, fixture.logicalDigest)
        XCTAssertEqual(pending.binding.opaqueRecordName, fixture.recordName)
        XCTAssertEqual(
            pending.binding.accountGeneration,
            fixture.scope.accountSession.generation
        )
        XCTAssertEqual(pending.attempt, 1)
        XCTAssertEqual(pending.leaseToken.rawValue, fixture.leaseUUID)

        try await bridge.applyOutboundResults([
            RemoteRecordResult(
                binding: pending.binding,
                callbackAccountGeneration:
                    fixture.scope.accountSession.generation,
                attempt: pending.attempt,
                leaseToken: pending.leaseToken,
                outcome: .success
            ),
        ])

        let applied = await recorder.appliedSnapshot()
        XCTAssertEqual(applied.count, 1)
        let ownerResults = try XCTUnwrap(applied.first)
        XCTAssertEqual(ownerResults.count, 2)
        XCTAssertEqual(
            Set(ownerResults.map(\.change.ownerKind.rawValue)),
            Set([
                JournalManagedRemoteOwnerKind.operation.rawValue,
                JournalManagedRemoteOwnerKind.event.rawValue,
            ])
        )
        XCTAssertTrue(ownerResults.allSatisfy {
            $0.disposition == .success(serverChangeTag: nil)
                && $0.observedAtMilliseconds == fixture.now
        })
    }

    func testUnknownRecordTypeAndEveryScopeOrLeaseMismatchFailBeforeSend()
        async throws
    {
        let fixture = try ManagedDeliveryBridgeFixture()
        let exact = fixture.managedChange(ownerKind: .operation)
        let mismatches: [JournalManagedPendingRemoteChange] = [
            fixture.replacing(exact, recordType: "LJUnknownV1"),
            fixture.replacing(exact, namespaceID: String(repeating: "9", count: 64)),
            fixture.replacing(
                exact,
                lease: fixture.replacing(
                    exact.lease,
                    accountScopeDigest: String(repeating: "8", count: 64)
                )
            ),
            fixture.replacing(
                exact,
                lease: fixture.replacing(
                    exact.lease,
                    engineGeneration: fixture.scope.engineGeneration + 1
                )
            ),
            fixture.replacing(
                exact,
                lease: fixture.replacing(
                    exact.lease,
                    attemptCount: Int64(UInt32.max) + 1
                )
            ),
            fixture.replacing(
                exact,
                lease: fixture.replacing(exact.lease, token: "not-a-uuid")
            ),
        ]

        for mismatch in mismatches {
            let recorder = ManagedDeliveryBridgeRecorder(claimed: [mismatch])
            let bridge = fixture.makeBridge(recorder: recorder)
            do {
                _ = try await bridge.duePendingChanges(
                    callbackScope: fixture.scope
                )
                XCTFail("Every mismatched managed lease must fail closed")
            } catch {
                XCTAssertEqual(
                    error as? CloudKitManagedStoreDeliveryBridgeError,
                    .managedAuthorityMismatch
                )
            }
        }
    }

    func testDuplicateExactManagedOwnerFailsBeforeTransportSend() async throws {
        let fixture = try ManagedDeliveryBridgeFixture()
        let duplicated = fixture.managedChange(ownerKind: .operation)
        let recorder = ManagedDeliveryBridgeRecorder(
            claimed: [duplicated, duplicated]
        )
        let bridge = fixture.makeBridge(recorder: recorder)

        do {
            _ = try await bridge.duePendingChanges(
                callbackScope: fixture.scope
            )
            XCTFail("A duplicate durable owner must fail before transport send")
        } catch {
            XCTAssertEqual(
                error as? CloudKitManagedStoreDeliveryBridgeError,
                .duplicateManagedAuthority
            )
        }
    }

    func testRetryableAndTerminalFailuresMapToDurableManagedDisposition()
        async throws
    {
        let fixture = try ManagedDeliveryBridgeFixture()

        let retryRecorder = ManagedDeliveryBridgeRecorder(
            claimed: [fixture.managedChange(ownerKind: .operation)]
        )
        let retryBridge = fixture.makeBridge(recorder: retryRecorder)
        let retryDue = try await retryBridge.duePendingChanges(
            callbackScope: fixture.scope
        )
        let retryChange = try XCTUnwrap(retryDue.first?.change)
        try await retryBridge.applyOutboundResults([
            fixture.result(for: retryChange, outcome: .failure(.networkUnavailable)),
        ])
        let retrySnapshot = await retryRecorder.appliedSnapshot()
        let retryApplied = try XCTUnwrap(retrySnapshot.first?.first)
        XCTAssertEqual(
            retryApplied.disposition,
            .retryable(
                failure: .networkUnavailable,
                nextAttemptAtMilliseconds: fixture.now + 1
            )
        )

        let terminalRecorder = ManagedDeliveryBridgeRecorder(
            claimed: [fixture.managedChange(ownerKind: .operation)]
        )
        let terminalBridge = fixture.makeBridge(recorder: terminalRecorder)
        let terminalDue = try await terminalBridge.duePendingChanges(
            callbackScope: fixture.scope
        )
        let terminalChange = try XCTUnwrap(terminalDue.first?.change)
        try await terminalBridge.applyOutboundResults([
            fixture.result(for: terminalChange, outcome: .failure(.notAuthenticated)),
        ])
        let terminalSnapshot = await terminalRecorder.appliedSnapshot()
        let terminalApplied = try XCTUnwrap(terminalSnapshot.first?.first)
        XCTAssertEqual(
            terminalApplied.disposition,
            .terminal(failure: .notAuthenticated)
        )
    }

    func testStaleCallbackCannotReachManagedResultApplier() async throws {
        let fixture = try ManagedDeliveryBridgeFixture()
        let recorder = ManagedDeliveryBridgeRecorder(
            claimed: [fixture.managedChange(ownerKind: .operation)]
        )
        let bridge = fixture.makeBridge(recorder: recorder)
        let due = try await bridge.duePendingChanges(callbackScope: fixture.scope)
        let pending = try XCTUnwrap(due.first?.change)
        let stale = PendingRemoteChange(
            operationID: pending.operationID,
            semanticDigest: pending.semanticDigest,
            binding: pending.binding,
            attempt: pending.attempt + 1,
            leaseToken: SyncAttemptLeaseToken(UUID())
        )

        do {
            try await bridge.applyOutboundResults([
                fixture.result(for: stale, outcome: .success),
            ])
            XCTFail("A stale callback must fail before the managed applier")
        } catch {
            XCTAssertEqual(
                error as? CloudKitManagedStoreDeliveryBridgeError,
                .callbackAuthorityMismatch
            )
        }
        let applied = await recorder.appliedSnapshot()
        XCTAssertTrue(applied.isEmpty)
    }
}

private actor ManagedDeliveryBridgeRecorder {
    let claimed: [JournalManagedPendingRemoteChange]
    private var applied: [[JournalManagedRemoteRecordResult]] = []

    init(claimed: [JournalManagedPendingRemoteChange]) {
        self.claimed = claimed
    }

    func claim(
        accountScopeDigest: String,
        engineGeneration: Int64,
        nowMilliseconds: Int64,
        leaseDurationMilliseconds: Int64,
        maximumOperationCount: Int
    ) -> [JournalManagedPendingRemoteChange] {
        claimed
    }

    func apply(_ results: [JournalManagedRemoteRecordResult]) {
        applied.append(results)
    }

    func appliedSnapshot() -> [[JournalManagedRemoteRecordResult]] { applied }
}

private struct ManagedDeliveryBridgeFixture {
    let namespaceID = String(repeating: "1", count: 64)
    let accountScopeDigest = String(repeating: "2", count: 64)
    let operationLogicalDigest = String(repeating: "3", count: 64)
    let semanticDigest = String(repeating: "4", count: 64)
    let logicalDigest = String(repeating: "5", count: 64)
    let eventHash = String(repeating: "6", count: 64)
    let recordName = "lj1_bridge_record"
    let operationID = UUID(
        uuidString: "60000000-0000-4000-8000-000000000001"
    )!
    let leaseUUID = UUID(
        uuidString: "60000000-0000-4000-8000-000000000002"
    )!
    let now: Int64 = 1_000
    let scope: CloudKitSyncEngineServiceScope

    init() throws {
        scope = CloudKitSyncEngineServiceScope(
            namespaceID: namespaceID,
            accountSession: try CloudKitAccountSessionFence(
                accountScopeDigest: accountScopeDigest,
                generation: SyncAccountGeneration(7)
            ),
            zoneName: "LocalJournalManagedV1",
            engineGeneration: 9
        )
    }

    func makeBridge(
        recorder: ManagedDeliveryBridgeRecorder
    ) -> CloudKitManagedStoreDeliveryBridge {
        CloudKitManagedStoreDeliveryBridge(
            scope: scope,
            leaseDurationMilliseconds: 500,
            maximumOperationCount: 8,
            nowMilliseconds: { now },
            claim: { account, generation, now, duration, maximum in
                await recorder.claim(
                    accountScopeDigest: account,
                    engineGeneration: generation,
                    nowMilliseconds: now,
                    leaseDurationMilliseconds: duration,
                    maximumOperationCount: maximum
                )
            },
            apply: { results in await recorder.apply(results) }
        )
    }

    func managedChange(
        ownerKind: JournalManagedRemoteOwnerKind
    ) -> JournalManagedPendingRemoteChange {
        JournalManagedPendingRemoteChange(
            namespaceID: namespaceID,
            changeID: "change-one",
            operationID: operationID.uuidString.lowercased(),
            operationLogicalKind: 0,
            operationLogicalDigest: operationLogicalDigest,
            operationSemanticDigest: semanticDigest,
            ownerKind: ownerKind,
            ownerDigest: ownerKind == .operation
                ? operationLogicalDigest : eventHash,
            logicalDigest: logicalDigest,
            recordType: "LJEventEnvelopeV1",
            recordName: recordName,
            eventHash: ownerKind == .event ? eventHash : nil,
            lease: JournalManagedRemoteDeliveryLease(
                accountScopeDigest: accountScopeDigest,
                engineGeneration: scope.engineGeneration,
                attemptCount: 1,
                token: leaseUUID.uuidString.lowercased(),
                expiresAtMilliseconds: now + 500
            )
        )
    }

    func result(
        for change: PendingRemoteChange,
        outcome: RemoteRecordOutcome
    ) -> RemoteRecordResult {
        RemoteRecordResult(
            binding: change.binding,
            callbackAccountGeneration: scope.accountSession.generation,
            attempt: change.attempt,
            leaseToken: change.leaseToken,
            outcome: outcome
        )
    }

    func replacing(
        _ change: JournalManagedPendingRemoteChange,
        namespaceID: String? = nil,
        recordType: String? = nil,
        lease: JournalManagedRemoteDeliveryLease? = nil
    ) -> JournalManagedPendingRemoteChange {
        JournalManagedPendingRemoteChange(
            namespaceID: namespaceID ?? change.namespaceID,
            changeID: change.changeID,
            operationID: change.operationID,
            operationLogicalKind: change.operationLogicalKind,
            operationLogicalDigest: change.operationLogicalDigest,
            operationSemanticDigest: change.operationSemanticDigest,
            ownerKind: change.ownerKind,
            ownerDigest: change.ownerDigest,
            logicalDigest: change.logicalDigest,
            recordType: recordType ?? change.recordType,
            recordName: change.recordName,
            eventHash: change.eventHash,
            lease: lease ?? change.lease
        )
    }

    func replacing(
        _ lease: JournalManagedRemoteDeliveryLease,
        accountScopeDigest: String? = nil,
        engineGeneration: Int64? = nil,
        attemptCount: Int64? = nil,
        token: String? = nil
    ) -> JournalManagedRemoteDeliveryLease {
        JournalManagedRemoteDeliveryLease(
            accountScopeDigest:
                accountScopeDigest ?? lease.accountScopeDigest,
            engineGeneration: engineGeneration ?? lease.engineGeneration,
            attemptCount: attemptCount ?? lease.attemptCount,
            token: token ?? lease.token,
            expiresAtMilliseconds: lease.expiresAtMilliseconds
        )
    }
}
