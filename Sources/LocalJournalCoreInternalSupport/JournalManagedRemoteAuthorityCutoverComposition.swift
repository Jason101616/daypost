import Foundation
import LocalJournalCore

enum JournalManagedRemoteAuthorityCutoverCompositionError:
    Error,
    Equatable,
    Sendable
{
    case missingFence
    case corruptFence
    case serverRefetchRequired
    case remoteAcknowledgementRejected(
        JournalManagedRemoteAuthorityFailureReason
    )
    case remoteAcknowledgementRequired
    case localBindingMismatch
    case localCutoverFailed
    case localAuthorityNotCommitted
    case fencePersistenceFailed
    case writerLockMismatch
}

/// Durable storage for the self-hashed remote authority fence. A concrete
/// application composition must place this store inside its exact run-owned
/// evidence root. This protocol does not grant an authority transition.
protocol JournalManagedRemoteAuthorityFenceStore: Sendable {
    func load() throws -> Data?
    func persist(_ data: Data) throws
}

/// The final writer-lock release seam. Implementations must compare the exact
/// preflight digest and must be idempotent after a durable final fence.
protocol JournalManagedRemoteWriterLock: Sendable {
    func release(expectedDigest: String) throws
}

struct JournalManagedRemoteAuthorityCutoverReport:
    Equatable,
    Sendable
{
    let remoteFence: JournalManagedRemoteAuthorityFence
    let highWater: JournalManagedAuthorityHighWaterRecord
    let localAuthority: JournalManagedAuthorityDisposition
}

/// Phase 9 local composition for one already-authorized cutover attempt.
///
/// It intentionally has no CloudKit dependency. The caller must supply the
/// exact server-refetch observation; save callbacks and unknown outcomes only
/// advance the persisted fence to `awaitingServerRefetch`. The local fixture
/// capability remains independently verified and single-use.
///
/// Shipping code does not instantiate this actor at H72. FileJournalRepository
/// remains the only live authority until the external Phase 8/9 gates and
/// separate production authorization have completed.
actor JournalManagedRemoteAuthorityCutoverComposition {
    private let localCoordinator: JournalManagedAuthorityCutoverCoordinator
    private let fenceStore: any JournalManagedRemoteAuthorityFenceStore
    private let writerLock: any JournalManagedRemoteWriterLock

    init(
        localCoordinator: JournalManagedAuthorityCutoverCoordinator,
        fenceStore: any JournalManagedRemoteAuthorityFenceStore,
        writerLock: any JournalManagedRemoteWriterLock
    ) {
        self.localCoordinator = localCoordinator
        self.fenceStore = fenceStore
        self.writerLock = writerLock
    }

    func cutOver(
        remoteObservation: JournalManagedRemoteAuthorityObservation,
        localCapability: JournalManagedAuthorityCutoverCapability
    ) async throws -> JournalManagedRemoteAuthorityCutoverReport {
        let currentFence = try loadFence()
        let remoteTransition = currentFence.applying(remoteObservation)
        let namespaceFence: JournalManagedRemoteAuthorityFence
        let namespaceACKNeedsPersistence: Bool

        switch remoteTransition.action {
        case .requireServerRefetch:
            try persist(remoteTransition.fence)
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .serverRefetchRequired
        case .failClosed(let reason):
            try persist(remoteTransition.fence)
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .remoteAcknowledgementRejected(reason)
        case .persistNamespaceAcknowledged:
            namespaceFence = remoteTransition.fence
            namespaceACKNeedsPersistence = true
        case .noChange:
            guard case .serverRefetchedNamespace(
                let observedBinding,
                let observedDigest
            ) = remoteObservation,
            currentFence.phase == .namespaceAcknowledged,
            observedBinding == currentFence.binding,
            observedDigest
                == currentFence.namespaceAcknowledgementDigest else {
                throw JournalManagedRemoteAuthorityCutoverCompositionError
                    .remoteAcknowledgementRequired
            }
            namespaceFence = currentFence
            namespaceACKNeedsPersistence = false
        case .unwindToExactLegacy,
             .persistLocalManagedCommitted,
             .persistExternalWitnessAndRelease,
             .pauseRemoteKeepSQLiteAuthority:
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .remoteAcknowledgementRequired
        }

        try validate(
            remoteFence: namespaceFence,
            localBinding: localCapability.binding
        )

        // The exact server-refetched namespace ACK must be durable before the
        // local capability is consumed or SQLite authority can change.
        if namespaceACKNeedsPersistence {
            try persist(namespaceFence)
        }

        let highWater: JournalManagedAuthorityHighWaterRecord
        do {
            let preparation = try await localCoordinator.prepare(
                capability: localCapability
            )
            highWater = try await localCoordinator.commitManagedAuthority(
                preparation: preparation
            )
        } catch {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .localCutoverFailed
        }
        guard highWater.state == .managedCommitted else {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .localAuthorityNotCommitted
        }

        let localTransition = namespaceFence.applying(
            .localSQLiteManagedCommitted(
                binding: namespaceFence.binding,
                commitDigest: highWater.selfDigest
            )
        )
        guard case .persistLocalManagedCommitted =
                localTransition.action else {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .localAuthorityNotCommitted
        }
        try persist(localTransition.fence)

        let witnessDigest = localCapability.binding.writerLockDigest
        let releaseTransition = localTransition.fence.applying(
            .externalWitnessReleaseRequested(
                binding: localTransition.fence.binding,
                localCommitDigest: highWater.selfDigest,
                witnessDigest: witnessDigest,
                highWaterState: highWater.state
            )
        )
        guard case .persistExternalWitnessAndRelease(let persistedDigest) =
                releaseTransition.action,
              persistedDigest == witnessDigest else {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .writerLockMismatch
        }

        // Persist the external witness state before releasing the legacy writer
        // lock. A crash in between is recoverable by an idempotent lock release
        // and can never re-enable the old writer.
        try persist(releaseTransition.fence)
        try writerLock.release(expectedDigest: witnessDigest)

        let authority = try await localCoordinator.discoverAuthority()
        guard authority == .managedSQLiteWritable else {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .localAuthorityNotCommitted
        }
        return JournalManagedRemoteAuthorityCutoverReport(
            remoteFence: releaseTransition.fence,
            highWater: highWater,
            localAuthority: authority
        )
    }

    private func loadFence() throws -> JournalManagedRemoteAuthorityFence {
        let data: Data
        do {
            guard let loaded = try fenceStore.load() else {
                throw JournalManagedRemoteAuthorityCutoverCompositionError
                    .missingFence
            }
            data = loaded
        } catch let error
            as JournalManagedRemoteAuthorityCutoverCompositionError
        {
            throw error
        } catch {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .fencePersistenceFailed
        }
        switch JournalManagedRemoteAuthorityFence.recover(from: data) {
        case .recovered(let fence):
            return fence
        case .failClosed:
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .corruptFence
        }
    }

    private func persist(
        _ fence: JournalManagedRemoteAuthorityFence
    ) throws {
        do {
            try fenceStore.persist(fence.encodedSnapshot())
        } catch let error
            as JournalManagedRemoteAuthorityCutoverCompositionError
        {
            throw error
        } catch {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .fencePersistenceFailed
        }
    }

    private func validate(
        remoteFence: JournalManagedRemoteAuthorityFence,
        localBinding: JournalManagedAuthorityCutoverBinding
    ) throws {
        let remote = remoteFence.binding
        guard remoteFence.phase == .namespaceAcknowledged,
              remoteFence.rootIdentityDigest
                == localBinding.rootID.opaqueValue,
              remote.namespaceDigest == localBinding.namespaceID,
              remote.manifestDigest == localBinding.manifestDigest,
              remote.lineageDigest == localBinding.lineageDigest,
              remote.parityDigest == localBinding.parityDigest,
              remote.accountScopeDigest
                == remoteFence.legacyReceipt.accountScopeDigest,
              remoteFence.legacyReceipt.rootIdentityDigest
                == localBinding.rootID.opaqueValue,
              isDigest(localBinding.writerLockDigest) else {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .localBindingMismatch
        }
    }

    private func isDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}
