import XCTest
@testable import OpenMinisProviders

/// Upstream's slash commands on a Daypost chat.
@MainActor
final class SlashCommandTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "big")

    private func chat(_ client: ScriptedClient, tools: [any AssistantTool] = [], conversation: AssistantConversation = AssistantConversation()) -> AssistantChat {
        AssistantChat(
            conversation: conversation, connections: [main], tools: tools, policy: AssistantPolicy(enabledScopes: [.memory]),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
    }

    func testMenuOpensOnASlashLine() {
        XCTAssertEqual(AssistantSlashCommands.filter(for: "/"), "")
        XCTAssertEqual(AssistantSlashCommands.filter(for: "/com"), "com")
        XCTAssertNil(AssistantSlashCommands.filter(for: "hello"))
        XCTAssertNil(AssistantSlashCommands.filter(for: "/a\nb"))
        XCTAssertNil(AssistantSlashCommands.filter(for: "/" + String(repeating: "x", count: 30)))
    }

    func testRowsOrderBuiltInsThenSkillsThenServersByLastUse() {
        let rows = AssistantSlashCommands.rows(
            filter: "", memoryWritesOn: true, thinkingOn: false,
            skills: [("alpha", "A"), ("beta", "")], servers: [("notes", "")],
            usage: ["skill:beta": 10]
        )
        XCTAssertEqual(rows.map(\.id), ["clear", "compact", "memory", "thinking", "skill:beta", "skill:alpha", "mcp:notes"])
        XCTAssertEqual(rows.first { $0.id == "memory" }?.subtitle, "Writes on — tap to switch")
        XCTAssertEqual(rows.first { $0.id == "skill:beta" }?.subtitle, "Skill")

        let filtered = AssistantSlashCommands.rows(
            filter: "AL", memoryWritesOn: true, thinkingOn: false, skills: [("alpha", "")], servers: [], usage: [:]
        )
        XCTAssertEqual(filtered.map(\.id), ["skill:alpha"])
    }

    func testOnlyAWholeBuiltInRuns() {
        XCTAssertEqual(AssistantSlashCommands.builtIn(typed: " /Compact ")?.id, "compact")
        XCTAssertNil(AssistantSlashCommands.builtIn(typed: "/compact this"))
        XCTAssertNil(AssistantSlashCommands.builtIn(typed: "/alpha"))
        XCTAssertEqual(AssistantSlashCommands.filled(AssistantSlashCommand(id: "skill:a", icon: "", title: "alpha", subtitle: "", kind: .skill)), "/alpha ")
    }

    func testUseRecordKeepsTheNewest200() {
        var usage: [String: Double] = [:]
        for i in 0..<205 { usage = AssistantSlashCommands.recordingUse(of: "c\(i)", in: usage, at: Date(timeIntervalSince1970: Double(i))) }
        XCTAssertEqual(usage.count, 200)
        XCTAssertNil(usage["c0"])
        XCTAssertNotNil(usage["c204"])
    }

    func testMemoryCommandHidesWritingMemoryToolsOnly() async {
        let write = FakeTool(name: "memory_write", scope: .memory, effect: .writeDaypost, output: "ok")
        let read = FakeTool(name: "memory_get", scope: .memory, effect: .read, output: "ok")
        let client = ScriptedClient([[.textDelta("a"), .done(stopReason: .endTurn)], [.textDelta("b"), .done(stopReason: .endTurn)]])
        var conversation = AssistantConversation()
        conversation.grantedScopes = [.memory]
        let chat = chat(client, tools: [write, read], conversation: conversation)
        chat.send("one")
        await chat.waitUntilIdle()
        XCTAssertEqual(Set(client.toolNames.last ?? []), ["memory_write", "memory_get"])

        chat.run(AssistantSlashCommands.builtIns.first { $0.id == "memory" }!)
        XCTAssertFalse(chat.memoryWritesOn)
        chat.send("two")
        await chat.waitUntilIdle()
        XCTAssertEqual(client.toolNames.last, ["memory_get"])
    }

    func testThinkingAndClearCommands() async {
        let client = ScriptedClient([[.textDelta("a"), .done(stopReason: .endTurn)]])
        let chat = chat(client)
        chat.run(AssistantSlashCommands.builtIns.first { $0.id == "thinking" }!)
        XCTAssertEqual(chat.thinkingLevel, .high)
        chat.run(AssistantSlashCommands.builtIns.first { $0.id == "thinking" }!)
        XCTAssertEqual(chat.thinkingLevel, .off)

        chat.send("hello")
        await chat.waitUntilIdle()
        XCTAssertFalse(chat.conversation.messages.isEmpty)
        chat.clear()
        XCTAssertTrue(chat.conversation.messages.isEmpty)
    }
}
