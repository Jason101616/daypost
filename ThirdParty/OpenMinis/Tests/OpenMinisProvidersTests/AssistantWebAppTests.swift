import Foundation
@testable import OpenMinisProviders
import XCTest

final class AssistantWebAppTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("AssistantWebAppTests-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testTitleIsReadLikeUpstream() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = folder.appendingPathComponent("timer.html")
        try Data("<html><HEAD><Title lang=en>  Tea &amp; Timer </TITLE></head></html>".utf8).write(to: page)
        XCTAssertEqual(AssistantWebApp.title(of: page), "Tea & Timer")
        try Data("<html><title> </title></html>".utf8).write(to: page)
        XCTAssertNil(AssistantWebApp.title(of: page))
        XCTAssertTrue(AssistantWebApp.isHTML("/a/B.HTM"))
        XCTAssertFalse(AssistantWebApp.isHTML("/a/b.md"))
    }

    func testSaveRenameRemoveAndSamePathOnce() {
        let store = AssistantWebAppStore(file: folder.appendingPathComponent("apps.json"))
        let first = store.save(title: "", path: "/apps/timer.html", now: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(first.title, "timer")
        let second = store.save(title: "Notes", path: "/mounts/Docs/notes.html", now: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(store.all().map(\.title), ["Notes", "timer"])
        let again = store.save(title: "Tea Timer", path: "/apps/timer.html")
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(store.all().count, 2)
        store.rename(second.id, to: "  ")
        XCTAssertEqual(store.app(second.id)?.title, "Notes")
        store.remove(first.id)
        XCTAssertEqual(store.all().map(\.id), [second.id])
    }
}
