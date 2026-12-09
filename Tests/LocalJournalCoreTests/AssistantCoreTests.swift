import XCTest
@testable import LocalJournalCore

final class AssistantCoreTests: XCTestCase {
    func testSecretsAreStoredAndRemoved() throws {
        let secrets = AssistantSecretStore.inMemory()
        XCTAssertNil(secrets.read("mail:me@imap.example.com:993"))
        try secrets.save("app-pw", "mail:me@imap.example.com:993")
        XCTAssertEqual(secrets.read("mail:me@imap.example.com:993"), "app-pw")
        try secrets.remove("mail:me@imap.example.com:993")
        XCTAssertNil(secrets.read("mail:me@imap.example.com:993"))
    }

    func testAssistantEventsCarryNoContent() {
        let events = AnalyticsEvent.samples(of: .assistantTool) + AnalyticsEvent.samples(of: .assistantOpened)
            + AnalyticsEvent.samples(of: .assistantTurn)
        for event in events {
            XCTAssertTrue(event.parameters.keys.allSatisfy { ["data", "outcome", "source"].contains($0) })
        }
        XCTAssertEqual(AnalyticsEvent.samples(of: .assistantTool).count, 8 * 4)
    }
}
