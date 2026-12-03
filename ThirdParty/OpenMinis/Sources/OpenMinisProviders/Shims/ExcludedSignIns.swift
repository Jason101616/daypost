// Written for Daypost. OpenMinis can sign in with consumer accounts by
// presenting itself as another company's app (Claude Code, Codex, Gemini CLI,
// Antigravity, Copilot, and the Grok and Kimi command-line tools). Daypost does
// not port those sign-ins. These stand-ins keep the upstream call sites
// compiling; every one of them reports "not signed in".
import Foundation

struct SignInNotOffered: LocalizedError {
    var errorDescription: String? { "This sign-in is not offered. Use an API key." }
}

struct ClaudeTokenStorage: Codable {
    var accessToken: String
    var refreshToken: String?
    var expireDate: Date?
    var lastRefresh: Date?
}

struct GeminiTokenStorage: Codable {
    var accessToken: String
    var refreshToken: String?
    var expireDate: Date?
    var lastRefresh: Date?
}

struct CodexTokenStorage: Codable {
    var accessToken: String
    var refreshToken: String?
    var idToken: String?
    var expireDate: Date?
    var lastRefresh: Date?
    var accountId: String?
    var planType: String?
}

struct XAITokenStorage: Codable {
    var accessToken: String
    var refreshToken: String?
    var idToken: String?
    var expireDate: Date?
    var lastRefresh: Date?
    var tokenEndpoint: String?
    var email: String?
    var displayName: String?
    var accountId: String?
}

final class ClaudeOAuthManager: Sendable {
    static let shared = ClaudeOAuthManager()
    static func loadLegacyToken() -> ClaudeTokenStorage? { nil }
    static func deleteLegacyToken() {}
    func validAccessToken(instanceId: String) async throws -> String { throw SignInNotOffered() }
}

@MainActor
final class CodexOAuthManager {
    static let shared = CodexOAuthManager()
    nonisolated static func loadLegacyToken() -> CodexTokenStorage? { nil }
    nonisolated static func deleteLegacyToken() {}
    nonisolated static func decodeJWTPayload(_ token: String) -> [String: Any]? { nil }
    func accountId(instanceId: String) -> String? { nil }
    func validAccessToken(instanceId: String) async throws -> String { throw SignInNotOffered() }
}

final class GeminiOAuthManager: Sendable {
    static let shared = GeminiOAuthManager()
    static let legacyEmailKey = "gemini.legacy.email"
    static let legacyProjectIDKey = "gemini.legacy.project"
    static func loadLegacyToken() -> GeminiTokenStorage? { nil }
    static func deleteLegacyToken() {}
    func gcpProjectID(instanceId: String) -> String? { nil }
    func discoverProjectIfNeeded(instanceId: String) async {}
    func validAccessToken(instanceId: String) async throws -> String { throw SignInNotOffered() }
}

final class AntigravityOAuthManager: Sendable {
    static let shared = AntigravityOAuthManager()
    func projectID(instanceId: String) -> String? { nil }
    func resolvedBaseURL(instanceId: String) -> String? { nil }
    func discoverProjectIfNeeded(instanceId: String) async {}
    func validAccessToken(instanceId: String) async throws -> String { throw SignInNotOffered() }
}

final class CopilotOAuthManager: Sendable {
    static let shared = CopilotOAuthManager()
    func validSessionToken(instanceId: String) async throws -> String { throw SignInNotOffered() }
}

final class XAIOAuthManager: Sendable {
    static let shared = XAIOAuthManager()
    func validAccessToken(instanceId: String) async throws -> String { throw SignInNotOffered() }
}

final class KimiOAuthManager: Sendable {
    static let shared = KimiOAuthManager()
    func validAccessToken(instanceId: String) async throws -> String { throw SignInNotOffered() }
}

enum CopilotConstants {
    static let isEnabled = false
    static let apiBaseURL = "https://api.githubcopilot.com"
    static let baseHeaders: [String: String] = [:]
    static func requestHeaders(isAgentTurn: Bool, hasImages: Bool) -> [String: String] { [:] }
    static func perRequestHeaders(forBody body: [String: Any]) -> [String: String] { [:] }
}

struct CopilotTokenStorage: Codable {
    var githubToken: String
}

enum AntigravityModelsAPI {
    static func fetchModelsBuiltIn() -> [LLMModel] { [] }
    static func fetchModels(oauthToken: String, projectID: String, forceRefresh: Bool = false) async throws -> [LLMModel] {
        throw SignInNotOffered()
    }
}

enum CopilotModelsAPI {
    static func fetchModels(sessionToken: String) async throws -> [LLMModel] { throw SignInNotOffered() }
}
