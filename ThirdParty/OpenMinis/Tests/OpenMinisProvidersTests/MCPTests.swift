import Foundation
@testable import OpenMinisProviders
import XCTest

/// MCP against a fake server: the handshake, SSE replies, a forgotten
/// session, OAuth refresh and discovery, imports, and the per-tool consent.
final class MCPTests: XCTestCase {
    /// A fake MCP server (and authorization server) answering every request.
    final class FakeServer: URLProtocol, @unchecked Sendable {
        struct Reply {
            var status = 200
            var headers: [String: String] = ["Content-Type": "application/json"]
            var body = ""
        }

        nonisolated(unsafe) static var handle: ((URLRequest, [String: Any]) -> Reply)?
        nonisolated(unsafe) static var seen: [(request: URLRequest, body: [String: Any])] = []
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while case let n = stream.read(&chunk, maxLength: chunk.count), n > 0 { data.append(chunk, count: n) }
                stream.close()
            }
            let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                ?? ["form": String(decoding: data, as: UTF8.self)]
            let reply = Self.lock.withLock { () -> Reply in
                Self.seen.append((request, body))
                return Self.handle?(request, body) ?? Reply(status: 500)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        session = URLSession(configuration: configuration)
        FakeServer.seen = []
        FakeServer.handle = nil
    }

    private func methods() -> [String] { FakeServer.seen.compactMap { $0.body["method"] as? String } }

    private static func rpc(_ body: [String: Any], _ result: Any) -> FakeServer.Reply {
        let object: [String: Any] = ["jsonrpc": "2.0", "id": body["id"] ?? 0, "result": result]
        return FakeServer.Reply(body: String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }

    /// A stateful server: hands out a session id, refuses calls without it.
    private func statefulServer(sessions: @escaping () -> String = { "s1" }) {
        FakeServer.handle = { request, body in
            switch body["method"] as? String {
            case "initialize":
                var reply = Self.rpc(body, ["protocolVersion": MCPHTTPTransport.protocolVersion, "capabilities": [:]])
                reply.headers["Mcp-Session-Id"] = sessions()
                return reply
            case "notifications/initialized":
                return FakeServer.Reply(status: 202, body: "")
            case "tools/list":
                guard request.value(forHTTPHeaderField: "Mcp-Session-Id") == sessions() else {
                    return FakeServer.Reply(status: 400, body: #"{"error":"no valid session"}"#)
                }
                // Answered as an SSE stream, like most streamable-HTTP servers.
                let object: [String: Any] = ["jsonrpc": "2.0", "id": body["id"]!, "result": ["tools": [
                    ["name": "search", "description": "Search notes", "inputSchema": ["type": "object", "properties": ["q": ["type": "string"]]]],
                    ["name": "delete_all", "description": "Delete everything"],
                ]]]
                let json = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
                return FakeServer.Reply(headers: ["Content-Type": "text/event-stream"], body: "event: message\ndata: \(json)\n\n")
            case "tools/call":
                let params = body["params"] as? [String: Any] ?? [:]
                let q = (params["arguments"] as? [String: Any])?["q"] as? String ?? ""
                return Self.rpc(body, ["content": [["type": "text", "text": "found \(q)"]], "isError": false])
            default:
                return FakeServer.Reply(status: 404)
            }
        }
    }

    @MainActor
    private func store(_ servers: [MCPServerConfig] = [], oauth: MCPOAuthStore = .inMemory()) -> MCPStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = MCPStore(directory: dir, oauth: oauth, session: session)
        servers.forEach(store.add)
        return store
    }

    // MARK: Transport

    func testOneHandshakeThenToolsFromAnSSEReplyAndACall() async throws {
        statefulServer()
        let transport = try MCPHTTPTransport(server: MCPServerConfig(id: "notes", url: "https://mcp.example.com/mcp"), session: session)
        let tools = try await transport.listTools()
        XCTAssertEqual(tools.map(\.name), ["search", "delete_all"])
        XCTAssertEqual(tools[0].inputSchema, #"{"properties":{"q":{"type":"string"}},"type":"object"}"#)
        let result = try await transport.callTool("search", arguments: ["q": "Lisbon"])
        XCTAssertEqual(MCPResult.output(result).text, "found Lisbon")
        XCTAssertEqual(methods(), ["initialize", "notifications/initialized", "tools/list", "tools/call"], "one handshake")
        XCTAssertEqual(FakeServer.seen.last?.request.value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream")
    }

    func testAForgottenSessionIsAnsweredByOneFreshHandshake() async throws {
        let current = NSLock()
        nonisolated(unsafe) var id = "s1"
        statefulServer { current.withLock { id } }
        let transport = try MCPHTTPTransport(server: MCPServerConfig(id: "notes", url: "https://mcp.example.com/mcp"), session: session)
        _ = try await transport.listTools()
        current.withLock { id = "s2" } // the server restarted
        let tools = try await transport.listTools()
        XCTAssertEqual(tools.count, 2)
        XCTAssertEqual(methods().filter { $0 == "initialize" }.count, 2)
    }

    func testPlainHTTPOnlyOnTheLocalNetwork() {
        XCTAssertNil(MCPHTTPTransport.refusal(for: URL(string: "http://192.168.1.4:8080/mcp")!))
        XCTAssertNil(MCPHTTPTransport.refusal(for: URL(string: "https://mcp.example.com")!))
        XCTAssertNotNil(MCPHTTPTransport.refusal(for: URL(string: "http://mcp.example.com")!))
    }

    // MARK: OAuth

    @MainActor
    func testAnExpiredSignInIsRenewedAndTheCallRetried() async throws {
        let oauth = MCPOAuthStore.inMemory()
        oauth.save(MCPOAuthTokens(accessToken: "old", refreshToken: "r1", expiresAt: Date().addingTimeInterval(3600)), server: "cal")
        let config = MCPServerConfig(
            id: "cal", url: "https://mcp.example.com/mcp",
            oauth: MCPOAuthConfig(mode: "dynamic", clientId: "c1", authorizationEndpoint: "https://auth.example.com/a", tokenEndpoint: "https://auth.example.com/token")
        )
        let store = store([config], oauth: oauth)
        FakeServer.handle = { request, body in
            if request.url?.host() == "auth.example.com" {
                return FakeServer.Reply(body: #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#)
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer new" else {
                return FakeServer.Reply(status: 401, body: "")
            }
            if body["method"] as? String == "tools/list" { return Self.rpc(body, ["tools": [["name": "events"]]]) }
            return Self.rpc(body, [:])
        }
        let tools = try await store.refreshTools(server: "cal")
        XCTAssertEqual(tools.map(\.name), ["events"])
        XCTAssertEqual(oauth.tokens(server: "cal")?.refreshToken, "r2", "a rotated refresh token is kept")
        let form = FakeServer.seen.first { $0.request.url?.host() == "auth.example.com" }?.body["form"] as? String ?? ""
        XCTAssertTrue(form.contains("grant_type=refresh_token"))
        XCTAssertTrue(form.contains("resource=https%3A%2F%2Fmcp.example.com%2Fmcp"), "RFC 8707 resource on refresh")
    }

    func testDiscoveryRegistersDaypostAsItsOwnPublicClient() async throws {
        FakeServer.handle = { request, body in
            switch request.url?.path() {
            case "/mcp":
                return FakeServer.Reply(status: 401, headers: [
                    "WWW-Authenticate": #"Bearer error="invalid_token", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource""#,
                ])
            case "/.well-known/oauth-protected-resource":
                return FakeServer.Reply(body: #"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"]}"#)
            case "/.well-known/oauth-authorization-server":
                return FakeServer.Reply(body: #"{"issuer":"https://auth.example.com","authorization_endpoint":"https://auth.example.com/authorize","token_endpoint":"https://auth.example.com/token","registration_endpoint":"https://auth.example.com/register","code_challenge_methods_supported":["S256"]}"#)
            case "/register":
                return FakeServer.Reply(status: 201, body: #"{"client_id":"daypost-123"}"#)
            default:
                return FakeServer.Reply(status: 404)
            }
        }
        let clients = MCPOAuthStore.inMemory()
        let found = try await MCPOAuth.discover(serverURL: "https://mcp.example.com/mcp", clients: clients, session: session)
        XCTAssertEqual(found.config.clientId, "daypost-123")
        XCTAssertEqual(found.config.mode, "dynamic")
        XCTAssertEqual(found.config.redirectURI, MCPOAuth.defaultRedirectURI)
        let registration = FakeServer.seen.first { $0.request.url?.path() == "/register" }?.body
        XCTAssertEqual(registration?["client_name"] as? String, "Daypost")
        XCTAssertEqual(registration?["token_endpoint_auth_method"] as? String, "none")

        let again = try await MCPOAuth.discover(serverURL: "https://mcp.example.com/mcp", clients: clients, session: session)
        XCTAssertTrue(again.reusedCachedClient)
        XCTAssertEqual(FakeServer.seen.filter { $0.request.url?.path() == "/register" }.count, 1)

        let attempt = try MCPOAuth.start(found.config, serverURL: "https://mcp.example.com/mcp")
        let items = URLComponents(url: attempt.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
        XCTAssertEqual(items.first { $0.name == "resource" }?.value, "https://mcp.example.com/mcp")
        let state = items.first { $0.name == "state" }!.value!
        XCTAssertEqual(try MCPOAuth.code(from: URL(string: "daypost-mcp://oauth/callback?code=abc&state=\(state)")!, for: attempt), "abc")
        XCTAssertThrowsError(try MCPOAuth.code(from: URL(string: "daypost-mcp://oauth/callback?code=abc&state=other")!, for: attempt))
    }

    func testWWWAuthenticateParsing() {
        XCTAssertEqual(
            MCPOAuth.resourceMetadataURL(fromWWWAuthenticate: #"Bearer resource_metadata=https://x.example/meta, error="invalid""#),
            URL(string: "https://x.example/meta")
        )
        XCTAssertNil(MCPOAuth.resourceMetadataURL(fromWWWAuthenticate: "Bearer realm=x"))
    }

    // MARK: Import / store

    func testImportAcceptsTheThreeShapesAndExportRoundTrips() throws {
        let desktop = try MCPImport.parse(#"{"mcpServers":{"b":{"url":"https://b.example/mcp","disabled":true},"a":{"command":"npx","args":["x"],"handshakeTimeout":30}}}"#)
        XCTAssertEqual(desktop.map(\.id), ["a", "b"])
        XCTAssertFalse(desktop[1].enabled)
        XCTAssertEqual(desktop[0].startupTimeoutSeconds, 30)
        XCTAssertEqual(try MCPImport.parse(#"{"notes":{"url":"https://n.example"}}"#).map(\.id), ["notes"])
        XCTAssertEqual(try MCPImport.parse(#"{"url":"https://n.example"}"#).map(\.id), ["new-server"])
        XCTAssertThrowsError(try MCPImport.parse(#"{"x":1}"#))

        let exported = try XCTUnwrap(MCPImport.export(desktop[1]))
        XCTAssertEqual(try MCPImport.parse(exported).first?.url, "https://b.example/mcp")
        XCTAssertEqual(try MCPImport.parse(exported).first?.enabled, false)
    }

    @MainActor
    func testPermissionsSurviveARelaunchAndARename() throws {
        let oauth = MCPOAuthStore.inMemory()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = MCPStore(directory: dir, oauth: oauth, session: session)
        store.add(MCPServerConfig(id: "notes", url: "https://n.example/mcp"))
        store.setPermission(.allow, tool: "search", server: "notes")
        store.setPermission(.off, tool: "delete_all", server: "notes")
        oauth.save(MCPOAuthTokens(accessToken: "t"), server: "notes")

        var renamed = try XCTUnwrap(store.server("notes"))
        renamed.id = "my-notes"
        store.update(renamed, renamedFrom: "notes")

        let relaunched = MCPStore(directory: dir, oauth: oauth, session: session)
        XCTAssertEqual(relaunched.servers.map(\.id), ["my-notes"])
        XCTAssertEqual(relaunched.permission(tool: "search", server: "my-notes"), .allow)
        XCTAssertEqual(relaunched.permission(tool: "delete_all", server: "my-notes"), .off)
        XCTAssertEqual(relaunched.permission(tool: "other", server: "my-notes"), .ask)
        XCTAssertTrue(oauth.isAuthorized(server: "my-notes"))
        XCTAssertFalse(oauth.isAuthorized(server: "notes"))
    }

    // MARK: Consent

    @MainActor
    func testEachToolIsAskedAllowedOrRefusedAsTheUserSet() async throws {
        statefulServer()
        let store = store([MCPServerConfig(id: "notes", note: "My notes", url: "https://mcp.example.com/mcp")])
        store.setPermission(.allow, tool: "search", server: "notes")
        store.setPermission(.off, tool: "delete_all", server: "notes")
        let call = MCPCallTool(store: store)
        let list = MCPListToolsTool(store: store)

        XCTAssertEqual(list.spec.scope, .mcp)
        XCTAssertEqual(list.spec.effect, .read)
        XCTAssertTrue(list.spec.description.contains("- notes: My notes"))
        let listed = try await list.run(AssistantArguments(["server": "notes"]))
        XCTAssertTrue(listed.text.contains("search"))
        XCTAssertFalse(listed.text.contains("delete_all"), "a tool set to off is not offered")

        let search = AssistantArguments(["server": "notes", "tool": "search", "arguments": #"{"q":"Porto"}"#])
        let allowed = await call.needsConfirmation(search)
        XCTAssertFalse(allowed, "set to Allow: runs without asking")
        let ran = try await call.run(search)
        XCTAssertEqual(ran.text, "found Porto")

        let other = AssistantArguments(["server": "notes", "tool": "summarize", "arguments": "{}"])
        let asks = await call.needsConfirmation(other)
        XCTAssertTrue(asks, "anything not set is asked")
        let preview = await call.preview(AssistantArguments(["server": "notes", "tool": "search", "arguments": ["q": "x"]]))
        XCTAssertEqual(preview?.verb, "Run search on notes")
        XCTAssertNotNil(preview?.body)

        let refused = try await call.run(AssistantArguments(["server": "notes", "tool": "delete_all"]))
        XCTAssertTrue(refused.isError)
        XCTAssertFalse(methods().contains("tools/call") && FakeServer.seen.contains {
            (($0.body["params"] as? [String: Any])?["name"] as? String) == "delete_all"
        }, "never sent")

        let unusable = await call.preview(AssistantArguments(["server": "notes", "tool": "search", "arguments": "not json"]))
        XCTAssertNil(unusable)
    }
}
