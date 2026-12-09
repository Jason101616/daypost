import XCTest
@testable import OpenMinisProviders

/// Folders the user added, seen by the file tools at /mounts/<name>.
final class MountedFolderTests: XCTestCase {
    private var root: URL!
    private var vault: URL!
    private var photos: URL!
    private var workspace: AssistantWorkspace!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mounts-\(UUID().uuidString)")
        root = base.appendingPathComponent("workspace")
        vault = base.appendingPathComponent("Vault")
        photos = base.appendingPathComponent("Photos")
        for folder in [root!, vault!, photos!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "# Plan\nline 2".write(to: vault.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        try "caption".write(to: photos.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let mounts = [
            AssistantMount(name: "Vault", url: vault, writable: true),
            AssistantMount(name: "Photos", url: photos, writable: false),
        ]
        workspace = AssistantWorkspace(root: root, mounts: { mounts })
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func testMountsAppearUnderMountsAndStayContained() throws {
        XCTAssertEqual(workspace.list("/")?.map(\.path), ["/mounts"])
        XCTAssertEqual(workspace.list("/mounts")?.map(\.path), ["/mounts/Photos", "/mounts/Vault"])
        XCTAssertEqual(workspace.list("/mounts/Vault")?.map(\.path), ["/mounts/Vault/plan.md"])
        XCTAssertEqual(workspace.resolve("/var/minis/mounts/Vault/plan.md"), workspace.resolve("/mounts/Vault/plan.md"))
        XCTAssertNil(workspace.resolve("/mounts/Vault/../Photos/a.txt"), "one folder cannot reach another")
        XCTAssertNil(workspace.resolve("/mounts/Vault/../../escape.txt"))
        XCTAssertNil(workspace.mount(for: "/mounts/Nope/a.txt"))
        // Without added folders, /mounts is an ordinary workspace path.
        let plain = AssistantWorkspace(root: root)
        XCTAssertEqual(plain.resolve("/mounts/x.txt")?.path, root.appendingPathComponent("mounts/x.txt").standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertFalse(plain.isInMount("/mounts/x.txt"))
    }

    func testReadingAMountUsesTheFoldersScope() async throws {
        let read = FileReadTool(workspace: workspace)
        let list = FileListTool(workspace: workspace)
        XCTAssertEqual(read.readScope(AssistantArguments(["path": "/mounts/Vault/plan.md"])), .folders)
        XCTAssertEqual(read.readScope(AssistantArguments(["path": "/notes.md"])), AssistantScope.none)
        XCTAssertEqual(list.readScope(AssistantArguments(["path": "/mounts"])), .folders)
        XCTAssertEqual(list.readScope(AssistantArguments([:])), AssistantScope.none)
        let text = try await read.run(AssistantArguments(["path": "/mounts/Vault/plan.md"]))
        XCTAssertTrue(text.text.hasPrefix("[/mounts/Vault/plan.md | 13 bytes | 2 lines"), text.text)
    }

    func testChangesInAMountAlwaysAskAndReadOnlyFoldersRefuse() async throws {
        let write = FileWriteTool(workspace: workspace, asks: { false })
        let edit = FileEditTool(workspace: workspace, asks: { false })
        let inVault = AssistantArguments(["path": "/mounts/Vault/new.md", "content": "hi"])
        let asksInVault = await write.needsConfirmation(inVault)
        let asksInWorkspace = await write.needsConfirmation(AssistantArguments(["path": "/new.md", "content": "hi"]))
        XCTAssertTrue(asksInVault)
        XCTAssertFalse(asksInWorkspace)
        let preview = await write.preview(inVault)
        XCTAssertEqual(preview?.verb, "Save a file in your folder")
        let wrote = try await write.run(inVault)
        XCTAssertEqual(wrote.text, "Wrote to /mounts/Vault/new.md (2 bytes)")
        XCTAssertEqual(try String(contentsOf: vault.appendingPathComponent("new.md"), encoding: .utf8), "hi")

        let refused = try await write.run(AssistantArguments(["path": "/mounts/Photos/b.txt", "content": "x"]))
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.contains("read-only"), refused.text)
        let editRefused = try await edit.run(AssistantArguments(["path": "/mounts/Photos/a.txt", "old_string": "caption", "new_string": "x"]))
        XCTAssertTrue(editRefused.isError)
        XCTAssertThrowsError(try workspace.delete("/mounts/Photos/a.txt"))
        XCTAssertThrowsError(try workspace.delete("/mounts/Vault"), "a folder's top is never removed")
        let rootWrite = try await write.run(AssistantArguments(["path": "/mounts", "content": "x"]))
        XCTAssertTrue(rootWrite.isError)
        try workspace.delete("/mounts/Vault/new.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.appendingPathComponent("new.md").path))
    }

    @MainActor
    func testAChatAsksOncePerConversationBeforeReadingAMount() async {
        let read = FileReadTool(workspace: workspace)
        let client = ScriptedClient([
            [.toolCallComplete(id: "c1", name: "file_read", args: ["tool_title": "Read", "path": "/mounts/Vault/plan.md"], metadata: nil), .done(stopReason: .toolUse)],
            [.toolCallComplete(id: "c2", name: "file_read", args: ["tool_title": "Read", "path": "/mounts/Vault/plan.md"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("Done."), .done(stopReason: .endTurn)],
        ])
        let chat = AssistantChat(
            conversation: AssistantConversation(), connections: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "m")],
            tools: [read], policy: AssistantPolicy(enabledScopes: [.folders]), instructions: "", seesImages: true, store: nil,
            client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.send("Read my plan")
        var asked: [AssistantConsentRequest] = []
        while chat.isRunning {
            if let request = chat.pendingConsent {
                asked.append(request)
                chat.answer(.allowForConversation)
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(asked, [.read(.folders, title: "Read")])
        XCTAssertEqual(chat.conversation.grantedScopes, [.folders])
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).map(\.status), [.done, .done])
    }

    func testTheStoreKeepsBookmarksAndUpstreamsNameRules() throws {
        let file = root.deletingLastPathComponent().appendingPathComponent("mounts.json")
        let store = AssistantMountStore(file: file)
        XCTAssertThrowsError(try store.add(vault, name: "a/b", allowWrite: true)) { XCTAssertEqual($0 as? AssistantMountStore.AddError, .invalidName) }
        XCTAssertThrowsError(try store.add(vault, name: "..", allowWrite: true))
        let entry = try store.add(vault, name: " Vault ", allowWrite: true)
        XCTAssertEqual(entry.name, "Vault")
        XCTAssertTrue(entry.isWritable, "the probe could write")
        XCTAssertThrowsError(try store.add(photos, name: "Vault", allowWrite: true)) { XCTAssertEqual($0 as? AssistantMountStore.AddError, .nameTaken) }
        XCTAssertEqual(store.mounts().map(\.name), ["Vault"])
        XCTAssertEqual(store.mounts().first?.url.resolvingSymlinksInPath().path, vault.resolvingSymlinksInPath().path)

        store.setAllowWrite(entry.id, false)
        try store.rename(entry.id, to: "Notes")
        let reopened = AssistantMountStore(file: file)
        XCTAssertEqual(reopened.entries.map(\.name), ["Notes"])
        XCTAssertEqual(reopened.mounts().first?.writable, false)
        reopened.remove(entry.id)
        XCTAssertTrue(AssistantMountStore(file: file).entries.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vault.appendingPathComponent("plan.md").path), "removing a folder keeps its files")
        XCTAssertEqual(AssistantMountEntry.sourceName(for: URL(fileURLWithPath: "/x/Mobile Documents/iCloud~md~obsidian/Documents/Vault")), "obsidian › Documents › Vault")
    }
}
