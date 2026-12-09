import Foundation
import XCTest
@testable import LocalJournalCore

/// Prompt building and provider exchanges. Every request is answered by a
/// stub; nothing here reaches a real API.
final class DiaryDraftTests: XCTestCase {
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private let home = FootprintCoordinate(latitude: 35.0000, longitude: 135.7600)
    private let market = FootprintCoordinate(latitude: 35.0100, longitude: 135.7600)

    override func setUp() {
        super.setUp()
        // Drafts and extractions leave through the OpenMinis bridge.
        DiaryDraftService.bridgeProtocolClasses = [StubProtocol.self]
    }

    override func tearDown() {
        StubProtocol.handler = nil
        super.tearDown()
    }

    private func date(_ text: String) -> Date {
        FootprintTimestamp.date(text + "+09:00")!
    }

    private func sampleContext(includeLocations: Bool = true) -> DiaryDraftContext {
        let day = FootprintDay(
            date: "2026-11-18",
            timeZone: tokyo.identifier,
            stays: [
                FootprintStay(
                    arrival: date("2026-11-18T07:00:00"), departure: date("2026-11-18T08:40:00"),
                    center: home, source: .recorded
                ),
                FootprintStay(
                    arrival: date("2026-11-18T09:00:00"), departure: date("2026-11-19T00:30:00"),
                    center: market, sourceName: "Source Label", source: .recorded
                ),
            ],
            trips: [FootprintTrip(
                start: date("2026-11-18T08:40:00"), end: date("2026-11-18T09:00:00"),
                from: home, to: market, mode: .walk, confidence: 0.9, distance: 1_120, source: .recorded
            )]
        )
        let photo = { (time: String, id: String) in
            MediaRef(
                localIdentifier: id, creationDate: self.date(time), mediaType: .photo,
                filename: "IMG_SECRET.HEIC", latitude: 35.0100, longitude: 135.7600
            )
        }
        return DiaryDraftContext.make(
            date: "2026-11-18",
            timeZone: tokyo,
            footprint: day,
            placeNames: [
                JournalLocationName(clusterKey: FootprintPlaceNames.key(for: home, userNamed: true), name: "Home"),
                JournalLocationName(clusterKey: FootprintPlaceNames.key(for: market, userNamed: true), name: "Nishiki Market"),
            ],
            media: [
                photo("2026-11-18T09:10:00", "a"),
                photo("2026-11-18T09:20:00", "b"),
                photo("2026-11-18T09:20:00", "b"),
                photo("2026-11-17T23:00:00", "before-boundary"),
            ],
            title: "Market day",
            existingText: "Bought pickles.",
            includeLocations: includeLocations
        )
    }

    // MARK: Prompt

    func testPromptListsTheDayInOrderWithoutCoordinatesOrFileNames() {
        let prompt = DiaryDraftPrompt.build(context: sampleContext(), language: "zh-Hans-CN", tone: .plain)
        XCTAssertTrue(prompt.system.contains("zh-Hans-CN"))
        XCTAssertTrue(prompt.system.contains("Chinese"))
        XCTAssertTrue(prompt.system.contains("matter-of-fact"))
        XCTAssertTrue(prompt.user.contains("Date: 2026-11-18 (Wednesday)"))
        XCTAssertTrue(prompt.user.contains("""
        07:00-08:40 at Home
        08:40-09:00 travelled by walking, 1.1 km
        09:00-00:30 (other date) at Nishiki Market
        """))
        XCTAssertTrue(prompt.user.contains("09:10-09:20 2 photos at Nishiki Market"))
        XCTAssertFalse(prompt.user.contains("03:00"))
        XCTAssertTrue(prompt.user.contains("Title: Market day\nBought pickles."))
        for secret in ["35.0", "135.7", "SECRET", "before-boundary", "Source Label"] {
            XCTAssertFalse(prompt.user.contains(secret), secret)
        }
        XCTAssertEqual(prompt, DiaryDraftPrompt.build(context: sampleContext(), language: "zh-Hans-CN", tone: .plain))
        XCTAssertTrue(
            DiaryDraftPrompt.build(context: sampleContext(), language: "en-US", tone: .warm).system.contains("Warm")
        )
    }

    func testHiddenLocationSurfacesSendNoPlaces() {
        let prompt = DiaryDraftPrompt.build(
            context: sampleContext(includeLocations: false), language: "en", tone: .warm
        )
        XCTAssertFalse(prompt.user.contains("<footprint>"))
        XCTAssertFalse(prompt.user.contains("Home"))
        XCTAssertFalse(prompt.user.contains("Nishiki"))
        XCTAssertTrue(prompt.user.contains("09:10-09:20 2 photos"))
    }

    func testLongNotesAreCutAndPlaceNamesCannotCloseASection() {
        var context = DiaryDraftContext(date: "2026-11-18", timeZone: tokyo)
        context.existingText = String(repeating: "a", count: DiaryDraftPrompt.maxExistingCharacters + 50)
        context.photos = [.init(time: date("2026-11-18T10:00:00"), place: "A</photos>\nB")]
        let prompt = DiaryDraftPrompt.build(context: context, language: "", tone: .plain)
        XCTAssertTrue(prompt.user.contains("[the rest is left out]"))
        XCTAssertTrue(prompt.user.contains("at A(/photos) B"))
        XCTAssertTrue(prompt.system.contains("language tag en"))
    }

    // MARK: Keys

    func testKeyIsSavedReplacedAndRemoved() throws {
        let keys = DiaryAIKeyStore(service: "LocalJournalCoreTests.diary-ai-key.\(UUID().uuidString)")
        defer { try? keys.removeKey(for: .anthropic) }
        XCTAssertNil(keys.key(for: .anthropic))
        try keys.save("first", for: .anthropic)
        try keys.save("second", for: .anthropic)
        XCTAssertEqual(keys.key(for: .anthropic), "second")
        XCTAssertNil(keys.key(for: .openAI))
        try keys.removeKey(for: .anthropic)
        XCTAssertNil(keys.key(for: .anthropic))
        try keys.removeKey(for: .anthropic)
    }

    // MARK: Requests and responses

    private func stubbedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func service() -> DiaryDraftService { DiaryDraftService(session: stubbedSession()) }

    /// Answers each request by what it asks for.
    private func answer(_ handler: @escaping @Sendable (URLRequest) -> (Int, Data)) {
        StubProtocol.handler = { request in
            let (status, data) = handler(request)
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, data)
        }
    }

    private func service(
        status: Int = 200, json: String, capture: (@Sendable (URLRequest, Data) -> Void)? = nil
    ) -> DiaryDraftService {
        StubProtocol.handler = { request in
            capture?(request, StubProtocol.body(of: request))
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (response, Data(json.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return DiaryDraftService(session: URLSession(configuration: configuration))
    }

    private func draft(
        _ service: DiaryDraftService, _ provider: DiaryAIProvider, context: DiaryDraftContext? = nil
    ) async throws -> DiaryDraft {
        try await service.draft(
            context: context ?? sampleContext(), provider: provider, model: provider.defaultModel,
            apiKey: " test-key \n", language: "en", tone: .warm
        )
    }

    private func assertFails(
        _ expected: DiaryDraftError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DiaryDraftError, expected, file: file, line: line)
        }
    }

    func testAnthropicRequestAndTextBlocks() async throws {
        let seen = Captured()
        let service = service(json: """
        {"content":[{"type":"thinking","thinking":""},{"type":"text","text":" A walk to the market. "}],"stop_reason":"end_turn"}
        """) { seen.set($0, $1) }
        let result = try await draft(service, .anthropic)
        XCTAssertEqual(result, DiaryDraft(text: "A walk to the market.", isTruncated: false))
        let request = try XCTUnwrap(seen.request)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: seen.body) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertNotNil(body["system"])
        XCTAssertNil(body["temperature"])
        XCTAssertFalse(String(decoding: seen.body, as: UTF8.self).contains("test-key"))
    }

    func testAnthropicFallbackRefusalAndTruncation() throws {
        let client = AnthropicDiaryClient()
        let fallback = try client.parse(Data("""
        {"content":[{"type":"text","text":"half"},{"type":"fallback"},{"type":"text","text":"whole"}],"stop_reason":"max_tokens"}
        """.utf8))
        XCTAssertEqual(fallback, DiaryDraft(text: "whole", isTruncated: true))
        XCTAssertThrowsError(try client.parse(Data(#"{"content":[],"stop_reason":"refusal"}"#.utf8))) {
            XCTAssertEqual($0 as? DiaryDraftError, .refused)
        }
        XCTAssertThrowsError(try client.parse(Data("<html>".utf8)))
    }

    func testOpenAIRequestAndOutputText() async throws {
        let seen = Captured()
        let service = service(json: """
        {"status":"completed","output":[{"type":"reasoning","summary":[]},{"type":"message","content":[{"type":"output_text","text":"A quiet day."}]}]}
        """) { seen.set($0, $1) }
        let result = try await draft(service, .openAI)
        XCTAssertEqual(result, DiaryDraft(text: "A quiet day.", isTruncated: false))
        let request = try XCTUnwrap(seen.request)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "Bearer test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: seen.body) as? [String: Any])
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertNotNil(body["instructions"])
        XCTAssertThrowsError(try OpenAIDiaryClient().parse(Data("""
        {"output":[{"type":"message","content":[{"type":"refusal","refusal":"no"}]}]}
        """.utf8))) { XCTAssertEqual($0 as? DiaryDraftError, .refused) }
    }

    func testKeyCheckListsModelsForEachProviderAndSendsNothingFromTheJournal() async throws {
        let cases: [(DiaryAIProvider, URL?, String, String, [String], String, String)] = [
            (.anthropic, nil, #"{"data":[{"id":"claude-sonnet-5-5"},{"id":"claude-haiku-5-5"}]}"#,
             "https://api.anthropic.com/v1/models?limit=1000", ["claude-sonnet-5-5", "claude-haiku-5-5"],
             "x-api-key", "test-key"),
            (.openAI, nil, #"{"data":[{"id":"gpt-a"}]}"#, "https://api.openai.com/v1/models", ["gpt-a"],
             "authorization", "Bearer test-key"),
            (.gemini, nil,
             #"{"models":[{"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent"]},{"name":"models/embedding-001","supportedGenerationMethods":["embedContent"]}]}"#,
             "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000", ["gemini-2.5-flash"],
             "x-goog-api-key", "test-key"),
            (.custom, URL(string: "https://relay.example.com/v1"), #"{"data":[{"id":"deepseek-chat"}]}"#,
             "https://relay.example.com/v1/models", ["deepseek-chat"], "authorization", "Bearer test-key"),
        ]
        for (provider, base, json, url, expected, header, value) in cases {
            let seen = Captured()
            let service = service(json: json) { seen.set($0, $1) }
            let models = try await service.checkKey(provider: provider, baseURL: base, apiKey: " test-key\n")
            XCTAssertEqual(models, expected, "\(provider)")
            XCTAssertEqual(seen.request?.url?.absoluteString, url)
            XCTAssertEqual(seen.request?.httpMethod, "GET")
            XCTAssertEqual(seen.request?.value(forHTTPHeaderField: header), value)
            XCTAssertEqual(seen.request?.timeoutInterval, 15)
            XCTAssertTrue(seen.body.isEmpty)
        }
    }

    func testKeyCheckAnswersWithoutAListWhenTheServerHasNone() async throws {
        let ok = service(json: "not json")
        let none = try await ok.checkKey(provider: .openAI, apiKey: "k")
        XCTAssertEqual(none, [])
        // A server of your own may have no model list and may need no key.
        let seen = Captured()
        let missing = service(status: 404, json: "{}") { seen.set($0, $1) }
        let models = try await missing.checkKey(
            provider: .custom, baseURL: URL(string: "http://localhost:11434/v1"), apiKey: ""
        )
        XCTAssertEqual(models, [])
        XCTAssertNil(seen.request?.value(forHTTPHeaderField: "authorization"))
        await assertFails(.modelUnavailable) {
            _ = try await self.service(status: 404, json: "{}").checkKey(provider: .openAI, apiKey: "k")
        }
        await assertFails(.invalidAddress) {
            _ = try await ok.checkKey(provider: .custom, baseURL: nil, apiKey: "k")
        }
    }

    func testKeyCheckFailuresNameTheirCause() async {
        let cases: [(DiaryAIProvider, Int, String, DiaryDraftError)] = [
            (.anthropic, 401, "{}", .invalidKey),
            (.openAI, 403, "{}", .invalidKey),
            (.gemini, 400, #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT"}}"#, .invalidKey),
            (.gemini, 429, #"{"error":{"code":429,"message":"You exceeded your current quota","status":"RESOURCE_EXHAUSTED"}}"#, .quotaExhausted),
            (.gemini, 429, #"{"error":{"code":429,"message":"slow down","status":"RESOURCE_EXHAUSTED"}}"#, .rateLimited),
            (.openAI, 402, "{}", .quotaExhausted),
            (.openAI, 429, #"{"error":{"message":"pay","code":"insufficient_quota"}}"#, .quotaExhausted),
            (.anthropic, 429, "{}", .rateLimited),
            (.anthropic, 503, "down", .providerUnavailable),
        ]
        for (provider, status, json, expected) in cases {
            let service = service(status: status, json: json)
            await assertFails(expected) { _ = try await service.checkKey(provider: provider, apiKey: "test-key") }
        }
        let service = service(json: "{}")
        StubProtocol.handler = { _ in throw URLError(.timedOut) }
        do {
            _ = try await service.checkKey(provider: .openAI, apiKey: "k")
            XCTFail("expected a network error")
        } catch {
            guard case .network = error as? DiaryDraftError else { return XCTFail("\(error)") }
        }
    }

    func testGeminiAndCompatibleDraftsBuildAndParse() async throws {
        let seen = Captured()
        let gemini = service(json: #"{"candidates":[{"content":{"parts":[{"text":"A "},{"text":"calm day."}]},"finishReason":"MAX_TOKENS"}]}"#) {
            seen.set($0, $1)
        }
        let result = try await draft(gemini, .gemini)
        XCTAssertEqual(result, DiaryDraft(text: "A calm day.", isTruncated: true))
        XCTAssertEqual(
            seen.request?.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:generateContent"
        )
        XCTAssertEqual(seen.request?.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
        XCTAssertNil(seen.request?.url?.query, "the key never travels in the address")
        XCTAssertThrowsError(try GeminiDiaryClient().parse(Data(#"{"promptFeedback":{"blockReason":"SAFETY"}}"#.utf8))) {
            XCTAssertEqual($0 as? DiaryDraftError, .refused)
        }
        XCTAssertThrowsError(try GeminiDiaryClient().parse(Data(#"{"candidates":[{"finishReason":"SAFETY"}]}"#.utf8))) {
            XCTAssertEqual($0 as? DiaryDraftError, .refused)
        }
        XCTAssertThrowsError(try GeminiDiaryClient().parse(Data("{".utf8))) {
            XCTAssertEqual($0 as? DiaryDraftError, .emptyResponse)
        }

        let compatible = service(json: #"{"choices":[{"message":{"content":"Rain."},"finish_reason":"length"}]}"#) {
            seen.set($0, $1)
        }
        let other = try await compatible.draft(
            context: sampleContext(), provider: .custom, baseURL: URL(string: "https://relay.example.com/v1"),
            model: "deepseek-chat", apiKey: "test-key", language: "en", tone: .plain
        )
        XCTAssertEqual(other, DiaryDraft(text: "Rain.", isTruncated: true))
        XCTAssertEqual(seen.request?.url?.absoluteString, "https://relay.example.com/v1/chat/completions")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: seen.body) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "deepseek-chat")
        XCTAssertThrowsError(try CompatibleDiaryClient(base: URL(string: "https://x.example")!).parse(Data(
            #"{"choices":[{"finish_reason":"content_filter"}]}"#.utf8
        ))) { XCTAssertEqual($0 as? DiaryDraftError, .refused) }
    }

    func testOpenRouterProvesTheKeyBeforeListingItsPublicModels() async throws {
        let paths = Captured()
        answer { request in
            paths.append(request)
            return request.url!.path.hasSuffix("/key")
                ? (401, Data(#"{"error":{"message":"no sk-or-bad here"}}"#.utf8))
                : (200, Data(#"{"data":[{"id":"openai/gpt-6.2-sol"}]}"#.utf8))
        }
        do {
            _ = try await service().checkKeyReportingDetail(provider: .openRouter, apiKey: "sk-or-bad")
            XCTFail("a refused key must not pass")
        } catch let failure as DiaryAIFailure {
            XCTAssertEqual(failure.error, .invalidKey)
            XCTAssertEqual(failure.detail, "HTTP 401: no [key] here")
        }
        XCTAssertEqual(paths.all.map { $0.url!.absoluteString }, ["https://openrouter.ai/api/v1/key"])
    }

    func testOpenRouterSignInUsesPKCEAndExchangesTheCodeForAKey() async throws {
        // The expected challenge was computed separately from this verifier.
        let attempt = DiaryOpenRouterSignIn(verifier: "dBjftJeZ4CVP-mB92K27uhbUWUb6BjmNnOZ1rAsfOWE")
        let query = attempt.authorizationURL.query() ?? ""
        XCTAssertTrue(query.contains("code_challenge=DvBxIZ5svLFZmfFQ8iaow-elWDhNONaCiWyfFyt3rkQ"), query)
        XCTAssertFalse(query.contains(attempt.verifier))
        XCTAssertEqual(DiaryOpenRouterSignIn.makeVerifier().count, 43)
        answer { request in
            XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/auth/keys")
            return (200, Data(#"{"key":"sk-or-new"}"#.utf8))
        }
        let key = try await attempt.exchange(code: " abc ", session: stubbedSession())
        XCTAssertEqual(key, "sk-or-new")
        answer { _ in (403, Data()) }
        do {
            _ = try await attempt.exchange(code: "abc", session: stubbedSession())
            XCTFail("a refused code gives no key")
        } catch {
            XCTAssertEqual(error as? DiaryDraftError, .invalidKey)
        }
    }

    func testXAIAndKimiUseTheirOwnAddresses() async throws {
        for (provider, host) in [(DiaryAIProvider.xAI, "api.x.ai"), (.kimi, "api.moonshot.ai")] {
            let seen = Captured()
            answer { request in
                seen.append(request)
                return (200, Data(#"{"data":[{"id":"m"}]}"#.utf8))
            }
            let models = try await service().checkKey(provider: provider, apiKey: "k")
            XCTAssertEqual(models, ["m"])
            XCTAssertEqual(seen.all.first?.url?.absoluteString, "https://\(host)/v1/models")
        }
    }

    func testPublicCatalogRequestCarriesNothingAndIsReadByProviderOrAddress() async {
        let seen = Captured()
        let catalog = Data("""
        {"anthropic":{"models":{
          "old":{"release_date":"2025-01-01","modalities":{"output":["text"]}},
          "new":{"release_date":"2026-01-01","modalities":{"output":["text"]}},
          "paint":{"release_date":"2026-02-01","modalities":{"output":["image"]}}}},
         "deepseek":{"api":"https://api.deepseek.com","models":{"deepseek-chat":{}}}}
        """.utf8)
        answer { request in
            seen.append(request)
            return (200, catalog)
        }
        let fallback = DiaryAIModelFallback(session: stubbedSession())
        let official = await fallback.list(provider: .anthropic, baseURL: nil, failed: true, previous: [])
        XCTAssertEqual(official, DiaryAIModelList(models: ["new", "old"], source: .publicCatalog))
        let relay = await fallback.list(
            provider: .custom, baseURL: URL(string: "https://api.deepseek.com/v1"), failed: false, previous: []
        )
        XCTAssertEqual(relay.models, ["deepseek-chat"])
        let down = await fallback.list(
            provider: .custom, baseURL: URL(string: "https://api.deepseek.com/v1"), failed: true, previous: ["kept"]
        )
        XCTAssertEqual(down, DiaryAIModelList(models: ["kept"], source: .kept))
        XCTAssertEqual(seen.all.count, 2, "an unreachable relay asks nobody else")
        for request in seen.all {
            XCTAssertEqual(request.url, DiaryAIModelFallback.publicCatalogURL)
            XCTAssertNil(request.value(forHTTPHeaderField: "authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"))
        }
    }

    func testQuickTestSendsNothingFromTheJournalAndKeysStayWithTheirAddress() async throws {
        let seen = Captured()
        answer { request in
            seen.append(request)
            return (200, Data(#"{"choices":[{"message":{"content":"Hello."}}]}"#.utf8))
        }
        let test = try await service().quickTest(
            provider: .openAI, baseURL: URL(string: "https://relay.example.com/v1"), model: "m", apiKey: "k"
        )
        XCTAssertEqual(test.result, .success("Hello."))
        XCTAssertEqual(seen.all.first?.url?.absoluteString, "https://relay.example.com/v1/chat/completions")

        XCTAssertNil(DiaryAIKeyStore.scope(provider: .openAI, baseURL: nil))
        XCTAssertNil(DiaryAIKeyStore.scope(provider: .openAI, baseURL: URL(string: "https://api.openai.com/v1")))
        XCTAssertEqual(
            DiaryAIKeyStore.scope(provider: .openAI, baseURL: URL(string: "http://localhost:8080/v1")), "localhost:8080"
        )
        let store = DiaryAIKeyStore.inMemory()
        try store.save("official", for: .openAI)
        XCTAssertNil(store.key(for: .openAI, scope: "relay.example.com"))
    }

    func testBaseURLsAreNormalisedAndNeverSendAKeyInTheClear() {
        XCTAssertEqual(DiaryAIBaseURL.parse(" api.example.com/v1/ ")?.absoluteString, "https://api.example.com/v1")
        XCTAssertEqual(DiaryAIBaseURL.parse("https://openrouter.ai/api/v1")?.absoluteString, "https://openrouter.ai/api/v1")
        XCTAssertEqual(DiaryAIBaseURL.parse("http://localhost:11434/v1")?.absoluteString, "http://localhost:11434/v1")
        XCTAssertEqual(DiaryAIBaseURL.parse("http://192.168.1.20:8080")?.absoluteString, "http://192.168.1.20:8080")
        XCTAssertEqual(DiaryAIBaseURL.parse("http://studio.local:1234/v1")?.absoluteString, "http://studio.local:1234/v1")
        XCTAssertNil(DiaryAIBaseURL.parse("http://api.example.com/v1"))
        XCTAssertNil(DiaryAIBaseURL.parse("http://172.40.0.1"))
        XCTAssertNil(DiaryAIBaseURL.parse(""))
        XCTAssertNil(DiaryAIBaseURL.parse("not a url"))
        XCTAssertNil(DiaryAIBaseURL.parse("https://user:pass@example.com"))
        XCTAssertNil(DiaryAIBaseURL.parse("https://example.com/v1?key=1"))
        XCTAssertNil(DiaryAIBaseURL.parse("ftp://example.com"))
    }

    func testStatusCodesBecomeClearErrors() async {
        let cases: [(Int, String, DiaryDraftError)] = [
            (401, "{}", .invalidKey),
            (404, "{}", .modelUnavailable),
            (429, #"{"error":{"message":"slow down","code":null}}"#, .rateLimited),
            (429, #"{"error":{"message":"pay","code":"insufficient_quota"}}"#, .quotaExhausted),
            (529, "overloaded", .providerUnavailable),
            (400, #"{"error":{"message":"bad test-key value"}}"#, .rejected("bad [key] value")),
            (200, #"{"content":[],"stop_reason":"end_turn"}"#, .emptyResponse),
        ]
        for (status, json, expected) in cases {
            let service = service(status: status, json: json)
            await assertFails(expected) { _ = try await self.draft(service, .anthropic) }
        }
    }

    func testNetworkFailureEmptyDayAndMissingKeySendNothingUseful() async {
        let service = service(json: "{}")
        let empty = DiaryDraftContext(date: "2026-11-18", timeZone: tokyo, existingText: "  \n")
        StubProtocol.handler = { _ in
            XCTFail("no request expected")
            throw URLError(.badURL)
        }
        await assertFails(.noData) { _ = try await self.draft(service, .openAI, context: empty) }
        await assertFails(.missingKey) {
            _ = try await service.checkKey(provider: .openAI, apiKey: "  ")
        }
        await assertFails(.invalidKeyFormat) {
            _ = try await service.checkKey(provider: .openAI, apiKey: "a\nb")
        }
        await assertFails(.invalidKeyFormat) {
            _ = try await service.checkKey(provider: .anthropic, apiKey: "sk ant")
        }
        StubProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await draft(service, .openAI)
            XCTFail("expected a network error")
        } catch {
            guard case .network = error as? DiaryDraftError else { return XCTFail("\(error)") }
        }
    }
}

private final class Captured: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequest: URLRequest?
    private var storedBody = Data()
    var request: URLRequest? { lock.withLock { storedRequest } }
    var body: Data { lock.withLock { storedBody } }
    private var requests: [URLRequest] = []
    var all: [URLRequest] { lock.withLock { requests } }
    func append(_ request: URLRequest) { lock.withLock { requests.append(request) } }
    func set(_ request: URLRequest, _ body: Data) {
        lock.withLock { storedRequest = request; storedBody = body }
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unsupportedURL) }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    /// URLSession hands a protocol the body as a stream.
    static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(buffer, count: count)
        }
    }
}
