// Written for Daypost. The providers and the default model group, kept in
// upstream's own provider-config.json format (instances, model entries, one
// fallback group), so upstream's config store and screens can open it later.
// Keys are not in it: each provider names its key by `id`, and the app keeps
// keys in its own device-only Keychain.
import Foundation

public struct OpenMinisSetup: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable, CaseIterable {
        case anthropic, openAI, openAIResponses, gemini, openRouter

        var providerType: ProviderType {
            switch self {
            case .anthropic: .anthropic
            case .openAI: .openAI
            case .openAIResponses: .openAIResponses
            case .gemini: .gemini
            case .openRouter: .openRouter
            }
        }

        public var api: OpenMinisConnection.API {
            switch self {
            case .anthropic: .anthropic
            case .openAI, .openRouter: .openAIChat
            case .openAIResponses: .openAIResponses
            case .gemini: .gemini
            }
        }
    }

    public struct Provider: Equatable, Sendable {
        /// Stable, and how the app finds the key.
        public var id: String
        public var label: String
        public var kind: Kind
        /// Nil for the provider's own address.
        public var baseURL: String?
        public var appendsV1: Bool
        public var model: String

        public init(id: String, label: String, kind: Kind, baseURL: String? = nil, appendsV1: Bool = true, model: String) {
            self.id = id
            self.label = label
            self.kind = kind
            self.baseURL = baseURL
            self.appendsV1 = appendsV1
            self.model = model
        }
    }

    /// In the default group's order: the first is asked first.
    public var providers: [Provider]

    public init(providers: [Provider]) {
        self.providers = providers
    }

    public static let defaultGroupID = "daypost-default"
    static let defaultGroupName = "Default"

    private static func entryID(_ provider: Provider) -> String { "\(provider.id).model" }

    /// Upstream's provider-config.json.
    public func configData() throws -> Data {
        let instances = providers.map {
            ProviderInstance(
                id: $0.id, label: $0.label, providerType: $0.kind.providerType, credentialType: .apiKey,
                createdAt: Date(timeIntervalSince1970: 0), customBaseURL: $0.baseURL, appendV1Suffix: $0.appendsV1
            )
        }
        let entries = providers.map {
            ModelEntry(
                uuid: Self.entryID($0), providerInstanceId: $0.id,
                model: LLMModel(id: $0.model, displayName: $0.model, provider: $0.kind.providerType.rawValue)
            )
        }
        let group = ModelGroup(
            id: Self.defaultGroupID, name: Self.defaultGroupName, memberEntryIds: entries.map(\.id),
            strategy: .fallback
        )
        let config = ProviderConfig(
            instances: instances, modelEntries: entries, modelGroups: providers.isEmpty ? [] : [group],
            defaultPrimaryGroupId: providers.isEmpty ? nil : group.id, defaultSubGroupId: nil, sessionBindings: [:]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(config)
    }

    /// Reads the default group back, in its order. Members whose provider or
    /// model is gone, or of a kind the bridge does not speak, are left out.
    public init(configData: Data) throws {
        let config = try JSONDecoder().decode(ProviderConfig.self, from: configData)
        let group = config.modelGroups.first { $0.id == config.defaultPrimaryGroupId }
        var providers: [Provider] = []
        for member in group?.memberEntryIds ?? [] {
            guard let entry = config.modelEntries.first(where: { $0.id == member || $0.uuid == member }),
                  let instance = config.instances.first(where: { $0.id == entry.providerInstanceId }),
                  instance.isEnabled,
                  let kind = Kind.allCases.first(where: { $0.providerType == instance.providerType })
            else { continue }
            providers.append(Provider(
                id: instance.id, label: instance.label, kind: kind, baseURL: instance.effectiveCustomBaseURL,
                appendsV1: instance.appendV1Suffix, model: entry.baseModel.id
            ))
        }
        self.providers = providers
    }

    /// The group as the bridge asks it, given each provider's key.
    public func group(key: (Provider) -> String?, patch: (Provider) -> OpenMinisRequestPatch = { _ in .init() }) -> [OpenMinisConnection] {
        providers.compactMap { provider in
            key(provider).map {
                OpenMinisConnection(
                    api: provider.kind.api, apiKey: $0, baseURL: provider.baseURL,
                    appendsV1: provider.appendsV1, model: provider.model, patch: patch(provider)
                )
            }
        }
    }
}
