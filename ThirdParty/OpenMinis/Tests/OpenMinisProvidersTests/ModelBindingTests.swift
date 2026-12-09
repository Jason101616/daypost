import XCTest
@testable import OpenMinisProviders

/// A conversation bound to its own model: no network.
@MainActor
final class ModelBindingTests: XCTestCase {
    private let main = OpenMinisConnection(api: .anthropic, apiKey: "k", model: "claude-sonnet-5-5")
    private let backup = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://b.example.com", model: "other")

    func testTheBoundModelIsUsedKeptAndCleared() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AssistantStore(directory: folder)
        let client = ScriptedClient([
            [.textDelta("a"), .done(stopReason: .endTurn)],
            [.textDelta("b"), .done(stopReason: .endTurn)],
        ])
        let chat = AssistantChat(
            conversation: AssistantConversation(), connections: [main, backup], tools: [],
            policy: AssistantPolicy(enabledScopes: []), instructions: "", seesImages: true, store: store,
            client: client, now: { Date() }
        )
        XCTAssertEqual(chat.currentModel, "claude-sonnet-5-5")
        chat.bind(model: " claude-haiku-5-5 ")
        XCTAssertEqual(chat.currentModel, "claude-haiku-5-5")
        chat.send("hi")
        await chat.waitUntilIdle()
        XCTAssertEqual(client.connections.last?.model, "claude-haiku-5-5")
        XCTAssertEqual(chat.routes.last, backup, "fallbacks keep their own model")
        XCTAssertEqual(try store.load(chat.conversation.id).model, "claude-haiku-5-5", "kept with the chat")

        chat.bind(model: "")
        XCTAssertNil(chat.conversation.model)
        chat.send("again")
        await chat.waitUntilIdle()
        XCTAssertEqual(client.connections.last?.model, "claude-sonnet-5-5")
    }

    func testSyncKeepsTheNewerSidesModel() {
        var local = AssistantConversation()
        local.model = "a"
        var remote = local
        remote.model = "b"
        remote.updatedAt = local.updatedAt.addingTimeInterval(5)
        XCTAssertEqual(AssistantChatSync.merge(local, remote).model, "b")
    }
}
