import Foundation
import OpenMinisProviders

/// One provider, model and key a request may go to. Drafts and Trips send
/// to the first; the rest are asked, in order, only when the one before
/// refuses the key, is rate limited, is down or cannot be reached.
public struct DiaryAIRoute: Equatable, Sendable {
    public var provider: DiaryAIProvider
    public var baseURL: URL?
    public var apiFormat: DiaryAIAPIFormat?
    public var model: String
    public var apiKey: String

    public init(
        provider: DiaryAIProvider, baseURL: URL? = nil, apiFormat: DiaryAIAPIFormat? = nil,
        model: String, apiKey: String
    ) {
        self.provider = provider
        self.baseURL = baseURL
        self.apiFormat = apiFormat
        self.model = model
        self.apiKey = apiKey
    }
}

/// How a request leaves through the OpenMinis bridge: which ported client,
/// which address, and the same request settings the app's own clients sent.
enum DiaryAIBridgeRequest {
    static let anthropicVersion = "2026-10-21"
    static let fallbackBeta = "server-side-fallback-2026-07-01"
    /// Compatible servers were asked for no more than this.
    static let compatibleTokenCap = 4_000

    struct Schema {
        var schema: [String: Any]
        var name: String
    }

    /// The bridge connection for a route.
    static func connection(
        _ route: DiaryAIRoute, key: String, schema: Schema?
    ) throws -> OpenMinisConnection {
        switch route.provider {
        case .anthropic:
            let base = route.baseURL ?? DiaryAIProvider.anthropic.officialBaseURL!
            let isOfficial = DiaryAIKeyStore.scope(provider: .anthropic, baseURL: base) == nil
            var headers = ["anthropic-version": anthropicVersion]
            var body: [String: Any] = [:]
            // A short diary or a list of places needs little thinking. A model
            // the user typed in may not accept these fields.
            if DiaryAIProvider.anthropic.suggestedModels.contains(route.model) {
                var output: [String: Any] = ["effort": "low"]
                if let schema, isOfficial { output["format"] = ["type": "json_schema", "schema": schema.schema] }
                body["output_config"] = output
            }
            // If a safety classifier declines, the provider retries on its own
            // recommended model within the same request. A relay may not know it.
            if isOfficial, route.model == "claude-sonnet-5-5" || route.model == "claude-opus-5-5" {
                body["fallbacks"] = "default"
                headers["anthropic-beta"] = fallbackBeta
            }
            return OpenMinisConnection(
                api: .anthropic, apiKey: key, baseURL: isOfficial ? nil : base.absoluteString,
                appendsV1: true, model: route.model,
                patch: OpenMinisRequestPatch(headers: headers, bodyFields: body)
            )
        case .openAI where route.baseURL == nil || route.apiFormat == .responses,
             .custom where route.apiFormat == .responses:
            guard let base = route.baseURL ?? (route.provider == .openAI ? DiaryAIProvider.openAI.officialBaseURL : nil)
            else { throw DiaryDraftError.invalidAddress }
            var body: [String: Any] = ["store": false]
            if DiaryAIProvider.openAI.suggestedModels.contains(route.model) {
                body["reasoning"] = ["effort": "low"]
                if let schema {
                    body["text"] = [
                        "format": ["type": "json_schema", "name": schema.name, "strict": true, "schema": schema.schema],
                    ]
                }
            }
            return OpenMinisConnection(
                api: .openAIResponses, apiKey: key, baseURL: base.absoluteString, appendsV1: false,
                model: route.model, patch: OpenMinisRequestPatch(bodyFields: body)
            )
        case .gemini:
            return OpenMinisConnection(api: .gemini, apiKey: key, model: route.model)
        case .openAI, .custom, .openRouter, .xAI, .kimi:
            guard let base = route.provider.officialBaseURL.flatMap({ route.provider == .openAI ? nil : $0 })
                ?? route.baseURL
            else { throw DiaryDraftError.invalidAddress }
            return OpenMinisConnection(
                api: .openAIChat, apiKey: key, baseURL: base.absoluteString, appendsV1: false,
                model: route.model, usesMaxTokens: true
            )
        }
    }

    static func maxTokens(_ maxTokens: Int, for connection: OpenMinisConnection) -> Int {
        connection.api == .openAIChat ? min(maxTokens, compatibleTokenCap) : maxTokens
    }

    /// The app's own reader for a provider's answer: truncation, refusals and
    /// an Anthropic fallback are read from the reply as it came.
    static func reader(for connection: OpenMinisConnection) -> any DiaryLLMClient {
        switch connection.api {
        case .anthropic: AnthropicDiaryClient()
        case .openAIResponses: OpenAIDiaryClient()
        case .gemini: GeminiDiaryClient()
        case .openAIChat: CompatibleDiaryClient(base: DiaryAIProvider.openAI.officialBaseURL!)
        }
    }

    /// What the first choice's failure means, in the app's own terms.
    static func failure(_ attempt: OpenMinisAttempt, route: DiaryAIRoute, key: String) -> DiaryAIFailure {
        if let status = attempt.status, let body = attempt.body {
            return DiaryAIFailure(
                DiaryDraftService.error(status: status, body: body, apiKey: key, provider: route.provider),
                detail: DiaryDraftService.detail(status: status, body: body, apiKey: key)
            )
        }
        func redacted(_ text: String) -> String {
            key.isEmpty ? text : text.replacingOccurrences(of: key, with: "[key]")
        }
        switch attempt.failure {
        case .noConnection: return DiaryAIFailure(.missingKey)
        case .invalidKey(let detail): return DiaryAIFailure(.invalidKey, detail: detail.isEmpty ? nil : redacted(detail))
        case .rateLimited: return DiaryAIFailure(.rateLimited)
        case .unavailable(let detail): return DiaryAIFailure(.providerUnavailable, detail: redacted(detail))
        case .network(let detail): return DiaryAIFailure(.network(redacted(detail)), detail: redacted(detail))
        case .provider(let detail): return DiaryAIFailure(.rejected(String(redacted(detail).prefix(200))))
        }
    }
}

extension DiaryDraftService {
    /// Sends one prompt to the first route, falling back along the rest.
    func send(
        prompt: DiaryDraftPrompt, routes: [DiaryAIRoute], schema: DiaryAIBridgeRequest.Schema?,
        maxTokens: Int, timeout: TimeInterval
    ) async throws -> DiaryDraft {
        guard let first = routes.first else { throw DiaryAIFailure(.missingKey) }
        // The first choice's problems are the user's to fix; a fallback that
        // cannot be used is skipped.
        var used: [(route: DiaryAIRoute, key: String, connection: OpenMinisConnection)] = []
        for route in routes {
            do {
                let key = try Self.cleaned(route.apiKey, provider: route.provider, baseURL: route.baseURL)
                let connection = try DiaryAIBridgeRequest.connection(route, key: key, schema: schema)
                used.append((route, key, connection))
            } catch let error as DiaryDraftError where route == first {
                throw DiaryAIFailure(error)
            } catch {
                continue
            }
        }
        let reply: OpenMinisReply
        do {
            reply = try await OpenMinisBridge.send(
                group: used.map(\.connection), system: prompt.system, user: prompt.user,
                maxTokens: DiaryAIBridgeRequest.maxTokens(maxTokens, for: used[0].connection),
                timeout: timeout
            )
        } catch let failure as OpenMinisGroupFailure {
            guard let attempt = failure.attempts.first, used.indices.contains(attempt.connectionIndex) else {
                throw DiaryAIFailure(.providerUnavailable)
            }
            let chosen = used[attempt.connectionIndex]
            throw DiaryAIBridgeRequest.failure(attempt, route: chosen.route, key: chosen.key)
        }
        let connection = used[reply.connectionIndex].connection
        var draft: DiaryDraft
        do {
            draft = reply.raw.isEmpty
                ? DiaryDraft(text: reply.text)
                : try DiaryAIBridgeRequest.reader(for: connection).parse(reply.raw)
        } catch let error as DiaryDraftError {
            throw DiaryAIFailure(error)
        }
        if draft.text.isEmpty, !reply.text.isEmpty { draft.text = reply.text }
        guard !draft.text.isEmpty else { throw DiaryAIFailure(.emptyResponse) }
        return draft
    }
}

extension DiaryDraftService {
    /// For tests: URL protocols that answer the bridge's requests in place of
    /// the network. Every request the ported clients make passes through them.
    public static var bridgeProtocolClasses: [AnyClass] {
        get { OpenMinisTransport.protocolClasses }
        set { OpenMinisTransport.protocolClasses = newValue }
    }
}
