import XCTest
@testable import OpenMinisProviders

/// user_ask in the chat: the card, the wait, and upstream's results.
@MainActor
final class UserAskTests: XCTestCase {
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func chat(_ questions: [[String: Any]], clock: Clock = Clock()) -> (AssistantChat, ScriptedClient) {
        let client = ScriptedClient([
            [.toolCallComplete(id: "ask1", name: "user_ask", args: ["questions": questions], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("Thanks."), .done(stopReason: .endTurn)],
        ])
        let chat = AssistantChat(
            conversation: AssistantConversation(), connections: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "m")],
            tools: [UserAskTool()], policy: AssistantPolicy(enabledScopes: []), instructions: "", seesImages: true, store: nil,
            client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.askClock = { clock.now }
        return (chat, client)
    }

    private func waitForCard(_ chat: AssistantChat) async -> PendingAsk? {
        for _ in 0..<200 where chat.pendingAsk == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return chat.pendingAsk
    }

    private func result(_ chat: AssistantChat) -> [[String: Any]] {
        for part in chat.conversation.messages.flatMap(\.parts) {
            if case .toolResult(let result) = part, result.name == "user_ask",
               let object = try? JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any] {
                return object["results"] as? [[String: Any]] ?? []
            }
        }
        return []
    }

    func testTheUserAnswersBothQuestionsOnTheCard() async {
        let (chat, _) = chat([
            ["type": "options", "question": "Which hotel?", "header": "Hotel",
             "options": [["label": "Kyoto Inn (Recommended)"], ["label": "Osaka Stay", "description": "cheaper"]]],
            ["type": "confirm", "question": "Book Kyoto Inn for 2 nights", "impact": "Charges your card", "risk": "high"],
        ])
        chat.send("Plan it")
        guard let card = await waitForCard(chat) else { return XCTFail("no card") }
        XCTAssertEqual(card.questions.map(\.type), [.options, .confirm])
        XCTAssertEqual(card.questions[0].options?.first?.label, "Kyoto Inn", "upstream strips the recommended marker")
        XCTAssertEqual(card.questions[1].risk, .high)
        XCTAssertEqual(chat.phase, .awaitingConsent)

        chat.updateAsk { $0.setAnswer(UserAskAnswer(selected: [1], note: "budget"), at: 0) }
        XCTAssertEqual(chat.submitAsk(0), .advanced(to: 1))
        chat.updateAsk { $0.setAnswer(UserAskAnswer(confirmChoice: .approve), at: 1) }
        XCTAssertEqual(chat.submitAsk(1), .complete)
        await chat.waitUntilIdle()

        let results = result(chat)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0]["status"] as? String, "answered")
        XCTAssertEqual(results[0]["answer"] as? String, "Osaka Stay")
        XCTAssertEqual(results[0]["note"] as? String, "budget")
        XCTAssertEqual(results[1]["status"] as? String, "approved")
        XCTAssertNil(chat.pendingAsk)
        XCTAssertEqual(chat.conversation.messages.last?.text, "Thanks.")
    }

    func testATimeoutAppliesNothingAndReturnsTheSuggestion() async {
        let clock = Clock()
        let (chat, _) = chat([["type": "options", "question": "Which?", "options": ["A", "B"], "default": "1"]], clock: clock)
        chat.askTimeoutMinutes = 5
        chat.send("Go")
        guard await waitForCard(chat) != nil else { return XCTFail("no card") }
        clock.now = clock.now.addingTimeInterval(5 * 60 + 1)
        await chat.waitUntilIdle()
        let entry = result(chat).first
        XCTAssertEqual(entry?["status"] as? String, "timeout")
        XCTAssertEqual(entry?["default"] as? String, "B")
        XCTAssertEqual(entry?["note"] as? String, "No answer within 5 min. Nothing was applied or approved.")
    }

    func testClosingTheCardDismissesItAndABadRequestIsAnError() async {
        let (chat, _) = chat([["type": "confirm", "question": "Delete the trip"]])
        chat.send("Go")
        guard await waitForCard(chat) != nil else { return XCTFail("no card") }
        chat.dismissAsk()
        await chat.waitUntilIdle()
        XCTAssertEqual(result(chat).first?["status"] as? String, "dismissed")

        let (bad, _) = self.chat([["type": "options", "question": "Only one?", "options": ["A"]]])
        bad.send("Go")
        await bad.waitUntilIdle()
        let call = bad.conversation.messages.flatMap(\.toolCalls).first
        XCTAssertEqual(call?.status, .failed)
    }

    func testTheDefinitionCarriesUpstreamsQuestionSchema() throws {
        let definition = UserAskTool().spec.definition
        XCTAssertEqual(definition.name, "user_ask")
        XCTAssertTrue(definition.description.hasPrefix("Ask the user questions on an in-chat card"))
        guard case .array(_, let items, let minItems, let maxItems)? = definition.parameters["questions"]?.schema,
              case .object(_, let properties, let required) = items else {
            return XCTFail("questions is not an array of objects")
        }
        XCTAssertEqual([minItems, maxItems], [1, 4])
        XCTAssertEqual(required, ["type", "question"])
        XCTAssertEqual(properties.map(\.name), ["type", "question", "header", "options", "multi_select", "impact", "risk", "default"])
    }
}
