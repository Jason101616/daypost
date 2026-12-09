import XCTest
@testable import OpenMinisProviders

/// Upstream's storage screen over Daypost's Assistant folders.
final class StorageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ bytes: Int, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 65, count: bytes).write(to: url)
    }

    func testChatsCountTheirOffloadedFilesAndOrphansAreFound() throws {
        let store = AssistantStore(directory: root.appendingPathComponent("Assistant"))
        let workspace = AssistantWorkspace(root: root.appendingPathComponent("Assistant-Workspace"))
        let small = AssistantConversation()
        let big = AssistantConversation()
        try store.save(small)
        try store.save(big)
        try write(5_000, "Assistant-Workspace/.offloads/\(big.id.uuidString.lowercased())/tools/web_fetch_1.txt")
        let gone = UUID()
        try write(700, "Assistant-Workspace/.offloads/\(gone.uuidString.lowercased())/tools/x.txt")

        let chats = AssistantStorage.chats(store: store, workspace: workspace)
        XCTAssertEqual(chats.map(\.id), [big.id, small.id], "largest first")
        XCTAssertEqual(chats[0].fileBytes, 5_000)
        XCTAssertEqual(chats[1].fileBytes, 0)
        XCTAssertGreaterThan(chats[0].chatBytes, 0)

        let orphans = AssistantStorage.orphans(store: store, workspace: workspace)
        XCTAssertEqual(orphans.folders.map(\.lastPathComponent), [gone.uuidString.lowercased()])
        XCTAssertEqual(orphans.bytes, 700)
        AssistantStorage.remove(orphans)
        XCTAssertTrue(AssistantStorage.orphans(store: store, workspace: workspace).folders.isEmpty)

        AssistantStorage.clearFiles(of: big.id, workspace: workspace)
        XCTAssertEqual(AssistantStorage.chats(store: store, workspace: workspace).first { $0.id == big.id }?.fileBytes, 0)
        XCTAssertEqual(try store.list().count, 2, "clearing files keeps the chat")
    }

    func testUsageAndCaches() throws {
        try write(1_000, "Assistant-Memory/MEMORY.md")
        try write(300, "Caches/com.openminis.app.models-cache/a.json")
        try write(50, "Caches/com.other.app/keep.json")
        let caches = root.appendingPathComponent("Caches")
        let usage = AssistantStorage.usage(root: root, caches: caches)
        XCTAssertEqual(usage.categories[.memory], 1_000)
        XCTAssertEqual(usage.caches, 300)
        XCTAssertEqual(usage.total, 1_300)
        XCTAssertEqual(AssistantStorage.clearCaches(caches), 300)
        XCTAssertTrue(FileManager.default.fileExists(atPath: caches.appendingPathComponent("com.other.app/keep.json").path), "other apps' caches stay")
        XCTAssertEqual(AssistantStorage.usage(root: root, caches: caches).caches, 0)
    }
}
