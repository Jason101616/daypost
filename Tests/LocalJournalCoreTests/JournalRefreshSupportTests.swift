import Foundation
import XCTest
@testable import LocalJournalCore

final class JournalRefreshSupportTests: XCTestCase {
    @MainActor
    func testThreeThousandEntriesDecodeOffTheMainActorAndOnlyOnce() async throws {
        let snapshot = try makeSnapshot(entries: 3_000)
        let cache = JournalCreationDateCache()
        var ticks = 0
        var longestGap: TimeInterval = 0
        let heartbeat = Task { @MainActor in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                longestGap = max(longestGap, Date().timeIntervalSince(last))
                last = Date()
                ticks += 1
            }
        }
        await Task.yield()
        let started = Date()
        let dates = await snapshot.verifiedCreationDatesOffMain(cache: cache)
        let elapsed = Date().timeIntervalSince(started)
        // One more beat, so a stall that lasted the whole call is measured.
        try await Task.sleep(for: .milliseconds(20))
        heartbeat.cancel()
        print("REFRESH-3000 decode \(elapsed)s, longest main gap \(longestGap)s, ticks \(ticks)")

        XCTAssertEqual(dates.count, 3_000)
        XCTAssertEqual(cache.decodeCount, 3_000)
        XCTAssertGreaterThan(ticks, 1)
        XCTAssertLessThan(longestGap, max(0.1, elapsed * 0.5))

        let again = await snapshot.verifiedCreationDatesOffMain(cache: cache)
        XCTAssertEqual(again, dates)
        XCTAssertEqual(cache.decodeCount, 3_000, "an unchanged entry is not decoded again")
        XCTAssertEqual(dates, snapshot.verifiedCreationDates())
    }

    @MainActor
    func testRequestsDuringARefreshShareOneFurtherRun() async {
        let refresh = JournalCoalescedRefresh()
        var runs = 0
        var published = 0
        var wanted = 0
        func request() -> Task<Int, Never> {
            wanted += 1
            return Task { @MainActor in
                await refresh.run {
                    runs += 1
                    let seen = wanted
                    try? await Task.sleep(for: .milliseconds(50))
                    published = seen
                }
                return published
            }
        }
        let first = request()
        while runs == 0 { await Task.yield() }
        let burst = (0..<5).map { _ in request() }
        _ = await first.value
        for task in burst {
            let seen = await task.value
            XCTAssertEqual(seen, 6, "each caller sees a run that started after it asked")
        }
        XCTAssertEqual(runs, 2)

        _ = await request().value
        XCTAssertEqual(runs, 3, "a later request runs again")
    }

    private func makeSnapshot(entries: Int) throws -> JournalEntryBranchSnapshot {
        let day = "2026-07-11"
        let date = try XCTUnwrap(DateFormatting.day(from: day))
        let projection = try JournalEntryBranchProjection(mutations: [
            JournalEntryBranchProjectionMutation(relativePath: "entries/2026/07/a.md", newData: Data("a".utf8)),
        ])
        let events = try (0..<entries).map { index in
            let id = try EntryID(String(format: "22222222-2222-4222-8222-%012d", index))
            let locator = try StorageLocator.current(entryID: id, dateString: day)
            let sidecar = JournalSidecar(
                entryID: locator.storageBasename,
                date: day,
                title: "Entry \(index)",
                lastEditedDevice: "fixture-device",
                updatedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index))
            )
            var event = try JournalEntryBranchEvent.deterministicBaseline(for: VersionedEntry(
                id: id,
                entry: JournalEntry(date: date, body: "Body", sidecar: sidecar, entryID: locator.storageBasename),
                revision: try .legacy(entryID: id, locator: locator, observedDigest: String(repeating: "a", count: 64)),
                locator: locator
            ))
            // Only creates made through the branch writer prove a date.
            event.projection = projection
            return event
        }
        return JournalEntryBranchSnapshot(events: events, heads: [], conflicts: [])
    }
}
