import XCTest
@testable import OpenMinisProviders

/// The text the Assistant's Shortcuts actions return.
final class ShortcutsTests: XCTestCase {
    private func message(_ role: AssistantMessage.Role, _ text: String) -> AssistantMessage {
        AssistantMessage(role: role, parts: [.text(text)])
    }

    func testListLine() {
        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let line = AssistantShortcuts.listLine(title: "Trip ideas", updatedAt: now.addingTimeInterval(-7200), id: id, now: now)
        XCTAssertTrue(line.hasPrefix("Trip ideas ("), line)
        XCTAssertTrue(line.hasSuffix(") — \(id.uuidString)"), line)
        XCTAssertTrue(AssistantShortcuts.listLine(title: "", updatedAt: now, id: id, now: now).hasPrefix("Untitled ("))
    }

    func testReplyIsWhatCameAfterThePrompt() {
        var conversation = AssistantConversation()
        conversation.messages = [message(.user, "old"), message(.assistant, "old answer")]
        let before = conversation.messages.count
        conversation.messages += [message(.user, "new"), message(.assistant, ""), message(.tool, "result"),
                                  message(.assistant, "First."), message(.assistant, "Second.")]
        XCTAssertEqual(AssistantShortcuts.reply(in: conversation, after: before), "First.\n\nSecond.")
    }

    func testOutcome() {
        var conversation = AssistantConversation()
        conversation.messages = [message(.user, "hi")]
        XCTAssertEqual(AssistantShortcuts.outcome(conversation, after: 0, running: true, awaitingConsent: true), .needsConsent)
        XCTAssertEqual(AssistantShortcuts.outcome(conversation, after: 0, running: true, awaitingConsent: false), .stillWorking)
        XCTAssertEqual(AssistantShortcuts.outcome(conversation, after: 0, running: false, awaitingConsent: false), .noReply)
        conversation.messages.append(message(.assistant, "Hello"))
        XCTAssertEqual(AssistantShortcuts.outcome(conversation, after: 0, running: false, awaitingConsent: false), .answered("Hello"))
    }
}
