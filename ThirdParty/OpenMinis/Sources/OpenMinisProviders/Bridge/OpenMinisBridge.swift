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

    /// No disk cache, cookies or stored credentials, and every request goes
    /// through `OpenMinisGate`, which also hands it to the test protocols.
    static func prepare(_ configuration: URLSessionConfiguration) {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.protocolClasses = [OpenMinisGate.self] + (configuration.protocolClasses ?? [])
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
    /// Headers and body fields this connection's requests also carry.
    public var patch: OpenMinisRequestPatch
    /// Chat completions name the limit `max_tokens`, as most compatible
    /// servers expect, rather than `max_completion_tokens`.
    public var usesMaxTokens: Bool
    /// The Assistant's thinking level for this request (an
    /// `AssistantThinkingLevel` raw value); nil is off.
    public var thinkingLevel: String? = nil

    public init(
        api: API, apiKey: String, baseURL: String? = nil, appendsV1: Bool = true, model: String,
        patch: OpenMinisRequestPatch = OpenMinisRequestPatch(), usesMaxTokens: Bool = false
    ) {
        self.usesMaxTokens = usesMaxTokens
        self.api = api
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.appendsV1 = appendsV1
        self.model = model
        self.patch = patch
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
    /// The client's stop reason, when it reports one.
    public var stopReason: String?
    /// The provider's answer as it came, for what the client does not keep
    /// (truncation, refusals).
    public var raw: Data

    public init(text: String, connectionIndex: Int, stopReason: String? = nil, raw: Data = Data()) {
        self.text = text
        self.connectionIndex = connectionIndex
        self.stopReason = stopReason
        self.raw = raw
    }
}

/// Why one connection of a group did not answer.
public struct OpenMinisAttempt: Equatable, Sendable {
    public var connectionIndex: Int
    public var failure: OpenMinisFailure
    /// What the provider answered, when it answered at all.
    public var status: Int?
    public var body: Data?
}

/// Every connection of the group failed, or one failed in a way the next
/// cannot fix. The first attempt is the group's first choice.
public struct OpenMinisGroupFailure: Error, Equatable, Sendable {
    public var attempts: [OpenMinisAttempt]
}

public enum OpenMinisBridge {
    /// Asks the first connection; when it cannot serve the request, the next.
    /// Which failures move on is upstream's own rule in `LLMError`, plus the
    /// transient and network failures it retries before moving on.
    public static func complete(
        group: [OpenMinisConnection], system: String, user: String, maxTokens: Int
    ) async throws -> OpenMinisReply {
        do {
            return try await send(group: group, system: system, user: user, maxTokens: maxTokens)
        } catch let failure as OpenMinisGroupFailure {
            throw failure.attempts.last?.failure ?? .noConnection
        }
    }

    /// As `complete`, with each request's patch and timeout applied, and every
    /// failed attempt reported with what its provider answered.
    public static func send(
        group: [OpenMinisConnection], system: String, user: String, maxTokens: Int,
        timeout: TimeInterval? = nil
    ) async throws -> OpenMinisReply {
        guard !group.isEmpty else {
            throw OpenMinisGroupFailure(attempts: [OpenMinisAttempt(connectionIndex: 0, failure: .noConnection)])
        }
        return try await OpenMinisCallQueue.shared.run {
            var attempts: [OpenMinisAttempt] = []
            for (index, connection) in group.enumerated() {
                let call = OpenMinisCall(connection: connection, timeout: timeout)
                OpenMinisCall.current = call
                defer { OpenMinisCall.current = nil }
                func attempt(_ failure: OpenMinisFailure) -> OpenMinisAttempt {
                    let answered = (call.status ?? 0) >= 300
                    return OpenMinisAttempt(
                        connectionIndex: index, failure: failure,
                        status: answered ? call.status : nil, body: answered ? call.body : nil
                    )
                }
                do {
                    let response = try await provider(for: connection).sendMessage(
                        messages: [LLMMessage(role: .user, content: user)],
                        systemPrompt: system, maxTokens: maxTokens, temperature: nil
                    )
                    return OpenMinisReply(
                        text: response.text, connectionIndex: index,
                        stopReason: response.stopReason, raw: call.body ?? Data()
                    )
                } catch let error as LLMError {
                    if case .cancelled = error { throw CancellationError() }
                    if let reply = undecoded(call, index: index) { return reply }
                    attempts.append(attempt(OpenMinisFailure(error)))
                    guard error.isFallbackable || error.isRetryable else { break }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as URLError where error.code == .cancelled {
                    throw CancellationError()
                } catch {
                    if let reply = undecoded(call, index: index) { return reply }
                    // A refusal the client did not map (the SDK's own errors).
                    let failure: OpenMinisFailure = (call.status ?? 0) >= 300
                        ? .provider(error.localizedDescription) : .network(error.localizedDescription)
                    attempts.append(attempt(failure))
                }
            }
            throw OpenMinisGroupFailure(attempts: attempts)
        }
    }
    /// The provider answered, but the client could not read the answer (an
    /// SDK decoder that does not know a newer field or block). That is not a
    /// reason to ask another provider: the answer goes back as it came, with
    /// no text, for the caller to read.
    private static func undecoded(_ call: OpenMinisCall, index: Int) -> OpenMinisReply? {
        guard let status = call.status, (200..<300).contains(status), let body = call.body, !body.isEmpty
        else { return nil }
        return OpenMinisReply(text: "", connectionIndex: index, stopReason: nil, raw: body)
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
            provider.useOpenRouterCompat = connection.usesMaxTokens
            return provider
        case .gemini:
            return GeminiProvider(apiKey: connection.apiKey, model: model, customBasePath: connection.baseURL)
        }
    }
}
