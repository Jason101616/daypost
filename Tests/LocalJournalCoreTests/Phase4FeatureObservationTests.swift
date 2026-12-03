import Observation
import XCTest
@testable import LocalJournalCore

private final class ObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.withLock { storage }
    }

    func increment() {
        lock.withLock { storage += 1 }
    }
}

@MainActor
final class Phase4FeatureObservationTests: XCTestCase {
    func testMediaProgressInvalidatesMediaReaderButNotEntriesReader() {
        let store = makeStore()
        let entriesChanges = ObservationCounter()
        let mediaChanges = ObservationCounter()

        withObservationTracking {
            _ = store.entries
        } onChange: {
            entriesChanges.increment()
        }
        withObservationTracking {
            _ = store.media
        } onChange: {
            mediaChanges.increment()
        }

        store.updateMedia { $0.reduce(.setLoading(true)) }

        XCTAssertEqual(mediaChanges.value, 1)
        XCTAssertEqual(entriesChanges.value, 0)
    }

    func testEntriesMutationDoesNotInvalidateEditorMediaMemoriesOrSettings() {
        let store = makeStore()
        let unrelatedChanges = ObservationCounter()

        withObservationTracking {
            _ = store.editor
            _ = store.media
            _ = store.memories
            _ = store.settings
        } onChange: {
            unrelatedChanges.increment()
        }

        store.updateEntries { $0.reduce(.setSearchText("needle")) }

        XCTAssertEqual(store.entries.searchText, "needle")
        XCTAssertEqual(unrelatedChanges.value, 0)
    }

    func testMemoriesStateOwnsAnchorSelectionAndVisibility() {
        let store = makeStore()
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)

        store.updateMemories { $0.reduce(.show(anchorDate: anchor)) }
        XCTAssertTrue(store.memories.isPresented)
        XCTAssertEqual(store.memories.anchorDate, anchor)
        XCTAssertNil(store.memories.selectedEntryID)

        store.updateMemories {
            $0.reduce(.select(entryID: "entry-a", anchorDate: anchor))
        }
        XCTAssertEqual(store.memories.selectedEntryID, "entry-a")

        store.updateMemories { $0.reduce(.hide) }
        XCTAssertFalse(store.memories.isPresented)
        XCTAssertNil(store.memories.selectedEntryID)
    }

    func testTenThousandMediaProgressTransitionsStayBoundedAndEntriesSilent() {
        let store = makeStore()
        let entriesChanges = ObservationCounter()
        withObservationTracking {
            _ = store.entries
        } onChange: {
            entriesChanges.increment()
        }

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for index in 0..<10_000 {
                store.updateMedia {
                    $0.reduce(.setLoading(index.isMultiple(of: 2)))
                }
            }
        }

        XCTAssertLessThan(
            elapsed,
            .seconds(1),
            "10,000 scoped Media state transitions exceeded the Phase 4 budget."
        )
        XCTAssertEqual(entriesChanges.value, 0)
    }

    private func makeStore() -> JournalFeatureStateStore {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return JournalFeatureStateStore(
            editor: JournalEditorFeatureState(
                selectedDate: date,
                selectedEntry: JournalEntry(date: date)
            ),
            memories: JournalMemoriesFeatureState(anchorDate: date)
        )
    }
}
