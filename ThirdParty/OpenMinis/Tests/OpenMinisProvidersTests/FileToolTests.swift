import XCTest
@testable import OpenMinisProviders

final class FileToolTests: XCTestCase {
    private var root: URL!
    private var workspace: AssistantWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        workspace = AssistantWorkspace(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testPathsStayInsideTheWorkspace() throws {
        XCTAssertNotNil(workspace.resolve("/notes/a.md"))
        XCTAssertEqual(workspace.resolve("/var/minis/workspace/a.md"), workspace.resolve("a.md"))
        XCTAssertNil(workspace.resolve("../escape.txt"))
        XCTAssertNil(workspace.resolve("/notes/../../escape.txt"))
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertNil(workspace.resolve("/link/secret.txt"), "a link out of the workspace is refused")
    }

    func testWriteAppendReadAndPage() async throws {
        let write = FileWriteTool(workspace: workspace)
        let noDir = try await write.run(AssistantArguments(["path": "/trip/plan.md", "content": "x"]))
        XCTAssertTrue(noDir.isError)
        let first = try await write.run(AssistantArguments(["path": "/trip/plan.md", "content": "line 1\nline 2\n", "create_dirs": true]))
        XCTAssertEqual(first.text, "Wrote to /trip/plan.md (14 bytes)")
        let appended = try await write.run(AssistantArguments(["path": "/trip/plan.md", "content": "line 3", "append": true]))
        XCTAssertEqual(appended.text, "Appended to /trip/plan.md (6 bytes)")

        let read = FileReadTool(workspace: workspace)
        let all = try await read.run(AssistantArguments(["path": "/trip/plan.md"]))
        XCTAssertEqual(all.text, "[/trip/plan.md | 20 bytes | 3 lines | showing lines 1-3 of 3]\nline 1\nline 2\nline 3")
        let tail = try await read.run(AssistantArguments(["path": "/trip/plan.md", "direction": "tail", "lines": 1]))
        XCTAssertTrue(tail.text.hasSuffix("showing lines 3-3 of 3]\nline 3"), tail.text)

        let long = (1...100).map { "row \($0) " + String(repeating: "x", count: 40) }.joined(separator: "\n")
        _ = try await write.run(AssistantArguments(["path": "/long.txt", "content": long]))
        let paged = try await read.run(AssistantArguments(["path": "/long.txt", "max_length": 500]))
        XCTAssertTrue(paged.text.contains("truncated at 500 chars, next_offset=11"), paged.text)
        let next = try await read.run(AssistantArguments(["path": "/long.txt", "offset": 11, "lines": 1]))
        XCTAssertTrue(next.text.contains("\nrow 11 "), next.text)

        try Data([0x50, 0x4b, 0, 1]).write(to: root.appendingPathComponent("a.zip"))
        let binary = try await read.run(AssistantArguments(["path": "/a.zip"]))
        XCTAssertTrue(binary.text.contains("binary file"))

        let list = try await FileListTool(workspace: workspace).run(AssistantArguments([:]))
        XCTAssertEqual(list.text.components(separatedBy: "\n").first, "/trip/")
        XCTAssertTrue(list.text.contains("/long.txt ("))
    }

    func testEditExactFuzzyAmbiguousAndMissing() async throws {
        try "He said “hello”  there\nbye\nbye\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let edit = FileEditTool(workspace: workspace)
        let fuzzy = try await edit.run(AssistantArguments(["path": "/a.txt", "old_string": "said \"hello\" there", "new_string": "said hi"]))
        XCTAssertTrue(fuzzy.text.hasPrefix("Edited /a.txt (1 replacement"), fuzzy.text)
        XCTAssertTrue(fuzzy.text.contains("fuzzy-matched"))
        let ambiguous = try await edit.run(AssistantArguments(["path": "/a.txt", "old_string": "bye", "new_string": "ciao"]))
        XCTAssertTrue(ambiguous.isError)
        XCTAssertTrue(ambiguous.text.contains("matches 2 locations"))
        let all = try await edit.run(AssistantArguments(["path": "/a.txt", "old_string": "bye", "new_string": "ciao", "replace_all": true]))
        XCTAssertTrue(all.text.contains("2 replacements"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "He said hi\nciao\nciao\n")
        let missing = try await edit.run(AssistantArguments(["path": "/a.txt", "old_string": "nothing like this", "new_string": "x"]))
        XCTAssertTrue(missing.text.contains("old_string not found in /a.txt"))
        XCTAssertTrue(missing.text.contains("First 20 lines:\n1: He said hi"))
    }

    func testConsentDeleteAndScopes() async throws {
        let write = FileWriteTool(workspace: workspace)
        XCTAssertEqual(write.spec.scope, .none)
        let quiet = await write.needsConfirmation(AssistantArguments(["path": "/a", "content": "b"]))
        XCTAssertFalse(quiet, "the Assistant's own files are written without asking by default")
        let asking = await FileWriteTool(workspace: workspace, asks: { true }).needsConfirmation(AssistantArguments([:]))
        XCTAssertTrue(asking)
        let delete = FileDeleteTool(workspace: workspace)
        let deleteAsks = await delete.needsConfirmation(AssistantArguments(["path": "/a"]))
        XCTAssertTrue(deleteAsks)
        _ = try await write.run(AssistantArguments(["path": "/a.txt", "content": "b"]))
        let gone = try await delete.run(AssistantArguments(["path": "/a.txt"]))
        XCTAssertEqual(gone.text, "Deleted /a.txt")
        let root = try await delete.run(AssistantArguments(["path": "/"]))
        XCTAssertTrue(root.isError, "the workspace itself cannot be deleted")
    }
}
