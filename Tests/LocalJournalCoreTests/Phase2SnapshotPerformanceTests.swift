import XCTest
@testable import LocalJournalCore

final class Phase2SnapshotPerformanceTests: XCTestCase {
    func testWarmSnapshotInvalidatesSameSizeRewriteWithRestoredModificationDate() async throws {
        let fixture = try makeFixture(entryCount: 1, bodyBytes: 1_024)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let repository = FileJournalRepository(rootURL: fixture.root)
        let first = try await repository.snapshot()
        XCTAssertEqual(first.active.first?.entry.body, String(repeating: "x", count: 1_024))

        let markdownURL = fixture.month
            .appendingPathComponent("2026-07-11-12000000-00000000.md")
        let attributes = try FileManager.default.attributesOfItem(atPath: markdownURL.path)
        let originalModificationDate = try XCTUnwrap(attributes[.modificationDate] as? Date)
        try Data(String(repeating: "y", count: 1_024).utf8).write(to: markdownURL)
        try FileManager.default.setAttributes(
            [.modificationDate: originalModificationDate],
            ofItemAtPath: markdownURL.path
        )

        let second = try await repository.snapshot()
        XCTAssertEqual(
            second.active.first?.entry.body,
            String(repeating: "y", count: 1_024),
            "The warm cache must include inode ctime and never trust only size/mtime."
        )
    }

    func testWarm2500EntrySnapshotMeetsP95Budget() async throws {
        let fixture = try makeFixture(entryCount: 2_500, bodyBytes: 1_024)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let repository = FileJournalRepository(rootURL: fixture.root)

        let warmup = try await repository.snapshot()
        XCTAssertEqual(warmup.active.count, 2_500)
        XCTAssertTrue(warmup.issues.isEmpty)

        var durations: [Duration] = []
        for _ in 0..<10 {
            let started = ContinuousClock.now
            let snapshot = try await repository.snapshot()
            durations.append(started.duration(to: .now))
            XCTAssertEqual(snapshot.active.count, 2_500)
        }
        let p95 = try XCTUnwrap(durations.sorted().last)
        XCTAssertLessThan(
            p95,
            .milliseconds(1_500),
            "Warm 2,500-entry snapshot exceeded the Phase 2 p95 budget: \(p95)"
        )
    }

    private func makeFixture(
        entryCount: Int,
        bodyBytes: Int
    ) throws -> (root: URL, month: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournal-Phase2Snapshot-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        let month = root
            .appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent("2026", isDirectory: true)
            .appendingPathComponent("07", isDirectory: true)
        try FileManager.default.createDirectory(at: month, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let body = Data(String(repeating: "x", count: bodyBytes).utf8)
        for index in 0..<entryCount {
            let basename = String(format: "2026-07-11-12000000-%08X", index)
            let sidecar = JournalSidecar(
                schemaVersion: 2,
                entryID: basename,
                date: "2026-07-11",
                title: "Entry \(index)",
                lastEditedDevice: "performance-fixture",
                updatedAt: Date(timeIntervalSince1970: 1_752_192_000)
            )
            try body.write(
                to: month.appendingPathComponent("\(basename).md")
            )
            try encoder.encode(sidecar).write(
                to: month.appendingPathComponent("\(basename).json")
            )
        }
        return (root, month)
    }
}
