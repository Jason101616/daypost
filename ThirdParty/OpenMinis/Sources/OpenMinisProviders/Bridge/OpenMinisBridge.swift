// Written for Daypost. The public door into the ported provider layer: one
// prompt in, one reply out, trying a group of connections in order.
import Foundation

/// Settings every session of the ported clients takes on.
public enum OpenMinisTransport {
    /// For tests: protocols that answer instead of the network. Set before the
    /// first request, because upstream builds some sessions only once.
    nonisolated(unsafe) public static var protocolClasses: [AnyClass] = []

    /// In place of `URLSession.shared`.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        prepare(configuration)
        return URLSession(configuration: configuration)
    }()

    /// No disk cache, cookies or stored credentials.
    static func prepare(_ configuration: URLSessionConfiguration) {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        if !protocolClasses.isEmpty { configuration.protocolClasses = protocolClasses }
    }
}

public struct OpenMinisConnection: Equatable, Sendable {
    public enum API: Equatable, Sendable {
        case anthropic, openAIChat, openAIResponses, gemini
    }

    public var api: API
    public var apiKey: String
    /// Nil for the provider's own address.
    public var baseURL: String?
    public var appendsV1: Bool
    public var model: String

    public init(api: API, apiKey: String, baseURL: String? = nil, appendsV1: Bool = true, model: String) {
        self.api = api
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.appendsV1 = appendsV1
        self.model = model
    }
}

public enum OpenMinisFailure: Error, Equatable, Sendable {
    case noConnection
    case invalidKey(String)
    case rateLimited
    case unavailable(String)
    case network(String)
    case provider(String)

    init(_ error: LLMError) {
        switch error {
        case .invalidAPIKey(let detail): self = .invalidKey(detail)
        case .rateLimited: self = .rateLimited
        case .transientError(let message, _): self = .unavailable(message)
        case .networkError(let underlying): self = .network(underlying.localizedDescription)
        default: self = .provider(error.errorDescription ?? "")
        }
    }
}

public struct OpenMinisReply: Equatable, Sendable {
    public var text: String
    /// Which connection of the group answered.
    public var connectionIndex: Int
}

public enum OpenMinisBridge {
    /// Asks the first connection; when it cannot serve the request, the next.
    /// Which failures move on is upstream's own rule in `LLMError`, plus the
    /// transient and network failures it retries before moving on.
    public static func complete(
        group: [OpenMinisConnection], system: String, user: String, maxTokens: Int
    ) async throws -> OpenMinisReply {
        var last = OpenMinisFailure.noConnection
        for (index, connection) in group.enumerated() {
            do {
                let response = try await provider(for: connection).sendMessage(
                    messages: [LLMMessage(role: .user, content: user)],
                    systemPrompt: system, maxTokens: maxTokens, temperature: nil
                )
                return OpenMinisReply(text: response.text, connectionIndex: index)
            } catch let error as LLMError {
                last = OpenMinisFailure(error)
                guard error.isFallbackable || error.isRetryable else { break }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                last = .network(error.localizedDescription)
            }
        }
        throw last
    }

    static func provider(for connection: OpenMinisConnection) -> any LLMProvider {
        let model = LLMModel(id: connection.model, displayName: connection.model, provider: "")
        switch connection.api {
        case .anthropic:
            return AnthropicProvider(
                apiKey: connection.apiKey, model: model,
                basePath: connection.baseURL, appendV1Suffix: connection.appendsV1
            )
        case .openAIChat, .openAIResponses:
            let provider = OpenAIProvider(
                apiKey: connection.apiKey, model: model,
                customBaseURL: connection.baseURL, appendV1Suffix: connection.appendsV1
            )
            provider.forceResponsesAPI = connection.api == .openAIResponses
            return provider
        case .gemini:
            return GeminiProvider(apiKey: connection.apiKey, model: model, customBasePath: connection.baseURL)
        }
    }
}
