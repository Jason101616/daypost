import Foundation
import LocalJournalCore

/// The service boundary is closed unless an audited synthetic Development
/// composition explicitly opens it. Normal app composition must use disabled.
@_spi(CloudKitInternalSupport)
public enum CloudKitSyncEngineServiceMode: Equatable, Sendable {
    case disabled
    case syntheticDevelopment
}

public enum CloudKitSyncEngineServiceAdapterError:
    Error,
    Equatable,
    Sendable
{
    case disabled
    case serviceDriverUnavailable
    case accountSessionInvalidated
    case accountScopeMismatch
    case staleAccountGeneration
    case zoneMismatch
    case namespaceMismatch
    case engineGenerationMismatch
    case engineStateScopeMismatch
    case duplicateExpectedChange(String)
    case duplicateResult(String)
    case duplicateInboundEnvelope(String)
    case unexpectedResult(String)
    case staleAttempt(String)
    case inboundEnvelopeScopeMismatch(String)
    case stateUpdateWithoutDurableDelivery
}

/// Content-free identity captured when one service adapter is constructed.
/// Every callback must echo the complete value before it can reach storage.
public struct CloudKitSyncEngineServiceScope: Equatable, Sendable {
    public let namespaceID: String
    public let accountSession: CloudKitAccountSessionFence
    public let zoneName: String
    public let engineGeneration: Int64

    public init(
        namespaceID: String,
        accountSession: CloudKitAccountSessionFence,
        zoneName: String,
        engineGeneration: Int64
    ) {
        self.namespaceID = namespaceID
        self.accountSession = accountSession
        self.zoneName = zoneName
        self.engineGeneration = engineGeneration
    }
}

public enum CloudKitSyncEngineServiceDecision: Equatable, Sendable {
    case awaitingRecordCallbacks(missingRecordNames: [String])
    case awaitingRemoteChanges
    case stateAdvanced
}

/// Injectable seam implemented by the audited concrete CKSyncEngine driver and
/// by offline fakes. Normal composition remains disabled by default.
@_spi(CloudKitInternalSupport)
public protocol CloudKitSyncEngineServiceDriving: Sendable {
    func requestSynchronization(
        scope: CloudKitSyncEngineServiceScope
    ) async throws
}

extension CloudKitSyncEngineServiceMode:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        switch self {
        case .disabled: return "CloudKitSyncEngineServiceMode.disabled"
        case .syntheticDevelopment:
            return "CloudKitSyncEngineServiceMode.syntheticDevelopment"
        }
    }

    public var debugDescription: String { description }
}

extension CloudKitSyncEngineServiceAdapterError:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        let name: String
        switch self {
        case .disabled: name = "disabled"
        case .serviceDriverUnavailable: name = "serviceDriverUnavailable"
        case .accountSessionInvalidated: name = "accountSessionInvalidated"
        case .accountScopeMismatch: name = "accountScopeMismatch"
        case .staleAccountGeneration: name = "staleAccountGeneration"
        case .zoneMismatch: name = "zoneMismatch"
        case .namespaceMismatch: name = "namespaceMismatch"
        case .engineGenerationMismatch: name = "engineGenerationMismatch"
        case .engineStateScopeMismatch: name = "engineStateScopeMismatch"
        case .duplicateExpectedChange: name = "duplicateExpectedChange"
        case .duplicateResult: name = "duplicateResult"
        case .duplicateInboundEnvelope: name = "duplicateInboundEnvelope"
        case .unexpectedResult: name = "unexpectedResult"
        case .staleAttempt: name = "staleAttempt"
        case .inboundEnvelopeScopeMismatch:
            name = "inboundEnvelopeScopeMismatch"
        case .stateUpdateWithoutDurableDelivery:
            name = "stateUpdateWithoutDurableDelivery"
        }
        return "CloudKitSyncEngineServiceAdapterError.\(name)"
    }

    public var debugDescription: String { description }
}

extension CloudKitSyncEngineServiceScope:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "CloudKitSyncEngineServiceScope(accountGeneration: "
            + "\(accountSession.generation.rawValue), engineGeneration: "
            + "\(engineGeneration))"
    }

    public var debugDescription: String { description }
}

extension CloudKitSyncEngineServiceDecision:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        switch self {
        case .awaitingRecordCallbacks(let missing):
            return "CloudKitSyncEngineServiceDecision.awaitingRecordCallbacks(count: \(missing.count))"
        case .awaitingRemoteChanges:
            return "CloudKitSyncEngineServiceDecision.awaitingRemoteChanges"
        case .stateAdvanced:
            return "CloudKitSyncEngineServiceDecision.stateAdvanced"
        }
    }

    public var debugDescription: String { description }
}

/// Serial local coordinator for CKSyncEngine-shaped callbacks. It validates
/// account/zone/generation/attempt identity, persists every per-record outcome,
/// and advances opaque engine state only after the covered inbox/outbox work is
/// durable. It performs no CloudKit service construction or network access.
public actor CloudKitSyncEngineServiceAdapter {
    public typealias OutboundResultApplier = @Sendable (
        [RemoteRecordResult]
    ) async throws -> Void
    public typealias InboundBatchApplier = @Sendable (
        [JournalManagedInboxEnvelope],
        JournalManagedSyncEngineState
    ) async throws -> Void
    public typealias EngineStateCommitter = @Sendable (
        JournalManagedSyncEngineState
    ) async throws -> Void

    public nonisolated let scope: CloudKitSyncEngineServiceScope
    @_spi(CloudKitInternalSupport)
    public nonisolated let mode: CloudKitSyncEngineServiceMode

    private let serviceDriver: (any CloudKitSyncEngineServiceDriving)?
    private let applyOutboundResults: OutboundResultApplier
    private let applyInboundBatch: InboundBatchApplier
    private let commitEngineState: EngineStateCommitter
    private var hasDurableOutboundDelivery = false
    private var isAccountSessionInvalidated = false
    private var pendingInboundEnvelopes: [JournalManagedInboxEnvelope] = []
    private var hasExclusiveDurabilityAccess = false
    private var durabilityWaiters: [CheckedContinuation<Void, Never>] = []

    @_spi(CloudKitInternalSupport)
    public init(
        scope: CloudKitSyncEngineServiceScope,
        mode: CloudKitSyncEngineServiceMode = .disabled,
        serviceDriver: (any CloudKitSyncEngineServiceDriving)? = nil,
        applyOutboundResults: @escaping OutboundResultApplier,
        applyInboundBatch: @escaping InboundBatchApplier,
        commitEngineState: @escaping EngineStateCommitter
    ) {
        self.scope = scope
        self.mode = mode
        self.serviceDriver = serviceDriver
        self.applyOutboundResults = applyOutboundResults
        self.applyInboundBatch = applyInboundBatch
        self.commitEngineState = commitEngineState
    }

    @_spi(CloudKitInternalSupport)
    public func requestSynchronization() async throws {
        let capturedDriver = try captureServiceDriver()
        try await capturedDriver.requestSynchronization(scope: scope)
    }

    @discardableResult
    public func handleOutboundResults(
        expectedChanges: [PendingRemoteChange],
        results: [RemoteRecordResult],
        state: JournalManagedSyncEngineState,
        callbackScope: CloudKitSyncEngineServiceScope
    ) async throws -> CloudKitSyncEngineServiceDecision {
        await acquireDurabilityAccess()
        defer { releaseDurabilityAccess() }
        try requireEnabled()
        try validate(callbackScope)
        try validate(state)

        let decision = try await stageOutboundResultsLocked(
            expectedChanges: expectedChanges,
            results: results
        )
        guard decision == .stateAdvanced else {
            return decision
        }

        try await commitEngineStateLocked(state)
        return .stateAdvanced
    }

    /// Durably records one complete CKSyncEngine sent-record callback without
    /// claiming that the later state-update callback has committed. Missing
    /// per-record callbacks remain visible and cannot authorize state advance.
    @discardableResult
    @_spi(CloudKitInternalSupport)
    public func stageOutboundResults(
        expectedChanges: [PendingRemoteChange],
        results: [RemoteRecordResult],
        callbackScope: CloudKitSyncEngineServiceScope
    ) async throws -> CloudKitSyncEngineServiceDecision {
        await acquireDurabilityAccess()
        defer { releaseDurabilityAccess() }
        try requireEnabled()
        try validate(callbackScope)
        return try await stageOutboundResultsLocked(
            expectedChanges: expectedChanges,
            results: results
        )
    }

    private func stageOutboundResultsLocked(
        expectedChanges: [PendingRemoteChange],
        results: [RemoteRecordResult]
    ) async throws -> CloudKitSyncEngineServiceDecision {
        var changesByRecordName: [String: PendingRemoteChange] = [:]
        for change in expectedChanges {
            let recordName = change.binding.opaqueRecordName
            guard changesByRecordName[recordName] == nil else {
                throw CloudKitSyncEngineServiceAdapterError
                    .duplicateExpectedChange(recordName)
            }
            guard change.binding.accountGeneration
                    == scope.accountSession.generation else {
                throw CloudKitSyncEngineServiceAdapterError
                    .staleAccountGeneration
            }
            changesByRecordName[recordName] = change
        }

        var seenResultNames = Set<String>()
        for result in results {
            let recordName = result.binding.opaqueRecordName
            guard seenResultNames.insert(recordName).inserted else {
                throw CloudKitSyncEngineServiceAdapterError
                    .duplicateResult(recordName)
            }
            guard let expected = changesByRecordName[recordName] else {
                throw CloudKitSyncEngineServiceAdapterError
                    .unexpectedResult(recordName)
            }
            guard result.callbackAccountGeneration
                    == scope.accountSession.generation,
                  result.binding.accountGeneration
                    == scope.accountSession.generation else {
                throw CloudKitSyncEngineServiceAdapterError
                    .staleAccountGeneration
            }
            guard result.binding == expected.binding,
                  result.attempt == expected.attempt,
                  result.leaseToken == expected.leaseToken else {
                throw CloudKitSyncEngineServiceAdapterError
                    .staleAttempt(recordName)
            }
        }

        // The durable store sees only exact, individually fenced outcomes.
        // A failure remains a failure; this layer never manufactures an ACK.
        try await applyOutboundResults(results)

        let missing = changesByRecordName.keys
            .filter { !seenResultNames.contains($0) }
            .sorted()
        guard missing.isEmpty else {
            return .awaitingRecordCallbacks(
                missingRecordNames: missing
            )
        }

        guard !results.isEmpty else {
            throw CloudKitSyncEngineServiceAdapterError
                .stateUpdateWithoutDurableDelivery
        }
        hasDurableOutboundDelivery = true
        return .stateAdvanced
    }

    @discardableResult
    public func handleInboundChanges(
        _ envelopes: [JournalManagedInboxEnvelope],
        moreComing: Bool,
        state: JournalManagedSyncEngineState,
        callbackScope: CloudKitSyncEngineServiceScope
    ) async throws -> CloudKitSyncEngineServiceDecision {
        await acquireDurabilityAccess()
        defer { releaseDurabilityAccess() }
        try requireEnabled()
        try validate(callbackScope)
        try validate(state)

        try bufferInboundChangesLocked(envelopes)
        if moreComing {
            return .awaitingRemoteChanges
        }

        try await commitPendingInboundOrStateLocked(state)
        return .stateAdvanced
    }

    /// Stages fetched record modifications and deletion markers in one durable
    /// callback boundary. State serialization remains a separate later event.
    @_spi(CloudKitInternalSupport)
    public func stageInboundChanges(
        _ envelopes: [JournalManagedInboxEnvelope],
        callbackScope: CloudKitSyncEngineServiceScope
    ) async throws {
        await acquireDurabilityAccess()
        defer { releaseDurabilityAccess() }
        try requireEnabled()
        try validate(callbackScope)
        try bufferInboundChangesLocked(envelopes)
    }

    /// Commits an opaque CKSyncEngine state only after a preceding fetched or
    /// sent callback was accepted by the durable store under the same scope.
    @_spi(CloudKitInternalSupport)
    public func handleEngineStateUpdate(
        _ state: JournalManagedSyncEngineState,
        callbackScope: CloudKitSyncEngineServiceScope
    ) async throws {
        await acquireDurabilityAccess()
        defer { releaseDurabilityAccess() }
        try requireEnabled()
        try validate(callbackScope)
        try validate(state)
        // A covering state and every buffered fetched envelope enter SQLite in
        // one transaction. State-only updates use the separate persistence API.
        try await commitPendingInboundOrStateLocked(state)
        hasDurableOutboundDelivery = false
    }

    /// An account-change callback permanently closes this adapter generation.
    /// A fresh verified account generation must construct a fresh adapter.
    @_spi(CloudKitInternalSupport)
    public func invalidateAccountSession(
        callbackScope: CloudKitSyncEngineServiceScope
    ) async throws {
        await acquireDurabilityAccess()
        defer { releaseDurabilityAccess() }
        try requireEnabled()
        try validate(callbackScope)
        isAccountSessionInvalidated = true
        hasDurableOutboundDelivery = false
        pendingInboundEnvelopes.removeAll(keepingCapacity: false)
    }

    private func bufferInboundChangesLocked(
        _ envelopes: [JournalManagedInboxEnvelope]
    ) throws {
        var recordNames = Set(pendingInboundEnvelopes.map(\.recordName))
        for envelope in envelopes {
            guard envelope.namespaceID == scope.namespaceID,
                  envelope.receiveGeneration == scope.engineGeneration else {
                throw CloudKitSyncEngineServiceAdapterError
                    .inboundEnvelopeScopeMismatch(envelope.recordName)
            }
            guard recordNames.insert(envelope.recordName).inserted else {
                throw CloudKitSyncEngineServiceAdapterError
                    .duplicateInboundEnvelope(envelope.recordName)
            }
        }
        pendingInboundEnvelopes.append(contentsOf: envelopes)
    }

    private func commitPendingInboundOrStateLocked(
        _ state: JournalManagedSyncEngineState
    ) async throws {
        guard !pendingInboundEnvelopes.isEmpty else {
            try await commitEngineState(state)
            return
        }
        try await applyInboundBatch(pendingInboundEnvelopes, state)
        pendingInboundEnvelopes.removeAll(keepingCapacity: true)
    }

    private func commitEngineStateLocked(
        _ state: JournalManagedSyncEngineState
    ) async throws {
        guard hasDurableOutboundDelivery else {
            throw CloudKitSyncEngineServiceAdapterError
                .stateUpdateWithoutDurableDelivery
        }
        try await commitEngineState(state)
        hasDurableOutboundDelivery = false
    }

    private func captureServiceDriver() throws
        -> any CloudKitSyncEngineServiceDriving {
        try requireEnabled()
        guard let serviceDriver else {
            throw CloudKitSyncEngineServiceAdapterError
                .serviceDriverUnavailable
        }
        return serviceDriver
    }

    private func acquireDurabilityAccess() async {
        guard hasExclusiveDurabilityAccess else {
            hasExclusiveDurabilityAccess = true
            return
        }
        await withCheckedContinuation { continuation in
            durabilityWaiters.append(continuation)
        }
    }

    private func releaseDurabilityAccess() {
        guard !durabilityWaiters.isEmpty else {
            hasExclusiveDurabilityAccess = false
            return
        }
        durabilityWaiters.removeFirst().resume()
    }

    private func requireEnabled() throws {
        guard mode == .syntheticDevelopment else {
            throw CloudKitSyncEngineServiceAdapterError.disabled
        }
        guard !isAccountSessionInvalidated else {
            throw CloudKitSyncEngineServiceAdapterError
                .accountSessionInvalidated
        }
    }

    private func validate(
        _ callbackScope: CloudKitSyncEngineServiceScope
    ) throws {
        guard callbackScope.accountSession.generation
                == scope.accountSession.generation else {
            throw CloudKitSyncEngineServiceAdapterError
                .staleAccountGeneration
        }
        guard callbackScope.accountSession.accountScopeDigest
                == scope.accountSession.accountScopeDigest else {
            throw CloudKitSyncEngineServiceAdapterError
                .accountScopeMismatch
        }
        guard callbackScope.zoneName == scope.zoneName else {
            throw CloudKitSyncEngineServiceAdapterError.zoneMismatch
        }
        guard callbackScope.namespaceID == scope.namespaceID else {
            throw CloudKitSyncEngineServiceAdapterError.namespaceMismatch
        }
        guard callbackScope.engineGeneration == scope.engineGeneration else {
            throw CloudKitSyncEngineServiceAdapterError
                .engineGenerationMismatch
        }
    }

    private func validate(
        _ state: JournalManagedSyncEngineState
    ) throws {
        guard state.namespaceID == scope.namespaceID,
              state.accountScopeDigest
                == scope.accountSession.accountScopeDigest,
              state.zoneName == scope.zoneName,
              state.engineGeneration == scope.engineGeneration,
              !state.stateSerialization.isEmpty else {
            throw CloudKitSyncEngineServiceAdapterError
                .engineStateScopeMismatch
        }
    }
}
