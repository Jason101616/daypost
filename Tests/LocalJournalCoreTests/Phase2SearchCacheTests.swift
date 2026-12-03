import XCTest
@testable import LocalJournalCore

final class Phase2SearchCacheTests: XCTestCase {
    func testRebuildReplacesStaleRowsAndKeepsSameDayEntryIDsDistinct() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let first = makeEntry(
            entryID: "2026-07-11-first",
            title: "First lighthouse",
            body: "stale-only-token"
        )
        let second = makeEntry(
            entryID: "2026-07-11-second",
            title: "Second lighthouse",
            body: "surviving-token"
        )

        try cache.rebuild(from: [first, second])
        XCTAssertEqual(
            Set(try cache.search("lighthouse").map(\.entryID)),
            [first.id, second.id]
        )

        try cache.rebuild(from: [second])
        XCTAssertTrue(try cache.search("stale-only-token").isEmpty)
        XCTAssertEqual(try cache.search("surviving-token").map(\.entryID), [second.id])
    }

    func testIncrementalUpsertAndRemoveKeepTableAndFTSInSync() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let original = makeEntry(
            entryID: "2026-07-11-incremental",
            title: "Original aurora",
            body: "before-token"
        )
        let updated = makeEntry(
            entryID: original.id,
            title: "Updated aurora",
            body: "after-token"
        )

        try cache.upsert(original)
        XCTAssertEqual(try cache.search("before-token").map(\.entryID), [original.id])
        try cache.upsert(updated)
        XCTAssertTrue(try cache.search("before-token").isEmpty)
        XCTAssertEqual(try cache.search("after-token").map(\.entryID), [original.id])

        try cache.remove(entryID: original.id)
        XCTAssertTrue(try cache.search("after-token").isEmpty)
        XCTAssertTrue(try cache.search("").isEmpty)
    }

    func testArbitraryUserTextIsEscapedBeforeFTSMatch() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let entry = makeEntry(
            entryID: "2026-07-11-special",
            title: "C++ quoted draft",
            body: "parentheses (and) operators OR remain user text"
        )
        try cache.rebuild(from: [entry])

        XCTAssertEqual(try cache.search("C++").map(\.entryID), [entry.id])
        XCTAssertNoThrow(try cache.search("\" OR ( - title:"))
        XCTAssertNoThrow(try cache.search("operators OR"))
        XCTAssertTrue(try cache.search("", limit: 0).isEmpty)
        XCTAssertTrue(try cache.search("draft", limit: 0).isEmpty)
    }

    func testChineseWordsInsideASentenceAreFound() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let trip = makeEntry(
            entryID: "2026-07-01-trip",
            title: "京都之旅",
            body: "今天去了京都，参观了清水寺和金阁寺。晚上吃了拉面。"
        )
        let routine = makeEntry(
            entryID: "2026-07-02-routine",
            title: "日常",
            body: "早上跑步,然后上班。 Lunch with Alex at the cafe."
        )
        try cache.rebuild(from: [trip, routine])

        // Default FTS5 tokenization keeps a run of Han characters as one
        // token, so only a prefix of the run used to match.
        XCTAssertEqual(try cache.search("清水寺").map(\.entryID), [trip.id])
        XCTAssertEqual(try cache.search("拉面").map(\.entryID), [trip.id])
        XCTAssertEqual(try cache.search("跑步").map(\.entryID), [routine.id])
        XCTAssertEqual(try cache.search("上班").map(\.entryID), [routine.id])
        XCTAssertEqual(try cache.search("京都").map(\.entryID), [trip.id])
        XCTAssertEqual(try cache.search("京").map(\.entryID), [trip.id])
        XCTAssertTrue(try cache.search("东京").isEmpty)
        // Every token must match, in the title or the body.
        XCTAssertEqual(try cache.search("京都 拉面").map(\.entryID), [trip.id])
        XCTAssertTrue(try cache.search("京都 上班").isEmpty)
        // Mixed Latin and Han text still works, and LIKE wildcards are literal.
        XCTAssertEqual(try cache.search("cafe").map(\.entryID), [routine.id])
        XCTAssertTrue(try cache.search("清_寺").isEmpty)
        XCTAssertTrue(try cache.search("清%寺").isEmpty)
        XCTAssertTrue(try cache.search("清水寺", limit: 0).isEmpty)
        let hit = try XCTUnwrap(cache.search("清水寺").first)
        XCTAssertTrue(hit.snippet.contains("[清水寺]"))
    }

    func testRebuild2500EntriesMeetsOneSecondReleaseBudget() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let body = String(repeating: "search-cache-payload ", count: 52)
        let entries = (0..<2_500).map { index in
            makeEntry(
                entryID: String(format: "2026-07-11-%04d", index),
                title: "Indexed entry \(index)",
                body: "\(body) unique-token-\(index)"
            )
        }

        let started = ContinuousClock.now
        try cache.rebuild(from: entries)
        let elapsed = started.duration(to: .now)

        XCTAssertLessThan(
            elapsed,
            .seconds(1),
            "2,500-entry SearchCache rebuild exceeded the Phase 2 Release budget: \(elapsed)"
        )
        XCTAssertEqual(try cache.search("unique-token-2499").map(\.entryID), [entries[2_499].id])
    }

    func testStartupProjectionPreservesFullTextAndMeetsHalfSecondBudget() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let body = String(repeating: "cached startup body ", count: 80)
        let entries = (0..<2_500).map { index in
            makeEntry(
                entryID: String(format: "2026-07-11-%04d", index),
                title: "Cached entry \(index)",
                body: "\(body)\(index)"
            )
        }
        try cache.rebuild(from: entries, owner: "icloud:account-a")

        let started = ContinuousClock.now
        let projection = try cache.startupProjection(owner: "icloud:account-a")
        let elapsed = started.duration(to: .now)

        XCTAssertEqual(projection.count, entries.count)
        XCTAssertEqual(
            projection.first(where: { $0.id == entries[1_337].id })?.body,
            entries[1_337].body
        )
        XCTAssertLessThan(
            elapsed,
            .milliseconds(500),
            "2,500-entry startup projection exceeded its 500 ms cache budget: \(elapsed)"
        )
    }

    func testStartupProjectionNeverServesAnotherOwnersRows() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let entry = makeEntry(
            entryID: "2026-07-11-private",
            title: "Account A only",
            body: "account-a-private-token"
        )

        // An index written before owners existed belongs to nobody provable.
        try cache.rebuild(from: [entry])
        XCTAssertNil(try cache.owner())
        XCTAssertTrue(try cache.startupProjection(owner: "icloud:account-a").isEmpty)

        try cache.rebuild(from: [entry], owner: "icloud:account-a")
        XCTAssertEqual(try cache.startupProjection(owner: "icloud:account-a").map(\.id), [entry.id])
        XCTAssertTrue(try cache.startupProjection(owner: "icloud:account-b").isEmpty)

        // Claiming for another account wipes the previous account's rows,
        // so a later search or startup paint cannot surface them either.
        XCTAssertTrue(try cache.claim(owner: "icloud:account-b"))
        XCTAssertEqual(try cache.owner(), "icloud:account-b")
        XCTAssertTrue(try cache.search("account-a-private-token").isEmpty)
        XCTAssertTrue(try cache.startupProjection(owner: "icloud:account-a").isEmpty)
        XCTAssertFalse(try cache.claim(owner: "icloud:account-b"))
    }

    func testBatchApplyUpsertsAndRemovesInOneOwnedTransaction() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = try SearchCache(url: fixture.cacheURL)
        let stale = makeEntry(entryID: "2026-07-11-stale", title: "Stale", body: "stale-token")
        try cache.rebuild(from: [stale], owner: "icloud:account-a")

        let batch = (0..<12).map { index in
            makeEntry(
                entryID: String(format: "2026-07-11-batch-%02d", index),
                title: "Batch \(index)",
                body: "batch-token-\(index)"
            )
        }
        try cache.apply(upserts: batch, removals: [stale.id], owner: "icloud:account-a")
        XCTAssertTrue(try cache.search("stale-token").isEmpty)
        XCTAssertEqual(try cache.search("batch-token-11").map(\.entryID), [batch[11].id])
        XCTAssertEqual(try cache.startupProjection(owner: "icloud:account-a").count, batch.count)

        // A batch for a different owner starts from an empty index.
        let other = makeEntry(entryID: "2026-07-11-other", title: "Other", body: "other-token")
        try cache.apply(upserts: [other], removals: [], owner: "icloud:account-b")
        XCTAssertEqual(try cache.startupProjection(owner: "icloud:account-b").map(\.id), [other.id])
        XCTAssertTrue(try cache.search("batch-token-11").isEmpty)
    }

    private func makeFixture() throws -> (root: URL, cacheURL: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournal-Phase2SearchCache-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        return (root, root.appendingPathComponent("cache.sqlite"))
    }

    private func makeEntry(
        entryID: String,
        title: String,
        body: String
    ) -> JournalEntry {
        var sidecar = JournalSidecar(date: "2026-07-11", title: title)
        sidecar.updatedAt = Date(timeIntervalSince1970: 1_752_192_000)
        return JournalEntry(
            date: Date(timeIntervalSince1970: 1_752_192_000),
            body: body,
            sidecar: sidecar,
            entryID: entryID,
            calendar: Calendar(identifier: .gregorian)
        )
    }
}
