import XCTest
@testable import OpenMinisProviders

/// Upstream's context offload against a scripted model: no network.
@MainActor
final class OffloadTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "big")
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func usage(_ tokens: Int) -> AgentStreamEvent {
        .usage(LLMUsage(inputTokens: tokens, outputTokens: 10, cacheCreationInputTokens: nil, cacheReadInputTokens: nil))
    }

    private func sentToolResults(_ request: [AgentMessage]) -> [String] {
        request.flatMap(\.parts).compactMap { part in
            if case .toolResult(_, _, let content, _, _, _, _, _, _) = part { return content }
            return nil
        }
    }

    func testPolicyTiers() {
        XCTAssertEqual(AssistantOffloadPolicy(contextWindow: 16_000).threshold, 0)
        XCTAssertEqual(AssistantOffloadPolicy(contextWindow: 48_000).threshold, 38_000)
        XCTAssertEqual(AssistantOffloadPolicy(contextWindow: 48_000).target, 33_000)
        XCTAssertEqual(AssistantOffloadPolicy(contextWindow: 100_000).threshold, 80_000)
        XCTAssertEqual(AssistantOffloadPolicy(contextWindow: 200_000).threshold, 160_000)
        XCTAssertEqual(AssistantOffloadPolicy(contextWindow: 200_000).target, 140_000)
    }

    func testOlderLargeOutputGoesToAFileAndTheRequestCarriesTheStub() async throws {
        let big = String(repeating: "line of search output\n", count: 100)
        let tool = FakeTool(name: "journal_search", scope: .journal, effect: .read, output: big)
        let client = ScriptedClient([
            [.toolCallComplete(id: "call_000000000001", name: "journal_search", args: ["tool_title": "Search"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("found it"), .done(stopReason: .endTurn)],
            [usage(85_000), .textDelta("second"), .done(stopReason: .endTurn)],
            [.textDelta("third"), .done(stopReason: .endTurn)],
        ])
        var conversation = AssistantConversation()
        conversation.grantedScopes = [.journal]
        let chat = AssistantChat(
            conversation: conversation, connections: [main], tools: [tool], policy: AssistantPolicy(enabledScopes: [.journal]),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.contextWindow = { _ in 100_000 }
        chat.offloadStore = AssistantOffloadStore(workspace: AssistantWorkspace(root: root))

        chat.send("search")
        await chat.waitUntilIdle()
        chat.send("more")
        await chat.waitUntilIdle()
        XCTAssertNil(chat.conversation.offloads, "below the threshold until the provider reported 85K")
        XCTAssertEqual(sentToolResults(client.requests[2]), [big])

        chat.send("again")
        await chat.waitUntilIdle()
        let moved = try XCTUnwrap(chat.conversation.offloads?["r:call_000000000001"])
        XCTAssertEqual(moved.path, "/.offloads/\(chat.conversation.id.uuidString.lowercased())/tools/journal_search_000000000001.txt")
        let saved = try String(contentsOf: XCTUnwrap(AssistantWorkspace(root: root).resolve(moved.path)), encoding: .utf8)
        XCTAssertEqual(saved, big)
        let sent = sentToolResults(client.requests[3])
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].hasPrefix("[CONTEXT OFFLOADED] Content (~"), sent[0])
        XCTAssertTrue(sent[0].contains(moved.path))
        XCTAssertTrue(chat.conversation.messages.contains { $0.parts.contains { if case .toolResult(let r) = $0 { return r.content == big }; return false } },
                      "the chat still shows the whole output")
    }

    func testCandidatesSkipSmallNewestUnansweredAndReadBacks() {
        let big = String(repeating: "x", count: 600)
        var conversation = AssistantConversation()
        func call(_ id: String, _ name: String, _ args: [String: Any]) -> AssistantPart {
            let json = String(decoding: try! JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            return .toolCall(AssistantToolCall(id: id, name: name, title: name, argumentsJSON: json, status: .done))
        }
        func result(_ id: String, _ name: String, _ content: String) -> AssistantPart {
            .toolResult(AssistantToolResult(callId: id, name: name, content: content, isError: false, images: []))
        }
        conversation.messages = [
            AssistantMessage(role: .user, parts: [.text("go")]),
            AssistantMessage(role: .assistant, parts: [
                call("a", "journal_search", [:]), call("b", "file_read", ["path": "/.offloads/x/tools/t.txt"]),
                call("c", "file_write", ["path": "/n.md", "content": big + big]), call("d", "journal_search", [:]),
            ]),
            AssistantMessage(role: .tool, parts: [
                result("a", "journal_search", big), result("b", "file_read", big),
                result("c", "file_write", "ok"), result("d", "journal_search", "short"),
            ]),
            AssistantMessage(role: .assistant, parts: [call("e", "file_write", ["path": "/m.md", "content": big])]),
            AssistantMessage(role: .user, parts: [.text("1")]),
            AssistantMessage(role: .assistant, parts: [.text("2")]),
            AssistantMessage(role: .user, parts: [.text("3")]),
            AssistantMessage(role: .assistant, parts: [.text("4")]),
        ]
        let keys = conversation.offloadCandidates(from: 0).map(\.key)
        XCTAssertEqual(keys, ["u:c", "r:a"], "largest first; read-back, small and unanswered skipped")

        conversation.offloads = ["u:c": AssistantOffload(path: "/.offloads/x/tools/file_write_c.txt", tokens: 9, bytes: 1200)]
        XCTAssertEqual(conversation.offloadCandidates(from: 0).map(\.key), ["r:a"])
        let request = conversation.agentMessages()
        let input = request.flatMap(\.parts).compactMap { part -> String? in
            if case .toolUse(_, "file_write", let input, _) = part { return input["content"] as? String }
            return nil
        }
        XCTAssertEqual(input.count, 1)
        XCTAssertTrue(input[0].hasPrefix("<system-reminder>\n[Minis System Notice]"), input[0])
        XCTAssertTrue(AssistantOffloadText.isStub(input[0]))
    }

    func testDeletingAChatRemovesItsOffloads() throws {
        let store = AssistantOffloadStore(workspace: AssistantWorkspace(root: root))
        let chat = UUID()
        let path = try XCTUnwrap(store.save("hello", chat: chat, toolName: "web/fetch", callId: "toolu_01abcdefghijkl"))
        XCTAssertTrue(path.hasSuffix("/tools/web_fetch_abcdefghijkl.txt"), path)
        XCTAssertTrue(AssistantOffloadStore.isOffloadPath(path))
        store.removeAll(chat: chat)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".offloads/\(chat.uuidString.lowercased())").path))
    }
}
