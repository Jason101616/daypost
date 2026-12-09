// Written for Daypost. Opens one streamed, tool-using reply on a connection
// through the ported agent providers.
import Foundation

protocol AssistantModelClient: Sendable {
    func stream(
        connection: OpenMinisConnection, seesImages: Bool,
        messages: [AgentMessage], system: String, tools: [AgentToolDefinition], maxTokens: Int
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error>
}

struct LiveAssistantModelClient: AssistantModelClient {
    func stream(
        connection: OpenMinisConnection, seesImages: Bool,
        messages: [AgentMessage], system: String, tools: [AgentToolDefinition], maxTokens: Int
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        try await Self.agentProvider(for: connection, seesImages: seesImages).streamAgentMessage(
            messages: messages, systemPrompt: system, tools: tools, maxTokens: maxTokens,
            thinkingLevel: connection.thinkingLevel.flatMap(ThinkingLevel.init(rawValue:)) ?? .off
        )
    }

    static func agentProvider(for connection: OpenMinisConnection, seesImages: Bool) -> any AgentProvider {
        var modalities: ModelModality = [.textInput, .textOutput]
        if seesImages { modalities.insert(.imageInput) }
        let model = LLMModel(id: connection.model, displayName: connection.model, provider: "", modalityOverride: modalities)
        switch connection.api {
        case .anthropic:
            return AnthropicAgentProvider(provider: AnthropicProvider(
                apiKey: connection.apiKey, model: model,
                basePath: connection.baseURL, appendV1Suffix: connection.appendsV1
            ))
        case .openAIChat, .openAIResponses:
            let provider = OpenAIProvider(
                apiKey: connection.apiKey, model: model,
                customBaseURL: connection.baseURL, appendV1Suffix: connection.appendsV1
            )
            provider.forceResponsesAPI = connection.api == .openAIResponses
            // The user's thinking rules (AssistantThinkingRules) apply here.
            provider.providerInstanceId = AssistantThinkingRules.instanceID
            return OpenAIAgentProvider(provider: provider)
        case .gemini:
            return GeminiAgentProvider(provider: GeminiProvider(
                apiKey: connection.apiKey, model: model, customBasePath: connection.baseURL
            ))
        }
    }
}
