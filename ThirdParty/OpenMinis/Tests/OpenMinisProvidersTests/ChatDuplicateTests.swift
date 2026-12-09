import XCTest
@testable import OpenMinisProviders

final class ChatDuplicateTests: XCTestCase {
    func testUpstreamTitleRule() {
        func make(_ source: String, _ existing: [String]) -> String {
            SessionDuplicateTitle.make(sourceTitle: source, existingTitles: existing, suffixWord: "Copy", knownSuffixWords: [], untitledTitle: "Untitled")
        }
        XCTAssertEqual(make("Kyoto", ["Kyoto"]), "Kyoto (Copy)")
        XCTAssertEqual(make("Kyoto", ["Kyoto", "Kyoto (Copy)"]), "Kyoto (Copy 2)")
        XCTAssertEqual(make("Kyoto (Copy)", ["Kyoto", "Kyoto (Copy)"]), "Kyoto (Copy 2)", "never Kyoto (Copy) (Copy)")
        XCTAssertEqual(make("Kyoto", ["Kyoto (Copy 2)"]), "Kyoto (Copy)", "the lowest free number")
        XCTAssertEqual(make("  ", []), "Untitled (Copy)")
    }

    func testDeepCopyRemapsTheCompaction() {
        let first = AssistantMessage(role: .user, parts: [.text("old")])
        let kept = AssistantMessage(role: .user, parts: [.text("kept")])
        var source = AssistantConversation(title: "Plan", messages: [first, kept], grantedScopes: [.journal], context: "2026-12-07")
        source.compaction = AssistantCompaction(summary: "earlier", firstKeptMessageID: kept.id, createdAt: Date(), model: "m")
        source.pinnedAt = Date()
        source.category = "travel"
        source.mcpOverrides = ["notes": false]

        let copy = AssistantChatDuplicate.duplicate(source, existingTitles: ["Plan"])
        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(copy.title, "Plan (Copy)")
        XCTAssertEqual(copy.messages.map(\.text), ["old", "kept"])
        XCTAssertTrue(Set(copy.messages.map(\.id)).isDisjoint(with: source.messages.map(\.id)), "new message ids, so sync keeps both")
        XCTAssertEqual(copy.compaction?.firstKeptMessageID, copy.messages[1].id, "the divider follows the copied message")
        XCTAssertEqual(copy.category, "travel")
        XCTAssertEqual(copy.mcpOverrides, ["notes": false])
        XCTAssertEqual(copy.context, "2026-12-07")
        XCTAssertTrue(copy.grantedScopes.isEmpty, "reading is asked again in the copy")
        XCTAssertNil(copy.pinnedAt)
        XCTAssertEqual(copy.titleSource, "user", "the helper leaves the copy's title alone")
    }
}
