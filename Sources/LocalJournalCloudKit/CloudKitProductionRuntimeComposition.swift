import Foundation

public enum CloudKitProductionRuntimeCompositionError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    case capabilityDisabled(
        capability: CloudKitProductionCapability,
        disposition: CloudKitProductionCapabilityPolicyDisposition
    )
    case policyInvariantViolation

    public var description: String {
        switch self {
        case .capabilityDisabled(let capability, let disposition):
            return "CloudKitProductionRuntimeCompositionError.capabilityDisabled("
                + "\(capability.rawValue), \(disposition.rawValue))"
        case .policyInvariantViolation:
            return "CloudKitProductionRuntimeCompositionError."
                + "policyInvariantViolation"
        }
    }

    public var debugDescription: String { description }
}

/// Phase 7's official runtime boundary. It consumes the checked all-off policy
/// but deliberately contains no path that can construct or invoke an external
/// service. Later phases must introduce a separately reviewed composition
/// rather than turning this boundary on.
public struct CloudKitProductionRuntimeComposition: Sendable {
    public typealias ExternalServiceOperation =
        @Sendable () async throws -> Void
    public typealias ExternalServiceFactory =
        @Sendable () throws -> ExternalServiceOperation

    public let capabilityPolicy: CloudKitProductionCapabilityPolicy

    public init() {
        capabilityPolicy = CloudKitProductionCapabilityPolicy()
    }

    public init(persistedPolicyState: Data?) {
        capabilityPolicy = CloudKitProductionCapabilityPolicy(
            persistedState: persistedPolicyState
        )
    }

    public init(
        capabilityPolicy: CloudKitProductionCapabilityPolicy
    ) {
        self.capabilityPolicy = capabilityPolicy
    }

    public func request(
        _ capability: CloudKitProductionCapability,
        externalServiceFactory: ExternalServiceFactory
    ) async throws {
        _ = externalServiceFactory
        guard !capabilityPolicy.allowsExternalMutation,
              !capabilityPolicy.allows(capability) else {
            throw CloudKitProductionRuntimeCompositionError
                .policyInvariantViolation
        }
        throw CloudKitProductionRuntimeCompositionError.capabilityDisabled(
            capability: capability,
            disposition: capabilityPolicy.persistedStateDisposition
        )
    }
}
