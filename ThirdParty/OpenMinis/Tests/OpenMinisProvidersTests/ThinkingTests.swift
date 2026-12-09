import XCTest
@testable import OpenMinisProviders

/// Per-chat thinking levels and the user's thinking rules.
@MainActor
final class ThinkingTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "big")
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        ThinkingRuleCache.shared.set([], for: AssistantThinkingRules.instanceID)
    }

    private func chat(_ client: ScriptedClient, conversation: AssistantConversation = AssistantConversation()) -> AssistantChat {
        AssistantChat(
            conversation: conversation, connections: [main], tools: [], policy: AssistantPolicy(enabledScopes: []),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
    }

    func testChatLevelRidesTheRequestAndFallsBackToTheDefault() async {
        let client = ScriptedClient([
            [.textDelta("a"), .done(stopReason: .endTurn)],
            [.textDelta("b"), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client)
        chat.defaultThinking = .medium
        chat.send("one")
        await chat.waitUntilIdle()
        XCTAssertEqual(client.connections.last?.thinkingLevel, "medium")

        chat.setThinking(.high)
        XCTAssertEqual(chat.conversation.thinkingLevel, "high")
        chat.send("two")
        await chat.waitUntilIdle()
        XCTAssertEqual(client.connections.last?.thinkingLevel, "high")

        chat.setThinking(nil)
        XCTAssertEqual(chat.thinkingLevel, .medium)
    }

    func testOldConversationFilesDecodeWithoutALevel() throws {
        let old = try JSONEncoder().encode(AssistantConversation())
        var json = try JSONSerialization.jsonObject(with: old) as! [String: Any]
        json["thinkingLevel"] = nil
        let decoded = try JSONDecoder().decode(AssistantConversation.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.thinkingLevel)
    }

    func testUserRuleWinsOverBuiltInsAndPersists() {
        let rules = AssistantThinkingRules(directory: directory)
        rules.save(AssistantThinkingRule(pattern: "my-model*", format: .booleanToggle, path: "enable_thinking"))
        XCTAssertEqual(AssistantThinkingRules.describe(modelID: "my-model-7b", level: .high), #"{"enable_thinking":true}"#)
        XCTAssertEqual(AssistantThinkingRules.describe(modelID: "my-model-7b", level: .off), #"{"enable_thinking":false}"#)

        let reloaded = AssistantThinkingRules(directory: directory)
        XCTAssertEqual(reloaded.rules.map(\.pattern), ["my-model*"])
        reloaded.delete(reloaded.rules[0].id)
        XCTAssertNotEqual(AssistantThinkingRules.describe(modelID: "my-model-7b", level: .high), #"{"enable_thinking":true}"#)
    }

    func testFirstMatchingRuleWins() {
        let rules = AssistantThinkingRules(directory: directory)
        rules.save(AssistantThinkingRule(pattern: "x-*", format: .omitEverything))
        rules.save(AssistantThinkingRule(pattern: "x-*", format: .booleanToggle, path: "think"))
        XCTAssertEqual(AssistantThinkingRules.describe(modelID: "x-1", level: .high), "nothing")
        rules.move(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(AssistantThinkingRules.describe(modelID: "x-1", level: .high), #"{"think":true}"#)
    }

    func testToggleWithoutAFieldIsIgnoredAndPatternsMatch() {
        XCTAssertNil(AssistantThinkingRule(format: .booleanToggle).upstream)
        XCTAssertTrue(AssistantThinkingRule(pattern: "").matches("anything"))
        XCTAssertTrue(AssistantThinkingRule(pattern: "qwen3-*").matches("qwen3-32b"))
        XCTAssertFalse(AssistantThinkingRule(pattern: "qwen3-*").matches("llama"))
    }
}
