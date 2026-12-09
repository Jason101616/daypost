import XCTest
@testable import OpenMinisProviders

/// Context compaction against a scripted model: no network.
@MainActor
final class CompactionTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "big")
    private let helper = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "small")

    private func history(turns: Int) -> AssistantConversation {
        var conversation = AssistantConversation()
        for turn in 1...turns {
            conversation.messages.append(AssistantMessage(role: .user, parts: [.text("question \(turn) about /notes/day\(turn).md")]))
            conversation.messages.append(AssistantMessage(role: .assistant, parts: [.text("answer \(turn)")]))
        }
        return conversation
    }

    private func chat(_ client: ScriptedClient, _ conversation: AssistantConversation, window: Int = 100_000) -> AssistantChat {
        let chat = AssistantChat(
            conversation: conversation, connections: [main], tools: [], policy: AssistantPolicy(enabledScopes: []),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.contextWindow = { _ in window }
        chat.helperConnections = [helper]
        return chat
    }

    private func usage(_ tokens: Int) -> AgentStreamEvent {
        .usage(LLMUsage(inputTokens: tokens, outputTokens: 10, cacheCreationInputTokens: nil, cacheReadInputTokens: nil))
    }

    func testPolicyTiersAndEstimate() {
        XCTAssertEqual(AssistantContextPolicy(contextWindow: 16_000).compactThreshold, 0)
        XCTAssertFalse(AssistantContextPolicy(contextWindow: 16_000).manualCompactAllowed)
        XCTAssertEqual(AssistantContextPolicy(contextWindow: 48_000).compactThreshold, 0)
        XCTAssertTrue(AssistantContextPolicy(contextWindow: 48_000).manualCompactAllowed)
        XCTAssertEqual(AssistantContextPolicy(contextWindow: 100_000).compactThreshold, 90_000)
        XCTAssertEqual(AssistantContextPolicy(contextWindow: 200_000).compactThreshold, 180_000)
        // 9 letters / 4.5 = 2, 2 digits / 2 = 1, one space 0.35, two CJK = 2 → 5.35 → 6.
        XCTAssertEqual(AssistantContextPolicy.estimateTokens("abcdefghi 12你好"), 6)
    }

    func testKeepsTheLastThreeUserTurns() {
        let conversation = history(turns: 4)
        XCTAssertEqual(AssistantCompactor.keepIndex(in: conversation.messages, from: 0), 2)
        XCTAssertNil(AssistantCompactor.keepIndex(in: history(turns: 3).messages, from: 0), "nothing older to fold")
        let text = AssistantCompactor.conversationText(Array(conversation.messages[0..<2]))
        XCTAssertEqual(text, "[User] question 1 about /notes/day1.md\n[Assistant] answer 1")
    }

    func testCompactsWithTheHelperWhenTheLastRequestNearedTheWindow() async throws {
        let client = ScriptedClient([
            [usage(95_000), .textDelta("answer 4"), .done(stopReason: .endTurn)],
            [.textDelta("User asked about day1 and day2."), .done(stopReason: .endTurn)],
            [.textDelta("answer 5"), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client, history(turns: 3))
        chat.send("question 4")
        await chat.waitUntilIdle()
        XCTAssertNil(chat.conversation.compaction, "under the threshold before the provider reports")

        chat.send("question 5")
        await chat.waitUntilIdle()
        let compaction = try XCTUnwrap(chat.conversation.compaction)
        XCTAssertEqual(compaction.summary, "User asked about day1 and day2.")
        XCTAssertEqual(compaction.model, "small")
        XCTAssertEqual(client.connections.map(\.model), ["big", "small", "big"])
        XCTAssertEqual(client.systems[1], AssistantCompactor.systemPrompt)
        guard case .text(let summaryRequest)? = client.requests[1].first?.parts.first else { return XCTFail() }
        XCTAssertTrue(summaryRequest.contains("[User] question 1 about /notes/day1.md"))
        XCTAssertFalse(summaryRequest.contains("question 3"), "the last three user turns are kept")

        // The next request starts at the kept tail with the summary in front.
        let sent = client.requests[2]
        guard case .text(let first)? = sent.first?.parts.first else { return XCTFail() }
        XCTAssertTrue(first.hasPrefix("<context-summary>"))
        XCTAssertTrue(first.contains("User asked about day1 and day2."))
        let texts = sent.flatMap(\.parts).compactMap { if case .text(let t) = $0 { return t } else { return nil } }
        XCTAssertFalse(texts.contains { $0.hasPrefix("question 1") })
        XCTAssertTrue(texts.contains("question 3 about /notes/day3.md"))
        XCTAssertEqual(chat.conversation.messages.count, 10, "the messages themselves stay on the device")

        chat.undoCompaction()
        XCTAssertNil(chat.conversation.compaction)
    }

    func testATooLongRefusalCompactsAndSendsAgain() async throws {
        let client = ScriptedClient([
            [.textDelta("Summary."), .done(stopReason: .endTurn)],
            [.textDelta("answer 4"), .done(stopReason: .endTurn)],
        ])
        client.failFirst = LLMError.providerError(message: "prompt is too long: 210000 tokens > 200000 maximum")
        let chat = chat(client, history(turns: 3))
        chat.send("question 4")
        await chat.waitUntilIdle()
        XCTAssertNil(chat.failure)
        XCTAssertEqual(chat.conversation.compaction?.summary, "Summary.")
        XCTAssertEqual(chat.conversation.messages.last?.text, "answer 4")
    }

    func testHelperOutOfQuotaFallsBackToTheChatModel() async throws {
        let client = ScriptedClient([
            [.textDelta("From the big model."), .done(stopReason: .endTurn)],
        ])
        client.failFirst = LLMError.rateLimited
        let chat = chat(client, history(turns: 4))
        XCTAssertTrue(chat.canCompact)
        chat.compactNow()
        await chat.waitUntilIdle()
        XCTAssertEqual(client.connections.map(\.model), ["small", "big"])
        XCTAssertEqual(chat.conversation.compaction?.model, "big")
        XCTAssertEqual(chat.phase, .idle)
    }

    func testAnInputTooLargeForTheWindowIsSplitInHalves() async throws {
        let client = ScriptedClient([
            [.textDelta("first half"), .done(stopReason: .endTurn)],
            [.textDelta("second half"), .done(stopReason: .endTurn)],
        ])
        var long = history(turns: 2)
        for index in long.messages.indices { long.messages[index].parts = [.text(String(repeating: "a", count: 50_000))] }
        let result = try await AssistantCompactor.summarize(
            long.messages, previous: nil, connections: [main], client: client, window: { _ in 40_000 }
        )
        XCTAssertEqual(result.summary, "first half\n\nsecond half")
        XCTAssertEqual(client.requests.count, 2, "the oversize request was never sent")
    }

    func testTooSmallAWindowNeverCompacts() {
        let chat = chat(ScriptedClient([]), history(turns: 5), window: 16_000)
        XCTAssertFalse(chat.canCompact)
    }

    func testSyncKeepsTheNewerSummaryAndOldFilesDecode() throws {
        var local = history(turns: 4)
        var remote = local
        local.compaction = AssistantCompaction(summary: "old", firstKeptMessageID: local.messages[2].id, createdAt: Date(timeIntervalSince1970: 1), model: "m")
        remote.compaction = AssistantCompaction(summary: "new", firstKeptMessageID: local.messages[4].id, createdAt: Date(timeIntervalSince1970: 2), model: "m")
        XCTAssertEqual(AssistantChatSync.merge(local, remote).compaction?.summary, "new")

        let data = try JSONEncoder().encode(history(turns: 1))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "compaction")
        let decoded = try JSONDecoder().decode(AssistantConversation.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.compaction)
    }
}
