import Foundation

public enum CloudKitProductionCapability:
    String,
    CaseIterable,
    Equatable,
    Sendable
{
    case eventPublish
    case eventFetch
    case mediaTransfer
    case purgePublication
}

public enum CloudKitProductionCapabilityPolicyDisposition:
    String,
    Equatable,
    Sendable
{
    case builtInDefaultOff
    case missingPersistedState
    case validatedPersistedOff
    case rejectedPersistedState
}

public struct CloudKitProductionCapabilityPolicy:
    Encodable,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public static let persistedSchemaVersion = 1
    private static let canonicalPersistedState = Data(
        #"{"policy":"allOff","schemaVersion":1}"#.utf8
    )

    public let persistedStateDisposition:
        CloudKitProductionCapabilityPolicyDisposition

    public init() {
        persistedStateDisposition = .builtInDefaultOff
    }

    public init(persistedState: Data?) {
        guard let persistedState else {
            persistedStateDisposition = .missingPersistedState
            return
        }

        guard
            persistedState == Self.canonicalPersistedState,
            let payload = try? JSONDecoder().decode(
                CloudKitProductionCapabilityPersistedState.self,
                from: persistedState
            ),
            payload.schemaVersion == Self.persistedSchemaVersion,
            payload.policy == CloudKitProductionCapabilityPersistedState
                .allOffPolicy
        else {
            persistedStateDisposition = .rejectedPersistedState
            return
        }

        persistedStateDisposition = .validatedPersistedOff
    }

    public var eventPublish: Bool { false }
    public var eventFetch: Bool { false }
    public var mediaTransfer: Bool { false }
    public var purgePublication: Bool { false }
    public var allowsExternalMutation: Bool { false }

    public func allows(_ capability: CloudKitProductionCapability) -> Bool {
        switch capability {
        case .eventPublish, .eventFetch, .mediaTransfer, .purgePublication:
            return false
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(
            keyedBy: CloudKitProductionCapabilityPersistedState.CodingKeys.self
        )
        try container.encode(
            Self.persistedSchemaVersion,
            forKey: .schemaVersion
        )
        try container.encode(
            CloudKitProductionCapabilityPersistedState.allOffPolicy,
            forKey: .policy
        )
    }

    public var description: String {
        "CloudKitProductionCapabilityPolicy(redacted)"
    }

    public var debugDescription: String { description }
}

private struct CloudKitProductionCapabilityPersistedState: Decodable {
    static let allOffPolicy = "allOff"

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion
        case policy
    }

    let schemaVersion: Int
    let policy: String

    init(from decoder: Decoder) throws {
        let dynamicContainer = try decoder.container(
            keyedBy: CloudKitProductionCapabilityDynamicKey.self
        )
        let actualKeys = Set(
            dynamicContainer.allKeys.map(\.stringValue)
        )
        let acceptedKeys = Set(CodingKeys.allCases.map(\.rawValue))
        guard actualKeys == acceptedKeys else {
            throw CloudKitProductionCapabilityPersistedStateError
                .unexpectedKeys
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        policy = try container.decode(String.self, forKey: .policy)
    }
}

private struct CloudKitProductionCapabilityDynamicKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(intValue: Int) {
        stringValue = String(intValue)
        self.intValue = intValue
    }
}

private enum CloudKitProductionCapabilityPersistedStateError: Error {
    case unexpectedKeys
}
