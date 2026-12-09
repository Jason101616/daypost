import XCTest
@testable import OpenMinisProviders

/// Upstream's `@` file mentions over the Assistant's workspace.
final class FileMentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ path: String, daysOld: Double = 30, folder: Bool = false) -> AssistantFileMention {
        AssistantFileMention(path: path, isDirectory: folder, modifiedAt: now.addingTimeInterval(-daysOld * 86_400))
    }

    func testTokenOpensOnlyAfterASpaceOrAtTheStart() {
        XCTAssertEqual(AssistantFileMentions.query(in: "@"), "")
        XCTAssertEqual(AssistantFileMentions.query(in: "read @pla"), "pla")
        XCTAssertEqual(AssistantFileMentions.query(in: "line\n@pla"), "pla")
        XCTAssertNil(AssistantFileMentions.query(in: "mail me@example.com"))
        XCTAssertNil(AssistantFileMentions.query(in: "read @plan.md "))
    }

    func testInsertingReplacesTheToken() {
        XCTAssertEqual(AssistantFileMentions.inserting(entry("/trip/plan.md"), into: "read @pla"), "read @/trip/plan.md ")
    }

    func testRankingFollowsUpstreamTiers() {
        let entries = [
            entry("/notes/xplan.txt"),
            entry("/plans/a.md"),
            entry("/trip/day-plan.md"),
            entry("/plan.md"),
            entry("/plan"),
            entry("/plan-b.md"),
        ]
        let ranked = AssistantFileMentions.matches(entries, query: "plan", now: now).map(\.path)
        XCTAssertEqual(ranked, ["/plan", "/plan.md", "/plan-b.md", "/trip/day-plan.md", "/notes/xplan.txt", "/plans/a.md"])
        XCTAssertTrue(AssistantFileMentions.matches(entries, query: "zzz", now: now).isEmpty)
    }

    func testRecencyOnlyBreaksTies() {
        let ranked = AssistantFileMentions.matches(
            [entry("/a/plan-old.md", daysOld: 50), entry("/b/plan-new.md", daysOld: 1)], query: "plan", now: now
        ).map(\.path)
        XCTAssertEqual(ranked, ["/b/plan-new.md", "/a/plan-old.md"])
    }

    func testScanListsTheWorkspaceToDepthThree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let deep = root.appendingPathComponent("a/b/c/d", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("top.md"))
        try Data("x".utf8).write(to: deep.appendingPathComponent("too-deep.md"))
        let paths = Set(AssistantFileMentions.scan(AssistantWorkspace(root: root)).map(\.path))
        XCTAssertTrue(paths.contains("/top.md"))
        XCTAssertTrue(paths.contains("/a/b/c"))
        XCTAssertFalse(paths.contains("/a/b/c/d/too-deep.md"))
    }
}
