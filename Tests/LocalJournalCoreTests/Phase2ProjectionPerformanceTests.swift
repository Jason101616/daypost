import XCTest
@testable import LocalJournalCore

final class Phase2ProjectionPerformanceTests: XCTestCase {
    func testIncrementalProjectionReadsStayConstantAndLifecycleMovesOneEntry() throws {
        let entries = try (0..<2_500).map { index in
            try makeVersionedEntry(index: index, isTrashed: false)
        }
        var state = VersionedJournalState(
            snapshot: JournalSnapshot(active: entries, trash: [])
        )
        XCTAssertEqual(state.active.count, 2_500)
        XCTAssertTrue(state.trash.isEmpty)

        var moved = entries[1_237]
        moved.entry.sidecar.isTrashed = true
        XCTAssertTrue(state.apply(JournalMutationChangeSet(upserts: [moved])))
        XCTAssertEqual(state.active.count, 2_499)
        XCTAssertEqual(state.trash.map(\.id), [moved.id])
        XCTAssertNil(state.active.first(where: { $0.id == moved.id }))
        XCTAssertEqual(state.entry(logicalID: moved.id), moved)
        XCTAssertEqual(
            state.active,
            state.active.sorted(by: entrySort),
            "Incremental insertion must preserve the canonical timeline order."
        )

        let started = ContinuousClock.now
        var checksum = 0
        for _ in 0..<10_000 {
            checksum &+= state.active.count
            checksum &+= state.trash.count
        }
        let elapsed = started.duration(to: .now)
        XCTAssertEqual(checksum, 25_000_000)
        XCTAssertLessThan(
            elapsed,
            .milliseconds(50),
            "Projection getters appear to be rebuilding or sorting: \(elapsed)"
        )
    }

    private func makeVersionedEntry(
        index: Int,
        isTrashed: Bool
    ) throws -> VersionedEntry {
        let entryID = EntryID()
        let dateString = "2026-07-11"
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: dateString
        )
        let sidecar = JournalSidecar(
            entryID: locator.storageBasename,
            date: dateString,
            title: "Projection \(index)",
            isTrashed: isTrashed
        )
        let entry = JournalEntry(
            date: try XCTUnwrap(DateFormatting.day(from: dateString)),
            body: "Body \(index)",
            sidecar: sidecar,
            entryID: locator.storageBasename
        )
        return VersionedEntry(
            id: entryID,
            entry: entry,
            revision: try .legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: String(format: "%064x", index + 1)
            ),
            locator: locator
        )
    }

    private func entrySort(_ lhs: VersionedEntry, _ rhs: VersionedEntry) -> Bool {
        if lhs.entry.date != rhs.entry.date {
            return lhs.entry.date > rhs.entry.date
        }
        return lhs.locator.storageBasename > rhs.locator.storageBasename
    }
}
