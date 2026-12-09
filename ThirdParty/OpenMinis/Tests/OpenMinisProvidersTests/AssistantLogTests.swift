import Foundation
@testable import OpenMinisProviders
import XCTest

final class AssistantLogTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("AssistantLogTests-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testWritesDailyFileWithUpstreamEntryFormatAndScrubsKeys() {
        let log = AssistantLog()
        log.configure(directory: directory, enabled: true)
        log.write("Chat", "request gpt · key sk-abcdefghijkl Bearer xyz.123")
        log.flush()
        let files = log.files()
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].kind, .running)
        XCTAssertTrue(files[0].name.hasPrefix("assistant-"))
        let text = log.read(files[0])
        XCTAssertTrue(text.contains("[INFO] [Chat] request gpt"))
        XCTAssertFalse(text.contains("abcdefghijkl"))
        XCTAssertFalse(text.contains("xyz.123"))
        XCTAssertNotNil(text.range(of: #"^\[\d\d:\d\d:\d\d\] \d{4}-\d\d-\d\d \d\d:\d\d:\d\d"#, options: .regularExpression))
    }

    func testOffWritesNothingButCrashReportsStillLand() {
        let log = AssistantLog()
        log.configure(directory: directory, enabled: false)
        log.write("Chat", "hello")
        log.writeCrash("MetricKit report", at: Date())
        log.flush()
        XCTAssertEqual(log.files().map(\.kind), [.crash])
    }

    func testUnconfiguredLogStaysOffDisk() {
        let log = AssistantLog()
        log.write("Chat", "hello")
        log.flush()
        XCTAssertTrue(log.files().isEmpty)
        XCTAssertNil(log.writeCrash("x", at: Date()))
    }

    func testPruneDropsFilesOlderThanFifteenDays() {
        let log = AssistantLog()
        log.configure(directory: directory, enabled: true)
        let old = Date().addingTimeInterval(-20 * 86_400)
        log.write("Chat", "old", at: old)
        log.writeCrash("old crash", at: old)
        log.write("Chat", "new")
        log.flush()
        XCTAssertEqual(log.files().count, 3)
        log.prune()
        XCTAssertEqual(log.files().count, 1)
        log.deleteAll()
        XCTAssertTrue(log.files().isEmpty)
    }

    func testExportBundleIsSanitised() throws {
        let root = directory.appendingPathComponent("bundle")
        let written = try CrashDiagnosticsExport.writeBundle([
            .init(kind: .log, path: "logs/a.log") { "mail me at a@b.com https://x.test/p?token=1" },
        ], into: root, header: "Daypost diagnostics")
        XCTAssertEqual(written, ["logs/a.log", "README.txt"])
        let text = try String(contentsOf: root.appendingPathComponent("logs/a.log"), encoding: .utf8)
        XCTAssertFalse(text.contains("a@b.com"))
        XCTAssertFalse(text.contains("token=1"))
    }
}
