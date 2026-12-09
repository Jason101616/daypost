import CryptoKit
import Foundation
import Security

/// A vendor's account sign-in, in the two standard shapes OpenMinis's sign-in
/// sheets use: a browser sign-in with PKCE (RFC 7636) and a device code
/// (RFC 8628), plus token refresh. Nothing here names a vendor's endpoints or
/// client: every address, client ID and scope comes from the build's
/// `Config/AIVendors.xcconfig`, filled in only with what a vendor issued to
/// Daypost. Without that, `DiaryAIVendorSignIn.configuration` is nil and the
/// row says "Sign-in coming soon".
public struct DiaryAIVendorOAuth: Sendable {
    public let configuration: DiaryAIVendorSignIn.Configuration
    private let session: URLSession

    public init(_ configuration: DiaryAIVendorSignIn.Configuration, session: URLSession = DiaryDraftService.privateSession) {
        self.configuration = configuration
        self.session = session
    }

    public enum Failure: Error, Equatable, Sendable {
        /// The address the browser came back to is not this sign-in's.
        case wrongCallback
        /// The person said no, or the vendor refused.
        case denied
        /// The code ran out before the person finished.
        case expired
        case server(Int)
        case unreadable
        case network(String)
    }

    // MARK: Browser sign-in with PKCE

    public struct BrowserAttempt: Equatable, Sendable {
        public let verifier: String
        public let state: String
        public let url: URL
    }

    public func startBrowser() throws -> BrowserAttempt {
        guard configuration.flow == .browser, let base = configuration.authorizationURL,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { throw Failure.unreadable }
        let verifier = DiaryOpenRouterSignIn.makeVerifier()
        let state = DiaryOpenRouterSignIn.makeVerifier()
        components.queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI),
            URLQueryItem(name: "scope", value: configuration.scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: DiaryOpenRouterSignIn.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ].filter { !($0.value ?? "").isEmpty }
        guard let url = components.url else { throw Failure.unreadable }
        return BrowserAttempt(verifier: verifier, state: state, url: url)
    }

    /// The code from the address the browser returned to. The state must be
    /// this attempt's, and the address this build's own redirect.
    public func code(from callback: URL, for attempt: BrowserAttempt) throws -> String {
        guard callback.absoluteString.hasPrefix(configuration.redirectURI),
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems
        else { throw Failure.wrongCallback }
        if items.contains(where: { $0.name == "error" }) { throw Failure.denied }
        guard items.first(where: { $0.name == "state" })?.value == attempt.state,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty
        else { throw Failure.wrongCallback }
        return code
    }

    public func exchange(code: String, for attempt: BrowserAttempt, now: Date = Date()) async throws -> DiaryAIVendorToken {
        try await token([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": configuration.redirectURI,
            "client_id": configuration.clientID,
            "code_verifier": attempt.verifier,
        ], now: now)
    }

    // MARK: Device code

    public struct DeviceCode: Equatable, Sendable {
        public var deviceCode: String
        public var userCode: String
        public var verificationURL: URL
        public var interval: Int
        public var expiresAt: Date
    }

    public func startDevice(now: Date = Date()) async throws -> DeviceCode {
        guard configuration.flow == .deviceCode, let url = configuration.authorizationURL else { throw Failure.unreadable }
        let data = try await post(url, ["client_id": configuration.clientID, "scope": configuration.scope])
        struct Reply: Decodable {
            var device_code: String
            var user_code: String
            var verification_uri: String?
            var verification_url: String?
            var verification_uri_complete: String?
            var interval: Int?
            var expires_in: Int?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let page = (reply.verification_uri_complete ?? reply.verification_uri ?? reply.verification_url).flatMap(URL.init),
              page.scheme == "https"
        else { throw Failure.unreadable }
        return DeviceCode(
            deviceCode: reply.device_code, userCode: reply.user_code, verificationURL: page,
            interval: max(reply.interval ?? 5, 1), expiresAt: now.addingTimeInterval(TimeInterval(reply.expires_in ?? 900))
        )
    }

    public enum Poll: Equatable, Sendable {
        case waiting
        /// The vendor asked to be asked less often: wait this many seconds.
        case slowDown(Int)
        case done(DiaryAIVendorToken)
    }

    /// One poll of the token endpoint while the person signs in elsewhere.
    public func poll(_ device: DeviceCode, now: Date = Date()) async throws -> Poll {
        guard now < device.expiresAt else { throw Failure.expired }
        do {
            return .done(try await token([
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                "device_code": device.deviceCode,
                "client_id": configuration.clientID,
            ], now: now))
        } catch let OAuthError.code(code) {
            switch code {
            case "authorization_pending": return .waiting
            case "slow_down": return .slowDown(device.interval + 5)
            case "expired_token": throw Failure.expired
            default: throw Failure.denied
            }
        }
    }

    // MARK: Refresh

    /// A fresh token from the refresh token, or the same one while it is good
    /// for another minute.
    public func refreshed(_ token: DiaryAIVendorToken, now: Date = Date()) async throws -> DiaryAIVendorToken {
        guard token.needsRefresh(at: now) else { return token }
        guard let refresh = token.refreshToken else { throw Failure.expired }
        var fresh = try await self.token(
            ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": configuration.clientID], now: now
        )
        // Vendors that keep the refresh token send none back.
        if fresh.refreshToken == nil { fresh.refreshToken = refresh }
        return fresh
    }

    // MARK: Requests

    private enum OAuthError: Error { case code(String) }

    private func token(_ form: [String: String], now: Date) async throws -> DiaryAIVendorToken {
        guard let url = configuration.tokenURL else { throw Failure.unreadable }
        let data = try await post(url, form)
        struct Reply: Decodable {
            var access_token: String
            var refresh_token: String?
            var expires_in: Int?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), !reply.access_token.isEmpty else {
            throw Failure.unreadable
        }
        return DiaryAIVendorToken(
            accessToken: reply.access_token, refreshToken: reply.refresh_token,
            expiresAt: reply.expires_in.map { now.addingTimeInterval(TimeInterval($0)) }
        )
    }

    /// `application/x-www-form-urlencoded`: everything but unreserved
    /// characters escaped, so `+`, `&` and `=` in a value stay in it.
    static func formEncoded(_ form: [String: String]) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
        return form.filter { !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\(escape($0.key))=\(escape($0.value))" }
            .joined(separator: "&")
    }

    /// A form POST that refuses redirects (the private session does) and
    /// turns an OAuth error reply into its code.
    private func post(_ url: URL, _ form: [String: String]) async throws -> Data {
        guard url.scheme == "https" else { throw Failure.unreadable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        request.setValue("application/json", forHTTPHeaderField: "accept")
        request.httpBody = Data(Self.formEncoded(form).utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw Failure.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return data }
        struct ErrorReply: Decodable { var error: String }
        if let code = (try? JSONDecoder().decode(ErrorReply.self, from: data))?.error { throw OAuthError.code(code) }
        throw Failure.server(status)
    }
}

/// What a sign-in leaves on the device.
public struct DiaryAIVendorToken: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    public func needsRefresh(at now: Date) -> Bool {
        expiresAt.map { $0.timeIntervalSince(now) < 60 } ?? false
    }
}

/// Sign-in tokens in this device's Keychain only: never synced, readable
/// after first unlock, one item per vendor.
public struct DiaryAIVendorTokenStore: Sendable {
    private let service: String
    private let memory: Memory?

    final class Memory: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: Data] = [:]
    }

    public init(service: String = "\(Bundle.main.bundleIdentifier ?? "LocalJournal").ai-signin") {
        self.service = service
        memory = nil
    }

    public static func inMemory() -> DiaryAIVendorTokenStore { DiaryAIVendorTokenStore(memory: Memory()) }

    private init(memory: Memory) {
        service = ""
        self.memory = memory
    }

    public func token(for vendor: DiaryAIVendorSignIn) -> DiaryAIVendorToken? {
        let data: Data?
        if let memory {
            data = memory.lock.withLock { memory.values[vendor.rawValue] }
        } else {
            var query = base(vendor)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            data = SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
        }
        return data.flatMap { try? JSONDecoder().decode(DiaryAIVendorToken.self, from: $0) }
    }

    public func save(_ token: DiaryAIVendorToken, for vendor: DiaryAIVendorSignIn) throws {
        let data = try JSONEncoder().encode(token)
        if let memory { return memory.lock.withLock { memory.values[vendor.rawValue] = data } }
        let query = base(vendor)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    public func remove(_ vendor: DiaryAIVendorSignIn) throws {
        if let memory { return memory.lock.withLock { memory.values[vendor.rawValue] = nil } }
        let status = SecItemDelete(base(vendor) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private func base(_ vendor: DiaryAIVendorSignIn) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: vendor.rawValue,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}
