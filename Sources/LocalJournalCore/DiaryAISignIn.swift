import CryptoKit
import Foundation

/// OpenRouter's own sign-in for third-party apps (OAuth with PKCE, no client
/// ID), in its copy-and-paste form: the person signs in in the browser,
/// OpenRouter shows a code, and the code is exchanged for a key of their own.
/// https://openrouter.ai/docs/use-cases/oauth-pkce
public struct DiaryOpenRouterSignIn: Sendable {
    public let verifier: String

    public init(verifier: String = DiaryOpenRouterSignIn.makeVerifier()) {
        self.verifier = verifier
    }

    public static func makeVerifier() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Without a callback address OpenRouter shows the code on screen.
    public var authorizationURL: URL {
        var components = URLComponents(string: "https://openrouter.ai/auth")!
        components.queryItems = [
            URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "key_label", value: "Daypost"),
        ]
        return components.url!
    }

    /// The key OpenRouter made for this sign-in.
    public func exchange(code: String, session: URLSession = DiaryDraftService.privateSession) async throws -> String {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { throw DiaryDraftError.missingKey }
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/auth/keys")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["code": code, "code_verifier": verifier, "code_challenge_method": "S256"],
            options: [.sortedKeys]
        )
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw DiaryDraftError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw status >= 500 ? DiaryDraftError.providerUnavailable : DiaryDraftError.invalidKey
        }
        struct Reply: Decodable { var key: String }
        guard let key = (try? JSONDecoder().decode(Reply.self, from: data))?.key, !key.isEmpty else {
            throw DiaryDraftError.emptyResponse
        }
        return key
    }
}

/// Account sign-ins that need the vendor's permission. Each is off until a
/// build supplies a client ID the vendor issued to Daypost; no other app's ID
/// is ever used. See `Config/AIVendors.xcconfig.example`.
public enum DiaryAIVendorSignIn: String, CaseIterable, Identifiable, Sendable {
    case claude, chatGPT, google, copilot, antigravity, xAI, kimi

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: "Claude account"
        case .chatGPT: "ChatGPT account"
        case .google: "Google account (Gemini)"
        case .copilot: "GitHub Copilot"
        case .antigravity: "Google Antigravity"
        case .xAI: "xAI account (Grok)"
        case .kimi: "Kimi account"
        }
    }

    /// Where to go meanwhile with an API key. Nil when the vendor has none here.
    public var apiKeyProvider: DiaryAIProvider? {
        switch self {
        case .claude: .anthropic
        case .chatGPT: .openAI
        case .google, .antigravity: .gemini
        case .copilot: nil
        case .xAI: .xAI
        case .kimi: .kimi
        }
    }

    /// The Info.plist key holding
    /// `enabled|client id|redirect URI|authorize or device URL|token URL|scope`.
    public var configurationKey: String { "AIVendorSignIn_\(rawValue)" }

    public struct Configuration: Equatable, Sendable {
        public enum Flow: Equatable, Sendable {
            /// The vendor's page in a browser, back to `redirectURI` with a code.
            case browser
            /// A code the person types on the vendor's page; the app polls.
            case deviceCode
        }

        public var clientID: String
        public var redirectURI: String
        /// The authorize page for `browser`, the device-code endpoint for `deviceCode`.
        public var authorizationURL: URL?
        public var tokenURL: URL?
        public var scope: String

        /// No redirect means a device code.
        public var flow: Flow { redirectURI.isEmpty ? .deviceCode : .browser }

        public init(clientID: String, redirectURI: String, authorizationURL: URL? = nil, tokenURL: URL? = nil, scope: String = "") {
            self.clientID = clientID
            self.redirectURI = redirectURI
            self.authorizationURL = authorizationURL
            self.tokenURL = tokenURL
            self.scope = scope
        }
    }

    /// Nil unless the flag is on and the build supplies a client ID and the
    /// vendor's https sign-in and token addresses. Nothing is built in.
    public func configuration(in info: [String: Any]) -> Configuration? {
        let parts = (info[configurationKey] as? String ?? "")
            .split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 6, parts[0].uppercased() == "YES", !parts[1].isEmpty,
              let authorize = URL(string: parts[3]), authorize.scheme == "https", authorize.host() != nil,
              let token = URL(string: parts[4]), token.scheme == "https", token.host() != nil
        else { return nil }
        return Configuration(
            clientID: parts[1], redirectURI: parts[2], authorizationURL: authorize, tokenURL: token,
            scope: parts[5...].joined(separator: "|")
        )
    }
}
