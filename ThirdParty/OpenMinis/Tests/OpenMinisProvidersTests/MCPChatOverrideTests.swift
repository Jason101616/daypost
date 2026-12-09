import XCTest
@testable import OpenMinisProviders

@MainActor
final class MCPChatOverrideTests: XCTestCase {
    private func store() -> MCPStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = MCPStore(directory: dir, oauth: .inMemory())
        store.add(MCPServerConfig(id: "notes", enabled: true, createdAt: 2, url: "https://notes.example.com/mcp"))
        store.add(MCPServerConfig(id: "tickets", enabled: false, createdAt: 1, url: "https://tickets.example.com/mcp"))
        return store
    }

    func testUpstreamOverrideRule() {
        let store = store()
        XCTAssertEqual(store.promptServers.map(\.id), ["notes"])

        let off = store.override(nil, server: "notes", enabled: false)
        XCTAssertEqual(off, ["notes": false])
        XCTAssertEqual(store.promptServers(overrides: off).map(\.id), [], "off for this chat only")
        XCTAssertEqual(store.promptServers.map(\.id), ["notes"], "other chats keep it")

        let both = store.override(off, server: "tickets", enabled: true)
        XCTAssertEqual(store.promptServers(overrides: both).map(\.id), ["tickets"], "a server off by default can be on for one chat")
        XCTAssertNil(store.override(store.override(both, server: "notes", enabled: true), server: "tickets", enabled: false),
                     "an override equal to the server's own switch is dropped")
    }

    func testToolsFollowTheChat() async throws {
        let store = store()
        let list = MCPListToolsTool(store: store, overrides: ["notes": false, "tickets": true])
        XCTAssertEqual(list.spec.parameters.first?.enumValues, ["tickets"])
        let call = MCPCallTool(store: store, overrides: ["notes": false])
        let refused = try await call.run(AssistantArguments(["server": "notes", "tool": "search", "arguments": "{}"]))
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.contains("turned off"), refused.text)

        var conversation = AssistantConversation()
        conversation.mcpOverrides = ["notes": false]
        let decoded = try JSONDecoder().decode(AssistantConversation.self, from: JSONEncoder().encode(conversation))
        XCTAssertEqual(decoded.mcpOverrides, ["notes": false], "kept with the chat, so it syncs")
    }
}
