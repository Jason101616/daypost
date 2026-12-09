// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) OpenMinis contributors. GPL-3.0; see ThirdParty/OpenMinis/LICENSE.
// Upstream path: src/ios/Agent/Session/MCPStore.swift (MCPServerConfig,
// parseImport, serverConfig, exportServerJSON) and MCPOAuthController.swift
// (MCPOAuthConfig).
//
// [Daypost] Changes from upstream: Sendable, public; the STDIO fields are kept
// so an import or export never drops them, but Daypost has no guest shell to
// run them; `toolPermissions` is Daypost's per-tool consent (upstream's CLI
// has none: the guest runs whatever the agent asks).
import Foundation

/// One MCP server entry. `id` is the server name (the key under `mcpServers`).
/// HTTP transport uses url+headers; STDIO uses command+args+env.
public struct MCPServerConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var note: String?
    public var enabled: Bool
    /// Epoch seconds when this server was first added. Drives the prompt order
    /// (newest first).
    public var createdAt: Double?
    public var updatedAt: Double?
    // HTTP transport
    public var url: String?
    public var headers: [String: String]?
    /// Non-secret OAuth config. Tokens live in this device's Keychain.
    public var oauth: MCPOAuthConfig?
    // STDIO transport (kept for round-trips; not run by Daypost)
    public var command: String?
    public var args: [String]?
    public var env: [String: String]?
    public var startupTimeoutSeconds: Int?
    /// [Daypost] Per-tool consent. A tool missing here is asked every time.
    public var toolPermissions: [String: MCPToolPermission]?

    public init(
        id: String, note: String? = nil, enabled: Bool = true, createdAt: Double? = nil, updatedAt: Double? = nil,
        url: String? = nil, headers: [String: String]? = nil, oauth: MCPOAuthConfig? = nil,
        command: String? = nil, args: [String]? = nil, env: [String: String]? = nil,
        startupTimeoutSeconds: Int? = nil, toolPermissions: [String: MCPToolPermission]? = nil
    ) {
        self.id = id
        self.note = note
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.url = url
        self.headers = headers
        self.oauth = oauth
        self.command = command
        self.args = args
        self.env = env
        self.startupTimeoutSeconds = startupTimeoutSeconds
        self.toolPermissions = toolPermissions
    }

    public var isHTTP: Bool { !(url?.isEmpty ?? true) }
    public var isSTDIO: Bool { !(command?.isEmpty ?? true) }

    /// Human-readable transport target for list rows ("https://…" or "npx …").
    public var transportSummary: String {
        if isHTTP { return url ?? "" }
        if isSTDIO {
            let argStr = (args ?? []).joined(separator: " ")
            return argStr.isEmpty ? (command ?? "") : "\(command ?? "") \(argStr)"
        }
        return ""
    }

    /// [Daypost]
    public func permission(for tool: String) -> MCPToolPermission {
        toolPermissions?[tool] ?? .ask
    }
}

/// [Daypost] What the Assistant may do with one remote tool.
public enum MCPToolPermission: String, Codable, CaseIterable, Hashable, Sendable {
    /// Show the call and its arguments, and wait for Allow.
    case ask
    /// Run without asking.
    case allow
    /// Never offered; a call is refused.
    case off
}

/// Non-secret OAuth config stored inside servers.json.
public struct MCPOAuthConfig: Codable, Hashable, Sendable {
    /// "static" = user-supplied client ID; "dynamic" = discovered and
    /// registered (RFC 7591) by Daypost itself.
    public var mode: String = "static"
    public var clientId: String = ""
    public var authorizationEndpoint: String = ""
    public var tokenEndpoint: String = ""
    /// Space-separated scopes.
    public var scopes: String?
    /// Custom redirect URI. Default `MCPOAuth.defaultRedirectURI`.
    public var redirectURI: String?

    public init(
        mode: String = "static", clientId: String = "", authorizationEndpoint: String = "", tokenEndpoint: String = "",
        scopes: String? = nil, redirectURI: String? = nil
    ) {
        self.mode = mode
        self.clientId = clientId
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.scopes = scopes
        self.redirectURI = redirectURI
    }
}

/// One tool a server lists.
public struct MCPToolInfo: Codable, Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let description: String
    /// The tool's `inputSchema`, as JSON text, shown to the model by
    /// `mcp_list_tools`.
    public let inputSchema: String?

    public init(name: String, description: String, inputSchema: String? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

// MARK: - Import / export

public enum MCPImport {
    public enum ImportError: LocalizedError, Equatable {
        case empty, unparseable, noServers

        public var errorDescription: String? {
            switch self {
            case .empty: "Paste a JSON configuration."
            case .unparseable: "That is not valid JSON."
            case .noServers: "No MCP servers were found in that JSON."
            }
        }
    }

    /// Three accepted shapes (upstream's): `{"mcpServers": {name: entry}}`
    /// (Claude Desktop), `{name: entry}`, or a single entry.
    public static func parse(_ text: String) throws -> [MCPServerConfig] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.empty }
        guard let data = trimmed.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ImportError.unparseable
        }

        var result: [MCPServerConfig] = []
        if let wrapped = root["mcpServers"] as? [String: Any] {
            for (name, value) in wrapped {
                if let obj = value as? [String: Any] { result.append(serverConfig(name: name, from: obj)) }
            }
        } else if root["command"] != nil || root["url"] != nil {
            result.append(serverConfig(name: root["name"] as? String ?? "new-server", from: root))
        } else {
            for (name, value) in root {
                if let obj = value as? [String: Any], obj["command"] != nil || obj["url"] != nil {
                    result.append(serverConfig(name: name, from: obj))
                }
            }
        }
        guard !result.isEmpty else { throw ImportError.noServers }
        return result.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    static func serverConfig(name: String, from obj: [String: Any]) -> MCPServerConfig {
        // `disabled: true` → enabled: false; otherwise honour `enabled` (default true).
        let enabled: Bool
        if let disabled = obj["disabled"] as? Bool {
            enabled = !disabled
        } else {
            enabled = (obj["enabled"] as? Bool) ?? true
        }
        // Upstream's "type" / "transport" hints ("http", "sse",
        // "streamable-http") need no field: a url means HTTP.
        return MCPServerConfig(
            id: name,
            note: obj["note"] as? String,
            enabled: enabled,
            url: obj["url"] as? String,
            headers: obj["headers"] as? [String: String],
            oauth: oauthConfig(from: obj["oauth"] as? [String: Any]),
            command: obj["command"] as? String,
            args: obj["args"] as? [String],
            env: obj["env"] as? [String: String],
            startupTimeoutSeconds: startupTimeout(from: obj)
        )
    }

    static func oauthConfig(from obj: [String: Any]?) -> MCPOAuthConfig? {
        guard let obj else { return nil }
        return MCPOAuthConfig(
            mode: obj["mode"] as? String ?? "static",
            clientId: obj["clientId"] as? String ?? "",
            authorizationEndpoint: obj["authorizationEndpoint"] as? String ?? "",
            tokenEndpoint: obj["tokenEndpoint"] as? String ?? "",
            scopes: obj["scopes"] as? String,
            redirectURI: obj["redirectURI"] as? String
        )
    }

    /// Same priority as the upstream CLI: the primary field, then aliases.
    private static let startupTimeoutKeys = [
        "startupTimeoutSeconds", "startup_timeout_sec", "startupTimeout",
        "handshakeTimeout", "initializeTimeout",
    ]

    static func startupTimeout(from obj: [String: Any]) -> Int? {
        for key in startupTimeoutKeys {
            guard let raw = obj[key] else { continue }
            if let n = raw as? NSNumber { return n.intValue }
            if let s = raw as? String, let n = Int(s) { return n }
        }
        return nil
    }

    /// One server as `{"mcpServers": {name: entry}}`, ready to paste into
    /// another client. Header values are included: the user asked to copy.
    public static func export(_ server: MCPServerConfig) -> String? {
        var entry: [String: Any] = [:]
        if let v = server.url { entry["url"] = v }
        if let v = server.headers, !v.isEmpty { entry["headers"] = v }
        if let v = server.command { entry["command"] = v }
        if let v = server.args, !v.isEmpty { entry["args"] = v }
        if let v = server.env, !v.isEmpty { entry["env"] = v }
        if let v = server.note, !v.isEmpty { entry["note"] = v }
        if let v = server.startupTimeoutSeconds { entry["startupTimeoutSeconds"] = v }
        if let o = server.oauth {
            var oauth: [String: Any] = [
                "mode": o.mode, "clientId": o.clientId,
                "authorizationEndpoint": o.authorizationEndpoint, "tokenEndpoint": o.tokenEndpoint,
            ]
            if let s = o.scopes { oauth["scopes"] = s }
            if let r = o.redirectURI { oauth["redirectURI"] = r }
            entry["oauth"] = oauth
        }
        if !server.enabled { entry["disabled"] = true }
        let root: [String: Any] = ["mcpServers": [server.id: entry]]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
