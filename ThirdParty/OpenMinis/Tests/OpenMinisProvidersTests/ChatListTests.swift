import XCTest
@testable import OpenMinisProviders

@MainActor
final class ChatListTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("chats-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func message(_ role: AssistantMessage.Role, _ parts: [AssistantPart], at seconds: TimeInterval) -> AssistantMessage {
        AssistantMessage(role: role, parts: parts, createdAt: Date(timeIntervalSince1970: seconds))
    }

    func testSearchMatchesTitlesTextAndToolsNewestFirst() {
        var kyoto = AssistantConversation(title: "Kyoto trip", createdAt: Date(timeIntervalSince1970: 0))
        kyoto.updatedAt = Date(timeIntervalSince1970: 100)
        kyoto.messages = [
            message(.user, [.text("Where should we eat in Kyoto?")], at: 1),
            message(.assistant, [.toolCall(AssistantToolCall(id: "1", name: "web_search", title: "", argumentsJSON: "{\"q\":\"ramen kyoto\"}"))], at: 2),
        ]
        var budget = AssistantConversation(title: "Budget", createdAt: Date(timeIntervalSince1970: 0))
        budget.updatedAt = Date(timeIntervalSince1970: 200)
        budget.messages = [message(.user, [.text("first line\nThe ramen place cost 1200 yen")], at: 1)]

        let ramen = AssistantChatSearch.search([kyoto, budget], query: "ramen")
        XCTAssertEqual(ramen.map(\.title), ["Budget", "Kyoto trip"], "newest first")
        XCTAssertEqual(ramen[0].snippet, "The ramen place cost 1200 yen", "the matching line, not the first")
        XCTAssertEqual(ramen[1].snippet?.hasPrefix("🔧 web_search: "), true, "a hit in a tool's input is marked")

        let either = AssistantChatSearch.search([kyoto, budget], query: "kyoto  YEN")
        XCTAssertEqual(either.count, 2, "terms are OR, case ignored")
        XCTAssertTrue(either.first { $0.title == "Kyoto trip" }!.titleMatched)
        XCTAssertEqual(AssistantChatSearch.search([kyoto, budget], query: "   "), [])
        XCTAssertEqual(AssistantChatSearch.search([kyoto, budget], query: "paris"), [])
    }

    func testLongLinesKeepTheHitInView() {
        let line = String(repeating: "a", count: 150) + " ramen " + String(repeating: "b", count: 150)
        let hit = AssistantChatSearch.searchHitLine(in: line, terms: ["ramen"])!
        XCTAssertTrue(hit.hasPrefix("…") && hit.hasSuffix("…"))
        XCTAssertTrue(hit.contains("ramen"))
    }

    func testFoldersAreUniqueRenamablePinnableAndKept() {
        let folders = AssistantFolderStore(directory: directory)
        let work = folders.create("  Work ")!
        XCTAssertEqual(work.name, "Work")
        XCTAssertEqual(folders.create("work")?.id, work.id, "names are unique ignoring case")
        XCTAssertNil(folders.create("   "))
        let trips = folders.create("Trips")!
        XCTAssertFalse(folders.rename(trips.id, to: "WORK"), "can't take another folder's name")
        XCTAssertTrue(folders.rename(trips.id, to: "Travel"))
        folders.togglePin(trips.id)
        XCTAssertEqual(folders.sorted.map(\.name), ["Travel", "Work"], "pinned first")

        let reopened = AssistantFolderStore(directory: directory)
        XCTAssertEqual(reopened.sorted.map(\.name), ["Travel", "Work"])
        reopened.dissolve(work.id)
        XCTAssertEqual(AssistantFolderStore(directory: directory).folders.map(\.name), ["Travel"])
    }

    func testOrganizeBumpsTheChatAndTheSummaryCarriesIt() throws {
        let store = AssistantStore(directory: directory.appendingPathComponent("chats"))
        var chat = AssistantConversation(title: "Plan", createdAt: Date(timeIntervalSince1970: 0))
        chat.messages = [
            message(.user, [.text("Plan the week")], at: 1),
            message(.assistant, [.text("Monday: rest\nTuesday: run")], at: 2),
        ]
        try store.save(chat)
        let folder = UUID()
        try store.update(chat.id) { $0.folderID = folder; $0.pinnedAt = Date() }
        let summary = try XCTUnwrap(store.list().first)
        XCTAssertEqual(summary.folderID, folder)
        XCTAssertNotNil(summary.pinnedAt)
        XCTAssertEqual(summary.preview, "Monday: rest", "the last thing said, first line")
        XCTAssertGreaterThan(summary.updatedAt, chat.updatedAt, "so sync carries the change")

        let old = Data(#"{"id":"\#(UUID().uuidString)","title":"Old","createdAt":0,"updatedAt":0,"messages":[],"grantedScopes":[]}"#.utf8)
        XCTAssertNoThrow(try JSONDecoder().decode(AssistantConversation.self, from: old), "chats saved before folders still open")
    }

    func testMarkdownExport() {
        var chat = AssistantConversation(title: "Kyoto: food?", createdAt: Date(timeIntervalSince1970: 0))
        chat.model = "test-model"
        chat.messages = [
            message(.user, [.text("Where to eat?")], at: 1),
            message(.assistant, [.toolCall(AssistantToolCall(id: "1", name: "web_search", title: "Searched the web", argumentsJSON: "{}"))], at: 2),
            message(.tool, [.toolResult(AssistantToolResult(callId: "1", name: "web_search", content: "secret page text", isError: false))], at: 3),
            message(.assistant, [.text("Try **Ippudo**.")], at: 4),
        ]
        let text = AssistantChatExport.markdown(chat, locale: Locale(identifier: "en_US"))
        XCTAssertTrue(text.hasPrefix("# Kyoto: food?\n"))
        XCTAssertTrue(text.contains("· test-model_"))
        XCTAssertTrue(text.contains("**You:**\n\nWhere to eat?"))
        XCTAssertTrue(text.contains("> 🔧 Searched the web"))
        XCTAssertTrue(text.contains("**Assistant:**\n\nTry **Ippudo**."))
        XCTAssertFalse(text.contains("secret page text"), "tool output stays out")
        XCTAssertEqual(AssistantChatExport.fileName(chat), "Kyoto  food.md")
    }
}
