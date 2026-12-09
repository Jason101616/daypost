import XCTest
@testable import OpenMinisProviders

/// Assistant backup: upstream's ZIP, encryption and Merge rule over Daypost's folders.
final class BackupTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("backup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func write(_ text: String, _ path: String, in root: URL, modified: Date? = nil) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
    }

    private func read(_ path: String, in root: URL) -> String? {
        (try? Data(contentsOf: root.appendingPathComponent(path))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func source() throws -> URL {
        let root = temp.appendingPathComponent("source", isDirectory: true)
        try write("{\"id\":1}", "Assistant/chat-1.json", in: root)
        try write("notes", "Assistant-Workspace/Shared/notes.md", in: root)
        try write("I like tea", "Assistant-Memory/MEMORY.md", in: root)
        try write("---\nname: Packing\n---\n", "Assistant-Skills/packing/SKILL.md", in: root)
        try write("{}", "Assistant-MCP/servers.json", in: root)
        try write("junk", "Assistant-cloud/state.bin", in: root)
        try write("x", "Assistant-Workspace/.DS_Store", in: root)
        return root
    }

    private func export(_ root: URL, _ categories: Set<AssistantBackup.Category> = Set(AssistantBackup.Category.allCases), passphrase: String? = nil) throws -> URL {
        let package = temp.appendingPathComponent("\(UUID().uuidString).daypostbak")
        try AssistantBackup.export(root: root, categories: categories, passphrase: passphrase, to: package,
                                   deviceName: "Test iPhone", appVersion: "1.2", build: "110",
                                   now: Date(timeIntervalSince1970: 1_800_000_000))
        return package
    }

    func testRoundTripRestoresEveryChosenFolderAndNothingElse() throws {
        let package = try export(try source())
        let summary = try AssistantBackup.summary(of: package)
        XCTAssertFalse(summary.encrypted)
        XCTAssertEqual(summary.deviceName, "Test iPhone")
        XCTAssertEqual(summary.categories[.chats]?.files, 1)
        XCTAssertEqual(summary.categories[.sharedFiles]?.files, 1, "Finder's .DS_Store is left out")

        let target = temp.appendingPathComponent("target", isDirectory: true)
        let report = try AssistantBackup.restore(from: package, into: target, categories: nil, passphrase: nil)
        XCTAssertEqual(report.imported, 5)
        XCTAssertEqual(read("Assistant/chat-1.json", in: target), "{\"id\":1}")
        XCTAssertEqual(read("Assistant-Skills/packing/SKILL.md", in: target), "---\nname: Packing\n---\n")
        XCTAssertNil(read("Assistant-cloud/state.bin", in: target), "sync state is never in a backup")
        XCTAssertEqual(report.categories, [.chats, .sharedFiles, .skills, .memory, .mcpServers])
    }

    func testOnlyTheChosenCategoriesAreWrittenOrRestored() throws {
        let package = try export(try source(), [.memory, .skills])
        XCTAssertEqual(Set(try AssistantBackup.summary(of: package).categories.keys), [.memory, .skills])
        let target = temp.appendingPathComponent("target", isDirectory: true)
        let report = try AssistantBackup.restore(from: package, into: target, categories: [.memory], passphrase: nil)
        XCTAssertEqual(report.imported, 1)
        XCTAssertNotNil(read("Assistant-Memory/MEMORY.md", in: target))
        XCTAssertNil(read("Assistant-Skills/packing/SKILL.md", in: target))
        XCTAssertThrowsError(try AssistantBackup.export(root: temp, categories: [], passphrase: nil, to: temp.appendingPathComponent("x"), deviceName: "", appVersion: "", build: ""))
    }

    func testMergeKeepsWhatIsNewerHereAndSkipsWhatIsTheSame() throws {
        let root = temp.appendingPathComponent("source", isDirectory: true)
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        try write("backup memory", "Assistant-Memory/MEMORY.md", in: root, modified: then)
        try write("backup soul", "Assistant-Memory/SOUL.md", in: root, modified: then)
        try write("same", "Assistant-Memory/same.md", in: root, modified: then)
        let package = try export(root)

        let target = temp.appendingPathComponent("target", isDirectory: true)
        try write("edited later here", "Assistant-Memory/MEMORY.md", in: target, modified: then.addingTimeInterval(60))
        try write("older here", "Assistant-Memory/SOUL.md", in: target, modified: then.addingTimeInterval(-60))
        try write("same", "Assistant-Memory/same.md", in: target)
        try write("only here", "Assistant-Memory/local.md", in: target)

        let report = try AssistantBackup.restore(from: package, into: target, categories: nil, passphrase: nil)
        XCTAssertEqual(report.updated, 1)
        XCTAssertEqual(report.skipped, 2)
        XCTAssertEqual(read("Assistant-Memory/MEMORY.md", in: target), "edited later here")
        XCTAssertEqual(read("Assistant-Memory/SOUL.md", in: target), "backup soul")
        XCTAssertEqual(read("Assistant-Memory/local.md", in: target), "only here", "Merge never deletes")
    }

    func testEncryptedPackagesNeedTheRightPassphrase() throws {
        let package = try export(try source(), [.memory], passphrase: "correct horse")
        let summary = try AssistantBackup.summary(of: package)
        XCTAssertTrue(summary.encrypted)
        XCTAssertEqual(summary.categories[.memory]?.files, 1, "what a package holds is readable before the passphrase")

        let names = try BackupPackageReader.listEntries(at: package)
        XCTAssertTrue(names.contains("data/Assistant-Memory/MEMORY.md.enc"))
        XCTAssertFalse(names.contains("data/Assistant-Memory/MEMORY.md"))
        let raw = try Data(contentsOf: package)
        XCTAssertNil(raw.range(of: Data("I like tea".utf8)), "no plaintext in the package")

        let target = temp.appendingPathComponent("target", isDirectory: true)
        XCTAssertThrowsError(try AssistantBackup.restore(from: package, into: target, categories: nil, passphrase: nil)) {
            XCTAssertEqual($0 as? AssistantBackup.Failure, .needsPassphrase)
        }
        XCTAssertThrowsError(try AssistantBackup.restore(from: package, into: target, categories: nil, passphrase: "wrong")) {
            XCTAssertEqual($0 as? AssistantBackup.Failure, .wrongPassphrase)
        }
        let report = try AssistantBackup.restore(from: package, into: target, categories: nil, passphrase: "correct horse")
        XCTAssertEqual(report.imported, 1)
        XCTAssertEqual(read("Assistant-Memory/MEMORY.md", in: target), "I like tea")
    }

    func testDamagedOrForeignFilesAreRefused() throws {
        let package = try export(try source(), [.memory])
        var bytes = try Data(contentsOf: package)
        if let at = bytes.range(of: Data("I like tea".utf8)) { bytes.replaceSubrange(at, with: Data("I like tee".utf8)) }
        let damaged = temp.appendingPathComponent("damaged.daypostbak")
        try bytes.write(to: damaged)
        let target = temp.appendingPathComponent("target", isDirectory: true)
        XCTAssertThrowsError(try AssistantBackup.restore(from: damaged, into: target, categories: nil, passphrase: nil))
        XCTAssertNil(read("Assistant-Memory/MEMORY.md", in: target), "nothing is written from a damaged package")

        let text = temp.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: text)
        XCTAssertThrowsError(try AssistantBackup.summary(of: text)) {
            XCTAssertEqual($0 as? AssistantBackup.Failure, .notABackup)
        }
    }

    func testMemberPathsCannotLeaveTheirFolder() {
        let root = URL(fileURLWithPath: "/tmp/root")
        XCTAssertNotNil(AssistantBackup.safeTarget("Assistant-Memory/MEMORY.md", category: .memory, root: root))
        XCTAssertNil(AssistantBackup.safeTarget("Assistant-Memory/../Assistant-cloud/x", category: .memory, root: root))
        XCTAssertNil(AssistantBackup.safeTarget("Assistant-Skills/x.md", category: .memory, root: root))
        XCTAssertNil(AssistantBackup.safeTarget("Assistant-Memory", category: .memory, root: root))
        XCTAssertNil(AssistantBackup.safeTarget("Assistant-Memory//x", category: .memory, root: root))
    }

    func testStoreListsAreJoinedByIdWithTheLocalItemWinning() throws {
        let root = temp.appendingPathComponent("source", isDirectory: true)
        try write(#"[{"id":"a","label":"backup a"},{"id":"b","label":"backup b"}]"#, "Assistant-Scheduled/jobs.json", in: root)
        try write(#"{"mcpServers":{"one":{"url":"https://one"},"two":{"url":"https://two"}}}"#, "Assistant-MCP/servers.json", in: root)
        let chat = UUID()
        try write("{}", "Assistant/\(chat.uuidString).json", in: root)
        let package = try export(root)

        let target = temp.appendingPathComponent("target", isDirectory: true)
        try write(#"[{"id":"a","label":"edited here"},{"id":"c","label":"only here"}]"#, "Assistant-Scheduled/jobs.json", in: target)
        try write(#"{"mcpServers":{"one":{"url":"https://changed"}}}"#, "Assistant-MCP/servers.json", in: target)
        let report = try AssistantBackup.restore(from: package, into: target, categories: nil, passphrase: nil)
        XCTAssertEqual(report.chats, [chat])

        let jobs = try JSONSerialization.jsonObject(with: Data(contentsOf: target.appendingPathComponent("Assistant-Scheduled/jobs.json"))) as! [[String: String]]
        XCTAssertEqual(jobs.map { $0["id"]! }, ["a", "c", "b"])
        XCTAssertEqual(jobs[0]["label"], "edited here")
        let servers = try JSONSerialization.jsonObject(with: Data(contentsOf: target.appendingPathComponent("Assistant-MCP/servers.json"))) as! [String: [String: [String: String]]]
        XCTAssertEqual(servers["mcpServers"]?["one"]?["url"], "https://changed")
        XCTAssertEqual(servers["mcpServers"]?["two"]?["url"], "https://two")

        let again = try AssistantBackup.restore(from: package, into: target, categories: nil, passphrase: nil)
        XCTAssertEqual(again.updated, 0, "a second restore changes nothing")
        XCTAssertEqual(again.imported, 0)
    }
}
