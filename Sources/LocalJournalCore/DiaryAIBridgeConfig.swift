import Foundation
import OpenMinisProviders

/// One provider as Daypost's AI settings keep it: the chosen model and, for
/// a relay or a server of your own, its address and protocol.
public struct DiaryAISavedConnection: Equatable, Sendable {
    public var provider: DiaryAIProvider
    public var baseURL: URL?
    public var apiFormat: DiaryAIAPIFormat?
    public var model: String

    public init(provider: DiaryAIProvider, baseURL: URL? = nil, apiFormat: DiaryAIAPIFormat? = nil, model: String) {
        self.provider = provider
        self.baseURL = baseURL
        self.apiFormat = apiFormat
        self.model = model
    }
}

/// Daypost's AI settings in the OpenMinis bridge's config: each finished
/// provider becomes an upstream provider instance with its model, and the
/// default model group lists them with the active one first. Keys stay where
/// they are, in Daypost's device-only Keychain; a provider names its key by
/// provider and address, so nobody has to set anything up again.
public enum DiaryAIBridgeConfig {
    /// Where the config lives: upstream's provider-config.json format, in the
    /// app's own Application Support.
    public static var defaultFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("OpenMinis", isDirectory: true)
            .appendingPathComponent("provider-config.json")
    }

    private static let idPrefix = "daypost."

    /// The stored fallback order: provider ids, first asked first.
    public static let orderKey = "diaryAI.order"

    /// Settings as `DiaryAISettings` stores them, read through `value`
    /// (its stored preferences, by key; the keys must stay in step with it). A
    /// provider whose setup is unfinished is left out. Connections come in the
    /// stored fallback order; providers it does not name follow in the app's.
    public static func savedConnections(
        _ value: (String) -> Any?
    ) -> (active: DiaryAIProvider, connections: [DiaryAISavedConnection]) {
        func setting(_ name: String, _ provider: DiaryAIProvider) -> String? {
            (value("diaryAI.\(name).\(provider.rawValue)") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
        }
        let active = (value("diaryAI.provider") as? String).flatMap(DiaryAIProvider.init) ?? .anthropic
        var connections: [DiaryAISavedConnection] = []
        for provider in DiaryAIProvider.allCases {
            // As the settings read it: with no model stored, the provider's default.
            guard value("diaryAI.pending.\(provider.rawValue)") as? Bool != true,
                  let model = setting("model", provider) ?? provider.defaultModel.nilIfEmpty
            else { continue }
            let baseURL = provider.needsBaseURL || provider.acceptsCustomBase
                ? setting("address", provider).flatMap { DiaryAIBaseURL.parse($0) } : nil
            if provider.needsBaseURL, baseURL == nil { continue }
            let format = baseURL != nil && provider != .anthropic
                ? setting("format", provider).flatMap(DiaryAIAPIFormat.init) ?? .chatCompletions : nil
            connections.append(DiaryAISavedConnection(provider: provider, baseURL: baseURL, apiFormat: format, model: model))
        }
        let order = ordered((value(orderKey) as? [String]) ?? [])
        connections.sort { order.firstIndex(of: $0.provider)! < order.firstIndex(of: $1.provider)! }
        return (active, connections)
    }

    /// Every provider once: the stored ids first, the rest in the app's order.
    public static func ordered(_ stored: [String]) -> [DiaryAIProvider] {
        var seen: [DiaryAIProvider] = []
        for provider in stored.compactMap(DiaryAIProvider.init) + DiaryAIProvider.allCases where !seen.contains(provider) {
            seen.append(provider)
        }
        return seen
    }

    /// The bridge's setup: the active provider first, then the rest in the
    /// order given (the stored fallback order). Only providers with a key (or an address of
    /// their own, which may need none) are in it.
    static func setup(
        active: DiaryAIProvider, connections: [DiaryAISavedConnection], keys: DiaryAIKeyStore
    ) -> OpenMinisSetup {
        let ordered = connections.filter { $0.provider == active } + connections.filter { $0.provider != active }
        return OpenMinisSetup(providers: ordered.compactMap { connection in
            guard key(for: connection, in: keys) != nil else { return nil }
            return provider(connection)
        })
    }

    static func provider(_ connection: DiaryAISavedConnection) -> OpenMinisSetup.Provider {
        let source = connection.provider
        let kind: OpenMinisSetup.Kind
        switch source {
        case .anthropic: kind = .anthropic
        case .gemini: kind = .gemini
        case .openRouter: kind = .openRouter
        case .openAI where connection.baseURL == nil: kind = .openAIResponses
        case .openAI, .custom: kind = connection.apiFormat == .responses ? .openAIResponses : .openAI
        case .xAI, .kimi: kind = .openAI
        }
        // Upstream reads the full address; the app's own addresses already
        // name their version.
        let base = connection.baseURL ?? (source == .anthropic || source == .openAI ? nil : source.officialBaseURL)
        let label = connection.baseURL.flatMap { $0.host() } ?? source.displayName
        return OpenMinisSetup.Provider(
            id: idPrefix + source.rawValue, label: label, kind: kind,
            baseURL: base?.absoluteString, appendsV1: false, model: connection.model
        )
    }

    /// The key for a provider at its address. An address of your own may need
    /// none, so it answers "".
    static func key(for connection: DiaryAISavedConnection, in keys: DiaryAIKeyStore) -> String? {
        let scope = DiaryAIKeyStore.scope(provider: connection.provider, baseURL: connection.baseURL)
        return keys.key(for: connection.provider, scope: scope)
            ?? (connection.provider.needsBaseURL || scope != nil ? "" : nil)
    }

    /// Writes the bridge config from the app's settings. Run at launch (which
    /// is the migration for existing users) and whenever a provider changes.
    public static func sync(
        active: DiaryAIProvider, connections: [DiaryAISavedConnection], keys: DiaryAIKeyStore,
        to fileURL: URL = defaultFileURL
    ) throws {
        let data = try setup(active: active, connections: connections, keys: keys).configData()
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? Data(contentsOf: fileURL)) == data { return }
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// The default group, read back from the bridge config, with each
    /// provider's key. `allowed` leaves out providers the person has not
    /// agreed to send this kind of request to.
    public static func routes(
        from fileURL: URL = defaultFileURL, keys: DiaryAIKeyStore,
        allowed: (DiaryAIProvider) -> Bool = { _ in true }
    ) -> [DiaryAIRoute] {
        guard let data = try? Data(contentsOf: fileURL), let setup = try? OpenMinisSetup(configData: data) else { return [] }
        return setup.providers.compactMap { item in
            guard item.id.hasPrefix(idPrefix),
                  let provider = DiaryAIProvider(rawValue: String(item.id.dropFirst(idPrefix.count))),
                  allowed(provider)
            else { return nil }
            let baseURL = provider.needsBaseURL || provider.acceptsCustomBase
                ? item.baseURL.flatMap { DiaryAIBaseURL.parse($0) } : nil
            let format: DiaryAIAPIFormat? = baseURL != nil && provider != .anthropic
                ? (item.kind == .openAIResponses ? .responses : .chatCompletions) : nil
            let connection = DiaryAISavedConnection(provider: provider, baseURL: baseURL, apiFormat: format, model: item.model)
            guard let key = key(for: connection, in: keys) else { return nil }
            return DiaryAIRoute(provider: provider, baseURL: baseURL, apiFormat: format, model: item.model, apiKey: key)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
