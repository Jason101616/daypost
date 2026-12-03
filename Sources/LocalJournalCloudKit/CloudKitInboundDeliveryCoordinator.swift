import Foundation
import LocalJournalCore

public enum CloudKitInboundDeliveryCoordinatorError: Error, Equatable, Sendable {
    case moreChangesPending
    case stateUpdateWithoutDurableDelivery
    case staleAccountGeneration
    case engineStateScopeMismatch
}

/// Serializes callbacks so engine state never advances ahead of durable inbox
/// staging. It is a local coordinator and performs no CloudKit service call.
public final class CloudKitInboundDeliveryCoordinator: @unchecked Sendable {
    public typealias InboxStager = @Sendable (
        [JournalManagedInboxEnvelope]
    ) throws -> Void
    public typealias EngineStateCommitter = @Sendable (
        JournalManagedSyncEngineState
    ) throws -> Void

    private let boundSession: CloudKitAccountSessionFence
    private let stageInbox: InboxStager
    private let commitEngineState: EngineStateCommitter
    private let lock = NSLock()
    private var hasDurableDelivery = false
    private var hasMoreChanges = false

    public init(
        boundSession: CloudKitAccountSessionFence,
        stageInbox: @escaping InboxStager,
        commitEngineState: @escaping EngineStateCommitter
    ) {
        self.boundSession = boundSession
        self.stageInbox = stageInbox
        self.commitEngineState = commitEngineState
    }

    public func handleRemoteChanges(
        _ envelopes: [JournalManagedInboxEnvelope],
        moreComing: Bool,
        callbackSession: CloudKitAccountSessionFence
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        try validate(callbackSession)
        guard !envelopes.isEmpty else {
            hasMoreChanges = moreComing
            return
        }
        try stageInbox(envelopes)
        hasDurableDelivery = true
        hasMoreChanges = moreComing
    }

    public func handleStateUpdate(
        _ state: JournalManagedSyncEngineState,
        callbackSession: CloudKitAccountSessionFence
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        try validate(callbackSession)
        guard state.accountScopeDigest == boundSession.accountScopeDigest,
              state.engineGeneration
                == Int64(boundSession.generation.rawValue) else {
            throw CloudKitInboundDeliveryCoordinatorError
                .engineStateScopeMismatch
        }
        guard hasDurableDelivery else {
            throw CloudKitInboundDeliveryCoordinatorError
                .stateUpdateWithoutDurableDelivery
        }
        guard !hasMoreChanges else {
            throw CloudKitInboundDeliveryCoordinatorError.moreChangesPending
        }
        try commitEngineState(state)
        hasDurableDelivery = false
    }

    private func validate(
        _ callbackSession: CloudKitAccountSessionFence
    ) throws {
        guard callbackSession == boundSession else {
            throw CloudKitInboundDeliveryCoordinatorError
                .staleAccountGeneration
        }
    }
}
