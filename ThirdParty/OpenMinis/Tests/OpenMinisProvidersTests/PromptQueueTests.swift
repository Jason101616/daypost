import XCTest
@testable import OpenMinisProviders

/// Messages typed while the Assistant works, against a scripted model.
@MainActor
final class PromptQueueTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "big")

    private func chat(_ client: ScriptedClient, tools: [any AssistantTool] = []) -> AssistantChat {
        AssistantChat(
            conversation: AssistantConversation(), connections: [main], tools: tools, policy: AssistantPolicy(enabledScopes: [.journal]),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
    }

    private func texts(_ chat: AssistantChat) -> [String] {
        chat.conversation.messages.map { "\($0.role == .user ? "U" : "A"): \($0.text)" }
    }

    func testQueuedMessagesFollowTheTurnAsOne() async {
        let client = ScriptedClient([
            [.textDelta("one"), .done(stopReason: .endTurn)],
            [.textDelta("two"), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client)
        chat.send("first")
        chat.send("second")
        chat.send("third")
        XCTAssertEqual(chat.queue.map(\.text), ["second", "third"])
        await chat.waitUntilIdle()
        await chat.waitUntilIdle()
        XCTAssertEqual(texts(chat), ["U: first", "A: one", "U: second\n\nthird", "A: two"])
        XCTAssertTrue(chat.queue.isEmpty)
    }

    func testQueuedMessageJoinsAfterAToolRound() async {
        let tool = FakeTool(name: "journal_search", scope: .journal, effect: .read, output: "found")
        let client = ScriptedClient([
            [.toolCallComplete(id: "c1", name: "journal_search", args: ["tool_title": "Search"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("done"), .done(stopReason: .endTurn)],
        ])
        var conversation = AssistantConversation()
        conversation.grantedScopes = [.journal]
        let chat = AssistantChat(
            conversation: conversation, connections: [main], tools: [tool], policy: AssistantPolicy(enabledScopes: [.journal]),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.send("look it up")
        chat.send("and only from May")
        await chat.waitUntilIdle()
        XCTAssertEqual(client.requests.count, 2, "no extra turn: it went with the next round")
        let secondRequest = client.requests[1].flatMap(\.parts).compactMap { if case .text(let t) = $0 { return t } else { return nil } }
        XCTAssertEqual(secondRequest.last, "and only from May")
        XCTAssertEqual(texts(chat).last, "A: done")
    }

    func testUnqueueAndStopStillDelivers() async {
        let client = ScriptedClient([
            [.textDelta("one"), .done(stopReason: .endTurn)],
            [.textDelta("two"), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client)
        chat.send("first")
        chat.send("drop me")
        chat.send("keep me")
        chat.unqueue(chat.queue[0].id)
        chat.stop()
        await chat.waitUntilIdle()
        await chat.waitUntilIdle()
        XCTAssertEqual(texts(chat).filter { $0.hasPrefix("U:") }, ["U: first", "U: keep me"])
    }
}
