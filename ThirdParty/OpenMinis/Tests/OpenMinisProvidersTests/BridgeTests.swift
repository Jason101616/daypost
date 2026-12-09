import XCTest
@testable import OpenMinisProviders

/// The ported clients behind the public bridge, answered by a stub: no network.
final class BridgeTests: XCTestCase {
    override class func setUp() {
        OpenMinisTransport.protocolClasses = [Stub.self]
    }

    private let relay = "https://relay.example.com"

    func testAChatReplyComesBackFromThePortedClient() async throws {
        Stub.answer = { _ in
            (200, #"{"id":"1","object":"chat.completion","model":"m","choices":[{"index":0,"message":{"role":"assistant","content":"A quiet day."},"finish_reason":"stop"}]}"#)
        }
        let reply = try await OpenMinisBridge.complete(
            group: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: relay, model: "m")],
            system: "s", user: "u", maxTokens: 100
        )
        XCTAssertEqual(reply.text, "A quiet day.")
        XCTAssertEqual(reply.connectionIndex, 0)
    }

    func testARefusedKeyFallsBackToTheNextInTheGroup() async throws {
        Stub.answer = { request in
            request.url!.host() == "bad.example.com"
                ? (401, #"{"error":{"message":"nope"}}"#)
                : (200, #"{"id":"1","object":"chat.completion","model":"m","choices":[{"index":0,"message":{"role":"assistant","content":"Second."},"finish_reason":"stop"}]}"#)
        }
        let reply = try await OpenMinisBridge.complete(
            group: [
                OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://bad.example.com", model: "m"),
                OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: relay, model: "m"),
            ],
            system: "s", user: "u", maxTokens: 100
        )
        XCTAssertEqual(reply.connectionIndex, 1)
    }

    func testAnEmptyGroupSaysSo() async {
        do {
            _ = try await OpenMinisBridge.complete(group: [], system: "s", user: "u", maxTokens: 1)
            XCTFail("nothing to ask")
        } catch {
            XCTAssertEqual(error as? OpenMinisFailure, .noConnection)
        }
    }
}


// MARK: - The gate: patches, redirects, keys, captured failures

final class GateTests: XCTestCase {
    override class func setUp() {
        OpenMinisTransport.protocolClasses = [Stub.self]
    }

    override func setUp() {
        Stub.seen = []
    }

    private static let chatOK = #"{"id":"1","object":"chat.completion","model":"m","choices":[{"index":0,"message":{"role":"assistant","content":"Fine."},"finish_reason":"length"}]}"#

    func testAPatchSetsHeadersMergesBodyAndTimeout() async throws {
        Stub.answer = { _ in (200, Self.chatOK) }
        let patch = OpenMinisRequestPatch(
            headers: ["x-extra": "1"], bodyFields: ["store": false, "reasoning": ["effort": "low"]]
        )
        let reply = try await OpenMinisBridge.send(
            group: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://relay.example.com/v1", appendsV1: false, model: "m", patch: patch)],
            system: "s", user: "u", maxTokens: 10, timeout: 42
        )
        XCTAssertEqual(reply.stopReason, "length")
        XCTAssertEqual(String(decoding: reply.raw, as: UTF8.self), Self.chatOK)
        let request = try XCTUnwrap(Stub.seen.first)
        XCTAssertEqual(request.url?.absoluteString, "https://relay.example.com/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-extra"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "Bearer k")
        XCTAssertEqual(request.timeoutInterval, 42)
        let body = try XCTUnwrap(Stub.body(request))
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertEqual(body["model"] as? String, "m")
    }

    func testARedirectIsNotFollowed() async {
        Stub.answer = { request in
            request.url?.host() == "relay.example.com" ? (302, "") : (200, Self.chatOK)
        }
        Stub.location = "https://elsewhere.example.com/v1/chat/completions"
        defer { Stub.location = nil }
        do {
            _ = try await OpenMinisBridge.send(
                group: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://relay.example.com/v1", appendsV1: false, model: "m")],
                system: "s", user: "u", maxTokens: 10
            )
            XCTFail("a redirect is not an answer")
        } catch {}
        XCTAssertFalse(Stub.seen.contains { $0.url?.host() == "elsewhere.example.com" })
    }

    func testARedirectWithoutAKeyIsLeftToTheSessionsOwnDelegate() async throws {
        Stub.answer = { request in
            request.url?.host() == "page.example.com" ? (302, "") : (200, "moved here")
        }
        Stub.location = "https://www.example.com/page"
        defer { Stub.location = nil }
        let configuration = URLSessionConfiguration.ephemeral
        OpenMinisTransport.prepare(configuration)
        let session = URLSession(configuration: configuration)
        let (data, response) = try await session.data(from: URL(string: "https://page.example.com/page")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "moved here")
        XCTAssertEqual(Stub.seen.last?.url?.host(), "www.example.com")

        // With a key, the same redirect is refused.
        Stub.seen = []
        var request = URLRequest(url: URL(string: "https://page.example.com/page")!)
        request.setValue("Bearer k", forHTTPHeaderField: "authorization")
        _ = try? await session.data(for: request)
        XCTAssertFalse(Stub.seen.contains { $0.url?.host() == "www.example.com" })
    }

    func testAGeminiKeyTravelsInAHeaderNotTheURL() async throws {
        Stub.answer = { _ in
            (200, #"{"candidates":[{"content":{"parts":[{"text":"Hi."}]},"finishReason":"MAX_TOKENS"}]}"#)
        }
        let reply = try await OpenMinisBridge.send(
            group: [OpenMinisConnection(api: .gemini, apiKey: "gkey", model: "gemini-x")],
            system: "s", user: "u", maxTokens: 10
        )
        XCTAssertEqual(reply.text, "Hi.")
        let request = try XCTUnwrap(Stub.seen.first)
        XCTAssertFalse(request.url!.absoluteString.contains("gkey"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "gkey")
        XCTAssertTrue(request.url!.path().hasSuffix("/models/gemini-x:generateContent"))
        XCTAssertTrue(String(decoding: reply.raw, as: UTF8.self).contains("MAX_TOKENS"))
    }

    func testAnAnthropicServerSideFallbackKeepsOnlyTheFinalAnswer() async throws {
        Stub.answer = { _ in
            (200, #"{"id":"m1","type":"message","role":"assistant","model":"c","content":[{"type":"text","text":"Declined."},{"type":"fallback","model":"other"},{"type":"text","text":"Answered."}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":1}}"#)
        }
        let patch = OpenMinisRequestPatch(headers: ["anthropic-version": "2026-10-21", "anthropic-beta": "b"], bodyFields: ["fallbacks": "default"])
        let reply = try await OpenMinisBridge.send(
            group: [OpenMinisConnection(api: .anthropic, apiKey: "ak", model: "c", patch: patch)],
            system: "s", user: "u", maxTokens: 10
        )
        XCTAssertEqual(reply.text, "Answered.")
        let request = try XCTUnwrap(Stub.seen.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "ak")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(Stub.body(request)?["fallbacks"] as? String, "default")
    }

    func testEachFailureMovesOnAndIsReportedWithWhatTheProviderSaid() async throws {
        Stub.answer = { request in
            switch request.url?.host() {
            case "a.example.com": (401, #"{"error":{"message":"bad key"}}"#)
            case "b.example.com": (429, #"{"error":{"message":"slow down"}}"#)
            case "c.example.com": (503, #"{"error":{"message":"overloaded"}}"#)
            default: (200, Self.chatOK)
            }
        }
        Stub.unreachable = ["d.example.com"]
        defer { Stub.unreachable = [] }
        let hosts = ["a", "b", "c", "d", "e"]
        let reply = try await OpenMinisBridge.send(
            group: hosts.map {
                OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://\($0).example.com/v1", appendsV1: false, model: "m")
            },
            system: "s", user: "u", maxTokens: 10
        )
        XCTAssertEqual(reply.connectionIndex, 4)
    }

    func testWhenAllFailTheAttemptsSayWhy() async {
        Stub.answer = { _ in (401, #"{"error":{"message":"bad key"}}"#) }
        do {
            _ = try await OpenMinisBridge.send(
                group: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com/v1", appendsV1: false, model: "m")],
                system: "s", user: "u", maxTokens: 10
            )
            XCTFail("refused")
        } catch let failure as OpenMinisGroupFailure {
            XCTAssertEqual(failure.attempts.first?.status, 401)
            XCTAssertTrue(String(decoding: failure.attempts.first?.body ?? Data(), as: UTF8.self).contains("bad key"))
            if case .invalidKey = failure.attempts.first?.failure {} else { XCTFail("\(failure)") }
        } catch {
            XCTFail("\(error)")
        }
    }

    func testASetupRoundTripsThroughUpstreamsConfigFile() throws {
        let setup = OpenMinisSetup(providers: [
            .init(id: "daypost.anthropic", label: "Anthropic", kind: .anthropic, model: "claude-x"),
            .init(id: "daypost.custom", label: "Home", kind: .openAI, baseURL: "http://192.168.1.2:11434/v1", appendsV1: false, model: "llama"),
        ])
        let data = try setup.configData()
        XCTAssertEqual(try OpenMinisSetup(configData: data), setup)
        // Upstream's own types read it.
        let config = try JSONDecoder().decode(ProviderConfig.self, from: data)
        XCTAssertEqual(config.defaultPrimaryGroupId, OpenMinisSetup.defaultGroupID)
        XCTAssertEqual(config.modelGroups.first?.memberEntryIds, ["daypost.anthropic/claude-x", "daypost.custom/llama"])
        let group = setup.group { $0.id == "daypost.custom" ? "" : "key" }
        XCTAssertEqual(group.map(\.apiKey), ["key", ""])
    }
}

/// Shared with the assistant tests.
final class Stub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer: (@Sendable (URLRequest) -> (Int, String))?
    nonisolated(unsafe) static var seen: [URLRequest] = []
    nonisolated(unsafe) static var location: String?
    nonisolated(unsafe) static var unreachable: Set<String> = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    static func body(_ request: URLRequest) -> [String: Any]? {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&chunk, maxLength: chunk.count)
                if n <= 0 { break }
                buffer.append(chunk, count: n)
            }
            stream.close()
            data = buffer
        }
        return data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    override func startLoading() {
        var copy = request
        if copy.httpBody == nil, let fields = Self.body(request) {
            copy.httpBody = try? JSONSerialization.data(withJSONObject: fields)
        }
        Self.seen.append(copy)
        if let host = request.url?.host(), Self.unreachable.contains(host) {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let (status, body) = Self.answer?(request) ?? (500, "")
        var headers = ["Content-Type": "application/json"]
        if (300..<400).contains(status), let location = Self.location {
            headers["Location"] = location
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
