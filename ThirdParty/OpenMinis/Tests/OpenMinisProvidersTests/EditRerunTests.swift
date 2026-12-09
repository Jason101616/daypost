import XCTest
@testable import OpenMinisProviders

/// Editing a sent message and rerunning a reply: no network.
@MainActor
final class EditRerunTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "m")

    private func chat(_ client: ScriptedClient) -> AssistantChat {
        AssistantChat(conversation: AssistantConversation(), connections: [main], tools: [],
                      policy: AssistantPolicy(enabledScopes: []), instructions: "", seesImages: true, store: nil,
                      client: client, now: { Date() })
    }

    private func reply(_ text: String) -> [AgentStreamEvent] { [.textDelta(text), .done(stopReason: .endTurn)] }

    func testEditKeepsPhotosDropsWhatFollowedAndAsksAgain() async throws {
        let client = ScriptedClient([reply("one"), reply("two"), reply("edited")])
        let chat = chat(client)
        chat.send("first", images: [AssistantImage(data: Data([1]))])
        await chat.waitUntilIdle()
        chat.send("second")
        await chat.waitUntilIdle()
        let first = chat.conversation.messages[0].id

        XCTAssertTrue(chat.canEdit(first))
        XCTAssertTrue(chat.edit(first, text: "first, fixed"))
        await chat.waitUntilIdle()
        XCTAssertEqual(chat.conversation.messages.map(\.text), ["first, fixed", "edited"])
        XCTAssertEqual(chat.conversation.messages[0].images.count, 1)
        XCTAssertEqual(chat.conversation.title, "first, fixed")
        XCTAssertEqual(client.requests.last?.count, 1, "only the edited message was sent")
    }

    func testRerunAnswersTheSameTurnAgain() async throws {
        let client = ScriptedClient([reply("one"), reply("two"), reply("two again")])
        let chat = chat(client)
        chat.send("a")
        await chat.waitUntilIdle()
        chat.send("b")
        await chat.waitUntilIdle()
        let lastReply = try XCTUnwrap(chat.conversation.messages.last).id
        XCTAssertFalse(chat.canEdit(lastReply), "replies are rerun, not edited")
        XCTAssertTrue(chat.rerun(lastReply))
        await chat.waitUntilIdle()
        XCTAssertEqual(chat.conversation.messages.map(\.text), ["a", "one", "b", "two again"])
    }

    func testEditingASummarizedMessageDropsTheSummary() async throws {
        let client = ScriptedClient([reply("again")])
        var conversation = AssistantConversation()
        for n in 1...4 {
            conversation.messages.append(AssistantMessage(role: .user, parts: [.text("q\(n)")]))
            conversation.messages.append(AssistantMessage(role: .assistant, parts: [.text("a\(n)")]))
        }
        conversation.compaction = AssistantCompaction(summary: "s", firstKeptMessageID: conversation.messages[2].id, createdAt: Date(), model: "m")
        let chat = AssistantChat(conversation: conversation, connections: [main], tools: [], policy: AssistantPolicy(enabledScopes: []),
                                 instructions: "", seesImages: true, store: nil, client: client, now: { Date() })
        XCTAssertTrue(chat.edit(conversation.messages[0].id, text: "q1 changed"))
        await chat.waitUntilIdle()
        XCTAssertNil(chat.conversation.compaction)
    }

    func testCallbacksAreNotEditable() {
        var conversation = AssistantConversation()
        conversation.messages.append(AssistantMessage(role: .user, parts: [.text(AgentCallback(kind: .finished, jobId: "j", title: "t", status: "done", body: "b").xml)]))
        let chat = AssistantChat(conversation: conversation, connections: [main], tools: [], policy: AssistantPolicy(enabledScopes: []),
                                 instructions: "", seesImages: true, store: nil, client: ScriptedClient([]), now: { Date() })
        XCTAssertFalse(chat.canEdit(conversation.messages[0].id))
    }
}
