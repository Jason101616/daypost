import Foundation
import LocalJournalCore

public enum CloudKitNamespaceBootstrapError: Error, Equatable, Sendable {
    case invalidDigest
    case invalidAddressingKey
    case invalidCanonicalEventCount
}

public struct CloudKitNamespaceHandoff: Equatable, Sendable,
    CustomStringConvertible {
    public let namespaceID: UUID
    public let manifestDigest: String
    public let lineageDigest: String
    public let addressingKey: Data

    public init(
        namespaceID: UUID,
        manifestDigest: String,
        lineageDigest: String,
        addressingKey: Data
    ) throws {
        let manifest = manifestDigest.lowercased()
        let lineage = lineageDigest.lowercased()
        guard Self.isSHA256(manifest), Self.isSHA256(lineage) else {
            throw CloudKitNamespaceBootstrapError.invalidDigest
        }
        guard addressingKey.count == 32 else {
            throw CloudKitNamespaceBootstrapError.invalidAddressingKey
        }
        self.namespaceID = namespaceID
        self.manifestDigest = manifest
        self.lineageDigest = lineage
        self.addressingKey = addressingKey
    }

    public var description: String {
        "CloudKitNamespaceHandoff(redacted)"
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

public enum CloudKitNamespaceBindingState: Equatable, Sendable {
    case unboundLocalMigration
    case bindingPrepared(CloudKitAccountSessionFence)
    case boundVerified(CloudKitAccountSessionFence)
    case detachedPreviouslyVerified(CloudKitAccountSessionFence)
}

public struct CloudKitNamespaceBootstrapSnapshot: Equatable, Sendable {
    public let bindingState: CloudKitNamespaceBindingState
    public let currentSession: CloudKitAccountSessionFence
    public let localCanonicalEventCount: Int
    public let localHandoff: CloudKitNamespaceHandoff

    public init(
        bindingState: CloudKitNamespaceBindingState,
        currentSession: CloudKitAccountSessionFence,
        localCanonicalEventCount: Int,
        localHandoff: CloudKitNamespaceHandoff
    ) throws {
        guard localCanonicalEventCount >= 0 else {
            throw CloudKitNamespaceBootstrapError.invalidCanonicalEventCount
        }
        self.bindingState = bindingState
        self.currentSession = currentSession
        self.localCanonicalEventCount = localCanonicalEventCount
        self.localHandoff = localHandoff
    }
}

public enum CloudKitNamespaceBootstrapObservation: Equatable, Sendable {
    case start
    case zoneMissing(priorServerZoneEvidence: Bool)
    case zoneAvailable
    case fixedNamespaceMissing
    case fixedNamespaceFound(CloudKitNamespaceHandoff)
    case createOnlyAcknowledged(CloudKitNamespaceHandoff)
}

public enum CloudKitNamespaceBootstrapFailure: Equatable, Sendable {
    case accountSessionMismatch
    case bindingNotPrepared
    case unexpectedObservation
    case nonemptyNamespaceMismatchRequiresExplicitImport
    case fixedNamespaceAcknowledgementMismatch
    case bindingNotVerified
    case fixedNamespaceNotAcknowledged
    case addressingKeyNotConfirmed
}

public enum CloudKitNamespaceBootstrapDecision: Equatable, Sendable {
    case persistBindingPrepared(CloudKitAccountSessionFence)
    case createZoneIdempotentlyThenFetchFixedNamespace
    case fetchFixedNamespace
    case compareAndCreateFixedNamespace(CloudKitNamespaceHandoff)
    case commitBoundVerified(CloudKitNamespaceHandoff)
    case adoptServerWinnerAndCommitBoundVerified(CloudKitNamespaceHandoff)
    case remoteResetRequired
    case failClosed(CloudKitNamespaceBootstrapFailure)
}

public enum CloudKitNamespacePublishAuthorization: Equatable, Sendable {
    case authorized
    case blocked(CloudKitNamespaceBootstrapFailure)
}

/// Pure decision policy for namespace bootstrap. The caller persists each
/// decision before translating it to any service operation.
public enum CloudKitNamespaceBootstrapPolicy {
    public static let managedZoneName = "LocalJournalManagedV1"
    public static let fixedNamespaceRecordName = "LJNamespaceV1"

    public static func decide(
        snapshot: CloudKitNamespaceBootstrapSnapshot,
        observation: CloudKitNamespaceBootstrapObservation
    ) -> CloudKitNamespaceBootstrapDecision {
        if case .unboundLocalMigration = snapshot.bindingState {
            guard observation == .start else {
                return .failClosed(.bindingNotPrepared)
            }
            return .persistBindingPrepared(snapshot.currentSession)
        }

        guard let boundSession = session(in: snapshot.bindingState),
              boundSession == snapshot.currentSession else {
            return .failClosed(.accountSessionMismatch)
        }

        if case .zoneMissing(let priorEvidence) = observation {
            switch snapshot.bindingState {
            case .boundVerified, .detachedPreviouslyVerified:
                return .remoteResetRequired
            case .bindingPrepared:
                return priorEvidence
                    ? .remoteResetRequired
                    : .createZoneIdempotentlyThenFetchFixedNamespace
            case .unboundLocalMigration:
                return .failClosed(.bindingNotPrepared)
            }
        }

        switch observation {
        case .start:
            return .failClosed(.unexpectedObservation)
        case .zoneMissing:
            return .failClosed(.unexpectedObservation)
        case .zoneAvailable:
            return .fetchFixedNamespace
        case .fixedNamespaceMissing:
            guard case .bindingPrepared = snapshot.bindingState else {
                return .failClosed(.unexpectedObservation)
            }
            return .compareAndCreateFixedNamespace(snapshot.localHandoff)
        case .fixedNamespaceFound(let serverHandoff):
            if serverHandoff == snapshot.localHandoff {
                return .commitBoundVerified(serverHandoff)
            }
            if snapshot.localCanonicalEventCount == 0 {
                return .adoptServerWinnerAndCommitBoundVerified(serverHandoff)
            }
            return .failClosed(
                .nonemptyNamespaceMismatchRequiresExplicitImport
            )
        case .createOnlyAcknowledged(let acknowledgedHandoff):
            guard acknowledgedHandoff == snapshot.localHandoff else {
                return .failClosed(.fixedNamespaceAcknowledgementMismatch)
            }
            return .commitBoundVerified(acknowledgedHandoff)
        }
    }

    public static func authorizeCanonicalPublish(
        bindingState: CloudKitNamespaceBindingState,
        currentSession: CloudKitAccountSessionFence,
        fixedNamespaceAcknowledged: Bool,
        confirmedAddressingKey: Data?
    ) -> CloudKitNamespacePublishAuthorization {
        guard case .boundVerified(let boundSession) = bindingState else {
            return .blocked(.bindingNotVerified)
        }
        guard boundSession == currentSession else {
            return .blocked(.accountSessionMismatch)
        }
        guard fixedNamespaceAcknowledged else {
            return .blocked(.fixedNamespaceNotAcknowledged)
        }
        guard confirmedAddressingKey?.count == 32 else {
            return .blocked(.addressingKeyNotConfirmed)
        }
        return .authorized
    }

    private static func session(
        in state: CloudKitNamespaceBindingState
    ) -> CloudKitAccountSessionFence? {
        switch state {
        case .unboundLocalMigration:
            return nil
        case .bindingPrepared(let session),
             .boundVerified(let session),
             .detachedPreviouslyVerified(let session):
            return session
        }
    }
}
