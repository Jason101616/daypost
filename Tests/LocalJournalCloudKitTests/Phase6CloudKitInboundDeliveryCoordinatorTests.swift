import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCore

final class Phase6CloudKitInboundDeliveryCoordinatorTests: XCTestCase {
    func testInboxStagesBeforeEngineStateAndMoreComingBlocksAdvance() throws {
        let fixture = try InboundCoordinatorFixture(label: "ordered-delivery")
        let coordinator = fixture.makeCoordinator()

        try coordinator.handleRemoteChanges(
            [fixture.envelope(name: "record-a", payload: "payload-a")],
            moreComing: true,
            callbackSession: fixture.session
        )
        try assertCoordinatorError(.moreChangesPending) {
            try coordinator.handleStateUpdate(
                fixture.engineState(generation: 7),
                callbackSession: fixture.session
            )
        }
        XCTAssertEqual(fixture.store.operations, [.stage(["record-a"])])

        try coordinator.handleRemoteChanges(
            [fixture.envelope(name: "record-b", payload: "payload-b")],
            moreComing: false,
            callbackSession: fixture.session
        )
        try coordinator.handleStateUpdate(
            fixture.engineState(generation: 7),
            callbackSession: fixture.session
        )

        XCTAssertEqual(
            fixture.store.operations,
            [
                .stage(["record-a"]),
                .stage(["record-b"]),
                .commitEngineState(7),
            ]
        )
        XCTAssertEqual(fixture.store.stagedRecordNames, ["record-a", "record-b"])
    }

    func testDuplicateAndReorderedDeliveriesConvergeBeforeOneStateAdvance() throws {
        let forward = try InboundCoordinatorFixture(label: "forward")
        let reversed = try InboundCoordinatorFixture(label: "reversed")

        try deliverDuplicateSequence(
            coordinator: forward.makeCoordinator(),
            fixture: forward,
            first: "record-a",
            second: "record-b"
        )
        try deliverDuplicateSequence(
            coordinator: reversed.makeCoordinator(),
            fixture: reversed,
            first: "record-b",
            second: "record-a"
        )

        XCTAssertEqual(forward.store.stagedRecordNames, ["record-a", "record-b"])
        XCTAssertEqual(reversed.store.stagedRecordNames, forward.store.stagedRecordNames)
        XCTAssertEqual(forward.store.committedStates, [forward.engineState(generation: 7)])
        XCTAssertEqual(reversed.store.committedStates, [reversed.engineState(generation: 7)])
        XCTAssertEqual(forward.store.operations.last, .commitEngineState(7))
        XCTAssertEqual(reversed.store.operations.last, .commitEngineState(7))
    }

    func testStateUpdateWithoutDurableDeliveryAndFailedStageCannotAdvance() throws {
        let fixture = try InboundCoordinatorFixture(label: "failed-stage")
        let coordinator = fixture.makeCoordinator()

        try assertCoordinatorError(.stateUpdateWithoutDurableDelivery) {
            try coordinator.handleStateUpdate(
                fixture.engineState(generation: 7),
                callbackSession: fixture.session
            )
        }

        fixture.store.failNextStage = true
        XCTAssertThrowsError(
            try coordinator.handleRemoteChanges(
                [fixture.envelope(name: "record-a", payload: "payload-a")],
                moreComing: false,
                callbackSession: fixture.session
            )
        )
        try assertCoordinatorError(.stateUpdateWithoutDurableDelivery) {
            try coordinator.handleStateUpdate(
                fixture.engineState(generation: 7),
                callbackSession: fixture.session
            )
        }

        XCTAssertTrue(fixture.store.stagedRecordNames.isEmpty)
        XCTAssertTrue(fixture.store.committedStates.isEmpty)
        XCTAssertTrue(fixture.store.operations.isEmpty)
    }

    func testAccountGenerationChangeRejectsDeliveryAndPendingStateCommit() throws {
        let fixture = try InboundCoordinatorFixture(label: "account-fence")
        let coordinator = fixture.makeCoordinator()
        let nextSession = try fixture.session(generation: 8)

        try assertCoordinatorError(.staleAccountGeneration) {
            try coordinator.handleRemoteChanges(
                [fixture.envelope(name: "record-stale", payload: "stale")],
                moreComing: false,
                callbackSession: nextSession
            )
        }
        XCTAssertTrue(fixture.store.operations.isEmpty)

        try coordinator.handleRemoteChanges(
            [fixture.envelope(name: "record-current", payload: "current")],
            moreComing: false,
            callbackSession: fixture.session
        )
        try assertCoordinatorError(.staleAccountGeneration) {
            try coordinator.handleStateUpdate(
                fixture.engineState(generation: 8),
                callbackSession: nextSession
            )
        }

        XCTAssertEqual(fixture.store.operations, [.stage(["record-current"])])
        XCTAssertEqual(fixture.store.stagedRecordNames, ["record-current"])
        XCTAssertTrue(fixture.store.committedStates.isEmpty)
    }

    private func deliverDuplicateSequence(
        coordinator: CloudKitInboundDeliveryCoordinator,
        fixture: InboundCoordinatorFixture,
        first: String,
        second: String
    ) throws {
        try coordinator.handleRemoteChanges(
            [
                fixture.envelope(name: first, payload: first),
                fixture.envelope(name: second, payload: second),
            ],
            moreComing: true,
            callbackSession: fixture.session
        )
        try coordinator.handleRemoteChanges(
            [
                fixture.envelope(name: second, payload: second),
                fixture.envelope(name: first, payload: first),
            ],
            moreComing: false,
            callbackSession: fixture.session
        )
        try coordinator.handleStateUpdate(
            fixture.engineState(generation: 7),
            callbackSession: fixture.session
        )
    }

    private func assertCoordinatorError(
        _ expected: CloudKitInboundDeliveryCoordinatorError,
        operation: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(
                error as? CloudKitInboundDeliveryCoordinatorError,
                expected,
                file: file,
                line: line
            )
        }
    }
}

private struct InboundCoordinatorFixture {
    let namespaceID = String(repeating: "a", count: 64)
    let accountScopeDigest = String(repeating: "b", count: 64)
    let zoneName = "LocalJournalAuditV1-task-owned"
    let session: CloudKitAccountSessionFence
    let store = RecordingInboundDurableStore()

    init(label: String) throws {
        session = try CloudKitAccountSessionFence(
            accountScopeDigest: accountScopeDigest,
            generation: SyncAccountGeneration(7)
        )
        store.label = label
    }

    func makeCoordinator() -> CloudKitInboundDeliveryCoordinator {
        CloudKitInboundDeliveryCoordinator(
            boundSession: session,
            stageInbox: { try store.stage($0) },
            commitEngineState: { try store.commit($0) }
        )
    }

    func session(generation: UInt64) throws -> CloudKitAccountSessionFence {
        try CloudKitAccountSessionFence(
            accountScopeDigest: accountScopeDigest,
            generation: SyncAccountGeneration(generation)
        )
    }

    func envelope(
        name: String,
        payload: String,
        generation: Int64 = 7
    ) -> JournalManagedInboxEnvelope {
        JournalManagedInboxEnvelope(
            namespaceID: namespaceID,
            recordName: name,
            recordType: "LJEventEnvelopeV1",
            encodedTransport: Data(payload.utf8),
            receiveGeneration: generation,
            validationState: 0,
            receivedAtMilliseconds: 1_000 + generation
        )
    }

    func engineState(generation: Int64) -> JournalManagedSyncEngineState {
        JournalManagedSyncEngineState(
            namespaceID: namespaceID,
            accountScopeDigest: accountScopeDigest,
            zoneName: zoneName,
            stateSerialization: Data("engine-state-\(generation)".utf8),
            engineGeneration: generation,
            updatedAtMilliseconds: 2_000 + generation
        )
    }
}

private enum InboundStoreOperation: Equatable {
    case stage([String])
    case commitEngineState(Int64)
}

private enum RecordingInboundStoreError: Error {
    case injectedStageFailure
    case conflictingDuplicate
}

private final class RecordingInboundDurableStore: @unchecked Sendable {
    var label = ""
    var failNextStage = false
    private(set) var operations: [InboundStoreOperation] = []
    private(set) var committedStates: [JournalManagedSyncEngineState] = []
    private var staged: [String: JournalManagedInboxEnvelope] = [:]

    var stagedRecordNames: [String] {
        staged.keys.sorted()
    }

    func stage(_ envelopes: [JournalManagedInboxEnvelope]) throws {
        if failNextStage {
            failNextStage = false
            throw RecordingInboundStoreError.injectedStageFailure
        }
        for envelope in envelopes {
            if let existing = staged[envelope.recordName], existing != envelope {
                throw RecordingInboundStoreError.conflictingDuplicate
            }
        }
        for envelope in envelopes {
            staged[envelope.recordName] = envelope
        }
        operations.append(.stage(envelopes.map(\.recordName)))
    }

    func commit(_ state: JournalManagedSyncEngineState) throws {
        committedStates.append(state)
        operations.append(.commitEngineState(state.engineGeneration))
    }
}
