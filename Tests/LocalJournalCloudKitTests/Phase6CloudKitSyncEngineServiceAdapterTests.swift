import Foundation
import CloudKit
@_spi(CloudKitInternalSupport) @testable import LocalJournalCloudKit
@_spi(CloudKitInternalSupport) @testable import LocalJournalCloudKitInternalSupport
@testable import LocalJournalCore
import XCTest

final class Phase6CloudKitSyncEngineServiceAdapterTests: XCTestCase {
    func testDefaultDisabledRefusesBeforeDriverOrDurableStore() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        let adapter = fixture.makeAdapter()

        await XCTAssertThrowsErrorAsync(
            try await adapter.requestSynchronization()
        ) { error in
            XCTAssertEqual(
                error as? CloudKitSyncEngineServiceAdapterError,
                .disabled
            )
        }
        await assertAdapterErrorAsync(.disabled) {
            _ = try await adapter.handleInboundChanges(
                [fixture.inboundEnvelope(name: "record-a")],
                moreComing: false,
                state: fixture.engineState(),
                callbackScope: fixture.scope
            )
        }

        XCTAssertEqual(fixture.driver.requestedScopes, [])
        XCTAssertEqual(fixture.store.operations, [])
    }

    func testEnabledRequestUsesOnlyInjectedDriverWithExactScope() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)

        try await adapter.requestSynchronization()

        XCTAssertEqual(fixture.driver.requestedScopes, [fixture.scope])
        XCTAssertEqual(fixture.store.operations, [])
    }

    func testAccountGenerationAndZoneFenceRejectBeforePersistence() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)
        let nextGeneration = try fixture.scope(
            generation: fixture.scope.accountSession.generation.rawValue + 1
        )
        let wrongZone = try fixture.scope(zoneName: "LocalJournalAuditV1-wrong")

        await assertAdapterErrorAsync(.staleAccountGeneration) {
            _ = try await adapter.handleInboundChanges(
                [fixture.inboundEnvelope(name: "record-a")],
                moreComing: false,
                state: fixture.engineState(),
                callbackScope: nextGeneration
            )
        }
        await assertAdapterErrorAsync(.zoneMismatch) {
            _ = try await adapter.handleOutboundResults(
                expectedChanges: fixture.changes,
                results: [fixture.result(for: fixture.changes[0], outcome: .success)],
                state: fixture.engineState(),
                callbackScope: wrongZone
            )
        }

        XCTAssertEqual(fixture.store.operations, [])
    }

    func testStaleOutboundAttemptOrLeaseCannotReachDurableStore() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)
        let current = fixture.changes[0]
        let staleAttempt = RemoteRecordResult(
            binding: current.binding,
            callbackAccountGeneration: fixture.scope.accountSession.generation,
            attempt: current.attempt + 1,
            leaseToken: current.leaseToken,
            outcome: .success
        )
        let staleLease = RemoteRecordResult(
            binding: current.binding,
            callbackAccountGeneration: fixture.scope.accountSession.generation,
            attempt: current.attempt,
            leaseToken: SyncAttemptLeaseToken(
                UUID(uuidString: "60000000-0000-4000-8000-000000000099")!
            ),
            outcome: .success
        )

        await assertAdapterErrorAsync(
            .staleAttempt(current.binding.opaqueRecordName)
        ) {
            _ = try await adapter.handleOutboundResults(
                expectedChanges: fixture.changes,
                results: [staleAttempt],
                state: fixture.engineState(),
                callbackScope: fixture.scope
            )
        }
        await assertAdapterErrorAsync(
            .staleAttempt(current.binding.opaqueRecordName)
        ) {
            _ = try await adapter.handleOutboundResults(
                expectedChanges: fixture.changes,
                results: [staleLease],
                state: fixture.engineState(),
                callbackScope: fixture.scope
            )
        }

        XCTAssertEqual(fixture.store.operations, [])
    }

    func testPartialOutboundResultsPersistExactResultWithoutStateOrEarlyACK() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 2)
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)
        let first = fixture.changes[0]

        let decision = try await adapter.handleOutboundResults(
            expectedChanges: fixture.changes,
            results: [fixture.result(for: first, outcome: .success)],
            state: fixture.engineState(),
            callbackScope: fixture.scope
        )

        XCTAssertEqual(
            decision,
            .awaitingRecordCallbacks(
                missingRecordNames: [fixture.changes[1].binding.opaqueRecordName]
            )
        )
        XCTAssertEqual(
            fixture.store.operations,
            [.applyOutbound([first.binding.opaqueRecordName])]
        )
        XCTAssertEqual(
            fixture.store.outbox.acknowledgedComponents(
                operationID: fixture.operationID
            ),
            [first.binding.component]
        )
        XCTAssertNotEqual(
            fixture.store.outbox.status(operationID: fixture.operationID),
            .acknowledged
        )
    }

    func testFullPerRecordOutcomesPersistBeforeStateAndFailurePreventsEarlyACK() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 2)
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)
        let results = [
            fixture.result(for: fixture.changes[0], outcome: .success),
            fixture.result(
                for: fixture.changes[1],
                outcome: .failure(.networkUnavailable)
            ),
        ]

        let decision = try await adapter.handleOutboundResults(
            expectedChanges: fixture.changes,
            results: results,
            state: fixture.engineState(),
            callbackScope: fixture.scope
        )

        XCTAssertEqual(decision, .stateAdvanced)
        XCTAssertEqual(
            fixture.store.operations,
            [
                .applyOutbound(
                    fixture.changes.map(\.binding.opaqueRecordName).sorted()
                ),
                .commitEngineState(fixture.scope.engineGeneration),
            ]
        )
        XCTAssertEqual(
            fixture.store.outbox.status(operationID: fixture.operationID),
            .retryScheduled
        )
        XCTAssertNotEqual(
            fixture.store.outbox.status(operationID: fixture.operationID),
            .acknowledged
        )
    }

    func testFailedOutboundDurabilityBlocksEngineStateCommit() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        fixture.store.failNextOutboundApply = true
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)

        await XCTAssertThrowsErrorAsync(
            try await adapter.handleOutboundResults(
                expectedChanges: fixture.changes,
                results: [
                    fixture.result(
                        for: fixture.changes[0],
                        outcome: .success
                    ),
                ],
                state: fixture.engineState(),
                callbackScope: fixture.scope
            )
        )

        XCTAssertEqual(fixture.store.operations, [])
        XCTAssertEqual(
            fixture.store.outbox.acknowledgedComponents(
                operationID: fixture.operationID
            ),
            []
        )
    }

    func testInboundPagesWaitForOneAtomicBatchWithCoveringState() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)

        let firstDecision = try await adapter.handleInboundChanges(
            [fixture.inboundEnvelope(name: "record-a")],
            moreComing: true,
            state: fixture.engineState(serialization: "intermediate"),
            callbackScope: fixture.scope
        )
        XCTAssertEqual(firstDecision, .awaitingRemoteChanges)
        XCTAssertEqual(
            fixture.store.operations,
            []
        )

        let finalDecision = try await adapter.handleInboundChanges(
            [fixture.inboundEnvelope(name: "record-b")],
            moreComing: false,
            state: fixture.engineState(serialization: "covering"),
            callbackScope: fixture.scope
        )
        XCTAssertEqual(finalDecision, .stateAdvanced)
        XCTAssertEqual(
            fixture.store.operations,
            [
                .applyInboundBatch(
                    ["record-a", "record-b"],
                    fixture.scope.engineGeneration
                ),
            ]
        )
    }

    func testFailedInboundStageAndMismatchedStateCannotAdvance() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        let adapter = fixture.makeAdapter(mode: .syntheticDevelopment)
        fixture.store.failNextInboxStage = true

        await XCTAssertThrowsErrorAsync(
            try await adapter.handleInboundChanges(
                [fixture.inboundEnvelope(name: "record-a")],
                moreComing: false,
                state: fixture.engineState(),
                callbackScope: fixture.scope
            )
        )
        XCTAssertEqual(fixture.store.operations, [])

        await assertAdapterErrorAsync(.engineStateScopeMismatch) {
            _ = try await adapter.handleInboundChanges(
                [fixture.inboundEnvelope(name: "record-b")],
                moreComing: false,
                state: fixture.engineState(zoneName: "LocalJournalAuditV1-wrong"),
                callbackScope: fixture.scope
            )
        }
        XCTAssertEqual(fixture.store.operations, [])
    }

    func testAsyncClosuresDirectlyAwaitJournalManagedStoreActorAPIs() async throws {
        let fixture = try ServiceAdapterFixture(componentCount: 1)
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "localjournal-phase6-async-store-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let store = try await JournalManagedStore.create(
            at: rootURL.appendingPathComponent("journal.sqlite"),
            scope: JournalManagedStoreScope(
                namespaceID: fixture.namespaceID,
                localStoreID: "phase6-async-store",
                migrationEpoch: "phase6-async-store",
                createdAtMilliseconds: 1_000,
                accountScopeDigest:
                    fixture.scope.accountSession.accountScopeDigest
            )
        )
        let adapter = CloudKitSyncEngineServiceAdapter(
            scope: fixture.scope,
            mode: .syntheticDevelopment,
            applyOutboundResults: { _ in },
            applyInboundBatch: { envelopes, state in
                _ = try await store.applyInboundBatch(
                    envelopes: envelopes,
                    engineState: state
                )
            },
            commitEngineState: { state in
                _ = try await store.persistSyncEngineState(state)
            }
        )

        _ = try await adapter.handleInboundChanges(
            [fixture.inboundEnvelope(name: "record-a")],
            moreComing: false,
            state: fixture.engineState(serialization: "covering"),
            callbackScope: fixture.scope
        )
        let laterState = JournalManagedSyncEngineState(
            namespaceID: fixture.namespaceID,
            accountScopeDigest:
                fixture.scope.accountSession.accountScopeDigest,
            zoneName: fixture.scope.zoneName,
            stateSerialization: Data("state-only".utf8),
            engineGeneration: fixture.scope.engineGeneration,
            updatedAtMilliseconds: 2_001
        )
        try await adapter.handleEngineStateUpdate(
            laterState,
            callbackScope: fixture.scope
        )

        let counts = try await store.inboundStateCounts()
        XCTAssertEqual(counts.inboxCount, 1)
        XCTAssertEqual(counts.engineStateCount, 1)
        let loaded = try await store.loadSyncEngineState(
            accountScopeDigest:
                fixture.scope.accountSession.accountScopeDigest,
            zoneName: fixture.scope.zoneName
        )
        XCTAssertEqual(loaded, laterState)
        await store.close()
    }

    private func assertAdapterErrorAsync(
        _ expected: CloudKitSyncEngineServiceAdapterError,
        operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await XCTAssertThrowsErrorAsync(
            try await operation(),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitSyncEngineServiceAdapterError,
                expected,
                file: file,
                line: line
            )
        }
    }

}

final class Phase6CloudKitConcreteSyncEngineDriverTests: XCTestCase {
    func testFactoryDefaultFuseRefusesBeforeEveryConstructionProbe() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)

        await assertConcreteError(.disabled) {
            _ = try await fixture.makeDriver()
        }

        XCTAssertEqual(fixture.constructor.steps, [])
        XCTAssertEqual(fixture.engine.requests, [])
    }

    func testIncompleteAuthorizationRefusesBeforeEveryConstructionProbe() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        var preflight = fixture.preflight
        preflight.teamIdentifier = nil

        await XCTAssertThrowsErrorAsync(
            try await fixture.makeDriver(
                mode: .syntheticDevelopment,
                preflight: preflight
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditGuardError,
                .missingTeamIdentifier
            )
        }

        XCTAssertEqual(fixture.constructor.steps, [])
        XCTAssertEqual(fixture.engine.requests, [])
    }

    func testAuthorizedFactoryConstructsExactPrivateScopeWithAutomaticSyncOff() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)

        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        XCTAssertEqual(
            fixture.constructor.steps,
            [.container, .privateDatabase, .syncEngine]
        )
        XCTAssertEqual(
            fixture.constructor.configuration?.authorization.containerIdentifier,
            fixture.preflight.containerIdentifier
        )
        XCTAssertEqual(
            fixture.constructor.configuration?.databaseScope,
            .privateDatabase
        )
        XCTAssertEqual(
            fixture.constructor.configuration?.scope.zoneName,
            fixture.scope.zoneName
        )
        XCTAssertEqual(
            fixture.constructor.configuration?.automaticallySync,
            false
        )
        XCTAssertEqual(driver.scope, fixture.scope)
        XCTAssertEqual(fixture.engine.requests, [])
    }

    func testAuthorizationZoneMismatchRefusesBeforeEveryConstructionProbe() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let wrongScope = try fixture.serviceFixture.scope(
            zoneName: "LocalJournalAuditV1-wrong"
        )

        await assertConcreteError(.authorizationScopeMismatch) {
            _ = try await fixture.makeDriver(
                mode: .syntheticDevelopment,
                scope: wrongScope
            )
        }

        XCTAssertEqual(fixture.constructor.steps, [])
    }

    func testWrongAccountNamespaceOrZoneInitialStateRefusesBeforeConstruction() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let exact = fixture.serviceFixture.engineState()
        let wrongStates = [
            JournalManagedSyncEngineState(
                namespaceID: "wrong-namespace",
                accountScopeDigest: exact.accountScopeDigest,
                zoneName: exact.zoneName,
                stateSerialization: exact.stateSerialization,
                engineGeneration: exact.engineGeneration,
                updatedAtMilliseconds: exact.updatedAtMilliseconds
            ),
            JournalManagedSyncEngineState(
                namespaceID: exact.namespaceID,
                accountScopeDigest: String(repeating: "f", count: 64),
                zoneName: exact.zoneName,
                stateSerialization: exact.stateSerialization,
                engineGeneration: exact.engineGeneration,
                updatedAtMilliseconds: exact.updatedAtMilliseconds
            ),
            fixture.serviceFixture.engineState(
                zoneName: "LocalJournalAuditV1-wrong"
            ),
        ]

        for wrongState in wrongStates {
            await assertConcreteError(.initialStateScopeMismatch) {
                _ = try await fixture.makeDriver(
                    mode: .syntheticDevelopment,
                    initialState: wrongState
                )
            }
        }

        XCTAssertEqual(fixture.constructor.steps, [])
    }

    func testInitialStateTimestampSeedsStrictlyMonotonicSDKStateUpdates() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let exact = fixture.serviceFixture.engineState()
        let initialState = JournalManagedSyncEngineState(
            namespaceID: exact.namespaceID,
            accountScopeDigest: exact.accountScopeDigest,
            zoneName: exact.zoneName,
            stateSerialization: Data("restart-initial".utf8),
            engineGeneration: exact.engineGeneration,
            updatedAtMilliseconds: 5_000
        )
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment,
            initialState: initialState
        )

        try await driver.receive(
            .stateUpdate(
                stateSerialization: Data("restart-next".utf8),
                observedAtMilliseconds: 100,
                callbackScope: fixture.scope
            )
        )

        XCTAssertEqual(
            fixture.serviceFixture.store.committedStates
                .map(\.updatedAtMilliseconds),
            [5_001]
        )
    }

    func testAsyncRequestFetchesThenSendsOnlyExactAuthorizedZone() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        try await driver.requestSynchronization(scope: fixture.scope)

        XCTAssertEqual(
            fixture.engine.requests,
            [
                .fetch(zoneName: fixture.scope.zoneName),
                .prepare(
                    recordNames: fixture.serviceFixture.changes
                        .map(\.binding.opaqueRecordName)
                        .sorted()
                ),
                .send(zoneName: fixture.scope.zoneName),
            ]
        )
    }

    func testMultipleHealthySDKStateUpdatesPersistInOrderWithoutEarlyACK() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        try await driver.receive(
            .stateUpdate(
                stateSerialization: Data("initial".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )
        try await driver.receive(
            .stateUpdate(
                stateSerialization: Data("internal".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )

        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            [
                .commitEngineState(fixture.scope.engineGeneration),
                .commitEngineState(fixture.scope.engineGeneration),
            ]
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.committedStates
                .map(\.updatedAtMilliseconds),
            [2_000, 2_001]
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.committedStates
                .map { String(decoding: $0.stateSerialization, as: UTF8.self) },
            ["initial", "internal"]
        )
        XCTAssertNotEqual(
            fixture.serviceFixture.store.outbox.status(
                operationID: fixture.serviceFixture.operationID
            ),
            .acknowledged
        )
    }

    func testEarlierPartialSentDurabilityFailurePoisonsLaterStateUpdate() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 2)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        await assertConcreteError(.incompletePerRecordResults) {
            try await driver.receive(
                .sentRecordZoneChanges(
                    expectedChanges: fixture.serviceFixture.changes,
                    results: [
                        fixture.serviceFixture.result(
                            for: fixture.serviceFixture.changes[0],
                            outcome: .success
                        ),
                    ],
                    callbackScope: fixture.scope
                )
            )
        }
        await assertConcreteError(.delegateEventRejected) {
            try await driver.receive(
                .stateUpdate(
                    stateSerialization: Data("blocked".utf8),
                    observedAtMilliseconds: 2_000,
                    callbackScope: fixture.scope
                )
            )
        }
        XCTAssertNotEqual(
            fixture.serviceFixture.store.outbox.status(
                operationID: fixture.serviceFixture.operationID
            ),
            .acknowledged
        )
    }

    func testEmptyFetchStateUpdatePersistsWithoutOutboxMutationOrEarlyACK() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        fixture.dueChanges = []
        fixture.engine.fetchEvent = .stateUpdate(
            stateSerialization: Data("empty-fetch".utf8),
            observedAtMilliseconds: 2_000,
            callbackScope: fixture.scope
        )
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        try await driver.requestSynchronization(scope: fixture.scope)

        XCTAssertEqual(
            fixture.engine.requests,
            [.fetch(zoneName: fixture.scope.zoneName)]
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            [.commitEngineState(fixture.scope.engineGeneration)]
        )
        XCTAssertNotEqual(
            fixture.serviceFixture.store.outbox.status(
                operationID: fixture.serviceFixture.operationID
            ),
            .acknowledged
        )
    }

    func testPendingBatchIntersectsEngineStateWithExactDueOutboxAndDropsUnknownDelete() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let due = fixture.dueChanges[0]
        let knownSave = CloudKitConcretePendingRecordChange(
            action: .save,
            recordName: due.change.binding.opaqueRecordName
        )
        let unknownDelete = CloudKitConcretePendingRecordChange(
            action: .delete,
            recordName: "lj1_unknown_delete"
        )

        XCTAssertEqual(
            try CloudKitConcretePendingChangeGate.selectBatch(
                enginePending: [unknownDelete, knownSave],
                dueChanges: fixture.dueChanges,
                scope: fixture.scope
            ),
            [knownSave]
        )
    }

    func testMismatchedDueOutboxScopeStopsBeforeEnginePrepareOrSend() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        fixture.dueChanges = [
            CloudKitConcreteDuePendingChange(
                action: .save,
                namespaceID: fixture.scope.namespaceID,
                accountScopeDigest:
                    fixture.scope.accountSession.accountScopeDigest,
                zoneName: "LocalJournalAuditV1-wrong",
                change: fixture.serviceFixture.changes[0]
            ),
        ]
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        await assertConcreteError(.duePendingChangeScopeMismatch) {
            try await driver.requestSynchronization(scope: fixture.scope)
        }

        XCTAssertEqual(
            fixture.engine.requests,
            [.fetch(zoneName: fixture.scope.zoneName)]
        )
    }

    func testRecordProviderOutputMustMatchExactRequestedRecordID() throws {
        let zoneID = CKRecordZone.ID(
            zoneName: CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
            ownerName: CKCurrentUserDefaultName
        )
        let requested = CKRecord.ID(
            recordName: "lj1_requested",
            zoneID: zoneID
        )
        let exact = CKRecord(
            recordType: "LJEventEnvelopeV1",
            recordID: requested
        )
        let mismatch = CKRecord(
            recordType: "LJEventEnvelopeV1",
            recordID: CKRecord.ID(
                recordName: "lj1_other",
                zoneID: zoneID
            )
        )

        XCTAssertNotNil(
            CloudKitConcretePendingChangeGate.exactProvidedRecord(
                requested: requested,
                provided: exact
            )
        )
        XCTAssertNil(
            CloudKitConcretePendingChangeGate.exactProvidedRecord(
                requested: requested,
                provided: mismatch
            )
        )
        XCTAssertNil(
            CloudKitConcretePendingChangeGate.exactProvidedRecord(
                requested: requested,
                provided: nil
            )
        )
    }

    func testSDKMappingOrSerializationFailurePoisonsEventPump() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        await assertConcreteError(.sdkEventRejected) {
            try await driver.receive(
                .sdkFailure(callbackScope: fixture.scope)
            )
        }
        await assertConcreteError(.delegateEventRejected) {
            try await driver.requestSynchronization(scope: fixture.scope)
        }

        XCTAssertEqual(fixture.engine.requests, [])
    }

    func testSentMapperCannotRedefineCapturedDueAttemptOrLeaseAuthority() throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let due = fixture.dueChanges[0]
        let exact = due.change
        let forged = PendingRemoteChange(
            operationID: exact.operationID,
            semanticDigest: exact.semanticDigest,
            binding: exact.binding,
            attempt: exact.attempt + 1,
            leaseToken: SyncAttemptLeaseToken(
                UUID(
                    uuidString:
                        "60000000-0000-4000-8000-000000000399"
                )!
            )
        )
        let forgedResult = RemoteRecordResult(
            binding: forged.binding,
            callbackAccountGeneration:
                fixture.scope.accountSession.generation,
            attempt: forged.attempt,
            leaseToken: forged.leaseToken,
            outcome: .success
        )

        XCTAssertThrowsError(
            try CloudKitConcretePendingChangeGate.validateSentCallback(
                expectedChanges: [forged],
                results: [forgedResult],
                dueChanges: fixture.dueChanges,
                scope: fixture.scope
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitConcreteSyncEngineDriverError,
                .sentCallbackAuthorityMismatch
            )
        }

        XCTAssertNoThrow(
            try CloudKitConcretePendingChangeGate.validateSentCallback(
                expectedChanges: [exact],
                results: [
                    fixture.serviceFixture.result(
                        for: exact,
                        outcome: .success
                    ),
                ],
                dueChanges: fixture.dueChanges,
                scope: fixture.scope
            )
        )
    }

    func testSentCallbackMayRepresentOneSDKBatchSubsetOfDueOutbox() throws {
        let fixture = try ConcreteDriverFixture(componentCount: 2)
        let batchChange = fixture.dueChanges[0].change

        XCTAssertNoThrow(
            try CloudKitConcretePendingChangeGate.validateSentCallback(
                expectedChanges: [batchChange],
                results: [
                    fixture.serviceFixture.result(
                        for: batchChange,
                        outcome: .success
                    ),
                ],
                dueChanges: fixture.dueChanges,
                scope: fixture.scope
            )
        )
    }

    func testSDKSentActualRecordCannotBeSubstitutedByMapper() throws {
        let fixture = try ConcreteDriverFixture(componentCount: 2)
        let actual = fixture.dueChanges[0]
        let substituted = fixture.dueChanges[1]

        XCTAssertThrowsError(
            try CloudKitConcretePendingChangeGate.validateSDKSentCallback(
                actualChanges: [actual.pendingRecordChange],
                expectedChanges: [substituted.change],
                results: [
                    fixture.serviceFixture.result(
                        for: substituted.change,
                        outcome: .success
                    ),
                ],
                dueChanges: fixture.dueChanges,
                scope: fixture.scope
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitConcreteSyncEngineDriverError,
                .sentCallbackAuthorityMismatch
            )
        }

        XCTAssertNoThrow(
            try CloudKitConcretePendingChangeGate.validateSDKSentCallback(
                actualChanges: [actual.pendingRecordChange],
                expectedChanges: [actual.change],
                results: [
                    fixture.serviceFixture.result(
                        for: actual.change,
                        outcome: .success
                    ),
                ],
                dueChanges: fixture.dueChanges,
                scope: fixture.scope
            )
        )
    }

    func testSDKFetchedMapperCannotSubstituteRecordIdentityOrScope() throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let zoneID = CKRecordZone.ID(
            zoneName: fixture.scope.zoneName,
            ownerName: CKCurrentUserDefaultName
        )
        let recordID = CKRecord.ID(
            recordName: "record-a",
            zoneID: zoneID
        )
        let exact = fixture.serviceFixture.inboundEnvelope(name: "record-a")

        XCTAssertNoThrow(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateMappedFetchedEnvelope(
                    exact,
                    recordID: recordID,
                    recordType: "LJEventEnvelopeV1",
                    scope: fixture.scope
                )
        )

        let substituted = [
            fixture.serviceFixture.inboundEnvelope(name: "record-b"),
            JournalManagedInboxEnvelope(
                namespaceID: exact.namespaceID,
                recordName: exact.recordName,
                recordType: "LJNamespaceV1",
                encodedTransport: exact.encodedTransport,
                receiveGeneration: exact.receiveGeneration,
                validationState: exact.validationState,
                receivedAtMilliseconds: exact.receivedAtMilliseconds
            ),
            JournalManagedInboxEnvelope(
                namespaceID: exact.namespaceID,
                recordName: exact.recordName,
                recordType: exact.recordType,
                encodedTransport: exact.encodedTransport,
                receiveGeneration: exact.receiveGeneration + 1,
                validationState: exact.validationState,
                receivedAtMilliseconds: exact.receivedAtMilliseconds
            ),
        ]
        for envelope in substituted {
            XCTAssertThrowsError(
                try CloudKitConcreteSyncEngineSDKEventScopeGate
                    .validateMappedFetchedEnvelope(
                        envelope,
                        recordID: recordID,
                        recordType: "LJEventEnvelopeV1",
                        scope: fixture.scope
                    )
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitConcreteSyncEngineDriverError,
                    .sdkEventRejected
                )
            }
        }
    }

    func testSDKRecordZoneLifecycleRequiresExactZoneAndNoFetchError() {
        let zoneID = CKRecordZone.ID(
            zoneName: CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
            ownerName: CKCurrentUserDefaultName
        )
        let wrongZoneID = CKRecordZone.ID(
            zoneName: "LocalJournalAuditV1-wrong",
            ownerName: CKCurrentUserDefaultName
        )

        XCTAssertNoThrow(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateRecordZoneFetchLifecycle(
                    zoneID: zoneID,
                    hasError: false,
                    authorizedZoneID: zoneID
                )
        )
        XCTAssertThrowsError(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateRecordZoneFetchLifecycle(
                    zoneID: wrongZoneID,
                    hasError: false,
                    authorizedZoneID: zoneID
                )
        )
        XCTAssertThrowsError(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateRecordZoneFetchLifecycle(
                    zoneID: zoneID,
                    hasError: true,
                    authorizedZoneID: zoneID
                )
        )
    }

    func testSDKFetchedDatabaseDeletionAlwaysFailsClosed() {
        let zoneID = CKRecordZone.ID(
            zoneName: CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
            ownerName: CKCurrentUserDefaultName
        )

        XCTAssertNoThrow(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateFetchedDatabaseChanges(
                    modifiedZoneIDs: [zoneID],
                    deletedZoneIDs: [],
                    authorizedZoneID: zoneID
                )
        )
        XCTAssertThrowsError(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateFetchedDatabaseChanges(
                    modifiedZoneIDs: [],
                    deletedZoneIDs: [zoneID],
                    authorizedZoneID: zoneID
                )
        )
    }

    func testSDKRejectsEverySentDatabaseMutation() {
        XCTAssertNoThrow(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateSentDatabaseChangeCount(0)
        )
        XCTAssertThrowsError(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateSentDatabaseChangeCount(1)
        )
    }

    func testSDKLifecycleScopesMustBeExactAuthorizedZone() {
        let zoneID = CKRecordZone.ID(
            zoneName: CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
            ownerName: CKCurrentUserDefaultName
        )
        let wrongZoneID = CKRecordZone.ID(
            zoneName: "LocalJournalAuditV1-wrong",
            ownerName: CKCurrentUserDefaultName
        )

        XCTAssertNoThrow(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateFetchScope(.zoneIDs([zoneID]), zoneID: zoneID)
        )
        XCTAssertThrowsError(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateFetchScope(.all, zoneID: zoneID)
        )
        XCTAssertNoThrow(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateSendScope(.zoneIDs([zoneID]), zoneID: zoneID)
        )
        XCTAssertThrowsError(
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateSendScope(
                    .zoneIDs([zoneID, wrongZoneID]),
                    zoneID: zoneID
                )
        )
    }

    func testDueAndEngineSetOrderingIsDeterministic() throws {
        let fixture = try ConcreteDriverFixture(componentCount: 2)
        let pending = fixture.dueChanges.map(\.pendingRecordChange)
        let forward = try CloudKitConcretePendingChangeGate.selectBatch(
            enginePending: pending,
            dueChanges: Array(fixture.dueChanges.reversed()),
            scope: fixture.scope
        )
        let reverse = try CloudKitConcretePendingChangeGate.selectBatch(
            enginePending: Array(pending.reversed()),
            dueChanges: fixture.dueChanges,
            scope: fixture.scope
        )

        XCTAssertEqual(forward, reverse)
        XCTAssertEqual(
            forward.map(\.recordName),
            forward.map(\.recordName).sorted()
        )
    }

    func testPublicConcreteTransportValuesHaveContentFreeDescriptionAndReflection() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(
            fixture.preflight
        )
        let stateSecret = "state-serialization-secret"
        let configuration =
            CloudKitConcreteSyncEngineConstructionConfiguration(
                authorization: authorization,
                scope: fixture.scope,
                databaseScope: .privateDatabase,
                automaticallySync: false,
                initialStateSerialization: Data(stateSecret.utf8)
            )
        let pending = fixture.dueChanges[0].pendingRecordChange
        let due = fixture.dueChanges[0]
        let envelope = fixture.serviceFixture.inboundEnvelope(
            name: "lj1_private_fetched_name"
        )
        let state = fixture.serviceFixture.engineState(
            serialization: stateSecret
        )
        let sdkBridge = CloudKitConcreteSyncEngineSDKBridge(
            mapFetchedRecord: { _, _ in envelope },
            mapFetchedDeletion: { _, _, _ in envelope },
            mapSentChanges: { _, _ in
                (fixture.serviceFixture.changes, [])
            },
            recordProvider: { _ in nil },
            reportFailure: { _ in },
            nowMilliseconds: { 1 }
        )
        let engineFactory = CloudKitConcreteSyncEngineFactory(
            constructor: fixture.constructor
        )
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )
        let binding = CloudKitConcreteSyncEngineDriverBinding()
        let compositionFactory =
            CloudKitConcreteSyncEngineCompositionFactory(
                engineFactory: engineFactory
            )
        let composition = try compositionFactory.make(
            preflight: fixture.preflight,
            scope: fixture.scope,
            mode: .syntheticDevelopment,
            initialState: nil,
            applyOutboundResults: { _ in },
            applyInboundBatch: { _, _ in },
            commitEngineState: { _ in },
            duePendingChangesProvider: { _ in fixture.dueChanges }
        )
        let values: [Any] = [
            configuration,
            CloudKitSyncEngineServiceMode.syntheticDevelopment,
            CloudKitConcreteSyncEngineDatabaseScope.privateDatabase,
            CloudKitConcretePendingRecordAction.save,
            pending,
            due,
            CloudKitConcreteSyncEngineEvent.fetchedRecordZoneChanges(
                modifications: [envelope],
                deletions: [],
                callbackScope: fixture.scope
            ),
            CloudKitConcreteSyncEngineEvent.stateUpdate(
                stateSerialization: state.stateSerialization,
                observedAtMilliseconds: state.updatedAtMilliseconds,
                callbackScope: fixture.scope
            ),
            CloudKitConcreteSyncEngineDriverError.sdkEventRejected,
            fixture.scope,
            CloudKitSyncEngineServiceAdapterError.unexpectedResult(
                pending.recordName
            ),
            CloudKitSyncEngineServiceDecision.awaitingRecordCallbacks(
                missingRecordNames: [pending.recordName]
            ),
            sdkBridge,
            engineFactory,
            driver,
            binding,
            compositionFactory,
            composition,
            CloudKitConcreteSyncEngineDurableEventSink(
                adapter: composition.adapter
            ),
        ]
        let rendered = values.flatMap {
            [String(describing: $0), String(reflecting: $0)]
        }.joined(separator: "\n")

        for forbidden in [
            fixture.scope.namespaceID,
            fixture.scope.accountSession.accountScopeDigest,
            fixture.scope.zoneName,
            pending.recordName,
            envelope.recordName,
            stateSecret,
            fixture.preflight.accountAlias!,
            fixture.preflight.teamIdentifier!,
            fixture.preflight.deviceIdentifier!,
            fixture.preflight.taskOwnershipMarker!,
            fixture.preflight.containerIdentifier,
        ] {
            XCTAssertFalse(
                rendered.contains(forbidden),
                "Description leaked forbidden content: \(forbidden)"
            )
        }
    }

    func testUnboundDriverRelayFailsClosedAndBindingIsOneTime() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let relay = CloudKitConcreteSyncEngineDriverBinding()
        let adapter = CloudKitSyncEngineServiceAdapter(
            scope: fixture.scope,
            mode: .syntheticDevelopment,
            serviceDriver: relay,
            applyOutboundResults: { _ in },
            applyInboundBatch: { _, _ in },
            commitEngineState: { _ in }
        )

        await assertAdapterErrorAsync(.serviceDriverUnavailable) {
            try await adapter.requestSynchronization()
        }
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )
        try relay.bind(driver)
        try await adapter.requestSynchronization()
        XCTAssertThrowsError(try relay.bind(driver)) { error in
            XCTAssertEqual(
                error as? CloudKitConcreteSyncEngineDriverError,
                .driverAlreadyBound
            )
        }
    }

    func testCompositionAdapterRequestAndDriverDelegateShareOneDurableAdapter() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let composition = try CloudKitConcreteSyncEngineCompositionFactory(
            engineFactory: CloudKitConcreteSyncEngineFactory(
                constructor: fixture.constructor
            )
        ).make(
            preflight: fixture.preflight,
            scope: fixture.scope,
            mode: .syntheticDevelopment,
            initialState: nil,
            applyOutboundResults: {
                try fixture.serviceFixture.store.applyOutbound($0)
            },
            applyInboundBatch: {
                try fixture.serviceFixture.store.applyInboundBatch(
                    $0,
                    state: $1
                )
            },
            commitEngineState: {
                try fixture.serviceFixture.store.commitEngineState($0)
            },
            duePendingChangesProvider: { _ in fixture.dueChanges }
        )

        try await composition.adapter.requestSynchronization()
        try await composition.driver.receive(
            .fetchedRecordZoneChanges(
                modifications: [
                    fixture.serviceFixture.inboundEnvelope(name: "record-a"),
                ],
                deletions: [],
                callbackScope: fixture.scope
            )
        )
        try await composition.driver.receive(
            .stateUpdate(
                stateSerialization: Data("composition-state".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )

        XCTAssertEqual(
            fixture.engine.requests,
            [
                .fetch(zoneName: fixture.scope.zoneName),
                .prepare(
                    recordNames: fixture.dueChanges
                        .map(\.change.binding.opaqueRecordName)
                        .sorted()
                ),
                .send(zoneName: fixture.scope.zoneName),
            ]
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            [
                .applyInboundBatch(
                    ["record-a"],
                    fixture.scope.engineGeneration
                ),
            ]
        )
    }

    func testCompositionAcceptsAsyncActorDurabilityInExactEventOrder() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let durableStore = RecordingAsyncSyncEngineDurableStore()
        let composition = try CloudKitConcreteSyncEngineCompositionFactory(
            engineFactory: CloudKitConcreteSyncEngineFactory(
                constructor: fixture.constructor
            )
        ).make(
            preflight: fixture.preflight,
            scope: fixture.scope,
            mode: .syntheticDevelopment,
            initialState: nil,
            applyOutboundResults: {
                try await durableStore.applyOutbound($0)
            },
            applyInboundBatch: {
                try await durableStore.applyInboundBatch($0, state: $1)
            },
            commitEngineState: {
                try await durableStore.commitEngineState($0)
            },
            duePendingChangesProvider: { _ in fixture.dueChanges }
        )

        try await composition.driver.receive(
            .fetchedRecordZoneChanges(
                modifications: [
                    fixture.serviceFixture.inboundEnvelope(name: "record-a"),
                ],
                deletions: [],
                callbackScope: fixture.scope
            )
        )
        try await composition.driver.receive(
            .stateUpdate(
                stateSerialization: Data("async-state".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )

        let operations = await durableStore.operations
        XCTAssertEqual(
            operations,
            [
                .applyInboundBatch(
                    ["record-a"],
                    fixture.scope.engineGeneration
                ),
            ]
        )
    }

    func testAsyncActorDurabilityFailurePoisonsLaterStateUpdate() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let durableStore = RecordingAsyncSyncEngineDurableStore(
            failNextInboxStage: true
        )
        let composition = try CloudKitConcreteSyncEngineCompositionFactory(
            engineFactory: CloudKitConcreteSyncEngineFactory(
                constructor: fixture.constructor
            )
        ).make(
            preflight: fixture.preflight,
            scope: fixture.scope,
            mode: .syntheticDevelopment,
            initialState: nil,
            applyOutboundResults: {
                try await durableStore.applyOutbound($0)
            },
            applyInboundBatch: {
                try await durableStore.applyInboundBatch($0, state: $1)
            },
            commitEngineState: {
                try await durableStore.commitEngineState($0)
            },
            duePendingChangesProvider: { _ in fixture.dueChanges }
        )

        try await composition.driver.receive(
            .fetchedRecordZoneChanges(
                modifications: [
                    fixture.serviceFixture.inboundEnvelope(name: "record-a"),
                ],
                deletions: [],
                callbackScope: fixture.scope
            )
        )
        await XCTAssertThrowsErrorAsync(
            try await composition.driver.receive(
                .stateUpdate(
                    stateSerialization: Data("must-not-commit".utf8),
                    observedAtMilliseconds: 2_000,
                    callbackScope: fixture.scope
                )
            )
        )
        await assertConcreteError(.delegateEventRejected) {
            try await composition.driver.receive(
                .stateUpdate(
                    stateSerialization: Data("still-must-not-commit".utf8),
                    observedAtMilliseconds: 2_001,
                    callbackScope: fixture.scope
                )
            )
        }

        let operations = await durableStore.operations
        XCTAssertEqual(operations, [])
    }

    func testRequestAndDelegateScopeFenceRejectBeforeEngineOrPersistence() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )
        let wrongZone = try fixture.serviceFixture.scope(
            zoneName: "LocalJournalAuditV1-wrong"
        )

        await assertConcreteError(.callbackScopeMismatch) {
            try await driver.requestSynchronization(scope: wrongZone)
        }
        await assertConcreteError(.callbackScopeMismatch) {
            try await driver.receive(
                .fetchedRecordZoneChanges(
                    modifications: [
                        fixture.serviceFixture.inboundEnvelope(name: "record-a"),
                    ],
                    deletions: [],
                    callbackScope: wrongZone
                )
            )
        }

        XCTAssertEqual(fixture.engine.requests, [])
        XCTAssertEqual(fixture.serviceFixture.store.operations, [])
    }

    func testFetchedModificationsAndDeletionsAreDurableBeforeStateSerialization() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        try await driver.receive(
            .fetchedRecordZoneChanges(
                modifications: [
                    fixture.serviceFixture.inboundEnvelope(name: "record-a"),
                ],
                deletions: [
                    fixture.serviceFixture.inboundEnvelope(name: "deleted-b"),
                ],
                callbackScope: fixture.scope
            )
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            []
        )

        try await driver.receive(
            .stateUpdate(
                stateSerialization: Data("covering".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            [
                .applyInboundBatch(
                    ["record-a", "deleted-b"],
                    fixture.scope.engineGeneration
                ),
            ]
        )
    }

    func testMultipleFetchedPagesThenMultipleStateUpdatesKeepDurableOrder() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        for name in ["record-a", "record-b"] {
            try await driver.receive(
                .fetchedRecordZoneChanges(
                    modifications: [
                        fixture.serviceFixture.inboundEnvelope(name: name),
                    ],
                    deletions: [],
                    callbackScope: fixture.scope
                )
            )
        }
        XCTAssertEqual(fixture.serviceFixture.store.operations, [])

        try await driver.receive(
            .stateUpdate(
                stateSerialization: Data("covering".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )
        try await driver.receive(
            .stateUpdate(
                stateSerialization: Data("scheduler".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )

        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            [
                .applyInboundBatch(
                    ["record-a", "record-b"],
                    fixture.scope.engineGeneration
                ),
                .commitEngineState(fixture.scope.engineGeneration),
            ]
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.committedStates
                .map(\.updatedAtMilliseconds),
            [2_000, 2_001]
        )
    }

    func testFailedFetchedDurabilityBlocksLaterStateSerialization() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        fixture.serviceFixture.store.failNextInboxStage = true
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        try await driver.receive(
            .fetchedRecordZoneChanges(
                modifications: [
                    fixture.serviceFixture.inboundEnvelope(name: "record-a"),
                ],
                deletions: [],
                callbackScope: fixture.scope
            )
        )
        await XCTAssertThrowsErrorAsync(
            try await driver.receive(
                .stateUpdate(
                    stateSerialization: Data("blocked".utf8),
                    observedAtMilliseconds: 2_000,
                    callbackScope: fixture.scope
                )
            )
        )
        await assertConcreteError(.delegateEventRejected) {
            try await driver.receive(
                .stateUpdate(
                    stateSerialization: Data("still-blocked".utf8),
                    observedAtMilliseconds: 2_001,
                    callbackScope: fixture.scope
                )
            )
        }

        XCTAssertEqual(fixture.serviceFixture.store.operations, [])
    }

    func testSentPartialFailurePersistsEveryRecordBeforeStateAndNeverWholeOperationACKs() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 2)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )
        let results = [
            fixture.serviceFixture.result(
                for: fixture.serviceFixture.changes[0],
                outcome: .success
            ),
            fixture.serviceFixture.result(
                for: fixture.serviceFixture.changes[1],
                outcome: .failure(.networkUnavailable)
            ),
        ]

        try await driver.receive(
            .sentRecordZoneChanges(
                expectedChanges: fixture.serviceFixture.changes,
                results: results,
                callbackScope: fixture.scope
            )
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            [
                .applyOutbound(
                    fixture.serviceFixture.changes
                        .map(\.binding.opaqueRecordName)
                        .sorted()
                ),
            ]
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.outbox.status(
                operationID: fixture.serviceFixture.operationID
            ),
            .retryScheduled
        )

        try await driver.receive(
            .stateUpdate(
                stateSerialization: Data("sent-state".utf8),
                observedAtMilliseconds: 2_000,
                callbackScope: fixture.scope
            )
        )
        XCTAssertEqual(
            fixture.serviceFixture.store.operations.last,
            .commitEngineState(fixture.scope.engineGeneration)
        )
        XCTAssertNotEqual(
            fixture.serviceFixture.store.outbox.status(
                operationID: fixture.serviceFixture.operationID
            ),
            .acknowledged
        )
    }

    func testMissingPerRecordCallbackCannotAuthorizeStateSerialization() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 2)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        await assertConcreteError(.incompletePerRecordResults) {
            try await driver.receive(
                .sentRecordZoneChanges(
                    expectedChanges: fixture.serviceFixture.changes,
                    results: [
                        fixture.serviceFixture.result(
                            for: fixture.serviceFixture.changes[0],
                            outcome: .success
                        ),
                    ],
                    callbackScope: fixture.scope
                )
            )
        }
        await assertConcreteError(.delegateEventRejected) {
            try await driver.receive(
                .stateUpdate(
                    stateSerialization: Data("blocked".utf8),
                    observedAtMilliseconds: 2_000,
                    callbackScope: fixture.scope
                )
            )
        }

        XCTAssertEqual(
            fixture.serviceFixture.store.operations,
            [
                .applyOutbound([
                    fixture.serviceFixture.changes[0].binding.opaqueRecordName,
                ]),
            ]
        )
    }

    func testAccountChangePermanentlyStopsGenerationBeforePersistence() async throws {
        let fixture = try ConcreteDriverFixture(componentCount: 1)
        let driver = try await fixture.makeDriver(
            mode: .syntheticDevelopment
        )

        try await driver.receive(
            .accountChanged(callbackScope: fixture.scope)
        )
        await assertConcreteError(.accountSessionInvalidated) {
            try await driver.requestSynchronization(scope: fixture.scope)
        }
        await assertConcreteError(.accountSessionInvalidated) {
            try await driver.receive(
                .fetchedRecordZoneChanges(
                    modifications: [
                        fixture.serviceFixture.inboundEnvelope(name: "record-a"),
                    ],
                    deletions: [],
                    callbackScope: fixture.scope
                )
            )
        }

        XCTAssertEqual(fixture.engine.requests, [])
        XCTAssertEqual(fixture.serviceFixture.store.operations, [])
    }

    private func assertConcreteError(
        _ expected: CloudKitConcreteSyncEngineDriverError,
        operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await XCTAssertThrowsErrorAsync(
            try await operation(),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitConcreteSyncEngineDriverError,
                expected,
                file: file,
                line: line
            )
        }
    }

    private func assertAdapterErrorAsync(
        _ expected: CloudKitSyncEngineServiceAdapterError,
        operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await XCTAssertThrowsErrorAsync(
            try await operation(),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitSyncEngineServiceAdapterError,
                expected,
                file: file,
                line: line
            )
        }
    }
}

private struct ServiceAdapterFixture {
    let operationID = UUID(
        uuidString: "60000000-0000-4000-8000-000000000201"
    )!
    let namespaceID = String(repeating: "a", count: 64)
    let scope: CloudKitSyncEngineServiceScope
    let changes: [PendingRemoteChange]
    let store: RecordingSyncEngineDurableStore
    let driver = RecordingSyncEngineServiceDriver()

    init(componentCount: Int) throws {
        let session = try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: "b", count: 64),
            generation: SyncAccountGeneration(7)
        )
        scope = CloudKitSyncEngineServiceScope(
            namespaceID: namespaceID,
            accountSession: session,
            zoneName: CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
            engineGeneration: 7
        )
        let kinds: [SyncComponentKind] = [.namespace, .eventEnvelope]
        let components = try (0..<componentCount).map { index in
            try SyncComponentID(
                kind: kinds[index],
                logicalDigest: String(
                    repeating: String(format: "%x", index + 1),
                    count: 64
                )
            )
        }
        let envelope = try SyncOperationEnvelope(
            operationID: operationID,
            namespaceDigest: namespaceID,
            semanticDigest: String(repeating: "c", count: 64),
            accountGeneration: session.generation,
            requiredComponents: components
        )
        let bindings = try components.enumerated().map { index, component in
            try SyncRecordBinding(
                component: component,
                opaqueRecordName: "lj1_service_\(index)",
                accountGeneration: session.generation
            )
        }
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: envelope, bindings: bindings)
        changes = outbox.prepareBatch(
            currentTick: 0,
            accountGeneration: session.generation,
            limit: componentCount
        )
        store = RecordingSyncEngineDurableStore(
            outbox: outbox,
            accountGeneration: session.generation
        )
    }

    func makeAdapter(
        mode: CloudKitSyncEngineServiceMode = .disabled
    ) -> CloudKitSyncEngineServiceAdapter {
        CloudKitSyncEngineServiceAdapter(
            scope: scope,
            mode: mode,
            serviceDriver: driver,
            applyOutboundResults: { try store.applyOutbound($0) },
            applyInboundBatch: {
                try store.applyInboundBatch($0, state: $1)
            },
            commitEngineState: { try store.commitEngineState($0) }
        )
    }

    func scope(
        generation: UInt64? = nil,
        zoneName: String? = nil
    ) throws -> CloudKitSyncEngineServiceScope {
        CloudKitSyncEngineServiceScope(
            namespaceID: namespaceID,
            accountSession: try CloudKitAccountSessionFence(
                accountScopeDigest: scope.accountSession.accountScopeDigest,
                generation: SyncAccountGeneration(
                    generation ?? scope.accountSession.generation.rawValue
                )
            ),
            zoneName: zoneName ?? scope.zoneName,
            engineGeneration: Int64(
                generation ?? UInt64(scope.engineGeneration)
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

    func inboundEnvelope(name: String) -> JournalManagedInboxEnvelope {
        JournalManagedInboxEnvelope(
            namespaceID: namespaceID,
            recordName: name,
            recordType: "LJEventEnvelopeV1",
            encodedTransport: Data("synthetic-\(name)".utf8),
            receiveGeneration: scope.engineGeneration,
            validationState: 0,
            receivedAtMilliseconds: 1_000
        )
    }

    func engineState(
        serialization: String = "engine-state",
        zoneName: String? = nil
    ) -> JournalManagedSyncEngineState {
        JournalManagedSyncEngineState(
            namespaceID: namespaceID,
            accountScopeDigest: scope.accountSession.accountScopeDigest,
            zoneName: zoneName ?? scope.zoneName,
            stateSerialization: Data(serialization.utf8),
            engineGeneration: scope.engineGeneration,
            updatedAtMilliseconds: 2_000
        )
    }
}

private enum RecordingServiceOperation: Equatable {
    case applyOutbound([String])
    case applyInboundBatch([String], Int64)
    case commitEngineState(Int64)
}

private enum RecordingServiceStoreError: Error {
    case injectedOutboundFailure
    case injectedInboxFailure
}

private actor RecordingAsyncSyncEngineDurableStore {
    private(set) var operations: [RecordingServiceOperation] = []
    private var failNextInboxStage: Bool

    init(failNextInboxStage: Bool = false) {
        self.failNextInboxStage = failNextInboxStage
    }

    func applyOutbound(_ results: [RemoteRecordResult]) throws {
        operations.append(
            .applyOutbound(
                results.map(\.binding.opaqueRecordName).sorted()
            )
        )
    }

    func applyInboundBatch(
        _ envelopes: [JournalManagedInboxEnvelope],
        state: JournalManagedSyncEngineState
    ) throws {
        if failNextInboxStage {
            failNextInboxStage = false
            throw RecordingServiceStoreError.injectedInboxFailure
        }
        operations.append(
            .applyInboundBatch(
                envelopes.map(\.recordName),
                state.engineGeneration
            )
        )
    }

    func commitEngineState(
        _ state: JournalManagedSyncEngineState
    ) throws {
        operations.append(.commitEngineState(state.engineGeneration))
    }
}

private final class RecordingSyncEngineDurableStore: @unchecked Sendable {
    var outbox: JournalSyncOutbox
    var failNextOutboundApply = false
    var failNextInboxStage = false
    private(set) var operations: [RecordingServiceOperation] = []
    private(set) var committedStates: [JournalManagedSyncEngineState] = []
    private let accountGeneration: SyncAccountGeneration

    init(
        outbox: JournalSyncOutbox,
        accountGeneration: SyncAccountGeneration
    ) {
        self.outbox = outbox
        self.accountGeneration = accountGeneration
    }

    func applyOutbound(_ results: [RemoteRecordResult]) throws {
        if failNextOutboundApply {
            failNextOutboundApply = false
            throw RecordingServiceStoreError.injectedOutboundFailure
        }
        _ = outbox.apply(
            results: results,
            currentTick: 1,
            accountGeneration: accountGeneration
        )
        operations.append(
            .applyOutbound(
                results.map(\.binding.opaqueRecordName).sorted()
            )
        )
    }

    func applyInboundBatch(
        _ envelopes: [JournalManagedInboxEnvelope],
        state: JournalManagedSyncEngineState
    ) throws {
        if failNextInboxStage {
            failNextInboxStage = false
            throw RecordingServiceStoreError.injectedInboxFailure
        }
        committedStates.append(state)
        operations.append(
            .applyInboundBatch(
                envelopes.map(\.recordName),
                state.engineGeneration
            )
        )
    }

    func commitEngineState(_ state: JournalManagedSyncEngineState) throws {
        committedStates.append(state)
        operations.append(.commitEngineState(state.engineGeneration))
    }
}

private final class RecordingSyncEngineServiceDriver:
    CloudKitSyncEngineServiceDriving,
    @unchecked Sendable
{
    private(set) var requestedScopes: [CloudKitSyncEngineServiceScope] = []

    func requestSynchronization(
        scope: CloudKitSyncEngineServiceScope
    ) async throws {
        requestedScopes.append(scope)
    }
}

private final class ConcreteDriverFixture: @unchecked Sendable {
    let serviceFixture: ServiceAdapterFixture
    let scope: CloudKitSyncEngineServiceScope
    let preflight: CloudKitDevelopmentAuditPreflight
    let engine = RecordingConcreteSyncEngine()
    var dueChanges: [CloudKitConcreteDuePendingChange]
    lazy var constructor = RecordingConcreteSyncEngineConstructor(
        engine: engine
    )

    init(componentCount: Int) throws {
        let exactServiceFixture = try ServiceAdapterFixture(
            componentCount: componentCount
        )
        let exactScope = exactServiceFixture.scope
        serviceFixture = exactServiceFixture
        scope = exactScope
        dueChanges = exactServiceFixture.changes.map {
            CloudKitConcreteDuePendingChange(
                action: .save,
                namespaceID: exactScope.namespaceID,
                accountScopeDigest:
                    exactScope.accountSession.accountScopeDigest,
                zoneName: exactScope.zoneName,
                change: $0
            )
        }
        let runID = UUID(
            uuidString: "60000000-0000-4000-8000-000000000301"
        )!
        preflight = CloudKitDevelopmentAuditPreflight(
            allowRealDevelopmentAudit: true,
            authorizedContainerIdentifier:
                "iCloud.com.example.daypost",
            containerIdentifier: "iCloud.com.example.daypost",
            authorizedTaskOwnershipMarker: "phase6-concrete-driver",
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: "synthetic-qa",
            teamIdentifier: "TEAMTEST",
            deviceIdentifier: "task-owned-device",
            runID: runID,
            zoneName: exactScope.zoneName,
            taskOwnershipMarker: "phase6-concrete-driver"
        )
    }

    func makeDriver(
        mode: CloudKitSyncEngineServiceMode = .disabled,
        preflight: CloudKitDevelopmentAuditPreflight? = nil,
        scope: CloudKitSyncEngineServiceScope? = nil,
        initialState: JournalManagedSyncEngineState? = nil
    ) async throws -> CloudKitConcreteSyncEngineDriver {
        let exactScope = scope ?? self.scope
        let adapter = serviceFixture.makeAdapter(
            mode: .syntheticDevelopment
        )
        return try CloudKitConcreteSyncEngineFactory(
            constructor: constructor
        ).make(
            preflight: preflight ?? self.preflight,
            scope: exactScope,
            mode: mode,
            initialState: initialState,
            eventSink: CloudKitConcreteSyncEngineDurableEventSink(
                adapter: adapter
            ),
            duePendingChangesProvider: { [weak self] requestedScope in
                guard let self else { return [] }
                XCTAssertEqual(requestedScope, self.scope)
                return self.dueChanges
            }
        )
    }
}

private enum RecordingConcreteRequest: Equatable {
    case fetch(zoneName: String)
    case prepare(recordNames: [String])
    case send(zoneName: String)
}

private enum RecordingConcreteSyncEngineFailurePoint {
    case prepare
    case send
}

private enum RecordingConcreteSyncEngineError: Error, Equatable {
    case injectedPrepareFailure
    case injectedSendFailure
}

private final class RecordingConcreteSyncEngine:
    CloudKitConcreteSyncEngineOperating,
    @unchecked Sendable
{
    private(set) var requests: [RecordingConcreteRequest] = []
    var failure: RecordingConcreteSyncEngineFailurePoint?
    var fetchEvent: CloudKitConcreteSyncEngineEvent?
    var prepareEvent: CloudKitConcreteSyncEngineEvent?
    var eventHandler: CloudKitConcreteSyncEngineEventHandler?

    func fetchChanges(zoneName: String) async throws {
        requests.append(.fetch(zoneName: zoneName))
        if let fetchEvent, let eventHandler {
            await eventHandler(fetchEvent)
        }
    }

    func sendChanges(zoneName: String) async throws {
        requests.append(.send(zoneName: zoneName))
        if failure == .send {
            throw RecordingConcreteSyncEngineError.injectedSendFailure
        }
    }

    func preparePendingChanges(
        _ changes: [CloudKitConcreteDuePendingChange],
        zoneName: String
    ) async throws {
        requests.append(
            .prepare(
                recordNames: changes
                    .map(\.change.binding.opaqueRecordName)
                    .sorted()
            )
        )
        if let prepareEvent, let eventHandler {
            await eventHandler(prepareEvent)
        }
        if failure == .prepare {
            throw RecordingConcreteSyncEngineError.injectedPrepareFailure
        }
    }
}

private final class RecordingConcreteSyncEngineConstructor:
    CloudKitConcreteSyncEngineConstructing,
    @unchecked Sendable
{
    enum Step: Equatable {
        case container
        case privateDatabase
        case syncEngine
    }

    let engine: RecordingConcreteSyncEngine
    private(set) var steps: [Step] = []
    private(set) var configuration:
        CloudKitConcreteSyncEngineConstructionConfiguration?

    init(engine: RecordingConcreteSyncEngine) {
        self.engine = engine
    }

    func construct(
        configuration: CloudKitConcreteSyncEngineConstructionConfiguration,
        eventHandler: @escaping CloudKitConcreteSyncEngineEventHandler
    ) throws -> any CloudKitConcreteSyncEngineOperating {
        self.configuration = configuration
        engine.eventHandler = eventHandler
        steps.append(.container)
        steps.append(.privateDatabase)
        steps.append(.syncEngine)
        return engine
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (any Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error to be thrown", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
