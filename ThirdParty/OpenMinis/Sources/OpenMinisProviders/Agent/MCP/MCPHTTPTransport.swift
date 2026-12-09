// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) OpenMinis contributors. GPL-3.0; see ThirdParty/OpenMinis/LICENSE.
// Upstream path: src/ios/default_mount/usr/local/lib/minis-mcp-cli/transport/http.py
//
// [Daypost] Upstream runs this transport in Python inside the iSH guest and
// the agent reaches it through `minis-mcp-cli`. Daypost has no guest, so the
// same JSON-RPC 2.0 flow is translated line for line to Swift and runs in the
// app: initialize → notifications/initialized → tools/list / tools/call over
// the streamable-HTTP endpoint (one POST answered by JSON or by an SSE body),
// one handshake per transport, Mcp-Session-Id kept, a session error answered
// by one fresh handshake, an OAuth 401 by one refresh. Changes: no `$VAR`
// expansion (an iOS app has no environment to read), https required except for
// hosts on the local network, and the timeout is 2 minutes instead of 5.
import Foundation

/// Errors keep upstream's codes so messages read the same.
public struct MCPError: Error, LocalizedError, Equatable, Sendable {
    public enum Code: String, Sendable {
        case connection = "CONNECTION_ERROR"
        case timeout = "TIMEOUT"
        case parse = "PARSE_ERROR"
        case mcp = "MCP_ERROR"
        case authRequired = "AUTH_REQUIRED"
        case unsupported = "UNSUPPORTED"
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Answers the bearer token for an OAuth server; `forceRefresh` after a 401.
public typealias MCPAccessToken = @Sendable (_ forceRefresh: Bool) async throws -> String

public actor MCPHTTPTransport {
    public static let timeout: TimeInterval = 120
    public static let protocolVersion = "2025-06-18"

    let url: URL
    let headers: [String: String]
    let serverName: String
    private let accessToken: MCPAccessToken?
    private let session: URLSession
    private var nextID = 0
    private var sessionID: String?
    /// True once a handshake has completed for this transport. A stateful
    /// server rejects a second `initialize` with HTTP 400 "Server already
    /// initialized"; a stateless one never sets a session id yet still must
    /// not be re-initialized.
    private var initialized = false

    public init(server: MCPServerConfig, accessToken: MCPAccessToken? = nil, session: URLSession? = nil) throws {
        guard let raw = server.url, let url = URL(string: raw.trimmingCharacters(in: .whitespaces)) else {
            throw MCPError(.unsupported, "Server '\(server.id)' has no URL. Daypost connects to MCP servers over HTTP only.")
        }
        if let refusal = Self.refusal(for: url) { throw MCPError(.connection, refusal) }
        self.url = url
        headers = server.headers ?? [:]
        serverName = server.id
        self.accessToken = server.oauth == nil ? nil : accessToken
        self.session = session ?? Self.defaultSession
    }

    /// https anywhere; plain http only to this device or the local network.
    public static func refusal(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host(), !host.isEmpty else {
            return "The server URL is not valid."
        }
        if url.user != nil || url.password != nil { return "Put credentials in a header, not in the URL." }
        if scheme == "https" { return nil }
        if scheme == "http", WebFetchTool.isLocal(host.lowercased()) { return nil }
        return "Use an https URL (plain http only for servers on your own network)."
    }

    public static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        OpenMinisTransport.prepare(configuration)
        configuration.timeoutIntervalForRequest = timeout
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    // MARK: JSON-RPC

    private func post(_ method: String, params: [String: Any]? = nil, notify: Bool = false, oauthRetried: Bool = false) async throws -> Any? {
        var body: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if !notify {
            nextID += 1
            body["id"] = nextID
        }
        if let params { body["params"] = params }

        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        // Force the Streamable HTTP Accept and Content-Type whatever the user
        // configured: drop any case-variant of the two, keep the rest as typed.
        for (key, value) in headers where !["accept", "content-type"].contains(key.lowercased()) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let accessToken {
            request.setValue("Bearer \(try await accessToken(oauthRetried))", forHTTPHeaderField: "Authorization")
        }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw MCPError(.timeout, "request timed out after \(Int(Self.timeout))s")
        } catch let error as MCPError {
            throw error
        } catch {
            throw MCPError(.connection, error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw MCPError(.connection, "No HTTP response.") }
        if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty { sessionID = sid }
        // 401 on an OAuth server: refresh once and retry the same request.
        if http.statusCode == 401, accessToken != nil, !oauthRetried {
            return try await post(method, params: params, notify: notify, oauthRetried: true)
        }
        if http.statusCode == 401 {
            throw MCPError(.authRequired, "server '\(serverName)' needs you to sign in again in Me › Assistant › MCP Servers")
        }
        guard http.statusCode < 400 else {
            throw MCPError(.connection, "HTTP \(http.statusCode): \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
        if notify { return nil }
        let rpc = try Self.parseResponse(data, contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "")
        if let object = rpc as? [String: Any] {
            if let error = object["error"] {
                let message = (error as? [String: Any])?["message"] as? String
                throw MCPError(.mcp, message ?? Self.jsonText(error))
            }
            return object["result"]
        }
        return rpc
    }

    /// The JSON-RPC object from either a JSON body or an SSE stream (the last
    /// `data:` payload that parses).
    static func parseResponse(_ data: Data, contentType: String) throws -> Any {
        let text = String(decoding: data, as: UTF8.self)
        if contentType.lowercased().contains("text/event-stream") {
            var result: Any?
            for line in text.split(whereSeparator: \.isNewline) {
                let line = line.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if let parsed = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) { result = parsed }
            }
            guard let result else { throw MCPError(.parse, "no JSON-RPC payload in SSE stream") }
            return result
        }
        do {
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            throw MCPError(.parse, "invalid JSON response: \(error.localizedDescription)")
        }
    }

    // MARK: Session

    @discardableResult
    public func initialize() async throws -> [String: Any]? {
        let result = try await post("initialize", params: [
            "protocolVersion": Self.protocolVersion,
            "capabilities": [String: Any](),
            "clientInfo": ["name": "Daypost", "version": "1.0.0"],
        ])
        // MCP requires notifications/initialized after a successful init.
        _ = try? await post("notifications/initialized", notify: true)
        initialized = true
        return result as? [String: Any]
    }

    private func resetSession() {
        sessionID = nil
        initialized = false
    }

    /// True when the server's idea of the session disagrees with ours: a
    /// duplicate initialize refused, or a session it forgot.
    static func isSessionError(_ error: MCPError) -> Bool {
        let message = error.message.lowercased()
        return message.contains("already initialized") || message.contains("session")
    }

    /// Handshake once, and on a session error drop the session and retry
    /// once from a fresh handshake.
    private func withReconnect(_ call: () async throws -> Any?) async throws -> Any? {
        if !initialized { try await initialize() }
        do {
            return try await call()
        } catch let error as MCPError where Self.isSessionError(error) {
            resetSession()
            try await initialize()
            return try await call()
        }
    }

    public func listTools() async throws -> [MCPToolInfo] {
        let result = try await withReconnect { try await post("tools/list") }
        let tools = (result as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        return tools.compactMap { tool in
            guard let name = tool["name"] as? String else { return nil }
            return MCPToolInfo(
                name: name, description: tool["description"] as? String ?? "",
                inputSchema: tool["inputSchema"].map(Self.jsonText)
            )
        }
    }

    /// The raw `tools/call` result.
    public func callTool(_ tool: String, arguments: [String: Any]) async throws -> [String: Any] {
        let result = try await withReconnect {
            try await post("tools/call", params: ["name": tool, "arguments": arguments])
        }
        return result as? [String: Any] ?? [:]
    }

    /// Reachability via a fresh handshake, leaving no half-open session.
    public func ping() async throws {
        resetSession()
        try await initialize()
    }

    static func jsonText(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Result text

public enum MCPResult {
    /// A `tools/call` result as tool output: text parts joined, images kept,
    /// other parts (resources, audio) described, `isError` honoured.
    public static func output(_ result: [String: Any], maxChars: Int = 60_000) -> AssistantToolOutput {
        var texts: [String] = []
        var images: [AssistantImage] = []
        for part in result["content"] as? [[String: Any]] ?? [] {
            switch part["type"] as? String {
            case "text":
                texts.append(part["text"] as? String ?? "")
            case "image":
                if let base64 = part["data"] as? String, let data = Data(base64Encoded: base64) {
                    images.append(AssistantImage(data: data, mimeType: part["mimeType"] as? String ?? "image/png"))
                }
            case "resource":
                let resource = part["resource"] as? [String: Any] ?? [:]
                if let text = resource["text"] as? String {
                    texts.append(text)
                } else {
                    texts.append("[resource \(resource["uri"] as? String ?? "")]")
                }
            case "resource_link":
                texts.append("[link \(part["uri"] as? String ?? "") \(part["name"] as? String ?? "")]")
            case let other:
                texts.append("[\(other ?? "unknown") content]")
            }
        }
        if texts.isEmpty, let structured = result["structuredContent"] {
            texts.append(MCPHTTPTransport.jsonText(structured))
        }
        var text = texts.joined(separator: "\n")
        if text.count > maxChars { text = String(text.prefix(maxChars)) + "\n(Cut at \(maxChars) characters.)" }
        if text.isEmpty { text = images.isEmpty ? "(The tool returned nothing.)" : "(The tool returned \(images.count) image(s).)" }
        return AssistantToolOutput(text, images: images, isError: result["isError"] as? Bool ?? false)
    }
}
