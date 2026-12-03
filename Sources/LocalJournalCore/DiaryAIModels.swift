import Foundation

/// A model list and where it came from.
public struct DiaryAIModelList: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// The provider's own list.
        case provider
        /// The public models.dev catalog.
        case publicCatalog
        /// The few models the app knows about.
        case builtIn
        /// The list from last time (possibly empty).
        case kept
    }

    public var models: [String]
    public var source: Source

    public init(models: [String], source: Source) {
        self.models = models
        self.source = source
    }
}

/// What replaces the provider's list when it failed or was empty:
/// the public catalog, then the built-in list for a provider's own address,
/// and otherwise whatever was there before. A relay that cannot be reached
/// keeps its previous list, because neither of the others describes it.
public struct DiaryAIModelFallback: Sendable {
    public static let publicCatalogURL = URL(string: "https://models.dev/api.json")!

    private let session: URLSession

    public init(session: URLSession = DiaryDraftService.privateSession) {
        self.session = session
    }

    public static func isThirdParty(provider: DiaryAIProvider, baseURL: URL?) -> Bool {
        provider == .custom || DiaryAIKeyStore.scope(provider: provider, baseURL: baseURL) != nil
    }

    public static func decide(
        failed: Bool, isThirdParty: Bool, catalog: [String], builtIn: [String], previous: [String]
    ) -> DiaryAIModelList {
        if failed, isThirdParty { return DiaryAIModelList(models: previous, source: .kept) }
        if !catalog.isEmpty { return DiaryAIModelList(models: catalog, source: .publicCatalog) }
        if !isThirdParty, !builtIn.isEmpty { return DiaryAIModelList(models: builtIn, source: .builtIn) }
        return DiaryAIModelList(models: previous, source: .kept)
    }

    /// `failed` is true when the provider's list could not be read at all, as
    /// opposed to being empty.
    public func list(
        provider: DiaryAIProvider, baseURL: URL?, failed: Bool, previous: [String]
    ) async -> DiaryAIModelList {
        let thirdParty = Self.isThirdParty(provider: provider, baseURL: baseURL)
        let catalog = failed && thirdParty ? [] : await publicModels(provider: provider, baseURL: baseURL)
        return Self.decide(
            failed: failed, isThirdParty: thirdParty, catalog: catalog,
            builtIn: provider.suggestedModels, previous: previous
        )
    }

    /// The request carries no key, no identifier and nothing from the journal.
    private func publicModels(provider: DiaryAIProvider, baseURL: URL?) async -> [String] {
        var request = URLRequest(url: Self.publicCatalogURL)
        request.timeoutInterval = 15
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return [] }
        let thirdParty = Self.isThirdParty(provider: provider, baseURL: baseURL)
        return Self.models(
            inCatalog: data,
            key: thirdParty ? nil : provider.catalogKey,
            host: thirdParty ? baseURL?.host() : nil
        )
    }

    /// Text models of one catalog provider, newest first. A third-party
    /// server is found by its address.
    static func models(inCatalog data: Data, key: String?, host: String?) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var entry = key.flatMap { root[$0] as? [String: Any] }
        if entry == nil, let host = host?.lowercased() {
            entry = root.keys.sorted().lazy.compactMap { root[$0] as? [String: Any] }.first { provider in
                (provider["api"] as? String).flatMap { URL(string: $0)?.host()?.lowercased() } == host
            }
        }
        guard let models = entry?["models"] as? [String: Any] else { return [] }
        return models
            .compactMap { id, value -> (id: String, released: String)? in
                let model = value as? [String: Any]
                let output = (model?["modalities"] as? [String: Any])?["output"] as? [String]
                guard output?.contains("text") ?? true else { return nil }
                return (id, model?["release_date"] as? String ?? "")
            }
            .sorted { $0.released != $1.released ? $0.released > $1.released : $0.id < $1.id }
            .map(\.id)
    }
}

/// How well a model ID matches what was typed: lower is better.
public enum DiaryAIModelSearch {
    public static func score(_ id: String, query: String) -> Int? {
        let id = id.lowercased()
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty || id == query { return 0 }
        if id.hasPrefix(query) { return 1 }
        if id.split(whereSeparator: { "-_/.: ".contains($0) }).contains(where: { $0.hasPrefix(query) }) { return 2 }
        if id.contains(query) { return 3 }
        // The typed letters in order, for "son55" finding "claude-sonnet-5-5".
        guard query.count >= 3 else { return nil }
        var rest = Substring(id)
        for character in query where character != " " {
            guard let found = rest.firstIndex(of: character) else { return nil }
            rest = rest[rest.index(after: found)...]
        }
        return 4
    }
}

/// Turns a model list into what the picker shows.
public enum DiaryAIModelCatalog {
    public static let displayLimit = 150

    public struct Listing: Equatable, Sendable {
        /// The provider's own suggestions that are in the list.
        public var recommended: [String]
        /// Best match first while searching; at most `displayLimit`.
        public var others: [String]
        /// Tagged "Default" and chosen when nothing else is.
        public var defaultModel: String?
        /// How many others matched, shown or not.
        public var matching: Int

        public var isCut: Bool { matching > others.count }
    }

    /// IDs that are never chat models, so they are not offered.
    private static let notForChat = [
        "embed", "whisper", "tts", "dall-e", "moderation", "transcribe", "realtime", "image", "audio", "rerank",
    ]

    public static func listing(provider: DiaryAIProvider, fetched: [String], query: String = "") -> Listing {
        var seen = Set<String>()
        let usable = fetched.filter { id in
            guard seen.insert(id).inserted else { return false }
            let lower = id.lowercased()
            return provider == .anthropic || provider == .gemini || !notForChat.contains { lower.contains($0) }
        }
        let recommended = provider.suggestedModels.filter(usable.contains)
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let rest = usable.filter { !recommended.contains($0) }
        let others: [String]
        if isSearching {
            others = rest
                .compactMap { id in DiaryAIModelSearch.score(id, query: query).map { (id, $0) } }
                .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 > $1.0 }
                .map(\.0)
        } else {
            others = rest.sorted(by: >)
        }
        return Listing(
            recommended: recommended.filter { DiaryAIModelSearch.score($0, query: query) != nil },
            others: Array(others.prefix(displayLimit)),
            defaultModel: recommended.first,
            matching: others.count
        )
    }
}
