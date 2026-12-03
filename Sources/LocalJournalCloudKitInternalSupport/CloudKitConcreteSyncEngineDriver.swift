import CloudKit
import Foundation
import LocalJournalCore

@_spi(CloudKitInternalSupport) import LocalJournalCloudKit
public enum CloudKitConcreteSyncEngineDriverError:
    Error,
    Equatable,
    Sendable
{
    case disabled
    case authorizationScopeMismatch
    case callbackScopeMismatch
    case incompletePerRecordResults
    case accountSessionInvalidated
    case delegateEventRejected
    case sdkEventRejected
    case duePendingChangeScopeMismatch
    case duplicateDuePendingChange
    case sentCallbackAuthorityMismatch
    case driverAlreadyBound
    case invalidStateSerialization
    case initialStateScopeMismatch
}

/// The only database scope supported by the concrete Phase 6 driver.
public enum CloudKitConcreteSyncEngineDatabaseScope: Equatable, Sendable {
    case privateDatabase
}

/// Content-free construction input captured only after the complete
/// Development audit preflight succeeds.
public struct CloudKitConcreteSyncEngineConstructionConfiguration: Sendable {
    public let authorization: CloudKitDevelopmentAuditAuthorization
    public let scope: CloudKitSyncEngineServiceScope
    public let databaseScope: CloudKitConcreteSyncEngineDatabaseScope
    public let automaticallySync: Bool
    public let initialStateSerialization: Data?

    public init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        scope: CloudKitSyncEngineServiceScope,
        databaseScope: CloudKitConcreteSyncEngineDatabaseScope,
        automaticallySync: Bool,
        initialStateSerialization: Data?
    ) {
        self.authorization = authorization
        self.scope = scope
        self.databaseScope = databaseScope
        self.automaticallySync = automaticallySync
        self.initialStateSerialization = initialStateSerialization
    }
}

public enum CloudKitConcretePendingRecordAction: Hashable, Sendable {
    case save
    case delete
}

public struct CloudKitConcretePendingRecordChange:
    Hashable,
    Sendable
{
    public let action: CloudKitConcretePendingRecordAction
    public let recordName: String

    public init(
        action: CloudKitConcretePendingRecordAction,
        recordName: String
    ) {
        self.action = action
        self.recordName = recordName
    }
}

/// One exact due-outbox lease. Scope fields are repeated deliberately so a
/// stale account/namespace/zone callback cannot be converted into engine work.
public struct CloudKitConcreteDuePendingChange: Hashable, Sendable {
    public let action: CloudKitConcretePendingRecordAction
    public let namespaceID: String
    public let accountScopeDigest: String
    public let zoneName: String
    public let change: PendingRemoteChange

    public init(
        action: CloudKitConcretePendingRecordAction,
        namespaceID: String,
        accountScopeDigest: String,
        zoneName: String,
        change: PendingRemoteChange
    ) {
        self.action = action
        self.namespaceID = namespaceID
        self.accountScopeDigest = accountScopeDigest
        self.zoneName = zoneName
        self.change = change
    }

    public var pendingRecordChange: CloudKitConcretePendingRecordChange {
        CloudKitConcretePendingRecordChange(
            action: action,
            recordName: change.binding.opaqueRecordName
        )
    }
}

/// Pure allowlist gate shared by the fake and live engine paths. Engine state
/// is never treated as send authority; it is intersected with exact due work.
public enum CloudKitConcretePendingChangeGate {
    public static func orderedValidatedDueChanges(
        _ dueChanges: [CloudKitConcreteDuePendingChange],
        scope: CloudKitSyncEngineServiceScope
    ) throws -> [CloudKitConcreteDuePendingChange] {
        var seenRecordNames = Set<String>()
        for due in dueChanges {
            guard due.namespaceID == scope.namespaceID,
                  due.accountScopeDigest
                    == scope.accountSession.accountScopeDigest,
                  due.zoneName == scope.zoneName,
                  due.change.binding.accountGeneration
                    == scope.accountSession.generation,
                  !due.change.binding.opaqueRecordName.isEmpty else {
                throw CloudKitConcreteSyncEngineDriverError
                    .duePendingChangeScopeMismatch
            }
            guard seenRecordNames.insert(
                due.change.binding.opaqueRecordName
            ).inserted else {
                throw CloudKitConcreteSyncEngineDriverError
                    .duplicateDuePendingChange
            }
        }
        return dueChanges.sorted {
            let lhsName = $0.change.binding.opaqueRecordName
            let rhsName = $1.change.binding.opaqueRecordName
            if lhsName != rhsName { return lhsName < rhsName }
            return actionOrder($0.action) < actionOrder($1.action)
        }
    }

    public static func validateDueChanges(
        _ dueChanges: [CloudKitConcreteDuePendingChange],
        scope: CloudKitSyncEngineServiceScope
    ) throws -> Set<CloudKitConcretePendingRecordChange> {
        Set(
            try orderedValidatedDueChanges(
                dueChanges,
                scope: scope
            ).map(\.pendingRecordChange)
        )
    }

    public static func selectBatch(
        enginePending: [CloudKitConcretePendingRecordChange],
        dueChanges: [CloudKitConcreteDuePendingChange],
        scope: CloudKitSyncEngineServiceScope
    ) throws -> [CloudKitConcretePendingRecordChange] {
        let due = try validateDueChanges(dueChanges, scope: scope)
        return Array(Set(enginePending).intersection(due)).sorted {
            if $0.recordName != $1.recordName {
                return $0.recordName < $1.recordName
            }
            return actionOrder($0.action) < actionOrder($1.action)
        }
    }

    public static func validateSentCallback(
        expectedChanges: [PendingRemoteChange],
        results: [RemoteRecordResult],
        dueChanges: [CloudKitConcreteDuePendingChange],
        scope: CloudKitSyncEngineServiceScope
    ) throws {
        let due = try orderedValidatedDueChanges(
            dueChanges,
            scope: scope
        ).map(\.change)
        guard !expectedChanges.isEmpty else {
            throw CloudKitConcreteSyncEngineDriverError
                .sentCallbackAuthorityMismatch
        }
        let expectedByName = Dictionary(
            uniqueKeysWithValues: due.map {
                ($0.binding.opaqueRecordName, $0)
            }
        )
        var callbackExpectedNames = Set<String>()
        for expected in expectedChanges {
            let name = expected.binding.opaqueRecordName
            guard callbackExpectedNames.insert(name).inserted,
                  expectedByName[name] == expected else {
                throw CloudKitConcreteSyncEngineDriverError
                    .sentCallbackAuthorityMismatch
            }
        }
        var resultNames = Set<String>()
        for result in results {
            let name = result.binding.opaqueRecordName
            guard resultNames.insert(name).inserted,
                  let expected = expectedByName[name],
                  result.binding == expected.binding,
                  result.callbackAccountGeneration
                    == scope.accountSession.generation,
                  result.attempt == expected.attempt,
                  result.leaseToken == expected.leaseToken else {
                throw CloudKitConcreteSyncEngineDriverError
                    .sentCallbackAuthorityMismatch
            }
        }
    }

    public static func validateSDKSentCallback(
        actualChanges: [CloudKitConcretePendingRecordChange],
        expectedChanges: [PendingRemoteChange],
        results: [RemoteRecordResult],
        dueChanges: [CloudKitConcreteDuePendingChange],
        scope: CloudKitSyncEngineServiceScope
    ) throws {
        try validateSentCallback(
            expectedChanges: expectedChanges,
            results: results,
            dueChanges: dueChanges,
            scope: scope
        )
        let orderedDue = try orderedValidatedDueChanges(
            dueChanges,
            scope: scope
        )
        let dueByName = Dictionary(
            uniqueKeysWithValues: orderedDue.map {
                ($0.change.binding.opaqueRecordName, $0)
            }
        )
        let actualNames = actualChanges.map(\.recordName)
        guard !actualChanges.isEmpty,
              actualNames.allSatisfy({ !$0.isEmpty }),
              Set(actualNames).count == actualChanges.count,
              expectedChanges.count == actualChanges.count,
              results.count == actualChanges.count else {
            throw CloudKitConcreteSyncEngineDriverError
                .sentCallbackAuthorityMismatch
        }
        var mappedExpectedActions: [CloudKitConcretePendingRecordChange] = []
        for expected in expectedChanges {
            guard let due = dueByName[
                expected.binding.opaqueRecordName
            ] else {
                throw CloudKitConcreteSyncEngineDriverError
                    .sentCallbackAuthorityMismatch
            }
            mappedExpectedActions.append(due.pendingRecordChange)
        }
        let expectedNames = Set(
            expectedChanges.map(\.binding.opaqueRecordName)
        )
        let resultNames = Set(results.map(\.binding.opaqueRecordName))
        guard Set(mappedExpectedActions) == Set(actualChanges),
              expectedNames == Set(actualNames),
              resultNames == Set(actualNames) else {
            throw CloudKitConcreteSyncEngineDriverError
                .sentCallbackAuthorityMismatch
        }
    }

    public static func exactProvidedRecord(
        requested: CKRecord.ID,
        provided: CKRecord?
    ) -> CKRecord? {
        guard let provided, provided.recordID == requested else {
            return nil
        }
        return provided
    }

    private static func actionOrder(
        _ action: CloudKitConcretePendingRecordAction
    ) -> Int {
        switch action {
        case .save: return 0
        case .delete: return 1
        }
    }
}

/// Pure SDK event/scope checks used before any event reaches durable storage.
/// The concrete driver owns one exact zone and no database-level mutations.
enum CloudKitConcreteSyncEngineSDKEventScopeGate {
    static func validateMappedFetchedEnvelope(
        _ envelope: JournalManagedInboxEnvelope,
        recordID: CKRecord.ID,
        recordType: CKRecord.RecordType,
        scope: CloudKitSyncEngineServiceScope
    ) throws {
        guard envelope.namespaceID == scope.namespaceID,
              envelope.recordName == recordID.recordName,
              envelope.recordType == recordType,
              !envelope.encodedTransport.isEmpty,
              envelope.receiveGeneration == scope.engineGeneration,
              envelope.receivedAtMilliseconds >= 0 else {
            throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
        }
    }

    static func validateFetchedDatabaseChanges(
        modifiedZoneIDs: [CKRecordZone.ID],
        deletedZoneIDs: [CKRecordZone.ID],
        authorizedZoneID: CKRecordZone.ID
    ) throws {
        guard deletedZoneIDs.isEmpty,
              modifiedZoneIDs.allSatisfy({ $0 == authorizedZoneID }) else {
            throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
        }
    }

    static func validateSentDatabaseChangeCount(_ count: Int) throws {
        guard count == 0 else {
            throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
        }
    }

    static func validateRecordZoneFetchLifecycle(
        zoneID: CKRecordZone.ID,
        hasError: Bool,
        authorizedZoneID: CKRecordZone.ID
    ) throws {
        guard zoneID == authorizedZoneID, !hasError else {
            throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
        }
    }

    static func validateFetchScope(
        _ scope: CKSyncEngine.FetchChangesOptions.Scope,
        zoneID: CKRecordZone.ID
    ) throws {
        guard case .zoneIDs(let zoneIDs) = scope,
              zoneIDs.count == 1,
              zoneIDs[0] == zoneID else {
            throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
        }
    }

    static func validateSendScope(
        _ scope: CKSyncEngine.SendChangesOptions.Scope,
        zoneID: CKRecordZone.ID
    ) throws {
        guard case .zoneIDs(let zoneIDs) = scope,
              zoneIDs.count == 1,
              zoneIDs[0] == zoneID else {
            throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
        }
    }
}

/// Transport-neutral delegate events used by offline tests and by the live SDK
/// bridge after it has converted CKRecord values into bounded durable inputs.
public enum CloudKitConcreteSyncEngineEvent: Sendable {
    case sdkFailure(callbackScope: CloudKitSyncEngineServiceScope)
    case accountChanged(callbackScope: CloudKitSyncEngineServiceScope)
    case fetchedRecordZoneChanges(
        modifications: [JournalManagedInboxEnvelope],
        deletions: [JournalManagedInboxEnvelope],
        callbackScope: CloudKitSyncEngineServiceScope
    )
    case sentRecordZoneChanges(
        expectedChanges: [PendingRemoteChange],
        results: [RemoteRecordResult],
        callbackScope: CloudKitSyncEngineServiceScope
    )
    case stateUpdate(
        stateSerialization: Data,
        observedAtMilliseconds: Int64,
        callbackScope: CloudKitSyncEngineServiceScope
    )

    fileprivate var callbackScope: CloudKitSyncEngineServiceScope {
        switch self {
        case .sdkFailure(let callbackScope),
             .accountChanged(let callbackScope),
             .fetchedRecordZoneChanges(_, _, let callbackScope),
             .sentRecordZoneChanges(_, _, let callbackScope),
             .stateUpdate(_, _, let callbackScope):
            return callbackScope
        }
    }
}

public typealias CloudKitConcreteSyncEngineEventHandler = @Sendable (
    CloudKitConcreteSyncEngineEvent
) async -> Void

/// Small injectable engine surface. Tests use a pure in-memory implementation;
/// only the production constructor below wraps CKSyncEngine.
public protocol CloudKitConcreteSyncEngineOperating: Sendable {
    func fetchChanges(zoneName: String) async throws
    func preparePendingChanges(
        _ changes: [CloudKitConcreteDuePendingChange],
        zoneName: String
    ) async throws
    func sendChanges(zoneName: String) async throws
}

/// Injectable construction seam used to prove that a refused preflight reaches
/// no container, private-database, or engine construction step.
public protocol CloudKitConcreteSyncEngineConstructing: Sendable {
    func construct(
        configuration: CloudKitConcreteSyncEngineConstructionConfiguration,
        eventHandler: @escaping CloudKitConcreteSyncEngineEventHandler
    ) throws -> any CloudKitConcreteSyncEngineOperating
}

protocol CloudKitConcreteSyncEngineEventSinking: Sendable {
    func handle(_ event: CloudKitConcreteSyncEngineEvent) async throws
}

/// Connects the serialized concrete event pump to the asynchronous durable
/// adapter. A fetched callback stages modifications and deletion markers
/// together; a sent callback stages exact per-record results. A later state
/// event is the only path that commits opaque engine state.
public final class CloudKitConcreteSyncEngineDurableEventSink:
    CloudKitConcreteSyncEngineEventSinking,
    @unchecked Sendable
{
    private let adapter: CloudKitSyncEngineServiceAdapter

    public init(adapter: CloudKitSyncEngineServiceAdapter) {
        self.adapter = adapter
    }

    func handle(
        _ event: CloudKitConcreteSyncEngineEvent
    ) async throws {
        switch event {
        case .sdkFailure:
            throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
        case .accountChanged(let callbackScope):
            try await adapter.invalidateAccountSession(
                callbackScope: callbackScope
            )
        case .fetchedRecordZoneChanges(
            let modifications,
            let deletions,
            let callbackScope
        ):
            try await adapter.stageInboundChanges(
                modifications + deletions,
                callbackScope: callbackScope
            )
        case .sentRecordZoneChanges(
            let expectedChanges,
            let results,
            let callbackScope
        ):
            let decision = try await adapter.stageOutboundResults(
                expectedChanges: expectedChanges,
                results: results,
                callbackScope: callbackScope
            )
            guard decision == .stateAdvanced else {
                throw CloudKitConcreteSyncEngineDriverError
                    .incompletePerRecordResults
            }
        case .stateUpdate(
            let stateSerialization,
            let observedAtMilliseconds,
            let callbackScope
        ):
            try await adapter.handleEngineStateUpdate(
                JournalManagedSyncEngineState(
                    namespaceID: callbackScope.namespaceID,
                    accountScopeDigest:
                        callbackScope.accountSession.accountScopeDigest,
                    zoneName: callbackScope.zoneName,
                    stateSerialization: stateSerialization,
                    engineGeneration: callbackScope.engineGeneration,
                    updatedAtMilliseconds: observedAtMilliseconds
                ),
                callbackScope: callbackScope
            )
        }
    }

}

/// One actor serializes SDK delegate events and request fences. It never holds
/// an NSLock across an await and cannot re-enter the adapter's synchronous lock.
private actor CloudKitConcreteSyncEngineEventPump {
    let scope: CloudKitSyncEngineServiceScope
    let eventSink: any CloudKitConcreteSyncEngineEventSinking
    private var isAccountSessionInvalidated = false
    private var hasRejectedDelegateEvent = false
    private var lastStateUpdateMilliseconds: Int64?
    private var hasExclusiveEventAccess = false
    private var eventWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        scope: CloudKitSyncEngineServiceScope,
        eventSink: any CloudKitConcreteSyncEngineEventSinking,
        initialStateUpdateMilliseconds: Int64?
    ) {
        self.scope = scope
        self.eventSink = eventSink
        lastStateUpdateMilliseconds = initialStateUpdateMilliseconds
    }

    func validateRequest(
        _ callbackScope: CloudKitSyncEngineServiceScope
    ) async throws {
        await acquireEventAccess()
        defer { releaseEventAccess() }
        guard !isAccountSessionInvalidated else {
            throw CloudKitConcreteSyncEngineDriverError
                .accountSessionInvalidated
        }
        guard !hasRejectedDelegateEvent else {
            throw CloudKitConcreteSyncEngineDriverError
                .delegateEventRejected
        }
        try validate(callbackScope)
    }

    func handle(_ event: CloudKitConcreteSyncEngineEvent) async throws {
        await acquireEventAccess()
        defer { releaseEventAccess() }
        do {
            guard !isAccountSessionInvalidated else {
                throw CloudKitConcreteSyncEngineDriverError
                    .accountSessionInvalidated
            }
            guard !hasRejectedDelegateEvent else {
                throw CloudKitConcreteSyncEngineDriverError
                    .delegateEventRejected
            }
            try validate(event.callbackScope)
            if case .sdkFailure = event {
                throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
            }
            let durableEvent = try normalizedStateUpdate(event)
            try await eventSink.handle(durableEvent)
            if case .accountChanged = event {
                isAccountSessionInvalidated = true
            }
        } catch {
            if !isAccountSessionInvalidated {
                hasRejectedDelegateEvent = true
            }
            throw error
        }
    }

    func captureDelegateEvent(
        _ event: CloudKitConcreteSyncEngineEvent
    ) async {
        do {
            try await handle(event)
        } catch {
            hasRejectedDelegateEvent = true
        }
    }

    private func acquireEventAccess() async {
        guard hasExclusiveEventAccess else {
            hasExclusiveEventAccess = true
            return
        }
        await withCheckedContinuation { continuation in
            eventWaiters.append(continuation)
        }
    }

    private func releaseEventAccess() {
        guard !eventWaiters.isEmpty else {
            hasExclusiveEventAccess = false
            return
        }
        eventWaiters.removeFirst().resume()
    }

    private func validate(
        _ callbackScope: CloudKitSyncEngineServiceScope
    ) throws {
        guard callbackScope == scope else {
            throw CloudKitConcreteSyncEngineDriverError
                .callbackScopeMismatch
        }
    }

    private func normalizedStateUpdate(
        _ event: CloudKitConcreteSyncEngineEvent
    ) throws -> CloudKitConcreteSyncEngineEvent {
        guard case .stateUpdate(
            let serialization,
            let observedAtMilliseconds,
            let callbackScope
        ) = event else {
            return event
        }
        let nextMinimum: Int64
        if let lastStateUpdateMilliseconds {
            let increment = lastStateUpdateMilliseconds
                .addingReportingOverflow(1)
            guard !increment.overflow else {
                throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
            }
            nextMinimum = increment.partialValue
        } else {
            nextMinimum = 0
        }
        let timestamp = max(observedAtMilliseconds, nextMinimum)
        lastStateUpdateMilliseconds = timestamp
        return .stateUpdate(
            stateSerialization: serialization,
            observedAtMilliseconds: timestamp,
            callbackScope: callbackScope
        )
    }
}

/// Exact-scope async driver. Fetch and send are always individually scoped to
/// the authorized zone, with the account/delegate fence rechecked between them.
@_spi(CloudKitInternalSupport)
public final class CloudKitConcreteSyncEngineDriver:
    CloudKitSyncEngineServiceDriving,
    @unchecked Sendable
{
    public let authorization: CloudKitDevelopmentAuditAuthorization
    public let scope: CloudKitSyncEngineServiceScope

    private let engine: any CloudKitConcreteSyncEngineOperating
    private let eventPump: CloudKitConcreteSyncEngineEventPump
    private let duePendingChangesProvider:
        CloudKitConcreteDuePendingChangesProvider

    fileprivate init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        scope: CloudKitSyncEngineServiceScope,
        engine: any CloudKitConcreteSyncEngineOperating,
        eventPump: CloudKitConcreteSyncEngineEventPump,
        duePendingChangesProvider:
            @escaping CloudKitConcreteDuePendingChangesProvider
    ) {
        self.authorization = authorization
        self.scope = scope
        self.engine = engine
        self.eventPump = eventPump
        self.duePendingChangesProvider = duePendingChangesProvider
    }

    public func requestSynchronization(
        scope callbackScope: CloudKitSyncEngineServiceScope
    ) async throws {
        try await eventPump.validateRequest(callbackScope)
        try await engine.fetchChanges(zoneName: scope.zoneName)
        try await eventPump.validateRequest(callbackScope)
        let dueChanges = try await duePendingChangesProvider(scope)
        let authorizedDueChanges = try CloudKitConcretePendingChangeGate
            .orderedValidatedDueChanges(
            dueChanges,
            scope: scope
        )
        guard !authorizedDueChanges.isEmpty else { return }

        try await engine.preparePendingChanges(
            authorizedDueChanges,
            zoneName: scope.zoneName
        )
        try await eventPump.validateRequest(callbackScope)
        try await engine.sendChanges(zoneName: scope.zoneName)
    }

    func receive(
        _ event: CloudKitConcreteSyncEngineEvent
    ) async throws {
        try await eventPump.handle(event)
    }
}

@_spi(CloudKitInternalSupport)
public typealias CloudKitConcreteDuePendingChangesProvider = @Sendable (
    CloudKitSyncEngineServiceScope
) async throws -> [CloudKitConcreteDuePendingChange]

/// One-time late binding used only to break the construction cycle between the
/// adapter request path and the concrete driver's delegate sink. The reference
/// is weak: driver -> event pump -> sink -> adapter -> relay does not retain the
/// driver back through the relay.
@_spi(CloudKitInternalSupport)
public final class CloudKitConcreteSyncEngineDriverBinding:
    CloudKitSyncEngineServiceDriving,
    @unchecked Sendable
{
    private let lock = NSLock()
    private weak var driver: CloudKitConcreteSyncEngineDriver?
    private var hasBound = false

    public init() {}

    public func bind(
        _ driver: CloudKitConcreteSyncEngineDriver
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !hasBound else {
            throw CloudKitConcreteSyncEngineDriverError.driverAlreadyBound
        }
        self.driver = driver
        hasBound = true
    }

    public func requestSynchronization(
        scope: CloudKitSyncEngineServiceScope
    ) async throws {
        let captured = try capturedDriver()
        try await captured.requestSynchronization(scope: scope)
    }

    private func capturedDriver() throws
        -> CloudKitConcreteSyncEngineDriver {
        lock.lock()
        defer { lock.unlock() }
        guard let driver else {
            throw CloudKitSyncEngineServiceAdapterError
                .serviceDriverUnavailable
        }
        return driver
    }
}

@_spi(CloudKitInternalSupport)
public struct CloudKitConcreteSyncEngineComposition: Sendable {
    public let adapter: CloudKitSyncEngineServiceAdapter
    public let driver: CloudKitConcreteSyncEngineDriver
}

/// Builds one adapter and routes both its request path and the driver's
/// serialized delegate path through that exact adapter instance.
@_spi(CloudKitInternalSupport)
public struct CloudKitConcreteSyncEngineCompositionFactory: Sendable {
    public let engineFactory: CloudKitConcreteSyncEngineFactory

    public init(engineFactory: CloudKitConcreteSyncEngineFactory) {
        self.engineFactory = engineFactory
    }

    public func make(
        preflight: CloudKitDevelopmentAuditPreflight,
        scope: CloudKitSyncEngineServiceScope,
        mode: CloudKitSyncEngineServiceMode = .disabled,
        initialState: JournalManagedSyncEngineState?,
        applyOutboundResults:
            @escaping CloudKitSyncEngineServiceAdapter.OutboundResultApplier,
        applyInboundBatch:
            @escaping CloudKitSyncEngineServiceAdapter.InboundBatchApplier,
        commitEngineState:
            @escaping CloudKitSyncEngineServiceAdapter.EngineStateCommitter,
        duePendingChangesProvider:
            @escaping CloudKitConcreteDuePendingChangesProvider
    ) throws -> CloudKitConcreteSyncEngineComposition {
        let binding = CloudKitConcreteSyncEngineDriverBinding()
        let adapter = CloudKitSyncEngineServiceAdapter(
            scope: scope,
            mode: mode,
            serviceDriver: binding,
            applyOutboundResults: applyOutboundResults,
            applyInboundBatch: applyInboundBatch,
            commitEngineState: commitEngineState
        )
        let driver = try engineFactory.make(
            preflight: preflight,
            scope: scope,
            mode: mode,
            initialState: initialState,
            eventSink: CloudKitConcreteSyncEngineDurableEventSink(
                adapter: adapter
            ),
            duePendingChangesProvider: duePendingChangesProvider
        )
        try binding.bind(driver)
        return CloudKitConcreteSyncEngineComposition(
            adapter: adapter,
            driver: driver
        )
    }
}

/// Authorizes before invoking the injected constructor. `production()` is the
/// sole route to the concrete private-database/CKSyncEngine construction tuple.
@_spi(CloudKitInternalSupport)
public struct CloudKitConcreteSyncEngineFactory: Sendable {
    private let constructor: any CloudKitConcreteSyncEngineConstructing

    init(
        constructor: any CloudKitConcreteSyncEngineConstructing
    ) {
        self.constructor = constructor
    }

    public static func production(
        sdkBridge: CloudKitConcreteSyncEngineSDKBridge
    ) -> Self {
        Self(
            constructor: CloudKitProductionSyncEngineConstructor(
                sdkBridge: sdkBridge
            )
        )
    }

    public func make(
        preflight: CloudKitDevelopmentAuditPreflight,
        scope: CloudKitSyncEngineServiceScope,
        mode: CloudKitSyncEngineServiceMode = .disabled,
        initialState: JournalManagedSyncEngineState?,
        eventSink: CloudKitConcreteSyncEngineDurableEventSink,
        duePendingChangesProvider:
            @escaping CloudKitConcreteDuePendingChangesProvider
    ) throws -> CloudKitConcreteSyncEngineDriver {
        guard mode == .syntheticDevelopment else {
            throw CloudKitConcreteSyncEngineDriverError.disabled
        }

        // No constructor method may run before this complete, pure preflight.
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(
            preflight
        )
        guard authorization.containerIdentifier
                == preflight.authorizedContainerIdentifier,
              authorization.zoneName == scope.zoneName else {
            throw CloudKitConcreteSyncEngineDriverError
                .authorizationScopeMismatch
        }

        let initialStateSerialization: Data?
        if let initialState {
            guard initialState.namespaceID == scope.namespaceID,
                  initialState.accountScopeDigest
                    == scope.accountSession.accountScopeDigest,
                  initialState.zoneName == scope.zoneName,
                  initialState.engineGeneration == scope.engineGeneration,
                  !initialState.stateSerialization.isEmpty else {
                throw CloudKitConcreteSyncEngineDriverError
                    .initialStateScopeMismatch
            }
            initialStateSerialization = initialState.stateSerialization
        } else {
            initialStateSerialization = nil
        }

        let eventPump = CloudKitConcreteSyncEngineEventPump(
            scope: scope,
            eventSink: eventSink,
            initialStateUpdateMilliseconds:
                initialState?.updatedAtMilliseconds
        )
        let configuration =
            CloudKitConcreteSyncEngineConstructionConfiguration(
                authorization: authorization,
                scope: scope,
                databaseScope: .privateDatabase,
                automaticallySync: false,
                initialStateSerialization: initialStateSerialization
            )
        let engine = try constructor.construct(
            configuration: configuration,
            eventHandler: { event in
                await eventPump.captureDelegateEvent(event)
            }
        )
        return CloudKitConcreteSyncEngineDriver(
            authorization: authorization,
            scope: scope,
            engine: engine,
            eventPump: eventPump,
            duePendingChangesProvider: duePendingChangesProvider
        )
    }
}

/// SDK-only conversion hooks. The caller supplies bounded record decoding,
/// deletion-marker construction, per-record result reconciliation, and an
/// outbound record provider. No remembered or unmeasured service limit lives
/// in this type.
public struct CloudKitConcreteSyncEngineSDKBridge: @unchecked Sendable {
    public typealias FetchedRecordMapper = @Sendable (
        CKRecord,
        CloudKitSyncEngineServiceScope
    ) throws -> JournalManagedInboxEnvelope
    public typealias FetchedDeletionMapper = @Sendable (
        CKRecord.ID,
        CKRecord.RecordType,
        CloudKitSyncEngineServiceScope
    ) throws -> JournalManagedInboxEnvelope
    public typealias SentChangesMapper = @Sendable (
        CKSyncEngine.Event.SentRecordZoneChanges,
        CloudKitSyncEngineServiceScope
    ) throws -> ([PendingRemoteChange], [RemoteRecordResult])
    public typealias RecordProvider = @Sendable (
        CKRecord.ID
    ) async -> CKRecord?
    public typealias FailureReporter = @Sendable (
        CloudKitConcreteSyncEngineDriverError
    ) async -> Void

    public let mapFetchedRecord: FetchedRecordMapper
    public let mapFetchedDeletion: FetchedDeletionMapper
    public let mapSentChanges: SentChangesMapper
    public let recordProvider: RecordProvider
    public let reportFailure: FailureReporter
    public let nowMilliseconds: @Sendable () -> Int64

    public init(
        mapFetchedRecord: @escaping FetchedRecordMapper,
        mapFetchedDeletion: @escaping FetchedDeletionMapper,
        mapSentChanges: @escaping SentChangesMapper,
        recordProvider: @escaping RecordProvider,
        reportFailure: @escaping FailureReporter,
        nowMilliseconds: @escaping @Sendable () -> Int64
    ) {
        self.mapFetchedRecord = mapFetchedRecord
        self.mapFetchedDeletion = mapFetchedDeletion
        self.mapSentChanges = mapSentChanges
        self.recordProvider = recordProvider
        self.reportFailure = reportFailure
        self.nowMilliseconds = nowMilliseconds
    }
}

/// This type is intentionally the only production implementation that combines
/// CKContainer construction, private database selection, and CKSyncEngine
/// construction. Account identity probes may construct their own container,
/// but cannot select a database or construct an engine through this boundary.
/// This constructor is reached only through the authorized factory above.
private struct CloudKitProductionSyncEngineConstructor:
    CloudKitConcreteSyncEngineConstructing,
    Sendable
{
    let sdkBridge: CloudKitConcreteSyncEngineSDKBridge

    func construct(
        configuration: CloudKitConcreteSyncEngineConstructionConfiguration,
        eventHandler: @escaping CloudKitConcreteSyncEngineEventHandler
    ) throws -> any CloudKitConcreteSyncEngineOperating {
        let container = CKContainer(
            identifier: configuration.authorization.containerIdentifier
        )
        let privateDatabase = container.privateCloudDatabase
        return try CloudKitLiveSyncEngine(
            database: privateDatabase,
            configuration: configuration,
            sdkBridge: sdkBridge,
            eventHandler: eventHandler
        )
    }
}

private final class CloudKitLiveSyncEngine:
    NSObject,
    CKSyncEngineDelegate,
    CloudKitConcreteSyncEngineOperating,
    @unchecked Sendable
{
    private let scope: CloudKitSyncEngineServiceScope
    private let zoneID: CKRecordZone.ID
    private let sdkBridge: CloudKitConcreteSyncEngineSDKBridge
    private let eventHandler: CloudKitConcreteSyncEngineEventHandler
    private let pendingLock = NSLock()
    private var duePendingChanges: [CloudKitConcreteDuePendingChange] = []
    private var engine: CKSyncEngine!

    init(
        database: CKDatabase,
        configuration: CloudKitConcreteSyncEngineConstructionConfiguration,
        sdkBridge: CloudKitConcreteSyncEngineSDKBridge,
        eventHandler: @escaping CloudKitConcreteSyncEngineEventHandler
    ) throws {
        scope = configuration.scope
        zoneID = CKRecordZone.ID(
            zoneName: configuration.scope.zoneName,
            ownerName: CKCurrentUserDefaultName
        )
        self.sdkBridge = sdkBridge
        self.eventHandler = eventHandler
        super.init()

        let stateSerialization: CKSyncEngine.State.Serialization?
        if let encoded = configuration.initialStateSerialization {
            do {
                stateSerialization = try JSONDecoder().decode(
                    CKSyncEngine.State.Serialization.self,
                    from: encoded
                )
            } catch {
                throw CloudKitConcreteSyncEngineDriverError
                    .invalidStateSerialization
            }
        } else {
            stateSerialization = nil
        }

        var engineConfiguration = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: stateSerialization,
            delegate: self
        )
        engineConfiguration.automaticallySync =
            configuration.automaticallySync
        engine = CKSyncEngine(engineConfiguration)
    }

    func fetchChanges(zoneName: String) async throws {
        guard zoneName == scope.zoneName else {
            throw CloudKitConcreteSyncEngineDriverError
                .callbackScopeMismatch
        }
        try await engine.fetchChanges(
            CKSyncEngine.FetchChangesOptions(
                scope: .zoneIDs([zoneID])
            )
        )
    }

    func sendChanges(zoneName: String) async throws {
        guard zoneName == scope.zoneName else {
            throw CloudKitConcreteSyncEngineDriverError
                .callbackScopeMismatch
        }
        try await engine.sendChanges(
            CKSyncEngine.SendChangesOptions(
                scope: .zoneIDs([zoneID])
            )
        )
    }

    func preparePendingChanges(
        _ changes: [CloudKitConcreteDuePendingChange],
        zoneName: String
    ) async throws {
        guard zoneName == scope.zoneName else {
            throw CloudKitConcreteSyncEngineDriverError
                .callbackScopeMismatch
        }
        let authorized = try CloudKitConcretePendingChangeGate
            .orderedValidatedDueChanges(changes, scope: scope)
        let currentExactZone = engine.state.pendingRecordZoneChanges.filter {
            switch $0 {
            case .saveRecord(let recordID), .deleteRecord(let recordID):
                return recordID.zoneID == zoneID
            @unknown default:
                return false
            }
        }
        if !currentExactZone.isEmpty {
            engine.state.remove(
                pendingRecordZoneChanges: currentExactZone
            )
        }

        let replacement: [CKSyncEngine.PendingRecordZoneChange] = authorized.map {
            let pending = $0.pendingRecordChange
            let recordID = CKRecord.ID(
                recordName: pending.recordName,
                zoneID: zoneID
            )
            switch pending.action {
            case .save: return .saveRecord(recordID)
            case .delete: return .deleteRecord(recordID)
            }
        }
        if !replacement.isEmpty {
            engine.state.add(pendingRecordZoneChanges: replacement)
        }
        replaceDuePendingChanges(changes)
    }

    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([zoneID]))
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        do {
            try CloudKitConcreteSyncEngineSDKEventScopeGate
                .validateSendScope(context.options.scope, zoneID: zoneID)
        } catch {
            await rejectSDKEvent()
            return nil
        }
        let capturedDueChanges = capturedDuePendingChanges()

        let enginePending: [CloudKitConcretePendingRecordChange] =
            syncEngine.state.pendingRecordZoneChanges.compactMap {
            switch $0 {
            case .saveRecord(let recordID), .deleteRecord(let recordID):
                guard recordID.zoneID == zoneID else { return nil }
                let action: CloudKitConcretePendingRecordAction
                switch $0 {
                case .saveRecord: action = .save
                case .deleteRecord: action = .delete
                @unknown default: return nil
                }
                return CloudKitConcretePendingRecordChange(
                    action: action,
                    recordName: recordID.recordName
                )
            @unknown default:
                return nil
            }
        }
        let selected: [CloudKitConcretePendingRecordChange]
        do {
            selected = try CloudKitConcretePendingChangeGate.selectBatch(
                enginePending: enginePending,
                dueChanges: capturedDueChanges,
                scope: scope
            )
        } catch {
            await rejectSDKEvent()
            return nil
        }
        let selectedSet = Set(selected)
        let exactChanges = syncEngine.state.pendingRecordZoneChanges.filter {
            switch $0 {
            case .saveRecord(let recordID):
                return recordID.zoneID == zoneID
                    && selectedSet.contains(
                        CloudKitConcretePendingRecordChange(
                            action: .save,
                            recordName: recordID.recordName
                        )
                    )
            case .deleteRecord(let recordID):
                return recordID.zoneID == zoneID
                    && selectedSet.contains(
                        CloudKitConcretePendingRecordChange(
                            action: .delete,
                            recordName: recordID.recordName
                        )
                    )
            @unknown default:
                return false
            }
        }
        guard !exactChanges.isEmpty else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(
            pendingChanges: exactChanges,
            recordProvider: { [sdkBridge, zoneID, eventHandler, scope] recordID in
                guard recordID.zoneID == zoneID else {
                    await sdkBridge.reportFailure(.sdkEventRejected)
                    await eventHandler(.sdkFailure(callbackScope: scope))
                    return nil
                }
                let provided = await sdkBridge.recordProvider(recordID)
                guard let exact = CloudKitConcretePendingChangeGate
                    .exactProvidedRecord(
                        requested: recordID,
                        provided: provided
                    ) else {
                    await sdkBridge.reportFailure(.sdkEventRejected)
                    await eventHandler(.sdkFailure(callbackScope: scope))
                    return nil
                }
                return exact
            }
        )
    }

    func handleEvent(
        _ event: CKSyncEngine.Event,
        syncEngine: CKSyncEngine
    ) async {
        do {
            switch event {
            case .accountChange:
                await eventHandler(
                    .accountChanged(callbackScope: scope)
                )
            case .fetchedDatabaseChanges(let changes):
                try CloudKitConcreteSyncEngineSDKEventScopeGate
                    .validateFetchedDatabaseChanges(
                        modifiedZoneIDs: changes.modifications.map(\.zoneID),
                        deletedZoneIDs: changes.deletions.map(\.zoneID),
                        authorizedZoneID: zoneID
                    )
            case .fetchedRecordZoneChanges(let changes):
                let records = changes.modifications.map(\.record)
                guard records.allSatisfy({ $0.recordID.zoneID == zoneID }),
                      changes.deletions.allSatisfy({
                          $0.recordID.zoneID == zoneID
                      }) else {
                    throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
                }
                let modifications = try records.map { record in
                    let envelope = try sdkBridge.mapFetchedRecord(
                        record,
                        scope
                    )
                    try CloudKitConcreteSyncEngineSDKEventScopeGate
                        .validateMappedFetchedEnvelope(
                            envelope,
                            recordID: record.recordID,
                            recordType: record.recordType,
                            scope: scope
                        )
                    return envelope
                }
                let deletions = try changes.deletions.map { deletion in
                    let envelope = try sdkBridge.mapFetchedDeletion(
                        deletion.recordID,
                        deletion.recordType,
                        scope
                    )
                    try CloudKitConcreteSyncEngineSDKEventScopeGate
                        .validateMappedFetchedEnvelope(
                            envelope,
                            recordID: deletion.recordID,
                            recordType: deletion.recordType,
                            scope: scope
                        )
                    return envelope
                }
                await eventHandler(
                    .fetchedRecordZoneChanges(
                        modifications: modifications,
                        deletions: deletions,
                        callbackScope: scope
                    )
                )
            case .sentDatabaseChanges(let changes):
                try CloudKitConcreteSyncEngineSDKEventScopeGate
                    .validateSentDatabaseChangeCount(
                        changes.savedZones.count
                            + changes.failedZoneSaves.count
                            + changes.deletedZoneIDs.count
                            + changes.failedZoneDeletes.count
                    )
            case .sentRecordZoneChanges(let changes):
                let saveRecordIDs = changes.savedRecords.map(\.recordID)
                    + changes.failedRecordSaves.map(\.record.recordID)
                let deleteRecordIDs = changes.deletedRecordIDs
                    + Array(changes.failedRecordDeletes.keys)
                let recordIDs = saveRecordIDs + deleteRecordIDs
                guard recordIDs.allSatisfy({ $0.zoneID == zoneID }) else {
                    throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
                }
                let actualChanges = saveRecordIDs.map {
                    CloudKitConcretePendingRecordChange(
                        action: .save,
                        recordName: $0.recordName
                    )
                } + deleteRecordIDs.map {
                    CloudKitConcretePendingRecordChange(
                        action: .delete,
                        recordName: $0.recordName
                    )
                }
                let mapped = try sdkBridge.mapSentChanges(changes, scope)
                let capturedDueChanges = capturedDuePendingChanges()
                try CloudKitConcretePendingChangeGate
                    .validateSDKSentCallback(
                        actualChanges: actualChanges,
                        expectedChanges: mapped.0,
                        results: mapped.1,
                        dueChanges: capturedDueChanges,
                        scope: scope
                    )
                await eventHandler(
                    .sentRecordZoneChanges(
                        expectedChanges: mapped.0,
                        results: mapped.1,
                        callbackScope: scope
                    )
                )
            case .stateUpdate(let update):
                let encoded = try JSONEncoder().encode(
                    update.stateSerialization
                )
                await eventHandler(
                    .stateUpdate(
                        stateSerialization: encoded,
                        observedAtMilliseconds: sdkBridge.nowMilliseconds(),
                        callbackScope: scope
                    )
                )
            case .willFetchChanges(let lifecycle):
                if #available(iOS 17.2, macOS 14.2, *) {
                    try CloudKitConcreteSyncEngineSDKEventScopeGate
                        .validateFetchScope(
                            lifecycle.context.options.scope,
                            zoneID: zoneID
                        )
                } else {
                    throw CloudKitConcreteSyncEngineDriverError
                        .sdkEventRejected
                }
            case .willFetchRecordZoneChanges(let lifecycle):
                try CloudKitConcreteSyncEngineSDKEventScopeGate
                    .validateRecordZoneFetchLifecycle(
                        zoneID: lifecycle.zoneID,
                        hasError: false,
                        authorizedZoneID: zoneID
                    )
            case .didFetchRecordZoneChanges(let lifecycle):
                try CloudKitConcreteSyncEngineSDKEventScopeGate
                    .validateRecordZoneFetchLifecycle(
                        zoneID: lifecycle.zoneID,
                        hasError: lifecycle.error != nil,
                        authorizedZoneID: zoneID
                    )
            case .didFetchChanges(let lifecycle):
                if #available(iOS 17.2, macOS 14.2, *) {
                    try CloudKitConcreteSyncEngineSDKEventScopeGate
                        .validateFetchScope(
                            lifecycle.context.options.scope,
                            zoneID: zoneID
                        )
                } else {
                    throw CloudKitConcreteSyncEngineDriverError
                        .sdkEventRejected
                }
            case .willSendChanges(let lifecycle):
                try CloudKitConcreteSyncEngineSDKEventScopeGate
                    .validateSendScope(
                        lifecycle.context.options.scope,
                        zoneID: zoneID
                    )
            case .didSendChanges(let lifecycle):
                try CloudKitConcreteSyncEngineSDKEventScopeGate
                    .validateSendScope(
                        lifecycle.context.options.scope,
                        zoneID: zoneID
                    )
            @unknown default:
                throw CloudKitConcreteSyncEngineDriverError.sdkEventRejected
            }
        } catch {
            await rejectSDKEvent()
        }
    }

    private func rejectSDKEvent() async {
        await sdkBridge.reportFailure(.sdkEventRejected)
        await eventHandler(.sdkFailure(callbackScope: scope))
    }

    private func replaceDuePendingChanges(
        _ changes: [CloudKitConcreteDuePendingChange]
    ) {
        pendingLock.lock()
        duePendingChanges = changes
        pendingLock.unlock()
    }

    private func capturedDuePendingChanges()
        -> [CloudKitConcreteDuePendingChange] {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return duePendingChanges
    }
}

extension CloudKitConcreteSyncEngineDriverError:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        let name: String
        switch self {
        case .disabled: name = "disabled"
        case .authorizationScopeMismatch:
            name = "authorizationScopeMismatch"
        case .callbackScopeMismatch: name = "callbackScopeMismatch"
        case .incompletePerRecordResults:
            name = "incompletePerRecordResults"
        case .accountSessionInvalidated:
            name = "accountSessionInvalidated"
        case .delegateEventRejected: name = "delegateEventRejected"
        case .sdkEventRejected: name = "sdkEventRejected"
        case .duePendingChangeScopeMismatch:
            name = "duePendingChangeScopeMismatch"
        case .duplicateDuePendingChange:
            name = "duplicateDuePendingChange"
        case .sentCallbackAuthorityMismatch:
            name = "sentCallbackAuthorityMismatch"
        case .driverAlreadyBound: name = "driverAlreadyBound"
        case .invalidStateSerialization:
            name = "invalidStateSerialization"
        case .initialStateScopeMismatch:
            name = "initialStateScopeMismatch"
        }
        return "CloudKitConcreteSyncEngineDriverError.\(name)"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineDatabaseScope:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteSyncEngineDatabaseScope.privateDatabase"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineConstructionConfiguration:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteSyncEngineConstructionConfiguration("
            + "databaseScope: \(databaseScope), automaticallySync: "
            + "\(automaticallySync), hasInitialState: "
            + "\(initialStateSerialization != nil))"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcretePendingRecordAction:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        switch self {
        case .save: return "CloudKitConcretePendingRecordAction.save"
        case .delete: return "CloudKitConcretePendingRecordAction.delete"
        }
    }

    public var debugDescription: String { description }
}

extension CloudKitConcretePendingRecordChange:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcretePendingRecordChange(action: \(action))"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteDuePendingChange:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteDuePendingChange(action: \(action), attempt: "
            + "\(change.attempt))"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineEvent:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        switch self {
        case .sdkFailure:
            return "CloudKitConcreteSyncEngineEvent.sdkFailure"
        case .accountChanged:
            return "CloudKitConcreteSyncEngineEvent.accountChanged"
        case .fetchedRecordZoneChanges(let modifications, let deletions, _):
            return "CloudKitConcreteSyncEngineEvent.fetchedRecordZoneChanges("
                + "modifications: \(modifications.count), deletions: "
                + "\(deletions.count))"
        case .sentRecordZoneChanges(let expected, let results, _):
            return "CloudKitConcreteSyncEngineEvent.sentRecordZoneChanges("
                + "expected: \(expected.count), results: \(results.count))"
        case .stateUpdate:
            return "CloudKitConcreteSyncEngineEvent.stateUpdate"
        }
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineDriver:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteSyncEngineDriver"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineDriverBinding:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteSyncEngineDriverBinding"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineComposition:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteSyncEngineComposition"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineCompositionFactory:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteSyncEngineCompositionFactory"
    }

    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineFactory:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String { "CloudKitConcreteSyncEngineFactory" }
    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineSDKBridge:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String { "CloudKitConcreteSyncEngineSDKBridge" }
    public var debugDescription: String { description }
}

extension CloudKitConcreteSyncEngineDurableEventSink:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitConcreteSyncEngineDurableEventSink"
    }

    public var debugDescription: String { description }
}
