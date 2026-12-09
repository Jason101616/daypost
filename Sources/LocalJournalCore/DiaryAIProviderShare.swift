// A provider's setup as a file to share, without its key. Laid out after
// OpenMinis's provider export (`ProviderConfigStore.exportInstanceJSON` /
// `importInstanceJSON` and the `.json` open prompt,
// https://github.com/OpenMinis/OpenMinis, GPL-3.0): the same top-level keys
// (providerType, label, credentialType, models with modelId / displayName /
// isHidden, customBaseURL), so a Daypost file opens in OpenMinis and an
// OpenMinis file opens here. Unlike upstream, keys, tokens and sign-ins are
// never written, and are ignored when a file carries them: the person who
// imports adds their own key.
import Foundation

public struct DiaryAIProviderShare: Equatable, Sendable {
    public var provider: DiaryAIProvider
    public var label: String
    /// The address, for an OpenAI-compatible server or a custom base.
    public var baseURL: String?
    public var apiFormat: DiaryAIAPIFormat?
    /// The model drafts use.
    public var model: String
    /// The models the provider listed.
    public var models: [String]
    /// True when the file came with a key, token or sign-in that was left out.
    public var droppedCredential = false

    public init(provider: DiaryAIProvider, label: String, baseURL: String?, apiFormat: DiaryAIAPIFormat?,
                model: String, models: [String]) {
        self.provider = provider
        self.label = label
        self.baseURL = baseURL
        self.apiFormat = apiFormat
        self.model = model
        self.models = models
    }

    /// Upstream's credential fields; never written, dropped on import.
    public static let credentialKeys = ["apiKey", "manualOAuthToken", "oauthToken", "oauthEmail", "oauthGcpProject"]

    public enum ImportError: Error, Equatable {
        case notAProviderFile
        /// Upstream providers that sign in to a vendor account (Antigravity,
        /// GitHub Copilot) or that this build does not know.
        case unsupported(String)
    }

    // MARK: - Export

    public func json() -> Data {
        var ours: [String: Any] = ["model": model, "provider": provider.rawValue]
        if let apiFormat { ours["apiFormat"] = apiFormat.rawValue }
        var dict: [String: Any] = [
            "providerType": Self.upstreamType(provider, apiFormat: apiFormat),
            "label": label,
            "credentialType": "apiKey",
            "models": ([model] + models.filter { $0 != model }).filter { !$0.isEmpty }.map { id -> [String: Any] in
                ["modelId": id, "displayName": id, "isHidden": false]
            },
            "daypost": ours,
        ]
        if let baseURL, !baseURL.isEmpty { dict["customBaseURL"] = baseURL }
        return (try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    public var fileName: String {
        let safe = label.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        return "\(safe.isEmpty ? provider.rawValue : safe).provider.json"
    }

    static func upstreamType(_ provider: DiaryAIProvider, apiFormat: DiaryAIAPIFormat?) -> String {
        switch provider {
        case .anthropic: "anthropic"
        case .openAI, .custom: apiFormat == .responses ? "openAIResponses" : "openAI"
        case .gemini: "gemini"
        case .openRouter: "openRouter"
        case .xAI: "xAI"
        case .kimi: "kimiCode"
        }
    }

    // MARK: - Import

    /// Whether `data` looks like a provider file: upstream's own test
    /// (providerType, credentialType and a models array).
    public static func isProviderFile(_ data: Data) -> Bool {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return dict["providerType"] is String && dict["credentialType"] is String && dict["models"] is [Any]
    }

    public static func parse(_ data: Data) throws -> DiaryAIProviderShare {
        guard isProviderFile(data),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = dict["providerType"] as? String else { throw ImportError.notAProviderFile }
        let ours = dict["daypost"] as? [String: Any]
        let baseURL = (dict["customBaseURL"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var format = (ours?["apiFormat"] as? String).flatMap(DiaryAIAPIFormat.init(rawValue:))
        let provider: DiaryAIProvider
        if let raw = ours?["provider"] as? String, let known = DiaryAIProvider(rawValue: raw) {
            provider = known
        } else {
            switch type {
            case "anthropic": provider = .anthropic
            case "gemini": provider = .gemini
            case "openRouter": provider = .openRouter
            case "xAI": provider = .xAI
            case "kimiCode": provider = .kimi
            case "openAI", "openAIResponses":
                if type == "openAIResponses" { format = .responses }
                let host = baseURL.flatMap { URL(string: $0)?.host() }
                provider = baseURL == nil || host == "api.openai.com" ? .openAI : .custom
                if provider == .custom, format == nil { format = .chatCompletions }
            default:
                throw ImportError.unsupported(type)
            }
        }
        let entries = (dict["models"] as? [[String: Any]]) ?? []
        let models = entries.filter { ($0["isHidden"] as? Bool) != true }.compactMap { $0["modelId"] as? String }
        let model = (ours?["model"] as? String) ?? models.first ?? provider.defaultModel
        let label = (dict["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? provider.displayName
        var share = DiaryAIProviderShare(provider: provider, label: label, baseURL: baseURL, apiFormat: format,
                                         model: model, models: models)
        share.droppedCredential = credentialKeys.contains { key in
            (dict[key] as? String).map { !$0.isEmpty } ?? false
        }
        return share
    }
}
