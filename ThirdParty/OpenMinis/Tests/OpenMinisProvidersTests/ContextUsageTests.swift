import XCTest
@testable import OpenMinisProviders

/// Upstream's context usage, per-reply usage snapshots, the usage stats and
/// the request image budget.
@MainActor
final class ContextUsageTests: XCTestCase {
    private let connection = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "m")

    func testRepliesKeepTheirUsageAndTheChatReportsItsContext() async {
        let client = ScriptedClient([[
            .textDelta("Hi"), .usage(LLMUsage(inputTokens: 90_000, outputTokens: 500, cacheCreationInputTokens: 2_000, cacheReadInputTokens: 8_000)),
            .done(stopReason: .endTurn),
        ]])
        let chat = AssistantChat(
            conversation: AssistantConversation(), connections: [connection], tools: [],
            policy: AssistantPolicy(enabledScopes: []), instructions: "", seesImages: true, store: nil,
            client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.contextWindow = { _ in 128_000 }
        XCTAssertNil(chat.contextUsage)
        chat.send("Hello")
        await chat.waitUntilIdle()
        let usage = chat.conversation.messages.last?.usage
        XCTAssertEqual(usage, AssistantUsage(input: 90_000, output: 500, cacheRead: 8_000, cacheWrite: 2_000, model: "m"))
        let context = chat.contextUsage
        XCTAssertEqual(context, AssistantContextUsage(usedTokens: 100_000, windowTokens: 128_000))
        XCTAssertEqual(context?.percentText, "78%")
        XCTAssertEqual(context?.sizeText, "100k / 128k")
        XCTAssertEqual(context?.tier, .warning)
        XCTAssertEqual(AssistantContextUsage(usedTokens: 103_000, windowTokens: 128_000).tier, .critical)
        XCTAssertEqual(AssistantContextUsage(usedTokens: 10, windowTokens: 128_000).tier, .normal)
        XCTAssertEqual(TokenCount.short(950), "950")
        XCTAssertEqual(TokenCount.short(54_300), "54.3k")
        XCTAssertEqual(TokenCount.short(2_000_000), "2M")
    }

    func testStatsGroupByModel() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        var a = AssistantConversation()
        var reply = AssistantMessage(role: .assistant, parts: [.text("x")], createdAt: day)
        reply.usage = AssistantUsage(input: 100, output: 10, cacheRead: 300, model: "big")
        var second = AssistantMessage(role: .assistant, parts: [.text("y")], createdAt: day.addingTimeInterval(86_400 * 2))
        second.usage = AssistantUsage(input: 50, output: 5, model: "big")
        a.messages = [AssistantMessage(role: .user, parts: [.text("q")]), reply, second]
        var b = AssistantConversation()
        var other = AssistantMessage(role: .assistant, parts: [.text("z")], createdAt: day)
        other.usage = AssistantUsage(input: 7, output: 1, model: "small")
        b.messages = [other, AssistantMessage(role: .assistant, parts: [.text("old reply")])]
        let stats = AssistantUsageStats([a, b], calendar: Calendar(identifier: .gregorian))
        XCTAssertEqual(stats.models.map(\.model), ["big", "small"])
        let big = stats.models[0]
        XCTAssertEqual([big.input, big.output, big.cacheRead, big.total], [150, 15, 300, 465])
        XCTAssertEqual(big.days.count, 2)
        XCTAssertEqual(big.chats, [a.id])
        XCTAssertEqual(big.dailyAverage, 232)
        XCTAssertEqual(big.cacheHitRate.map { Int($0.rounded()) }, 67)
        XCTAssertEqual(stats.output, 16)
        XCTAssertTrue(AssistantUsageStats([]).models.isEmpty)
    }

    func testTheRequestKeepsTheNewestImagesWithinUpstreamsByteBudget() {
        // 4.5 MB raw is 6 MB of base64, counted as 5 MB: five fit in 25 MB.
        let big = AssistantImage(data: Data(count: 4_500_000))
        var conversation = AssistantConversation()
        for index in 0..<7 {
            conversation.messages.append(AssistantMessage(role: .user, parts: [.image(big), .text("photo \(index)")]))
            conversation.messages.append(AssistantMessage(role: .assistant, parts: [.text("ok")]))
        }
        let parts = conversation.agentMessages().flatMap(\.parts)
        let sent = parts.filter { if case .imageData = $0 { return true } else { return false } }
        XCTAssertEqual(sent.count, 5)
        guard case .imageData? = conversation.agentMessages().last(where: { $0.role == .user })?.parts.first else {
            return XCTFail("the newest image is sent")
        }
        let notes = parts.filter { if case .text(let text) = $0 { return text.contains("image budget") } else { return false } }
        XCTAssertEqual(notes.count, 2)
    }
}
