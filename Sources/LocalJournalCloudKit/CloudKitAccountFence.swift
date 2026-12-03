import Foundation
import LocalJournalCore

public enum CloudKitAccountIdentityBindingState: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case unbound
    case bindingPrepared(CloudKitAccountSessionFence)
    case boundVerified(CloudKitAccountSessionFence)
    case detachedPreviouslyVerified(CloudKitAccountSessionFence)

    public var description: String {
        switch self {
        case .unbound:
            return "CloudKitAccountIdentityBindingState.unbound"
        case .bindingPrepared:
            return "CloudKitAccountIdentityBindingState.bindingPrepared(redacted)"
        case .boundVerified:
            return "CloudKitAccountIdentityBindingState.boundVerified(redacted)"
        case .detachedPreviouslyVerified:
            return "CloudKitAccountIdentityBindingState.detachedPreviouslyVerified(redacted)"
        }
    }

    public var debugDescription: String { description }
}

public enum CloudKitAccountIdentityObservation: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case resolved(CloudKitAccountSessionFence)
    case temporarilyUnavailable(nextGeneration: SyncAccountGeneration)
    case signedOut(nextGeneration: SyncAccountGeneration)

    public var description: String {
        switch self {
        case .resolved:
            return "CloudKitAccountIdentityObservation.resolved(redacted)"
        case .temporarilyUnavailable:
            return "CloudKitAccountIdentityObservation.temporarilyUnavailable"
        case .signedOut:
            return "CloudKitAccountIdentityObservation.signedOut"
        }
    }

    public var debugDescription: String { description }
}

public enum CloudKitAccountIdentityTransition: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case state(CloudKitAccountIdentityBindingState)
    case differentAccountRequiresSeparateScope(
        detachedPrior: CloudKitAccountIdentityBindingState,
        candidate: CloudKitAccountSessionFence
    )
    case rejectedStaleGeneration
    case failClosed

    public var description: String {
        switch self {
        case .state:
            return "CloudKitAccountIdentityTransition.state(redacted)"
        case .differentAccountRequiresSeparateScope:
            return "CloudKitAccountIdentityTransition.differentAccountRequiresSeparateScope(redacted)"
        case .rejectedStaleGeneration:
            return "CloudKitAccountIdentityTransition.rejectedStaleGeneration"
        case .failClosed:
            return "CloudKitAccountIdentityTransition.failClosed"
        }
    }

    public var debugDescription: String { description }
}

/// Pure local account state machine. It has no accountStatus input because
/// availability is not identity. A previously verified digest is retained on
/// detach, while every old-generation async result is rejected.
public enum CloudKitAccountIdentityFenceMachine {
    public static func transition(
        from state: CloudKitAccountIdentityBindingState,
        observation: CloudKitAccountIdentityObservation
    ) -> CloudKitAccountIdentityTransition {
        switch observation {
        case .resolved(let resolved):
            return resolve(resolved, from: state)
        case .temporarilyUnavailable(let nextGeneration),
             .signedOut(let nextGeneration):
            return detach(state, at: nextGeneration)
        }
    }

    public static func acceptsAsyncResult(
        _ callbackSession: CloudKitAccountSessionFence,
        in state: CloudKitAccountIdentityBindingState
    ) -> Bool {
        guard case .boundVerified(let currentSession) = state else {
            return false
        }
        return callbackSession == currentSession
    }

    private static func resolve(
        _ resolved: CloudKitAccountSessionFence,
        from state: CloudKitAccountIdentityBindingState
    ) -> CloudKitAccountIdentityTransition {
        switch state {
        case .unbound:
            return .state(.bindingPrepared(resolved))
        case .bindingPrepared(let prepared):
            guard resolved.generation > prepared.generation else {
                return .rejectedStaleGeneration
            }
            guard resolved.accountScopeDigest == prepared.accountScopeDigest else {
                return .failClosed
            }
            return .state(.bindingPrepared(resolved))
        case .boundVerified(let prior),
             .detachedPreviouslyVerified(let prior):
            guard resolved.generation > prior.generation else {
                return .rejectedStaleGeneration
            }
            if resolved.accountScopeDigest == prior.accountScopeDigest {
                return .state(.boundVerified(resolved))
            }
            guard let detachedPrior = try? CloudKitAccountSessionFence(
                accountScopeDigest: prior.accountScopeDigest,
                generation: resolved.generation
            ) else {
                return .failClosed
            }
            return .differentAccountRequiresSeparateScope(
                detachedPrior: .detachedPreviouslyVerified(detachedPrior),
                candidate: resolved
            )
        }
    }

    private static func detach(
        _ state: CloudKitAccountIdentityBindingState,
        at nextGeneration: SyncAccountGeneration
    ) -> CloudKitAccountIdentityTransition {
        switch state {
        case .unbound:
            return .state(.unbound)
        case .bindingPrepared(let prepared):
            guard nextGeneration > prepared.generation else {
                return .rejectedStaleGeneration
            }
            return .state(.unbound)
        case .boundVerified(let prior),
             .detachedPreviouslyVerified(let prior):
            guard nextGeneration > prior.generation,
                  let detached = try? CloudKitAccountSessionFence(
                    accountScopeDigest: prior.accountScopeDigest,
                    generation: nextGeneration
                  ) else {
                return .rejectedStaleGeneration
            }
            return .state(.detachedPreviouslyVerified(detached))
        }
    }
}

public enum CloudKitAccountFenceError: Error, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case invalidAccountScopeDigest

    public var description: String {
        "CloudKitAccountFenceError(redacted)"
    }

    public var debugDescription: String { description }
}

/// Content-free identity for one exact CloudKit account generation. The digest
/// is derived outside this type; no Apple Account identifier is retained.
public struct CloudKitAccountSessionFence: Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountScopeDigest: String
    public let generation: SyncAccountGeneration

    public init(
        accountScopeDigest: String,
        generation: SyncAccountGeneration
    ) throws {
        let normalized = accountScopeDigest.lowercased()
        guard Self.isSHA256(normalized) else {
            throw CloudKitAccountFenceError.invalidAccountScopeDigest
        }
        self.accountScopeDigest = normalized
        self.generation = generation
    }

    private enum CodingKeys: String, CodingKey {
        case accountScopeDigest
        case generation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            accountScopeDigest: container.decode(
                String.self,
                forKey: .accountScopeDigest
            ),
            generation: container.decode(
                SyncAccountGeneration.self,
                forKey: .generation
            )
        )
    }

    public var description: String {
        "CloudKitAccountSessionFence(generation:\(generation.rawValue), redacted)"
    }

    public var debugDescription: String { description }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

public enum CloudKitRecordCallbackDecision: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case accepted(RemoteRecordResult)
    case rejectedRecordName(String)
    case rejectedStaleGeneration(String)
    case rejectedAccountScope(String)

    public var description: String {
        switch self {
        case .accepted:
            return "CloudKitRecordCallbackDecision.accepted(redacted)"
        case .rejectedRecordName:
            return "CloudKitRecordCallbackDecision.rejectedRecordName(redacted)"
        case .rejectedStaleGeneration:
            return "CloudKitRecordCallbackDecision.rejectedStaleGeneration(redacted)"
        case .rejectedAccountScope:
            return "CloudKitRecordCallbackDecision.rejectedAccountScope(redacted)"
        }
    }

    public var debugDescription: String { description }
}

/// Converts a service callback into a transport-neutral result only after the
/// exact record binding and account session have been revalidated.
public struct CloudKitRecordCallbackGate: Sendable, CustomStringConvertible,
    CustomDebugStringConvertible {
    public let currentSession: CloudKitAccountSessionFence

    public init(currentSession: CloudKitAccountSessionFence) {
        self.currentSession = currentSession
    }

    public var description: String {
        "CloudKitRecordCallbackGate(generation:\(currentSession.generation.rawValue), redacted)"
    }

    public var debugDescription: String { description }

    public func result(
        for change: PendingRemoteChange,
        savedRecordName: String,
        callbackSession: CloudKitAccountSessionFence,
        outcome: RemoteRecordOutcome
    ) -> CloudKitRecordCallbackDecision {
        guard savedRecordName == change.binding.opaqueRecordName else {
            return .rejectedRecordName(savedRecordName)
        }
        guard callbackSession.generation == currentSession.generation,
              change.binding.accountGeneration == currentSession.generation else {
            return .rejectedStaleGeneration(savedRecordName)
        }
        guard callbackSession.accountScopeDigest
                == currentSession.accountScopeDigest else {
            return .rejectedAccountScope(savedRecordName)
        }
        return .accepted(
            RemoteRecordResult(
                binding: change.binding,
                callbackAccountGeneration: callbackSession.generation,
                attempt: change.attempt,
                leaseToken: change.leaseToken,
                outcome: outcome
            )
        )
    }
}

