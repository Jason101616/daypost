import XCTest
@testable import OpenMinisProviders

/// Helper-model chat titles against a scripted model: no network.
@MainActor
final class TitleTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "big")
    private let helper = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "small")

    private func chat(_ client: ScriptedClient, helpers: Bool = true) -> AssistantChat {
        let chat = AssistantChat(
            conversation: AssistantConversation(), connections: [main], tools: [], policy: AssistantPolicy(enabledScopes: []),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.helperConnections = helpers ? [helper] : []
        chat.generatesTitles = true
        return chat
    }

    func testParsesFencedJSONAndKeepsKnownCategories() {
        XCTAssertEqual(AssistantTitler.parse("```json\n{\"title\": \"“Lisbon Trip Plan”\", \"category\": \"Travel\"}\n```")?.title, "Lisbon Trip Plan")
        XCTAssertEqual(AssistantTitler.parse("{\"title\": \"x\", \"category\": \"travel\"}")?.category, "travel")
        XCTAssertNil(AssistantTitler.parse("{\"title\": \"x\", \"category\": \"spaceflight\"}")?.category)
        XCTAssertNil(AssistantTitler.parse("Sure! Here is a title: Lisbon"))
        XCTAssertNil(AssistantTitler.parse("{\"title\": \"  \"}"))
    }

    func testSummaryUsesFirstAndLastExchange() {
        let messages = [
            AssistantMessage(role: .user, parts: [.text("first question")]),
            AssistantMessage(role: .assistant, parts: [.text("first answer")]),
            AssistantMessage(role: .user, parts: [.text("middle")]),
            AssistantMessage(role: .assistant, parts: [.text("middle answer")]),
            AssistantMessage(role: .user, parts: [.text("last question")]),
            AssistantMessage(role: .assistant, parts: [.text(String(repeating: "a", count: 300))]),
        ]
        let summary = try! XCTUnwrap(AssistantTitler.summary(messages))
        XCTAssertTrue(summary.hasPrefix("[Start of conversation]\nUser: first question\n\nAssistant: first answer"))
        XCTAssertTrue(summary.contains("[... middle of conversation omitted ...]\n\nUser: last question"))
        XCTAssertFalse(summary.contains("middle answer"))
        XCTAssertTrue(summary.hasSuffix(String(repeating: "a", count: 200) + "…"))
    }

    func testHelperNamesTheChatOnceAndARenameSticks() async throws {
        let client = ScriptedClient([
            [.textDelta("Take tram 28."), .done(stopReason: .endTurn)],
            [.textDelta("{\"title\": \"里斯本电车路线\", \"category\": \"travel\"}"), .done(stopReason: .endTurn)],
            [.textDelta("Also Belém."), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client)
        chat.send("里斯本怎么坐 28 路电车？")
        await chat.waitUntilIdle()
        await chat.waitForTitle()
        XCTAssertEqual(chat.conversation.title, "里斯本电车路线")
        XCTAssertEqual(chat.conversation.titleSource, "small")
        XCTAssertEqual(chat.conversation.category, "travel")
        XCTAssertEqual(client.connections.map(\.model), ["big", "small"])
        XCTAssertEqual(client.systems[1], AssistantTitler.systemPrompt)

        chat.send("还有呢？")
        await chat.waitUntilIdle()
        await chat.waitForTitle()
        XCTAssertEqual(client.connections.count, 3, "titled once")

        chat.rename("Lisbon")
        XCTAssertEqual(chat.conversation.titleSource, "user")
        XCTAssertEqual(chat.conversation.title, "Lisbon")
    }

    func testNoHelperKeepsTheFirstWords() async {
        let client = ScriptedClient([[.textDelta("Hi."), .done(stopReason: .endTurn)]])
        let chat = chat(client, helpers: false)
        chat.send("Hello there")
        await chat.waitUntilIdle()
        await chat.waitForTitle()
        XCTAssertEqual(chat.conversation.title, "Hello there")
        XCTAssertNil(chat.conversation.titleSource)
        XCTAssertEqual(client.connections.count, 1, "the chat's own model is never used for titles")
    }

    func testSyncKeepsAGeneratedTitleOverFirstWords() {
        var titled = AssistantConversation(title: "Lisbon Trams")
        titled.titleSource = "small"
        titled.updatedAt = Date(timeIntervalSince1970: 1)
        var newer = titled
        newer.title = "How do I take"
        newer.titleSource = nil
        newer.updatedAt = Date(timeIntervalSince1970: 2)
        let merged = AssistantChatSync.merge(titled, newer)
        XCTAssertEqual(merged.title, "Lisbon Trams")
        XCTAssertEqual(merged.titleSource, "small")
    }
}
