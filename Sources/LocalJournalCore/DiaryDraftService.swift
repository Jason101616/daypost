import Foundation

public struct DiaryDraft: Equatable, Sendable {
    public var text: String
    /// The model hit its length limit, so the text may stop mid-sentence.
    public var isTruncated: Bool

    public init(text: String, isTruncated: Bool = false) {
        self.text = text
        self.isTruncated = isTruncated
    }
}

/// Talks to the user's own provider account with the user's own key. Nothing
/// here logs, caches or stores a request, a response or a key.
public struct DiaryDraftService: Sendable {
    private static let maxOutputTokens = 8_000
    private static let timeout: TimeInterval = 90
    private static let checkTimeout: TimeInterval = 15

    private let session: URLSession

    public init(session: URLSession = DiaryDraftService.privateSession) {
        self.session = session
    }

    /// No disk cache, cookies or credential storage.
    public static let privateSession = URLSession(configuration: .ephemeral)

    public func draft(
        context: DiaryDraftContext,
        provider: DiaryAIProvider,
        baseURL: URL? = nil,
        apiFormat: DiaryAIAPIFormat? = nil,
        model: String,
        apiKey: String,
        language: String,
        tone: DiaryDraftTone
    ) async throws -> DiaryDraft {
        do {
            return try await draftReportingDetail(
                context: context, provider: provider, baseURL: baseURL, apiFormat: apiFormat,
                model: model, apiKey: apiKey, language: language, tone: tone
            )
        } catch let failure as DiaryAIFailure {
            throw failure.error
        }
    }

    /// A reply constrained to a JSON schema, for the listed models; a model the
    /// user typed in is only asked for JSON in the prompt.
    func structuredReply(
        prompt: DiaryDraftPrompt,
        schema: [String: Any],
        schemaName: String,
        provider: DiaryAIProvider,
        baseURL: URL? = nil,
        apiFormat: DiaryAIAPIFormat? = nil,
        model: String,
        apiKey: String,
        maxTokens: Int
    ) async throws -> DiaryDraft {
        do {
            let client = try Self.client(provider, baseURL: baseURL, apiFormat: apiFormat)
            let key = try Self.cleaned(apiKey, provider: provider, baseURL: baseURL)
            let request = try client.structuredRequest(
                prompt: prompt, schema: schema, schemaName: schemaName,
                model: model, apiKey: key, maxTokens: maxTokens
            )
            let data = try await send(request, apiKey: key, provider: provider, timeout: Self.timeout)
            let reply = try client.parse(data)
            guard !reply.text.isEmpty else { throw DiaryDraftError.emptyResponse }
            return reply
        } catch let failure as DiaryAIFailure {
            throw failure.error
        }
    }

    /// As `draft`, but a failure keeps what the provider answered.
    public func draftReportingDetail(
        context: DiaryDraftContext,
        provider: DiaryAIProvider,
        baseURL: URL? = nil,
        apiFormat: DiaryAIAPIFormat? = nil,
        model: String,
        apiKey: String,
        language: String,
        tone: DiaryDraftTone
    ) async throws -> DiaryDraft {
        guard !context.isEmpty else { throw DiaryAIFailure(.noData) }
        let prompt = DiaryDraftPrompt.build(context: context, language: language, tone: tone)
        return try await complete(
            prompt: prompt, provider: provider, baseURL: baseURL, apiFormat: apiFormat,
            model: model, apiKey: apiKey, maxTokens: Self.maxOutputTokens
        )
    }

    /// One prompt, one reply, from whichever provider is connected.
    func complete(
        prompt: DiaryDraftPrompt,
        provider: DiaryAIProvider,
        baseURL: URL?,
        apiFormat: DiaryAIAPIFormat?,
        model: String,
        apiKey: String,
        maxTokens: Int,
        timeout: TimeInterval = DiaryDraftService.timeout
    ) async throws -> DiaryDraft {
        do {
            let client = try Self.client(provider, baseURL: baseURL, apiFormat: apiFormat)
            let key = try Self.cleaned(apiKey, provider: provider, baseURL: baseURL)
            let request = try client.draftRequest(prompt: prompt, model: model, apiKey: key, maxTokens: maxTokens)
            let data = try await send(request, apiKey: key, provider: provider, timeout: timeout)
            let draft = try client.parse(data)
            guard !draft.text.isEmpty else { throw DiaryDraftError.emptyResponse }
            return draft
        } catch let error as DiaryDraftError {
            throw DiaryAIFailure(error)
        }
    }

    /// Sends one tiny request to a model, so a person can see it answer.
    /// Nothing from the journal is in it; it costs a few tokens.
    public func quickTest(
        provider: DiaryAIProvider,
        baseURL: URL? = nil,
        apiFormat: DiaryAIAPIFormat? = nil,
        model: String,
        apiKey: String
    ) async throws -> DiaryAIQuickTest {
        let start = ContinuousClock.now
        func seconds() -> Double {
            let elapsed = (ContinuousClock.now - start).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }
        do {
            let reply = try await complete(
                prompt: DiaryDraftPrompt(
                    system: "This is a connection test. Answer in one short sentence.",
                    user: "Say hello to someone starting a diary."
                ),
                provider: provider, baseURL: baseURL, apiFormat: apiFormat,
                model: model, apiKey: apiKey, maxTokens: 2_000, timeout: 30
            )
            return DiaryAIQuickTest(result: .success(reply.text), seconds: seconds())
        } catch let failure as DiaryAIFailure {
            return DiaryAIQuickTest(result: .failure(failure), seconds: seconds())
        }
    }

    /// Asks the provider which models this key can use. That one request
    /// both proves the key and fills the model list; it costs no tokens and
    /// sends nothing from the journal. An empty list means the key worked
    /// but the server did not list models.
    public func checkKey(provider: DiaryAIProvider, baseURL: URL? = nil, apiKey: String) async throws -> [String] {
        do {
            return try await checkKeyReportingDetail(provider: provider, baseURL: baseURL, apiKey: apiKey)
        } catch let failure as DiaryAIFailure {
            throw failure.error
        }
    }

    /// As `checkKey`, but a failure keeps what the provider answered.
    public func checkKeyReportingDetail(
        provider: DiaryAIProvider, baseURL: URL? = nil, apiKey: String
    ) async throws -> [String] {
        do {
            let key = try Self.cleaned(apiKey, provider: provider, baseURL: baseURL)
            let client = try Self.client(provider, baseURL: baseURL, apiFormat: nil)
            // Some model lists are public, so they prove nothing about a key.
            if let proof = client.keyProofRequest(apiKey: key) {
                _ = try await send(proof, apiKey: key, provider: provider, timeout: Self.checkTimeout)
            }
            let data: Data
            do {
                data = try await send(
                    client.modelsRequest(apiKey: key), apiKey: key, provider: provider, timeout: Self.checkTimeout
                )
            } catch let failure as DiaryAIFailure
                where failure.error == .modelUnavailable && (provider == .custom || baseURL != nil) {
                // Many compatible servers have no model list.
                return []
            }
            return client.parseModels(data)
        } catch let error as DiaryDraftError {
            throw DiaryAIFailure(error)
        }
    }

    /// Looks the key and model up. Kept for callers that only need a yes or no.
    public func testKey(provider: DiaryAIProvider, model: String, apiKey: String) async throws {
        let models = try await checkKey(provider: provider, apiKey: apiKey)
        if !models.isEmpty, !models.contains(model) { throw DiaryDraftError.modelUnavailable }
    }

    private static func client(
        _ provider: DiaryAIProvider, baseURL: URL?, apiFormat: DiaryAIAPIFormat?
    ) throws -> any DiaryLLMClient {
        switch provider {
        case .anthropic:
            return baseURL.map { AnthropicDiaryClient(base: $0) } ?? AnthropicDiaryClient()
        case .openAI:
            guard let baseURL else { return OpenAIDiaryClient() }
            return apiFormat == .responses ? OpenAIDiaryClient(base: baseURL) : CompatibleDiaryClient(base: baseURL)
        case .gemini:
            return GeminiDiaryClient()
        case .openRouter:
            return CompatibleDiaryClient(base: provider.officialBaseURL!, provesKeySeparately: true)
        case .xAI, .kimi:
            return CompatibleDiaryClient(base: provider.officialBaseURL!)
        case .custom:
            guard let baseURL else { throw DiaryDraftError.invalidAddress }
            return apiFormat == .responses ? OpenAIDiaryClient(base: baseURL) : CompatibleDiaryClient(base: baseURL)
        }
    }

    private static func cleaned(_ apiKey: String, provider: DiaryAIProvider, baseURL: URL?) throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // A server of your own (Ollama) may need no key at all.
        guard !key.isEmpty else {
            if provider == .custom || DiaryAIKeyStore.scope(provider: provider, baseURL: baseURL) != nil { return "" }
            throw DiaryDraftError.missingKey
        }
        // Anything else cannot be a key and must not be put in a header.
        guard key.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value < 127 }) else {
            throw DiaryDraftError.invalidKeyFormat
        }
        return key
    }

    private func send(
        _ request: URLRequest, apiKey: String, provider: DiaryAIProvider, timeout: TimeInterval
    ) async throws -> Data {
        var request = request
        request.timeoutInterval = timeout
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: NoRedirects())
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw DiaryAIFailure(.network(error.localizedDescription), detail: error.localizedDescription)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw DiaryAIFailure(.providerUnavailable)
        }
        guard !(200..<300).contains(status) else { return data }
        throw DiaryAIFailure(
            Self.error(status: status, body: data, apiKey: apiKey, provider: provider),
            detail: Self.detail(status: status, body: data, apiKey: apiKey)
        )
    }

    /// "HTTP 401: invalid x-api-key", with the key itself taken out.
    static func detail(status: Int, body: Data, apiKey: String) -> String {
        let message = (try? JSONDecoder().decode(ErrorBody.self, from: body))?.error.message
        var text = message ?? String(decoding: body.prefix(400), as: UTF8.self)
        if !apiKey.isEmpty { text = text.replacingOccurrences(of: apiKey, with: "[key]") }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(text.prefix(200))"
    }

    static func error(
        status: Int, body: Data, apiKey: String, provider: DiaryAIProvider = .anthropic
    ) -> DiaryDraftError {
        // The providers answer `{"error": {"message", "type", "code"}}`.
        let detail = (try? JSONDecoder().decode(ErrorBody.self, from: body))?.error
        let message = detail?.message?.lowercased() ?? ""
        // Google answers a bad key with 400, and quota with 429.
        if provider == .gemini, status == 400, message.contains("api key") { return .invalidKey }
        switch status {
        case 401, 403: return .invalidKey
        case 402: return .quotaExhausted
        case 404: return .modelUnavailable
        case 429:
            let spent = detail?.code == "insufficient_quota"
                || (provider == .gemini && detail?.status == "RESOURCE_EXHAUSTED" && message.contains("quota"))
            return spent ? .quotaExhausted : .rateLimited
        case 500...: return .providerUnavailable
        default:
            var message = detail?.message ?? "HTTP \(status)."
            if !apiKey.isEmpty { message = message.replacingOccurrences(of: apiKey, with: "[key]") }
            return .rejected(String(message.prefix(200)))
        }
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable {
            var message: String?
            var code: String?
            var status: String?

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                message = try? container.decode(String.self, forKey: .message)
                code = try? container.decode(String.self, forKey: .code)
                status = try? container.decode(String.self, forKey: .status)
            }

            enum CodingKeys: CodingKey { case message, code, status }
        }

        var error: Detail
    }
}

/// A redirect would carry the key header to another address.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// A failure and, when the provider said something, what it said.
public struct DiaryAIFailure: Error, Equatable, Sendable {
    public var error: DiaryDraftError
    public var detail: String?

    public init(_ error: DiaryDraftError, detail: String? = nil) {
        self.error = error
        self.detail = detail
    }
}

public struct DiaryAIQuickTest: Equatable, Sendable {
    /// The model's reply, or why there is none.
    public var result: Result<String, DiaryAIFailure>
    public var seconds: Double

    public init(result: Result<String, DiaryAIFailure>, seconds: Double) {
        self.result = result
        self.seconds = seconds
    }
}

/// A provider that is briefly down is tried again, with the wait shown.
public enum DiaryAIRetry {
    public static let delays = [2, 4, 8]

    /// Seconds to wait before retry number `attempt` (from 0), or nil to stop.
    public static func delay(after error: DiaryDraftError, attempt: Int) -> Int? {
        guard error == .providerUnavailable, delays.indices.contains(attempt) else { return nil }
        return delays[attempt]
    }
}

protocol DiaryLLMClient: Sendable {
    func draftRequest(prompt: DiaryDraftPrompt, model: String, apiKey: String, maxTokens: Int) throws -> URLRequest
    /// A reply held to a JSON schema. Where a provider or address has no such
    /// setting, the prompt alone asks for JSON.
    func structuredRequest(
        prompt: DiaryDraftPrompt, schema: [String: Any], schemaName: String,
        model: String, apiKey: String, maxTokens: Int
    ) throws -> URLRequest
    func modelsRequest(apiKey: String) -> URLRequest
    /// Set when listing models would succeed with a wrong key.
    func keyProofRequest(apiKey: String) -> URLRequest?
    func parseModels(_ data: Data) -> [String]
    func parse(_ data: Data) throws -> DiaryDraft
}

extension DiaryLLMClient {
    func keyProofRequest(apiKey: String) -> URLRequest? { nil }

    func structuredRequest(
        prompt: DiaryDraftPrompt, schema: [String: Any], schemaName: String,
        model: String, apiKey: String, maxTokens: Int
    ) throws -> URLRequest {
        try draftRequest(prompt: prompt, model: model, apiKey: apiKey, maxTokens: maxTokens)
    }
}

private func jsonRequest(_ url: URL, body: [String: Any]) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    return request
}

/// `{"data": [{"id": "..."}]}`, the shape Anthropic, OpenAI and compatible
/// servers share. Anything else is an empty list, not an error: the key worked.
private func modelIDs(in data: Data) -> [String] {
    struct Listing: Decodable {
        struct Item: Decodable { var id: String }
        var data: [Item]
    }
    return (try? JSONDecoder().decode(Listing.self, from: data))?.data.map(\.id) ?? []
}

private func joined(_ parts: [String]) -> String {
    parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Anthropic Messages API.
struct AnthropicDiaryClient: DiaryLLMClient {
    var base = DiaryAIProvider.anthropic.officialBaseURL!
    private var isOfficial: Bool { DiaryAIKeyStore.scope(provider: .anthropic, baseURL: base) == nil }
    private static let version = "2026-10-21"

    private func authorize(_ request: inout URLRequest, apiKey: String) {
        if !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
        request.setValue(Self.version, forHTTPHeaderField: "anthropic-version")
    }

    func draftRequest(prompt: DiaryDraftPrompt, model: String, apiKey: String, maxTokens: Int) throws -> URLRequest {
        try messageRequest(prompt: prompt, schema: nil, model: model, apiKey: apiKey, maxTokens: maxTokens)
    }

    func structuredRequest(
        prompt: DiaryDraftPrompt, schema: [String: Any], schemaName: String,
        model: String, apiKey: String, maxTokens: Int
    ) throws -> URLRequest {
        try messageRequest(prompt: prompt, schema: schema, model: model, apiKey: apiKey, maxTokens: maxTokens)
    }

    private func messageRequest(
        prompt: DiaryDraftPrompt, schema: [String: Any]?, model: String, apiKey: String, maxTokens: Int
    ) throws -> URLRequest {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": prompt.system,
            "messages": [["role": "user", "content": prompt.user]],
        ]
        // A short diary or a list of places needs little thinking. A model the
        // user typed in may not accept these fields, so only the listed ones
        // get them.
        if DiaryAIProvider.anthropic.suggestedModels.contains(model) {
            var output: [String: Any] = ["effort": "low"]
            if let schema, isOfficial { output["format"] = ["type": "json_schema", "schema": schema] }
            body["output_config"] = output
        }
        // If a safety classifier declines, the provider retries on its own
        // recommended model within the same request.
        // A relay may not know the field.
        let usesFallback = isOfficial && (model == "claude-sonnet-5-5" || model == "claude-opus-5-5")
        if usesFallback { body["fallbacks"] = "default" }
        var request = try jsonRequest(base.appendingPathComponent("messages"), body: body)
        authorize(&request, apiKey: apiKey)
        if usesFallback {
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        return request
    }

    func modelsRequest(apiKey: String) -> URLRequest {
        var components = URLComponents(url: base.appendingPathComponent("models"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: "1000")]
        var request = URLRequest(url: components.url!)
        authorize(&request, apiKey: apiKey)
        return request
    }

    func parseModels(_ data: Data) -> [String] { modelIDs(in: data) }

    func parse(_ data: Data) throws -> DiaryDraft {
        struct Response: Decodable {
            struct Block: Decodable {
                var type: String
                var text: String?
            }
            var content: [Block]
            var stop_reason: String?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DiaryDraftError.emptyResponse
        }
        if response.stop_reason == "refusal" { throw DiaryDraftError.refused }
        // After a fallback only the blocks that follow it are the answer.
        let start = response.content.lastIndex { $0.type == "fallback" }.map { $0 + 1 } ?? 0
        let text = joined(response.content[start...].compactMap { $0.type == "text" ? $0.text : nil })
        return DiaryDraft(text: text, isTruncated: response.stop_reason == "max_tokens")
    }
}

/// OpenAI Responses API.
struct OpenAIDiaryClient: DiaryLLMClient {
    var base = DiaryAIProvider.openAI.officialBaseURL!

    private func authorize(_ request: inout URLRequest, apiKey: String) {
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
    }

    func draftRequest(prompt: DiaryDraftPrompt, model: String, apiKey: String, maxTokens: Int) throws -> URLRequest {
        try responseRequest(prompt: prompt, format: nil, model: model, apiKey: apiKey, maxTokens: maxTokens)
    }

    func structuredRequest(
        prompt: DiaryDraftPrompt, schema: [String: Any], schemaName: String,
        model: String, apiKey: String, maxTokens: Int
    ) throws -> URLRequest {
        try responseRequest(
            prompt: prompt,
            format: ["type": "json_schema", "name": schemaName, "strict": true, "schema": schema],
            model: model, apiKey: apiKey, maxTokens: maxTokens
        )
    }

    private func responseRequest(
        prompt: DiaryDraftPrompt, format: [String: Any]?, model: String, apiKey: String, maxTokens: Int
    ) throws -> URLRequest {
        var body: [String: Any] = [
            "model": model,
            "max_output_tokens": maxTokens,
            "instructions": prompt.system,
            "input": prompt.user,
            // Do not keep the request for later retrieval.
            "store": false,
        ]
        if DiaryAIProvider.openAI.suggestedModels.contains(model) {
            body["reasoning"] = ["effort": "low"]
            if let format { body["text"] = ["format": format] }
        }
        var request = try jsonRequest(base.appendingPathComponent("responses"), body: body)
        authorize(&request, apiKey: apiKey)
        return request
    }

    func modelsRequest(apiKey: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("models"))
        authorize(&request, apiKey: apiKey)
        return request
    }

    func parseModels(_ data: Data) -> [String] { modelIDs(in: data) }

    func parse(_ data: Data) throws -> DiaryDraft {
        struct Response: Decodable {
            struct Item: Decodable {
                struct Part: Decodable {
                    var type: String
                    var text: String?
                }
                var type: String
                var content: [Part]?
            }
            var output: [Item]
            var status: String?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DiaryDraftError.emptyResponse
        }
        let parts = response.output.filter { $0.type == "message" }.flatMap { $0.content ?? [] }
        let text = joined(parts.compactMap { $0.type == "output_text" ? $0.text : nil })
        if text.isEmpty, parts.contains(where: { $0.type == "refusal" }) { throw DiaryDraftError.refused }
        return DiaryDraft(text: text, isTruncated: response.status == "incomplete")
    }
}

/// Google Gemini generateContent API.
struct GeminiDiaryClient: DiaryLLMClient {
    private static let base = URL(string: "https://generativelanguage.googleapis.com/v1beta")!

    private func authorize(_ request: inout URLRequest, apiKey: String) {
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    }

    func draftRequest(prompt: DiaryDraftPrompt, model: String, apiKey: String, maxTokens: Int) throws -> URLRequest {
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": prompt.system]]],
            "contents": [["role": "user", "parts": [["text": prompt.user]]]],
            "generationConfig": ["maxOutputTokens": maxTokens],
        ]
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        let name = model.addingPercentEncoding(withAllowedCharacters: allowed) ?? model
        guard let url = URL(string: "\(Self.base.absoluteString)/models/\(name):generateContent") else {
            throw DiaryDraftError.modelUnavailable
        }
        var request = try jsonRequest(url, body: body)
        authorize(&request, apiKey: apiKey)
        return request
    }

    func modelsRequest(apiKey: String) -> URLRequest {
        var components = URLComponents(url: Self.base.appendingPathComponent("models"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "pageSize", value: "1000")]
        var request = URLRequest(url: components.url!)
        authorize(&request, apiKey: apiKey)
        return request
    }

    func parseModels(_ data: Data) -> [String] {
        struct Listing: Decodable {
            struct Item: Decodable {
                var name: String
                var supportedGenerationMethods: [String]?
            }
            var models: [Item]
        }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return [] }
        return listing.models
            .filter { $0.supportedGenerationMethods?.contains("generateContent") ?? true }
            .map { $0.name.hasPrefix("models/") ? String($0.name.dropFirst(7)) : $0.name }
    }

    func parse(_ data: Data) throws -> DiaryDraft {
        struct Response: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable { var text: String? }
                    var parts: [Part]?
                }
                var content: Content?
                var finishReason: String?
            }
            struct Feedback: Decodable { var blockReason: String? }
            var candidates: [Candidate]?
            var promptFeedback: Feedback?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DiaryDraftError.emptyResponse
        }
        if response.promptFeedback?.blockReason != nil { throw DiaryDraftError.refused }
        let candidate = response.candidates?.first
        let text = joined(candidate?.content?.parts?.compactMap(\.text) ?? [])
        if text.isEmpty, ["SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST"].contains(candidate?.finishReason ?? "") {
            throw DiaryDraftError.refused
        }
        return DiaryDraft(text: text, isTruncated: candidate?.finishReason == "MAX_TOKENS")
    }
}

/// Any server that speaks the OpenAI chat completions API.
struct CompatibleDiaryClient: DiaryLLMClient {
    var base: URL
    /// OpenRouter lists its models to anyone, so the key is checked on its own.
    var provesKeySeparately = false

    func keyProofRequest(apiKey: String) -> URLRequest? {
        guard provesKeySeparately else { return nil }
        var request = URLRequest(url: base.appendingPathComponent("key"))
        authorize(&request, apiKey: apiKey)
        return request
    }

    private func authorize(_ request: inout URLRequest, apiKey: String) {
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
    }

    func draftRequest(prompt: DiaryDraftPrompt, model: String, apiKey: String, maxTokens: Int) throws -> URLRequest {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": min(maxTokens, 4_000),
            "messages": [
                ["role": "system", "content": prompt.system],
                ["role": "user", "content": prompt.user],
            ],
        ]
        var request = try jsonRequest(base.appendingPathComponent("chat/completions"), body: body)
        authorize(&request, apiKey: apiKey)
        return request
    }

    func modelsRequest(apiKey: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("models"))
        authorize(&request, apiKey: apiKey)
        return request
    }

    func parseModels(_ data: Data) -> [String] { modelIDs(in: data) }

    func parse(_ data: Data) throws -> DiaryDraft {
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { var content: String? }
                var message: Message?
                var finish_reason: String?
            }
            var choices: [Choice]
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DiaryDraftError.emptyResponse
        }
        let choice = response.choices.first
        if choice?.finish_reason == "content_filter" { throw DiaryDraftError.refused }
        return DiaryDraft(
            text: joined([choice?.message?.content ?? ""]), isTruncated: choice?.finish_reason == "length"
        )
    }
}

/// Where a compatible server lives, written the way a person types it.
public enum DiaryAIBaseURL {
    /// Adds https when missing, drops a trailing slash, and refuses anything
    /// that would send a key in the clear to another machine. Plain http is
    /// only for this device or the local network.
    public static func parse(_ text: String, appendingV1: Bool = false) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        guard scheme == "https" || (scheme == "http" && isLocal(host)) else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        // Left alone when the address already names a version, such as /v1 or /v1beta.
        if appendingV1, path.range(of: #"/v\d"#, options: .regularExpression) == nil { path += "/v1" }
        var result = components
        result.path = path
        return result.url
    }

    /// Official hosts need a key; a server of your own may not.
    private static func isLocal(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 127 || parts[0] == 10 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
    }
}
