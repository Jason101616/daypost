// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) OpenMinis contributors. GPL-3.0; see ThirdParty/OpenMinis/LICENSE.
// Upstream paths: src/ios/Agent/Session/MCPOAuthDiscovery.swift (RFC 9728 →
// RFC 8414 → RFC 7591 discovery and registration) and
// src/ios/Agent/Session/MCPOAuthController.swift (PKCE authorization, token
// exchange with the RFC 8707 resource, Keychain storage) and the refresh in
// minis-mcp-cli/transport/http.py.
//
// [Daypost] Changes from upstream: the browser step is handed to the app (an
// ASWebAuthenticationSession on a custom scheme; no loopback server), so this
// file has no UIKit; there is no guest "token bridge" file, the transport asks
// `accessToken` directly; registration names the client "Daypost". Dynamic
// registration makes a client of Daypost's own at each server: no other
// vendor's client ID is used.
import CryptoKit
import Foundation
import Security

public enum MCPOAuth {
    /// The redirect Daypost registers. A custom scheme, so the system browser
    /// sheet hands it back to the app.
    public static let defaultRedirectURI = "daypost-mcp://oauth/callback"

    public enum OAuthError: LocalizedError, Equatable {
        case badConfig(String)
        case dcrUnsupported(issuer: String)
        case notProtected
        case malformed(String)
        case registrationRejected(String)
        case network(String)
        case stateMismatch
        case denied(String)
        case exchangeFailed(String)

        public var errorDescription: String? {
            switch self {
            case let .badConfig(m), let .malformed(m), let .network(m), let .exchangeFailed(m): m
            case .dcrUnsupported: "This server does not let apps register themselves. Enter a client ID it gave you."
            case .notProtected: "This server did not ask for a sign-in. It may not need one."
            case let .registrationRejected(m): m
            case .stateMismatch: "The sign-in came back for a different request. Try again."
            case let .denied(m): "Sign-in was refused: \(m)"
            }
        }
    }

    // MARK: - Discovery (RFC 9728 → RFC 8414 → RFC 7591)

    struct ResourceMetadata: Decodable {
        var resource: String?
        var authorizationServers: [String]?
        enum CodingKeys: String, CodingKey {
            case resource
            case authorizationServers = "authorization_servers"
        }
    }

    struct ASMetadata: Decodable {
        var issuer: String?
        var authorizationEndpoint: String?
        var tokenEndpoint: String?
        var registrationEndpoint: String?
        var codeChallengeMethodsSupported: [String]?
        var scopesSupported: [String]?
        enum CodingKeys: String, CodingKey {
            case issuer
            case authorizationEndpoint = "authorization_endpoint"
            case tokenEndpoint = "token_endpoint"
            case registrationEndpoint = "registration_endpoint"
            case codeChallengeMethodsSupported = "code_challenge_methods_supported"
            case scopesSupported = "scopes_supported"
        }
    }

    /// Parse `resource_metadata="…"` out of a `WWW-Authenticate` header
    /// (RFC 9728 §5.1), tolerating parameter order and unquoted values.
    public static func resourceMetadataURL(fromWWWAuthenticate header: String) -> URL? {
        guard let range = header.range(of: "resource_metadata", options: .caseInsensitive) else { return nil }
        var rest = header[range.upperBound...].drop(while: { $0 == " " })
        guard rest.first == "=" else { return nil }
        rest = rest.dropFirst().drop(while: { $0 == " " })
        let value: String
        if rest.first == "\"" {
            let body = rest.dropFirst()
            guard let end = body.firstIndex(of: "\"") else { return nil }
            value = String(body[..<end])
        } else {
            value = String(rest.prefix(while: { $0 != "," && $0 != " " }))
        }
        return URL(string: value)
    }

    public struct Discovery: Equatable, Sendable {
        public var config: MCPOAuthConfig
        public var issuer: String
        public var reusedCachedClient: Bool
    }

    /// The whole chain for `serverURL`: an unauthenticated probe, the
    /// protected-resource metadata, the authorization server's metadata, and
    /// a registration (or the client registered earlier at that issuer).
    /// Throws `.dcrUnsupported` when the server has no registration endpoint:
    /// the form then asks for a client ID.
    public static func discover(
        serverURL: String, redirectURI: String = defaultRedirectURI,
        clients: MCPOAuthStore, session: URLSession = MCPHTTPTransport.defaultSession
    ) async throws -> Discovery {
        guard let mcpURL = URL(string: serverURL), MCPHTTPTransport.refusal(for: mcpURL) == nil else {
            throw OAuthError.malformed("The server URL is not valid.")
        }
        let resourceMetaURL = try await probeForResourceMetadata(mcpURL, session: session)
        let resourceMeta: ResourceMetadata = try await getJSON(resourceMetaURL, session: session)
        guard let asBase = resourceMeta.authorizationServers?.first, !asBase.isEmpty else {
            throw OAuthError.malformed("The server did not name an authorization server.")
        }
        let meta = try await fetchASMetadata(asBase: asBase, session: session)
        let issuer = meta.issuer ?? asBase
        guard let authEndpoint = meta.authorizationEndpoint, let tokenEndpoint = meta.tokenEndpoint else {
            throw OAuthError.malformed("The authorization server's metadata is incomplete.")
        }
        // PKCE S256 is mandatory under OAuth 2.1.
        if let methods = meta.codeChallengeMethodsSupported, !methods.contains("S256") {
            throw OAuthError.malformed("This authorization server does not support PKCE (S256), which is required.")
        }
        guard let registration = meta.registrationEndpoint, !registration.isEmpty else {
            throw OAuthError.dcrUnsupported(issuer: issuer)
        }
        var reused = false
        let clientID: String
        if let cached = clients.registeredClient(issuer: issuer, redirectURI: redirectURI) {
            clientID = cached
            reused = true
        } else {
            clientID = try await register(endpoint: registration, redirectURI: redirectURI, session: session)
            clients.rememberClient(clientID, issuer: issuer, redirectURI: redirectURI)
        }
        let config = MCPOAuthConfig(
            mode: "dynamic", clientId: clientID, authorizationEndpoint: authEndpoint, tokenEndpoint: tokenEndpoint,
            scopes: meta.scopesSupported.flatMap { $0.isEmpty ? nil : $0.joined(separator: " ") },
            redirectURI: redirectURI
        )
        return Discovery(config: config, issuer: issuer, reusedCachedClient: reused)
    }

    /// An unauthenticated initialize; a 401 is the expected answer. Falls back
    /// to the well-known path when the 401 has no usable header.
    static func probeForResourceMetadata(_ mcpURL: URL, session: URLSession) async throws -> URL {
        var request = URLRequest(url: mcpURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        let response: URLResponse
        do {
            (_, response) = try await session.data(for: request)
        } catch {
            throw OAuthError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw OAuthError.malformed("The server gave an unexpected response.")
        }
        guard http.statusCode == 401 || http.statusCode == 403 else { throw OAuthError.notProtected }
        if let url = resourceMetadataURL(fromWWWAuthenticate: http.value(forHTTPHeaderField: "WWW-Authenticate") ?? "") {
            return url
        }
        guard var components = URLComponents(url: mcpURL, resolvingAgainstBaseURL: false) else {
            throw OAuthError.malformed("The server URL is not valid.")
        }
        components.path = "/.well-known/oauth-protected-resource"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw OAuthError.malformed("The server URL is not valid.") }
        return url
    }

    /// RFC 8414 path first, OIDC discovery second.
    static func fetchASMetadata(asBase: String, session: URLSession) async throws -> ASMetadata {
        guard var components = URLComponents(string: asBase) else {
            throw OAuthError.malformed("The authorization server URL is not valid.")
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.query = nil
        components.fragment = nil
        for suffix in ["/.well-known/oauth-authorization-server", "/.well-known/openid-configuration"] {
            components.path = basePath + suffix
            guard let url = components.url else { continue }
            if let meta: ASMetadata = try? await getJSON(url, session: session) { return meta }
        }
        throw OAuthError.malformed("Could not read the authorization server's metadata.")
    }

    /// RFC 7591, as a public client: an app cannot keep a secret; PKCE
    /// protects the exchange.
    static func register(endpoint: String, redirectURI: String, session: URLSession) async throws -> String {
        guard let url = URL(string: endpoint), url.scheme == "https" || MCPHTTPTransport.refusal(for: url) == nil else {
            throw OAuthError.malformed("The registration endpoint is not valid.")
        }
        let body: [String: Any] = [
            "redirect_uris": [redirectURI],
            "client_name": "Daypost",
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ]
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw OAuthError.network(error.localizedDescription)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...201).contains(code) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let detail = (object?["error_description"] as? String) ?? (object?["error"] as? String)
            throw OAuthError.registrationRejected(detail ?? "The authorization server refused the registration (HTTP \(code)).")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientID = object["client_id"] as? String, !clientID.isEmpty
        else { throw OAuthError.malformed("The registration response could not be read.") }
        return clientID
    }

    static func getJSON<T: Decodable>(_ url: URL, session: URLSession) async throws -> T {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw OAuthError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw OAuthError.malformed("\(url.host() ?? "The server") answered HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw OAuthError.malformed("Could not read \(url.lastPathComponent).")
        }
    }

    // MARK: - Authorization (PKCE, RFC 8707 resource)

    public struct Attempt: Equatable, Sendable {
        public let url: URL
        public let redirectURI: String
        public let callbackScheme: String
        let verifier: String
        let state: String
        let resource: String?
    }

    /// The MCP server's canonical URI (RFC 8707): scheme and host lowercased,
    /// no fragment, no trailing slash.
    public static func canonicalResourceURI(_ raw: String?) -> String? {
        guard let raw, var components = URLComponents(string: raw.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme, let host = components.host
        else { return nil }
        components.scheme = scheme.lowercased()
        components.host = host.lowercased()
        components.fragment = nil
        var text = components.string ?? raw
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    public static func start(_ oauth: MCPOAuthConfig, serverURL: String?) throws -> Attempt {
        guard !oauth.clientId.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw OAuthError.badConfig("Client ID is required.")
        }
        guard let authBase = URL(string: oauth.authorizationEndpoint), authBase.scheme == "https" else {
            throw OAuthError.badConfig("Authorization Endpoint must be a valid https URL.")
        }
        guard URL(string: oauth.tokenEndpoint)?.scheme == "https" else {
            throw OAuthError.badConfig("Token Endpoint must be a valid https URL.")
        }
        let redirect = oauth.redirectURI.flatMap { $0.isEmpty ? nil : $0 } ?? defaultRedirectURI
        guard let scheme = URL(string: redirect)?.scheme?.lowercased(), scheme != "http", scheme != "https" else {
            throw OAuthError.badConfig("The Redirect URI must use an app scheme, such as \(defaultRedirectURI).")
        }
        let verifier = randomURLSafe(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let state = randomURLSafe(24)
        let resource = canonicalResourceURI(serverURL)

        var components = URLComponents(url: authBase, resolvingAgainstBaseURL: false)!
        var items = components.queryItems ?? []
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: oauth.clientId),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            // Ask for a refresh token where the provider supports these hints.
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        if let resource { items.append(URLQueryItem(name: "resource", value: resource)) }
        if let scopes = oauth.scopes?.trimmingCharacters(in: .whitespaces), !scopes.isEmpty {
            items.append(URLQueryItem(name: "scope", value: scopes))
        }
        components.queryItems = items
        guard let url = components.url else { throw OAuthError.badConfig("Could not build the authorization URL.") }
        return Attempt(url: url, redirectURI: redirect, callbackScheme: scheme, verifier: verifier, state: state, resource: resource)
    }

    /// The code from the address the browser returned to.
    public static func code(from callback: URL, for attempt: Attempt) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = items.first(where: { $0.name == "error" })?.value {
            throw OAuthError.denied(items.first(where: { $0.name == "error_description" })?.value ?? error)
        }
        guard items.first(where: { $0.name == "state" })?.value == attempt.state else { throw OAuthError.stateMismatch }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw OAuthError.malformed("The sign-in returned no code.")
        }
        return code
    }

    public static func exchange(
        code: String, attempt: Attempt, oauth: MCPOAuthConfig, clientSecret: String?,
        session: URLSession = MCPHTTPTransport.defaultSession, now: Date = Date()
    ) async throws -> MCPOAuthTokens {
        var form = [
            "grant_type": "authorization_code", "code": code, "redirect_uri": attempt.redirectURI,
            "client_id": oauth.clientId, "code_verifier": attempt.verifier,
        ]
        if let clientSecret, !clientSecret.isEmpty { form["client_secret"] = clientSecret }
        if let resource = attempt.resource { form["resource"] = resource }
        return try await token(form, endpoint: oauth.tokenEndpoint, previous: nil, session: session, now: now)
    }

    /// A refresh_token grant. Providers that rotate refresh tokens send a new one.
    public static func refresh(
        _ tokens: MCPOAuthTokens, oauth: MCPOAuthConfig, clientSecret: String?, serverURL: String?,
        session: URLSession = MCPHTTPTransport.defaultSession, now: Date = Date()
    ) async throws -> MCPOAuthTokens {
        guard let refresh = tokens.refreshToken else { throw OAuthError.exchangeFailed("No refresh token.") }
        var form = ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": oauth.clientId]
        if let clientSecret, !clientSecret.isEmpty { form["client_secret"] = clientSecret }
        if let resource = canonicalResourceURI(serverURL) { form["resource"] = resource }
        return try await token(form, endpoint: oauth.tokenEndpoint, previous: tokens, session: session, now: now)
    }

    private static func token(
        _ form: [String: String], endpoint: String, previous: MCPOAuthTokens?, session: URLSession, now: Date
    ) async throws -> MCPOAuthTokens {
        guard let url = URL(string: endpoint), url.scheme == "https" else {
            throw OAuthError.badConfig("Token Endpoint must be a valid https URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(formEncoded(form).utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw OAuthError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode < 400 else {
            throw OAuthError.exchangeFailed("Token exchange failed: \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty
        else { throw OAuthError.exchangeFailed("The token endpoint returned no access_token.") }
        let expiresIn = (object["expires_in"] as? NSNumber)?.doubleValue ?? 0
        return MCPOAuthTokens(
            accessToken: access,
            refreshToken: object["refresh_token"] as? String ?? previous?.refreshToken,
            expiresAt: expiresIn > 0 ? now.addingTimeInterval(expiresIn) : nil
        )
    }

    static func formEncoded(_ form: [String: String]) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")" }
            .joined(separator: "&")
    }

    static func randomURLSafe(_ length: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "").prefix(length).description
    }
}

public struct MCPOAuthTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    /// Refreshed 60 s early, like upstream.
    public func expired(at now: Date) -> Bool {
        expiresAt.map { now > $0.addingTimeInterval(-60) } ?? false
    }
}

/// Tokens, client secrets and header values in iCloud Keychain
/// (synchronizable, end-to-end encrypted, so the user's other devices can use
/// a synced server), and the clients registered at each issuer.
public final class MCPOAuthStore: @unchecked Sendable {
    private let service: String
    private let memory: NSMutableDictionary?
    private let lock = NSLock()
    private let defaults: UserDefaults

    public init(service: String = "\(Bundle.main.bundleIdentifier ?? "LocalJournal").mcp-oauth", defaults: UserDefaults = .standard) {
        self.service = service
        memory = nil
        self.defaults = defaults
    }

    private init(memory: NSMutableDictionary, defaults: UserDefaults) {
        service = ""
        self.memory = memory
        self.defaults = defaults
    }

    public static func inMemory() -> MCPOAuthStore {
        let suite = "mcp-oauth-test-\(UUID().uuidString)"
        return MCPOAuthStore(memory: NSMutableDictionary(), defaults: UserDefaults(suiteName: suite)!)
    }

    // Tokens

    public func tokens(server: String) -> MCPOAuthTokens? {
        get("\(server)#tokens").flatMap { try? JSONDecoder().decode(MCPOAuthTokens.self, from: $0) }
    }

    public func save(_ tokens: MCPOAuthTokens, server: String) {
        if let data = try? JSONEncoder().encode(tokens) { set(data, "\(server)#tokens") }
    }

    public func isAuthorized(server: String) -> Bool { tokens(server: server) != nil }

    public func signOut(server: String) { delete("\(server)#tokens") }

    /// Everything for a server that is removed.
    public func purge(server: String, headers: [String] = []) {
        delete("\(server)#tokens")
        delete("\(server)#secret")
        for name in headers { delete("\(server)#header#\(name)") }
    }

    // Header values (API keys) [Daypost]

    public func header(name: String, server: String) -> String? {
        get("\(server)#header#\(name)").map { String(decoding: $0, as: UTF8.self) }
    }

    public func setHeader(_ value: String, name: String, server: String) {
        guard header(name: name, server: server) != value else { return }
        set(Data(value.utf8), "\(server)#header#\(name)")
    }

    public func clientSecret(server: String) -> String? {
        get("\(server)#secret").map { String(decoding: $0, as: UTF8.self) }
    }

    public func setClientSecret(_ secret: String?, server: String) {
        if let secret, !secret.isEmpty { set(Data(secret.utf8), "\(server)#secret") } else { delete("\(server)#secret") }
    }

    // Registered clients (not secret: public clients)

    private static let clientsKey = "mcp.oauth.dcr.clients.v1"

    func registeredClient(issuer: String, redirectURI: String) -> String? {
        (defaults.dictionary(forKey: Self.clientsKey) as? [String: String])?["\(issuer) \(redirectURI)"]
    }

    func rememberClient(_ id: String, issuer: String, redirectURI: String) {
        var all = (defaults.dictionary(forKey: Self.clientsKey) as? [String: String]) ?? [:]
        all["\(issuer) \(redirectURI)"] = id
        defaults.set(all, forKey: Self.clientsKey)
    }

    // Keychain

    private func get(_ account: String) -> Data? {
        if let memory { return lock.withLock { memory[account] as? Data } }
        var query = base(account)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
    }

    private func set(_ data: Data, _ account: String) {
        if let memory { return lock.withLock { memory[account] = data } }
        // An older device-only item is replaced by a synchronizable one.
        delete(account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(base(account).merging(attributes) { _, new in new } as CFDictionary, nil)
    }

    private func delete(_ account: String) {
        if let memory { return lock.withLock { memory.removeObject(forKey: account) } }
        var query = base(account)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        SecItemDelete(query as CFDictionary)
    }

    private func base(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}
