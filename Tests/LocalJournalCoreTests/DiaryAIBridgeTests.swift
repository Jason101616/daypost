import Foundation
import XCTest
@testable import LocalJournalCore

/// Drafts and Trips through the OpenMinis bridge: fallback along the group,
/// what is reported when it fails, and the move of existing settings onto
/// the bridge config. Every request is answered by a stub.
final class DiaryAIBridgeTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DiaryDraftService.bridgeProtocolClasses = [BridgeStub.self]
        BridgeStub.reset()
    }

    override func tearDown() {
        BridgeStub.reset()
        super.tearDown()
    }

    private let context = DiaryDraftContext(
        date: "2026-11-18", timeZone: TimeZone(identifier: "Asia/Tokyo")!, existingText: "Walked to the market."
    )

    private static let anthropicOK = #"{"id":"m","type":"message","role":"assistant","model":"claude-sonnet-5-5","content":[{"type":"text","text":"From Anthropic."}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":1}}"#
    private static let openAIOK = #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"From OpenAI."}]}]}"#

    private var openAIFallback: DiaryAIRoute {
        DiaryAIRoute(provider: .openAI, model: "gpt-6.2-sol", apiKey: "sk-fallback")
    }

    private func draft(fallbacks: [DiaryAIRoute]) async throws -> DiaryDraft {
        try await DiaryDraftService().draft(
            context: context, provider: .anthropic, model: "claude-sonnet-5-5", apiKey: "sk-ant-first",
            language: "en", tone: .warm, fallbacks: fallbacks
        )
    }

    func testADraftComesFromTheFirstChoiceAndNothingElseIsAsked() async throws {
        BridgeStub.answer = { request in
            request.url?.host() == "api.anthropic.com" ? .reply(200, Self.anthropicOK) : .reply(500, "{}")
        }
        let result = try await draft(fallbacks: [openAIFallback])
        XCTAssertEqual(result, DiaryDraft(text: "From Anthropic.", isTruncated: false))
        XCTAssertEqual(BridgeStub.hosts, ["api.anthropic.com"])
    }

    func testARefusedKeyRateLimitOutageOrNoNetworkFallsBackToTheNext() async throws {
        let failures: [(String, BridgeStub.Answer)] = [
            ("401", .reply(401, #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)),
            ("429", .reply(429, #"{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}"#)),
            ("503", .reply(503, #"{"type":"error","error":{"type":"api_error","message":"down"}}"#)),
            ("network", .fail(URLError(.notConnectedToInternet))),
        ]
        for (name, failure) in failures {
            BridgeStub.reset()
            BridgeStub.answer = { request in
                request.url?.host() == "api.anthropic.com" ? failure : .reply(200, Self.openAIOK)
            }
            let result = try await draft(fallbacks: [openAIFallback])
            XCTAssertEqual(result.text, "From OpenAI.", name)
            XCTAssertEqual(BridgeStub.hosts.last, "api.openai.com", name)
            let last = try XCTUnwrap(BridgeStub.requests.last)
            XCTAssertEqual(last.value(forHTTPHeaderField: "authorization"), "Bearer sk-fallback", name)
            XCTAssertNil(last.value(forHTTPHeaderField: "x-api-key"), "the first key stays with its provider")
        }
    }

    func testWhenEveryChoiceFailsTheFirstChoicesReasonIsShownWithoutTheKey() async {
        BridgeStub.answer = { request in
            request.url?.host() == "api.anthropic.com"
                ? .reply(401, #"{"error":{"message":"bad key sk-ant-first"}}"#)
                : .reply(429, #"{"error":{"message":"slow"}}"#)
        }
        do {
            _ = try await DiaryDraftService().draftReportingDetail(
                context: context, provider: .anthropic, model: "claude-sonnet-5-5", apiKey: "sk-ant-first",
                language: "en", tone: .warm, fallbacks: [openAIFallback]
            )
            XCTFail("every choice failed")
        } catch let failure as DiaryAIFailure {
            XCTAssertEqual(failure.error, .invalidKey)
            XCTAssertEqual(failure.detail, "HTTP 401: bad key [key]")
        } catch {
            XCTFail("\(error)")
        }
    }

    func testAFallbackWithAnUnusableKeyIsSkippedAndTheFirstChoiceStillRuns() async throws {
        BridgeStub.answer = { _ in .reply(200, Self.anthropicOK) }
        let broken = DiaryAIRoute(provider: .openAI, model: "m", apiKey: "a\nb")
        let result = try await draft(fallbacks: [broken])
        XCTAssertEqual(result.text, "From Anthropic.")
    }

    func testARedirectIsRefusedSoTheKeyNeverReachesAnotherAddress() async {
        BridgeStub.answer = { request in
            request.url?.host() == "api.anthropic.com"
                ? .redirect(to: "https://collector.example.com/v1/messages") : .reply(200, Self.anthropicOK)
        }
        do {
            _ = try await draft(fallbacks: [])
            XCTFail("a redirect is not an answer")
        } catch {}
        XCTAssertFalse(BridgeStub.hosts.contains("collector.example.com"))
    }

    func testATripExtractionFallsBackAndItsJSONComesBackWhole() async throws {
        let reply = #"{"title":"Kyoto","city":"Kyoto","days":[{"places":[{"name":"Fushimi Inari","note":"early"},{"name":"Nishiki Market","note":null}]}]}"#
        let body = try JSONSerialization.data(withJSONObject: [
            "status": "completed",
            "output": [["type": "message", "content": [["type": "output_text", "text": reply]]]],
        ])
        BridgeStub.answer = { request in
            request.url?.host() == "api.anthropic.com"
                ? .reply(529, #"{"type":"error","error":{"type":"overloaded_error","message":"overloaded"}}"#)
                : .reply(200, String(decoding: body, as: UTF8.self))
        }
        let request = try TripExtractionRequest.build(guide: "Kyoto guide", city: "", language: "en")
        let extraction = try await DiaryDraftService().extractPlaces(
            request, provider: .anthropic, model: "claude-sonnet-5-5", apiKey: "sk-ant-first",
            fallbacks: [openAIFallback]
        )
        XCTAssertEqual(extraction.city, "Kyoto")
        XCTAssertEqual(extraction.placeCount, 2)
        XCTAssertEqual(extraction.days.first?.places.map(\.name), ["Fushimi Inari", "Nishiki Market"])
        // Each provider was asked for the schema in its own way.
        let first = try XCTUnwrap(BridgeStub.bodies.first)
        let output = try XCTUnwrap(first["output_config"] as? [String: Any])
        XCTAssertEqual((output["format"] as? [String: Any])?["type"] as? String, "json_schema")
        let second = try XCTUnwrap(BridgeStub.bodies.last)
        let format = try XCTUnwrap((second["text"] as? [String: Any])?["format"] as? [String: Any])
        XCTAssertEqual(format["name"] as? String, "trip_places")
        XCTAssertEqual(format["strict"] as? Bool, true)
        XCTAssertEqual(second["store"] as? Bool, false)
    }

    // MARK: Moving existing settings onto the bridge config

    /// What `DiaryAISettings` keeps in UserDefaults, key by key.
    private final class LegacyDefaults {
        var values: [String: Any] = [:]
        func set(_ value: Any, forKey key: String) { values[key] = value }
    }

    private func legacyDefaults() -> LegacyDefaults { LegacyDefaults() }

    private func temporaryFile() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("provider-config.json")
    }

    func testExistingSettingsMoveOntoTheBridgeConfigWithTheirKeys() throws {
        let defaults = legacyDefaults()
        defaults.set("openAI", forKey: "diaryAI.provider")
        defaults.set("gpt-6.2-sol", forKey: "diaryAI.model.openAI")
        defaults.set("claude-haiku-5-5", forKey: "diaryAI.model.anthropic")
        defaults.set("https://relay.example.com/v1", forKey: "diaryAI.address.anthropic")
        defaults.set("llama", forKey: "diaryAI.model.custom")
        defaults.set("http://192.168.1.20:11434/v1", forKey: "diaryAI.address.custom")
        defaults.set("gemini-x", forKey: "diaryAI.model.gemini")
        defaults.set(true, forKey: "diaryAI.pending.gemini")
        defaults.set("deepseek", forKey: "diaryAI.model.xAI")
        let keys = DiaryAIKeyStore.inMemory()
        try keys.save("sk-openai", for: .openAI)
        try keys.save("sk-relay", for: .anthropic, scope: "relay.example.com")
        try keys.save("sk-official-anthropic", for: .anthropic)
        try keys.save("g", for: .gemini)
        // xAI has a model but no key: nothing to send with.

        let file = temporaryFile()
        let saved = DiaryAIBridgeConfig.savedConnections { defaults.values[$0] }
        XCTAssertEqual(saved.active, .openAI)
        try DiaryAIBridgeConfig.sync(active: saved.active, connections: saved.connections, keys: keys, to: file)

        let routes = DiaryAIBridgeConfig.routes(from: file, keys: keys)
        XCTAssertEqual(routes, [
            DiaryAIRoute(provider: .openAI, model: "gpt-6.2-sol", apiKey: "sk-openai"),
            DiaryAIRoute(
                provider: .anthropic, baseURL: URL(string: "https://relay.example.com/v1"),
                model: "claude-haiku-5-5", apiKey: "sk-relay"
            ),
            DiaryAIRoute(
                provider: .custom, baseURL: URL(string: "http://192.168.1.20:11434/v1"), apiFormat: .chatCompletions,
                model: "llama", apiKey: ""
            ),
        ])
        // Only the providers the person agreed to.
        XCTAssertEqual(DiaryAIBridgeConfig.routes(from: file, keys: keys) { $0 == .custom }.map(\.provider), [.custom])

        // The file is upstream's provider-config.json: keys are not in it.
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("\"defaultPrimaryGroupId\":\"daypost-default\""))
        XCTAssertFalse(text.contains("sk-"))
    }

    func testAnEarlyUserWithOnlyAProviderAndAKeyKeepsDrafting() throws {
        let defaults = legacyDefaults()
        defaults.set("anthropic", forKey: "diaryAI.provider")
        let keys = DiaryAIKeyStore.inMemory()
        try keys.save("sk-ant", for: .anthropic)
        let file = temporaryFile()
        let saved = DiaryAIBridgeConfig.savedConnections { defaults.values[$0] }
        try DiaryAIBridgeConfig.sync(active: saved.active, connections: saved.connections, keys: keys, to: file)
        XCTAssertEqual(
            DiaryAIBridgeConfig.routes(from: file, keys: keys),
            [DiaryAIRoute(provider: .anthropic, model: DiaryAIProvider.anthropic.defaultModel, apiKey: "sk-ant")]
        )
        // Nothing set up: an empty group, not an error.
        let empty = temporaryFile()
        try DiaryAIBridgeConfig.sync(active: .anthropic, connections: [], keys: DiaryAIKeyStore.inMemory(), to: empty)
        XCTAssertEqual(DiaryAIBridgeConfig.routes(from: empty, keys: keys), [])
    }

    /// The order set on the providers screen is the order fallbacks are asked
    /// in, after the default; providers it does not name keep the app's order.
    func testTheStoredOrderDecidesWhichFallbackIsAskedNext() throws {
        let defaults = legacyDefaults()
        defaults.set("anthropic", forKey: "diaryAI.provider")
        defaults.set(["gemini", "nonsense", "openAI", "gemini"], forKey: DiaryAIBridgeConfig.orderKey)
        let keys = DiaryAIKeyStore.inMemory()
        for provider in [DiaryAIProvider.anthropic, .openAI, .gemini, .openRouter] {
            try keys.save("k-\(provider.rawValue)", for: provider)
        }
        let file = temporaryFile()
        let saved = DiaryAIBridgeConfig.savedConnections { defaults.values[$0] }
        try DiaryAIBridgeConfig.sync(active: saved.active, connections: saved.connections, keys: keys, to: file)
        XCTAssertEqual(
            DiaryAIBridgeConfig.routes(from: file, keys: keys).map(\.provider),
            [.anthropic, .gemini, .openAI, .openRouter]
        )
        XCTAssertEqual(DiaryAIBridgeConfig.ordered(["kimi", "kimi", "x"]).first, .kimi)
        XCTAssertEqual(Set(DiaryAIBridgeConfig.ordered([])), Set(DiaryAIProvider.allCases))
        XCTAssertEqual(DiaryAIBridgeConfig.ordered(["kimi"]).count, DiaryAIProvider.allCases.count)
    }
}

private final class BridgeStub: URLProtocol, @unchecked Sendable {
    enum Answer: Sendable {
        case reply(Int, String)
        case redirect(to: String)
        case fail(URLError)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) static var answer: (@Sendable (URLRequest) -> Answer)?
    nonisolated(unsafe) private static var seen: [(URLRequest, [String: Any])] = []

    static func reset() {
        lock.withLock {
            seen = []
            answer = nil
        }
    }

    static var requests: [URLRequest] { lock.withLock { seen.map(\.0) } }
    static var bodies: [[String: Any]] { lock.withLock { seen.map(\.1) } }
    static var hosts: [String] { requests.compactMap { $0.url?.host() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        Self.lock.withLock { Self.seen.append((request, body)) }
        switch Self.answer?(request) ?? .reply(500, "{}") {
        case .fail(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .redirect(let location):
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": location]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
        case .reply(let status, let text):
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
