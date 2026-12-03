// Written for Daypost. OpenMinis features Daypost does not have (voice, chat
// history sync, sub-agents, the Antigravity provider). These stand-ins keep the
// upstream call sites compiling and do nothing.
import Foundation

struct VoiceProviderTemplate {
    var mockModels: [LLMModel] = []
    static func template(forBaseURL url: String?) -> VoiceProviderTemplate? { nil }
    static func mockEntries(for instance: ProviderInstance) -> [ModelEntry] { [] }
}

enum SystemVoiceProvider {
    static let builtinProviderId = "builtin-system-voice"
    static var providerInstance: ProviderInstance? { nil }
}

enum SystemVoiceCatalog {
    static func entry(forCompositeId id: String) -> ModelEntry? { nil }
}

actor ChatStore {
    static let shared = ChatStore()
    func markDirty(recordType: String, recordId: String, operation: String) {}
    func fetchMostUsedModelId(since: Date) -> String? { nil }
}

final class ProviderRowCredentialCache: Sendable {
    static let shared = ProviderRowCredentialCache()
    func invalidateAll() {}
}

final class SubAgentStore: Sendable {
    static let shared = SubAgentStore()
    func clearModelGroup(_ id: String) {}
}

struct KimiTokenStorage: Codable {
    var accessToken: String
}

/// Never constructed in Daypost: its sign-in is not offered.
final class AntigravityProvider: LLMProvider, @unchecked Sendable {
    let name = "Antigravity"
    var model: LLMModel
    var projectID: String?
    var activeBaseURL: String?

    init(oauthTokenProvider: @escaping @Sendable () async throws -> String, model: LLMModel) {
        self.model = model
    }

    func sendMessage(
        messages: [LLMMessage], systemPrompt: String?, maxTokens: Int, temperature: Double?
    ) async throws -> LLMResponse {
        throw SignInNotOffered()
    }

    func streamMessage(
        messages: [LLMMessage], systemPrompt: String?, maxTokens: Int, temperature: Double?
    ) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        throw SignInNotOffered()
    }
}

enum VisionGroupResolver {
    static func visionImagePathNote(linuxPath: String?) -> String? { nil }
    static func attachmentPlaceholder(linuxPath: String?) -> String { "[image]" }
}

enum VoiceProviderFactory {
    static func supportsVoice(for instance: ProviderInstance) -> Bool { false }
}
