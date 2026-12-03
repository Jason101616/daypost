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
        XCTAssertEqual(reply, OpenMinisReply(text: "A quiet day.", connectionIndex: 0))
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

private final class Stub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer: (@Sendable (URLRequest) -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let (status, body) = Self.answer?(request) ?? (500, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
