import Foundation
import Security

/// OpenAI's public-client authorization for ChatGPT plan usage.
public struct DiaryChatGPTPlan: Sendable {
    private static let issuer = "https://auth.openai.com"
    private static let api = "https://api.openai.com/v1"
    private static let registration = "dynamic_agent_client"
    private static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    private let session: URLSession

    public init(session: URLSession = DiaryDraftService.privateSession) {
        self.session = session
    }

    public enum Failure: LocalizedError, Equatable {
        case canceled, invalidAuthorization, planNotGranted, noModels, sessionExpired, rejected(Int)

        public var errorDescription: String? {
            switch self {
            case .canceled: "ChatGPT authorization was canceled."
            case .invalidAuthorization: "ChatGPT authorization could not be verified. Please sign in again."
            case .planNotGranted: "This connection has no ChatGPT plan permission for Daypost."
            case .noModels: "ChatGPT returned no models for this account."
            case .sessionExpired: "Your ChatGPT session expired. Please sign in again."
            case let .rejected(status): "OpenAI could not complete the request (HTTP \(status))."
            }
        }
    }

    public struct Account: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        fileprivate let subject: String
        public let email: String?
        fileprivate var idToken: String?
        fileprivate var accessToken: String?
        fileprivate var refreshToken: String?
        fileprivate var expiresAt: Date?
        fileprivate var scopes: Set<String> = []

        public var isSignedIn: Bool { accessToken != nil }
        /// The bearer for OpenAI's API, only with ChatGPT plan permission.
        public var planBearer: String? { hasPlanPermission ? accessToken : nil }
        public var hasPlanPermission: Bool {
            isSignedIn && scopes.isSuperset(of: ["resource.invoke", "chatgpt.tokens.use.direct"])
        }

        public func signedOut() -> Self {
            var copy = self
            copy.idToken = nil
            copy.accessToken = nil
            copy.refreshToken = nil
            copy.expiresAt = nil
            copy.scopes = []
            return copy
        }
    }

    public struct Authorization: Sendable {
        public let url: URL
        public let state: String
        fileprivate let nonce: String
        fileprivate let verifier: String
        fileprivate let redirect: String
        fileprivate let account: Account?
    }

    public struct Model: Decodable, Identifiable, Sendable {
        public let slug: String
        public let displayName: String
        fileprivate let visibility: String
        public var id: String { slug }

        enum CodingKeys: String, CodingKey {
            case slug, visibility
            case displayName = "display_name"
        }
    }

    public func begin(port: UInt16, hostID: String, account: Account? = nil) -> Authorization {
        let verifier = DiaryOpenRouterSignIn.makeVerifier()
        let state = DiaryOpenRouterSignIn.makeVerifier()
        let nonce = DiaryOpenRouterSignIn.makeVerifier()
        let redirect = "http://127.0.0.1:\(port)/auth/callback"
        var parameters = [
            "client_id": account?.id ?? Self.registration, "ext_agent_host_id": hostID,
            "redirect_uri": redirect, "resource": Self.api, "response_type": "code",
            "scope": Self.scopes, "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": DiaryOpenRouterSignIn.challenge(for: verifier),
        ]
        if let account {
            parameters["id_token_hint"] = account.idToken
            parameters["login_hint"] = account.email
        } else {
            parameters["agent_name_hint"] = "Daypost"
        }
        let query = DiaryAIVendorOAuth.formEncoded(parameters)
        return Authorization(
            url: URL(string: "\(Self.issuer)/api/accounts/authorize?\(query)")!,
            state: state, nonce: nonce, verifier: verifier, redirect: redirect, account: account
        )
    }

    public func finish(_ callback: URL, authorization: Authorization) async throws -> Account {
        guard var parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.fragment == nil, let items = parts.queryItems
        else { throw Failure.invalidAuthorization }
        parts.query = nil
        guard parts.string == authorization.redirect else { throw Failure.invalidAuthorization }
        func value(_ name: String) -> String? {
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches[0].value : nil
        }
        guard value("state") == authorization.state else { throw Failure.invalidAuthorization }
        if items.contains(where: { $0.name == "error" }) { throw Failure.canceled }
        let callbackID = value("client_id")
        guard items.filter({ $0.name == "client_id" }).count <= 1,
              let id = authorization.account?.id ?? callbackID, id.hasPrefix("oaiapp_"),
              callbackID == nil || callbackID == id, let code = value("code"), !code.isEmpty
        else { throw Failure.invalidAuthorization }
        let reply = try await tokens([
            "grant_type": "authorization_code", "code": code, "client_id": id,
            "code_verifier": authorization.verifier, "redirect_uri": authorization.redirect, "resource": Self.api,
        ])
        guard let idToken = reply.id_token else { throw Failure.invalidAuthorization }
        let identity = try await identity(idToken, audience: id, nonce: authorization.nonce)
        guard authorization.account == nil || identity.sub == authorization.account?.subject else {
            throw Failure.invalidAuthorization
        }
        var account = Account(id: id, subject: identity.sub, email: identity.email, idToken: idToken)
        reply.apply(to: &account)
        return account
    }

    public func refreshed(_ account: Account) async throws -> Account {
        guard account.hasPlanPermission else { throw Failure.planNotGranted }
        if let expiry = account.expiresAt, expiry.timeIntervalSinceNow >= 60 { return account }
        guard let refresh = account.refreshToken else { throw Failure.sessionExpired }
        let reply: TokenReply
        do {
            reply = try await tokens([
                "grant_type": "refresh_token", "client_id": account.id, "refresh_token": refresh, "resource": Self.api,
            ])
        } catch Failure.rejected(400) {
            throw Failure.sessionExpired
        } catch Failure.rejected(401) {
            throw Failure.sessionExpired
        }
        var updated = account
        reply.apply(to: &updated)
        return updated
    }

    public func revoke(_ account: Account) async throws {
        guard let refresh = account.refreshToken else { return }
        let request = Self.formRequest("/api/accounts/oauth/revoke", [
            "token": refresh, "token_type_hint": "refresh_token", "client_id": account.id,
        ])
        _ = try await data(for: request)
    }

    public func models(_ account: Account) async throws -> [Model] {
        struct Catalog: Decodable { let models: [Model] }
        let request = try Self.apiRequest("/models", account: account)
        let models = try JSONDecoder().decode(Catalog.self, from: await data(for: request))
            .models.filter { $0.visibility == "list" && !$0.slug.isEmpty }
        guard !models.isEmpty else { throw Failure.noModels }
        return models
    }

    public func draft(prompt: DiaryDraftPrompt, model: String, account: Account) async throws -> DiaryDraft {
        var request = try Self.apiRequest("/responses", account: account)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "instructions": prompt.system,
            "input": [["role": "user", "content": prompt.user]],
            "store": false, "stream": true,
        ])
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
        try Self.check(response)
        for try await line in bytes.lines where line.hasPrefix("data:") {
            let event = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if let draft = try Self.completedEvent(event) { return draft }
        }
        throw DiaryDraftError.emptyResponse
    }

    static func completedEvent(_ event: String) throws -> DiaryDraft? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(event.utf8)) as? [String: Any] else { return nil }
        switch json["type"] as? String {
        case "response.completed", "response.incomplete":
            guard let response = json["response"] as? [String: Any] else { throw DiaryDraftError.emptyResponse }
            let draft = try OpenAIDiaryClient().parse(JSONSerialization.data(withJSONObject: response))
            guard !draft.text.isEmpty else { throw DiaryDraftError.emptyResponse }
            return draft
        case "response.failed", "error":
            throw DiaryDraftError.providerUnavailable
        default:
            return nil
        }
    }

    private static func apiRequest(_ path: String, account: Account) throws -> URLRequest {
        guard account.hasPlanPermission, let token = account.accessToken else { throw Failure.planNotGranted }
        var request = URLRequest(url: URL(string: api + path)!, timeoutInterval: 90)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private struct TokenReply: Decodable {
        let access_token: String
        let token_type: String
        let expires_in: Int
        let scope: String?
        let refresh_token: String?
        let id_token: String?

        func apply(to account: inout Account) {
            account.accessToken = access_token
            account.expiresAt = Date().addingTimeInterval(TimeInterval(expires_in))
            if let refresh_token { account.refreshToken = refresh_token }
            if let scope { account.scopes = Set(scope.split(whereSeparator: \.isWhitespace).map(String.init)) }
        }
    }

    private func tokens(_ form: [String: String]) async throws -> TokenReply {
        let request = Self.formRequest("/api/accounts/oauth/token", form)
        let reply = try JSONDecoder().decode(TokenReply.self, from: await data(for: request))
        guard reply.token_type.lowercased() == "bearer", !reply.access_token.isEmpty, reply.expires_in > 0,
              reply.access_token.unicodeScalars.allSatisfy({ (33..<127).contains($0.value) })
        else { throw Failure.invalidAuthorization }
        return reply
    }

    private static func formRequest(_ path: String, _ form: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: issuer + path)!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(DiaryAIVendorOAuth.formEncoded(form).utf8)
        return request
    }

    private func data(for request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        try Self.check(response)
        return data
    }

    private static func check(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure.rejected(status) }
    }

    private struct Identity: Decodable {
        let iss: String
        let aud: String
        let exp: Double
        let nonce: String
        let sub: String
        let email: String?
    }

    private func identity(_ token: String, audience: String, nonce: String) async throws -> Identity {
        struct Header: Decodable { let alg: String; let kid: String }
        struct Key: Decodable { let kid: String; let kty: String; let n: String?; let e: String? }
        struct KeySet: Decodable { let keys: [Key] }
        let sections = token.split(separator: ".", omittingEmptySubsequences: false)
        let decoder = JSONDecoder()
        guard sections.count == 3, let header = Self.base64URL(sections[0]), let body = Self.base64URL(sections[1]),
              let signature = Self.base64URL(sections[2]),
              let metadata = try? decoder.decode(Header.self, from: header), metadata.alg == "RS256"
        else { throw Failure.invalidAuthorization }
        let request = URLRequest(url: URL(string: Self.issuer + "/.well-known/jwks.json")!, timeoutInterval: 20)
        let keys = try decoder.decode(KeySet.self, from: await data(for: request))
        guard let jwk = keys.keys.first(where: { $0.kid == metadata.kid && $0.kty == "RSA" }),
              let n = jwk.n.flatMap({ Self.base64URL($0[...]) }), let e = jwk.e.flatMap({ Self.base64URL($0[...]) }),
              let key = SecKeyCreateWithData(Self.rsaPublicKey(modulus: n, exponent: e) as CFData, [
                  kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
              ] as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((sections[0] + "." + sections[1]).utf8) as CFData, signature as CFData, nil),
              let claims = try? decoder.decode(Identity.self, from: body),
              claims.iss == Self.issuer, claims.aud == audience, claims.nonce == nonce,
              claims.exp > Date().timeIntervalSince1970, !claims.sub.isEmpty
        else { throw Failure.invalidAuthorization }
        return claims
    }

    private static func base64URL(_ input: Substring) -> Data? {
        let standard = input.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4))
    }

    // Security.framework expects a PKCS#1 RSAPublicKey SEQUENCE of unsigned integers.
    private static func rsaPublicKey(modulus: Data, exponent: Data) -> Data {
        func element(_ tag: UInt8, _ value: Data) -> Data {
            if value.count < 128 { return Data([tag, UInt8(value.count)]) + value }
            let bytes = withUnsafeBytes(of: UInt64(value.count).bigEndian) { Data($0.drop(while: { $0 == 0 })) }
            return Data([tag, 0x80 | UInt8(bytes.count)]) + bytes + value
        }
        func integer(_ bytes: Data) -> Data {
            let value = Data(bytes.drop(while: { $0 == 0 }))
            return element(0x02, value.first.map { $0 < 0x80 } == true ? value : Data([0]) + value)
        }
        return element(0x30, integer(modulus) + integer(exponent))
    }
}

/// Keeps each issued client registration separate and coalesces rotating-token refreshes.
public actor DiaryChatGPTAccounts {
    private let plan: DiaryChatGPTPlan
    private let service: String
    private var refreshes: [String: Task<DiaryChatGPTPlan.Account, Error>] = [:]

    public init(service: String, plan: DiaryChatGPTPlan = DiaryChatGPTPlan()) {
        self.service = service
        self.plan = plan
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "registrations",
            kSecAttrSynchronizable as String: false,
        ]
    }

    public func accounts() throws -> [DiaryChatGPTPlan.Account] {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return try JSONDecoder().decode([DiaryChatGPTPlan.Account].self, from: data)
    }

    public func save(_ account: DiaryChatGPTPlan.Account) throws {
        var saved = try accounts()
        if let index = saved.firstIndex(where: { $0.id == account.id }) {
            guard saved[index].subject == account.subject else { throw DiaryChatGPTPlan.Failure.invalidAuthorization }
            saved[index] = account
        } else {
            saved.append(account)
        }
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(saved),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private func current(_ id: String) throws -> DiaryChatGPTPlan.Account {
        guard let account = try accounts().first(where: { $0.id == id }), account.isSignedIn else {
            throw DiaryChatGPTPlan.Failure.sessionExpired
        }
        return account
    }

    public func ready(_ id: String) async throws -> DiaryChatGPTPlan.Account {
        if let task = refreshes[id] { return try await task.value }
        let account = try current(id)
        let task = Task {
            let updated = try await plan.refreshed(account)
            guard try current(id) == account else { throw DiaryChatGPTPlan.Failure.sessionExpired }
            if updated != account { try save(updated) }
            return updated
        }
        refreshes[id] = task
        defer { refreshes[id] = nil }
        return try await task.value
    }

    /// Removes local credentials even if OpenAI's revocation endpoint cannot be reached.
    public func signOut(_ id: String) async throws {
        if let task = refreshes[id] { _ = try? await task.value }
        let account = try current(id)
        try save(account.signedOut())
        do {
            try await plan.revoke(account)
        } catch {
            try await Task.sleep(for: .seconds(1))
            try await plan.revoke(account)
        }
    }
}
