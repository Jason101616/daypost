import CryptoKit
import Foundation

public enum JournalRootIdentityError: Error, Equatable, Sendable {
    case invalidOpaqueIdentity
}

/// An opaque, stable identity derived from bookmark or filesystem identity
/// material. Paths and display names are never retained by this value.
public struct JournalRootID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let opaqueValue: String

    public init(identityMaterial: Data) {
        var scopedMaterial = Data("LocalJournalRootIDV1\0".utf8)
        scopedMaterial.append(identityMaterial)
        opaqueValue = SHA256.hash(data: scopedMaterial)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    public init(identityMaterial: String) {
        self.init(identityMaterial: Data(identityMaterial.utf8))
    }

    public init(opaqueValue: String) throws {
        let normalized = opaqueValue.lowercased()
        guard normalized.count == 64,
              normalized.unicodeScalars.allSatisfy({
                  CharacterSet(charactersIn: "0123456789abcdef").contains($0)
              })
        else {
            throw JournalRootIdentityError.invalidOpaqueIdentity
        }
        self.opaqueValue = normalized
    }

    public var description: String {
        "root:\(opaqueValue.prefix(12))"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(opaqueValue: container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(opaqueValue)
    }
}

public struct JournalRootLoadPurpose: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.init(rawValue: rawValue)
    }

    public static let startup = JournalRootLoadPurpose("startup")
    public static let reload = JournalRootLoadPurpose("reload")
    public static let foregroundRefresh = JournalRootLoadPurpose("foreground-refresh")
    public static let externalChange = JournalRootLoadPurpose("external-change")
}

public struct JournalRootSessionIdentity: Hashable, Sendable {
    public let rootID: JournalRootID
    public let rootGeneration: UInt64

    public init(rootID: JournalRootID, rootGeneration: UInt64) {
        self.rootID = rootID
        self.rootGeneration = rootGeneration
    }
}

/// One successful security-scope acquisition. Implementations must make
/// `release()` balance that acquisition and must not include paths in logs.
public protocol JournalRootLease: AnyObject, Sendable {
    func release()
}

public enum JournalRootTransitionFailure: String, Codable, Equatable, Sendable {
    case validation
    case leaseAcquisition
    case snapshot
    case generationExhausted
}

public enum JournalRootTransitionOutcome: Equatable, Sendable {
    case committed(JournalRootSessionIdentity)
    case stale
    case cancelled
    case invalidated
    case failed(JournalRootTransitionFailure)
}

public enum JournalRootReloadFailure: String, Codable, Equatable, Sendable {
    case snapshotRead
}

public enum JournalRootReloadOutcome: Equatable, Sendable {
    case committed(JournalRootSessionIdentity)
    case stale
    case cancelled
    case invalidated
    case failed(JournalRootReloadFailure)
    case noCurrentSession
}

public struct JournalRootReloadDisposition: Equatable, Sendable {
    public let outcome: JournalRootReloadOutcome
    public let didApply: Bool

    public init(outcome: JournalRootReloadOutcome, didApply: Bool) {
        self.outcome = outcome
        self.didApply = didApply
    }
}

public enum JournalRootCloseReason: String, Codable, Equatable, Sendable {
    case userRequested
    case bookmarkRevoked
    case rootDisconnected
    case permissionLost
    case volumeIdentityChanged
    case shutdown
}

public enum JournalRootCloseOutcome: Equatable, Sendable {
    case closed(previous: JournalRootSessionIdentity?, reason: JournalRootCloseReason)
    case alreadyClosed(reason: JournalRootCloseReason)
}

public struct JournalRootCoordinatorSnapshot: Equatable, Sendable {
    public let currentSession: JournalRootSessionIdentity?
    public let rootGeneration: UInt64
    public let candidateGeneration: UInt64
    public let snapshotLoadGeneration: UInt64
    public let activeCandidateRootID: JournalRootID?
    public let activeLoadPurpose: JournalRootLoadPurpose?
    public let hasCurrentLease: Bool
    public let rememberedCandidateTerminalCount: Int
    public let rememberedLoadTerminalCount: Int

    public init(
        currentSession: JournalRootSessionIdentity?,
        rootGeneration: UInt64,
        candidateGeneration: UInt64,
        snapshotLoadGeneration: UInt64,
        activeCandidateRootID: JournalRootID?,
        activeLoadPurpose: JournalRootLoadPurpose?,
        hasCurrentLease: Bool,
        rememberedCandidateTerminalCount: Int,
        rememberedLoadTerminalCount: Int
    ) {
        self.currentSession = currentSession
        self.rootGeneration = rootGeneration
        self.candidateGeneration = candidateGeneration
        self.snapshotLoadGeneration = snapshotLoadGeneration
        self.activeCandidateRootID = activeCandidateRootID
        self.activeLoadPurpose = activeLoadPurpose
        self.hasCurrentLease = hasCurrentLease
        self.rememberedCandidateTerminalCount = rememberedCandidateTerminalCount
        self.rememberedLoadTerminalCount = rememberedLoadTerminalCount
    }
}

public struct JournalRootReloadToken: Hashable, Sendable {
    public let session: JournalRootSessionIdentity
    public let purpose: JournalRootLoadPurpose
    public let loadGeneration: UInt64

    fileprivate let id: UUID
    fileprivate let coordinatorID: UUID
}

/// MainActor-owned root authority. Validation and snapshot I/O may suspend, but
/// the generation check, state application, lease promotion, and old-lease
/// release are one non-suspending MainActor transition.
@MainActor
public final class JournalRootCoordinator {
    private struct CandidateToken: Hashable, Sendable {
        let id: UUID
        let rootID: JournalRootID
        let candidateGeneration: UInt64
        let baseRootGeneration: UInt64
        let coordinatorID: UUID
    }

    private final class LeaseHandle {
        let lease: any JournalRootLease
        private(set) var isReleased = false
        private var releaseRequested = false
        private var pinCount = 0

        init(_ lease: any JournalRootLease) {
            self.lease = lease
        }

        func releaseOnce() {
            guard !releaseRequested else { return }
            releaseRequested = true
            releaseIfReady()
        }

        func pin() -> LeasePin? {
            guard !isReleased, !releaseRequested else { return nil }
            pinCount += 1
            return LeasePin(handle: self)
        }

        fileprivate func unpin() {
            precondition(pinCount > 0)
            pinCount -= 1
            releaseIfReady()
        }

        private func releaseIfReady() {
            guard releaseRequested, pinCount == 0, !isReleased else { return }
            isReleased = true
            lease.release()
        }

        deinit {
            if !isReleased {
                lease.release()
            }
        }
    }

    private final class LeasePin {
        private var handle: LeaseHandle?

        init(handle: LeaseHandle) {
            self.handle = handle
        }

        func releaseOnce() {
            guard let handle else { return }
            self.handle = nil
            handle.unpin()
        }

        deinit {
            releaseOnce()
        }
    }

    private struct ActiveCandidate {
        var token: CandidateToken
        var lease: LeaseHandle?
    }

    private enum CandidateTerminal: Equatable {
        case committed(JournalRootSessionIdentity)
        case stale
        case cancelled
        case invalidated
        case failed(JournalRootTransitionFailure)

        var publicOutcome: JournalRootTransitionOutcome {
            switch self {
            case .committed(let session): return .committed(session)
            case .stale: return .stale
            case .cancelled: return .cancelled
            case .invalidated: return .invalidated
            case .failed(let failure): return .failed(failure)
            }
        }
    }

    private enum LoadTerminal: Equatable {
        case committed(JournalRootSessionIdentity)
        case stale
        case cancelled
        case invalidated
        case failed(JournalRootReloadFailure)

        var publicOutcome: JournalRootReloadOutcome {
            switch self {
            case .committed(let session): return .committed(session)
            case .stale: return .stale
            case .cancelled: return .cancelled
            case .invalidated: return .invalidated
            case .failed(let failure): return .failed(failure)
            }
        }
    }

    private let coordinatorID = UUID()
    private let rememberedCandidateTerminalLimit: Int
    private let rememberedLoadTerminalLimit: Int

    private var rootGeneration: UInt64
    private var currentSession: JournalRootSessionIdentity?
    private var currentLease: LeaseHandle?

    private var candidateGeneration: UInt64 = 0
    private var activeCandidate: ActiveCandidate?
    private var candidateTerminals: [CandidateToken: CandidateTerminal] = [:]
    private var candidateTerminalOrder: [CandidateToken] = []

    /// Full snapshots share one generation regardless of purpose.
    private var snapshotLoadGeneration: UInt64 = 0
    private var activeLoad: JournalRootReloadToken?
    private var loadTerminals: [JournalRootReloadToken: LoadTerminal] = [:]
    private var loadTerminalOrder: [JournalRootReloadToken] = []
    private var isApplyingState = false

    public init(
        rememberedCandidateTerminalLimit: Int = 128,
        rememberedLoadTerminalLimit: Int = 512
    ) {
        rootGeneration = 0
        currentSession = nil
        currentLease = nil
        self.rememberedCandidateTerminalLimit = max(rememberedCandidateTerminalLimit, 1)
        self.rememberedLoadTerminalLimit = max(rememberedLoadTerminalLimit, 1)
    }

    public init(
        initialRootID: JournalRootID,
        initialLease: any JournalRootLease,
        initialRootGeneration: UInt64 = 0,
        rememberedCandidateTerminalLimit: Int = 128,
        rememberedLoadTerminalLimit: Int = 512
    ) {
        rootGeneration = initialRootGeneration
        currentSession = JournalRootSessionIdentity(
            rootID: initialRootID,
            rootGeneration: initialRootGeneration
        )
        currentLease = LeaseHandle(initialLease)
        self.rememberedCandidateTerminalLimit = max(rememberedCandidateTerminalLimit, 1)
        self.rememberedLoadTerminalLimit = max(rememberedLoadTerminalLimit, 1)
    }

    public func snapshot() -> JournalRootCoordinatorSnapshot {
        JournalRootCoordinatorSnapshot(
            currentSession: currentSession,
            rootGeneration: rootGeneration,
            candidateGeneration: candidateGeneration,
            snapshotLoadGeneration: snapshotLoadGeneration,
            activeCandidateRootID: activeCandidate?.token.rootID,
            activeLoadPurpose: activeLoad?.purpose,
            hasCurrentLease: currentLease != nil,
            rememberedCandidateTerminalCount: candidateTerminals.count,
            rememberedLoadTerminalCount: loadTerminals.count
        )
    }

    public func isCurrent(_ session: JournalRootSessionIdentity) -> Bool {
        currentSession == session
    }

    /// Runs validate -> synchronous security-scope acquisition -> snapshot, then
    /// atomically applies the prepared state if this is still the newest root.
    /// `acquireLease` is deliberately synchronous and MainActor-isolated: once
    /// it succeeds, the coordinator records the lease before any suspension.
    /// `canCommit` is the final synchronous veto after snapshot loading; it sees
    /// both the prepared payload and proposed session before current state or
    /// lease ownership changes.
    public func transition<Validated: Sendable, Payload: Sendable>(
        to rootID: JournalRootID,
        validate: @escaping @Sendable () async throws -> Validated,
        acquireLease: @escaping @MainActor @Sendable (Validated) throws -> any JournalRootLease,
        loadSnapshot: @escaping @Sendable (
            Validated,
            any JournalRootLease
        ) async throws -> Payload,
        canCommit: @escaping @MainActor @Sendable (
            Payload,
            JournalRootSessionIdentity
        ) -> Bool = { _, _ in true },
        apply: (Payload, JournalRootSessionIdentity) -> Void
    ) async -> JournalRootTransitionOutcome {
        requireNonreentrantMutation()
        let token = beginCandidate(rootID: rootID)
        return await withTaskCancellationHandler {
            await performTransition(
                token: token,
                validate: validate,
                acquireLease: acquireLease,
                loadSnapshot: loadSnapshot,
                canCommit: canCommit,
                apply: apply
            )
        } onCancel: {
            Task { @MainActor [weak self] in
                _ = self?.finishCandidate(token, as: .cancelled)
            }
        }
    }

    /// Structured full-snapshot reload. Every purpose participates in the same
    /// generation, so an older reload can never publish after a newer refresh.
    public func reloadSnapshot<Snapshot: Sendable>(
        purpose: JournalRootLoadPurpose,
        load: @escaping @Sendable (JournalRootSessionIdentity) async throws -> Snapshot,
        apply: (Snapshot, JournalRootSessionIdentity) -> Void
    ) async -> JournalRootReloadOutcome {
        requireNonreentrantMutation()
        guard let token = beginSnapshotReload(purpose: purpose) else {
            return .noCurrentSession
        }
        guard let leasePin = currentLease?.pin() else {
            return finishLoad(token, as: .invalidated).outcome
        }
        return await withTaskCancellationHandler {
            defer { leasePin.releaseOnce() }
            do {
                try Task.checkCancellation()
                let value = try await load(token.session)
                try Task.checkCancellation()
                return publishSnapshotIfCurrent(token, value: value, apply: apply).outcome
            } catch is CancellationError {
                return finishLoad(token, as: .cancelled).outcome
            } catch {
                return finishLoad(token, as: .failed(.snapshotRead)).outcome
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                _ = self?.finishLoad(token, as: .cancelled)
            }
        }
    }

    func beginSnapshotReload(
        purpose: JournalRootLoadPurpose
    ) -> JournalRootReloadToken? {
        requireNonreentrantMutation()
        guard let currentSession else { return nil }
        if let activeLoad {
            _ = finishLoad(activeLoad, as: .stale)
        }
        if snapshotLoadGeneration < UInt64.max {
            snapshotLoadGeneration += 1
        }
        let token = JournalRootReloadToken(
            session: currentSession,
            purpose: purpose,
            loadGeneration: snapshotLoadGeneration,
            id: UUID(),
            coordinatorID: coordinatorID
        )
        activeLoad = token
        return token
    }

    func publishSnapshotIfCurrent<Snapshot>(
        _ token: JournalRootReloadToken,
        value: Snapshot,
        apply: (Snapshot, JournalRootSessionIdentity) -> Void
    ) -> JournalRootReloadDisposition {
        requireNonreentrantMutation()
        guard token.coordinatorID == coordinatorID else {
            return JournalRootReloadDisposition(outcome: .stale, didApply: false)
        }
        if let terminal = loadTerminals[token] {
            return JournalRootReloadDisposition(outcome: terminal.publicOutcome, didApply: false)
        }
        guard activeLoad == token,
              token.loadGeneration == snapshotLoadGeneration,
              currentSession == token.session
        else {
            return finishLoad(token, as: .stale)
        }

        withStateApplication {
            apply(value, token.session)
        }
        activeLoad = nil
        rememberLoad(.committed(token.session), for: token)
        return JournalRootReloadDisposition(
            outcome: .committed(token.session),
            didApply: true
        )
    }

    func cancelSnapshotReload(
        _ token: JournalRootReloadToken
    ) -> JournalRootReloadDisposition {
        requireNonreentrantMutation()
        return finishLoad(token, as: .cancelled)
    }

    /// Clears the applied root state and releases all root-related leases in one
    /// non-suspending MainActor transition. Repeated closes are idempotent.
    public func closeCurrentSession(
        reason: JournalRootCloseReason,
        clear: (JournalRootSessionIdentity?) -> Void
    ) -> JournalRootCloseOutcome {
        requireNonreentrantMutation()
        let previous = currentSession
        let hadState = previous != nil || activeCandidate != nil || activeLoad != nil
        guard hadState else {
            return .alreadyClosed(reason: reason)
        }

        if let candidate = activeCandidate {
            _ = finishCandidate(candidate.token, as: .invalidated)
        }
        if let activeLoad {
            _ = finishLoad(activeLoad, as: .invalidated)
        }

        currentSession = nil
        if rootGeneration < UInt64.max {
            rootGeneration += 1
        }
        withStateApplication {
            clear(previous)
        }
        currentLease?.releaseOnce()
        currentLease = nil
        return .closed(previous: previous, reason: reason)
    }

    private func performTransition<Validated: Sendable, Payload: Sendable>(
        token: CandidateToken,
        validate: @escaping @Sendable () async throws -> Validated,
        acquireLease: @escaping @MainActor @Sendable (Validated) throws -> any JournalRootLease,
        loadSnapshot: @escaping @Sendable (
            Validated,
            any JournalRootLease
        ) async throws -> Payload,
        canCommit: @MainActor @Sendable (
            Payload,
            JournalRootSessionIdentity
        ) -> Bool,
        apply: (Payload, JournalRootSessionIdentity) -> Void
    ) async -> JournalRootTransitionOutcome {
        let validated: Validated
        do {
            try Task.checkCancellation()
            validated = try await validate()
            try Task.checkCancellation()
        } catch is CancellationError {
            return finishCandidate(token, as: .cancelled)
        } catch {
            return finishCandidate(token, as: .failed(.validation))
        }
        guard candidateIsCurrent(token) else {
            return candidateOutcome(for: token)
        }

        let leaseHandle: LeaseHandle
        do {
            let lease = try acquireLease(validated)
            leaseHandle = LeaseHandle(lease)
        } catch {
            return finishCandidate(token, as: .failed(.leaseAcquisition))
        }
        guard attach(leaseHandle, to: token) else {
            leaseHandle.releaseOnce()
            return candidateOutcome(for: token)
        }
        if Task.isCancelled {
            return finishCandidate(token, as: .cancelled)
        }

        let payload: Payload
        do {
            payload = try await loadSnapshot(validated, leaseHandle.lease)
            try Task.checkCancellation()
        } catch is CancellationError {
            return finishCandidate(token, as: .cancelled)
        } catch {
            return finishCandidate(token, as: .failed(.snapshot))
        }
        return commitCandidate(
            token,
            leaseHandle: leaseHandle,
            payload: payload,
            canCommit: canCommit,
            apply: apply
        )
    }

    private func beginCandidate(rootID: JournalRootID) -> CandidateToken {
        if let activeCandidate {
            _ = finishCandidate(activeCandidate.token, as: .stale)
        }
        if candidateGeneration < UInt64.max {
            candidateGeneration += 1
        }
        let token = CandidateToken(
            id: UUID(),
            rootID: rootID,
            candidateGeneration: candidateGeneration,
            baseRootGeneration: rootGeneration,
            coordinatorID: coordinatorID
        )
        activeCandidate = ActiveCandidate(token: token, lease: nil)
        return token
    }

    private func candidateIsCurrent(_ token: CandidateToken) -> Bool {
        token.coordinatorID == coordinatorID
            && activeCandidate?.token == token
            && token.candidateGeneration == candidateGeneration
            && token.baseRootGeneration == rootGeneration
    }

    private func attach(_ lease: LeaseHandle, to token: CandidateToken) -> Bool {
        guard candidateIsCurrent(token), activeCandidate?.lease == nil else {
            return false
        }
        activeCandidate?.lease = lease
        return true
    }

    private func commitCandidate<Payload>(
        _ token: CandidateToken,
        leaseHandle: LeaseHandle,
        payload: Payload,
        canCommit: @MainActor @Sendable (
            Payload,
            JournalRootSessionIdentity
        ) -> Bool,
        apply: (Payload, JournalRootSessionIdentity) -> Void
    ) -> JournalRootTransitionOutcome {
        guard candidateIsCurrent(token), activeCandidate?.lease === leaseHandle else {
            leaseHandle.releaseOnce()
            return candidateOutcome(for: token)
        }
        guard rootGeneration < UInt64.max else {
            return finishCandidate(token, as: .failed(.generationExhausted))
        }
        let committed = JournalRootSessionIdentity(
            rootID: token.rootID,
            rootGeneration: rootGeneration + 1
        )
        guard canCommit(payload, committed) else {
            return finishCandidate(token, as: .cancelled)
        }

        let previousLease = currentLease

        // No await is permitted from this check through UI/store application and
        // lease handoff. Other MainActor work cannot observe an intermediate root.
        currentSession = committed
        rootGeneration = committed.rootGeneration
        currentLease = leaseHandle
        activeCandidate = nil
        rememberCandidate(.committed(committed), for: token)
        invalidateActiveLoad(as: .invalidated)
        withStateApplication {
            apply(payload, committed)
        }
        previousLease?.releaseOnce()
        return .committed(committed)
    }

    private func finishCandidate(
        _ token: CandidateToken,
        as requested: CandidateTerminal
    ) -> JournalRootTransitionOutcome {
        if let terminal = candidateTerminals[token] {
            return terminal.publicOutcome
        }
        guard token.coordinatorID == coordinatorID else { return .stale }
        guard activeCandidate?.token == token else { return .stale }

        // Terminal publication and physical lease release are intentionally
        // separate. `performTransition` retains the same handle across the
        // suspended snapshot accessor; a supersede/cancel may mark it stale,
        // but must not revoke security scope while that accessor still uses
        // the root. Once the accessor returns, the local handle either moves
        // to `currentLease` on commit or deinitializes and releases exactly once.
        activeCandidate = nil
        rememberCandidate(requested, for: token)
        return requested.publicOutcome
    }

    private func candidateOutcome(for token: CandidateToken) -> JournalRootTransitionOutcome {
        candidateTerminals[token]?.publicOutcome ?? .stale
    }

    private func rememberCandidate(_ terminal: CandidateTerminal, for token: CandidateToken) {
        guard candidateTerminals[token] == nil else { return }
        candidateTerminals[token] = terminal
        candidateTerminalOrder.append(token)
        while candidateTerminalOrder.count > rememberedCandidateTerminalLimit {
            candidateTerminals.removeValue(forKey: candidateTerminalOrder.removeFirst())
        }
    }

    private func finishLoad(
        _ token: JournalRootReloadToken,
        as requested: LoadTerminal
    ) -> JournalRootReloadDisposition {
        guard token.coordinatorID == coordinatorID else {
            return JournalRootReloadDisposition(outcome: .stale, didApply: false)
        }
        if let terminal = loadTerminals[token] {
            return JournalRootReloadDisposition(outcome: terminal.publicOutcome, didApply: false)
        }
        if activeLoad == token {
            activeLoad = nil
        }
        rememberLoad(requested, for: token)
        return JournalRootReloadDisposition(outcome: requested.publicOutcome, didApply: false)
    }

    private func invalidateActiveLoad(as terminal: LoadTerminal) {
        guard let activeLoad else { return }
        _ = finishLoad(activeLoad, as: terminal)
    }

    private func rememberLoad(_ terminal: LoadTerminal, for token: JournalRootReloadToken) {
        guard loadTerminals[token] == nil else { return }
        loadTerminals[token] = terminal
        loadTerminalOrder.append(token)
        while loadTerminalOrder.count > rememberedLoadTerminalLimit {
            loadTerminals.removeValue(forKey: loadTerminalOrder.removeFirst())
        }
    }

    private func requireNonreentrantMutation() {
        precondition(
            !isApplyingState,
            "JournalRootCoordinator state-application closures must not reenter mutation APIs."
        )
    }

    private func withStateApplication(_ operation: () -> Void) {
        precondition(!isApplyingState)
        isApplyingState = true
        defer { isApplyingState = false }
        operation()
    }
}
