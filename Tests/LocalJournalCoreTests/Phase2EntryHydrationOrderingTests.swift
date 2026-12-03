import XCTest
@testable import LocalJournalCore

final class Phase2EntryHydrationOrderingTests: XCTestCase {
    func testSelectedVisibleAndStartupPrioritiesArePreservedAt2500Entries() throws {
        let locators = try makeLocators(count: 2_500)
        let ids = locators.map(\.storageBasename)
        let selectedID = ids[2_499]
        let visibleIDs: Set<String> = [ids[1_900], ids[2_100]]
        let hydratedID = ids[7]
        let ineligibleID = ids[8]
        let priorities = Dictionary(
            uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) }
        )
        var eligibleIDs = Set(ids)
        eligibleIDs.remove(ineligibleID)

        let ordered = JournalEntryHydrationOrdering.orderedUnhydratedLocators(
            locators,
            eligibleStorageIDs: eligibleIDs,
            hydratedStorageIDs: [hydratedID],
            selectedStorageID: selectedID,
            visibleStorageIDs: visibleIDs,
            priorityByStorageID: priorities
        )
        let orderedIDs = ordered.map(\.storageBasename)

        XCTAssertEqual(orderedIDs.count, 2_498)
        XCTAssertEqual(orderedIDs.prefix(3), [selectedID, ids[1_900], ids[2_100]])
        XCTAssertFalse(orderedIDs.contains(hydratedID))
        XCTAssertFalse(orderedIDs.contains(ineligibleID))
        XCTAssertEqual(
            Array(orderedIDs.dropFirst(3).prefix(3)),
            [ids[0], ids[1], ids[2]],
            "Non-visible entries must retain catalog/inventory startup priority."
        )
        XCTAssertEqual(
            JournalEntryHydrationOrdering.highestPriorityUnhydratedLocators(
                locators,
                limit: 12,
                eligibleStorageIDs: eligibleIDs,
                hydratedStorageIDs: [hydratedID],
                selectedStorageID: selectedID,
                visibleStorageIDs: visibleIDs,
                priorityByStorageID: priorities
            ),
            Array(ordered.prefix(12)),
            "The bounded frontier must preserve the full ordering policy."
        )
    }

    func testOrderingMeets2500And10000EntryBudgets() throws {
        let locators = try makeLocators(count: 10_000)
        let ids = locators.map(\.storageBasename)
        let priorities = Dictionary(
            uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) }
        )
        let visibleIDs = Set(stride(from: 137, to: ids.count, by: 997).map { ids[$0] })

        _ = ordered(
            Array(locators.prefix(2_500)),
            priorities: priorities,
            visibleIDs: visibleIDs
        )
        _ = ordered(locators, priorities: priorities, visibleIDs: visibleIDs)

        var smallDurations: [Duration] = []
        var largeDurations: [Duration] = []
        for _ in 0..<10 {
            var started = ContinuousClock.now
            XCTAssertEqual(
                ordered(
                    Array(locators.prefix(2_500)),
                    priorities: priorities,
                    visibleIDs: visibleIDs
                ).count,
                16
            )
            smallDurations.append(started.duration(to: .now))

            started = .now
            XCTAssertEqual(
                ordered(
                    locators,
                    priorities: priorities,
                    visibleIDs: visibleIDs
                ).count,
                16
            )
            largeDurations.append(started.duration(to: .now))
        }

        XCTAssertLessThan(
            percentile95(smallDurations),
            .milliseconds(20),
            "Entry hydration frontier exceeded the 2,500-entry p95 budget."
        )
        XCTAssertLessThan(
            percentile95(largeDurations),
            .milliseconds(50),
            "Entry hydration frontier exceeded the 10,000-entry p95 budget."
        )
    }

    func testBlockedFrontierCanBeExcludedBeforeBoundedSelection() throws {
        let locators = try makeLocators(count: 64)
        let ids = locators.map(\.storageBasename)
        let priorities = Dictionary(
            uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) }
        )
        let blocked = Set(ids.prefix(16))

        let frontier = JournalEntryHydrationOrdering
            .highestPriorityUnhydratedLocators(
                locators,
                limit: 16,
                eligibleStorageIDs: Set(ids),
                hydratedStorageIDs: blocked,
                selectedStorageID: nil,
                visibleStorageIDs: [],
                priorityByStorageID: priorities
            )

        XCTAssertEqual(frontier.map(\.storageBasename), Array(ids[16..<32]))
    }

    // MARK: - Hydration ledger

    func testChangedFilesOfAShownPairAreReadAgain() {
        var ledger = JournalEntryHydrationLedger()
        let id = "2026-07-19-lj-shown"
        let now = Date(timeIntervalSince1970: 1_000)
        ledger.observe(current(1), half: .markdown, storageID: id, now: now)
        ledger.observe(current(1), half: .sidecar, storageID: id, now: now)
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)
        XCTAssertTrue(ledger.hydratedStorageIDs.contains(id))
        XCTAssertTrue(ledger.refreshStorageIDs.isEmpty)

        // Metadata-only noise (same date, size and status) is not a change.
        XCTAssertEqual(
            ledger.observe(current(1), half: .markdown, storageID: id, now: now),
            .none
        )
        // A Mac edit lands: the pair must be read again, while it still
        // counts as hydrated so the journal does not flip back to loading.
        XCTAssertEqual(
            ledger.observe(current(2), half: .markdown, storageID: id, now: now),
            .refresh
        )
        XCTAssertTrue(ledger.refreshStorageIDs.contains(id))
        XCTAssertTrue(ledger.hydratedStorageIDs.contains(id))

        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)
        XCTAssertTrue(ledger.refreshStorageIDs.isEmpty)
    }

    func testEvictionIsNotAChangeButANewerVersionArrivingIs() {
        var ledger = JournalEntryHydrationLedger()
        let id = "2026-07-19-lj-evicted"
        let now = Date(timeIntervalSince1970: 1_000)
        ledger.observe(current(1), half: .markdown, storageID: id, now: now)
        ledger.observe(current(1), half: .sidecar, storageID: id, now: now)
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)

        // iOS evicts the local bytes: same version, nothing to re-read (and
        // re-reading would download it again).
        XCTAssertEqual(
            ledger.observe(evicted(1), half: .markdown, storageID: id, now: now),
            .none
        )
        XCTAssertEqual(
            ledger.observe(current(1), half: .markdown, storageID: id, now: now),
            .none
        )
        // iCloud announces a newer version of the local copy, then delivers it.
        XCTAssertEqual(
            ledger.observe(stale(1), half: .sidecar, storageID: id, now: now),
            .refresh
        )
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)
        XCTAssertEqual(
            ledger.observe(current(1), half: .sidecar, storageID: id, now: now),
            .refresh
        )
    }

    func testRereadThatRacedANewerChangeIsDiscardedAndRetried() {
        var ledger = JournalEntryHydrationLedger()
        let id = "2026-07-19-lj-race"
        let now = Date(timeIntervalSince1970: 1_000)
        ledger.observe(current(1), half: .markdown, storageID: id, now: now)
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)

        ledger.observe(current(2), half: .markdown, storageID: id, now: now)
        ledger.beginRead(storageID: id)
        ledger.observe(current(3), half: .markdown, storageID: id, now: now)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .discard)
        XCTAssertTrue(ledger.refreshStorageIDs.contains(id))

        // A local save during a re-read must not be replaced by older bytes.
        ledger.beginRead(storageID: id)
        ledger.noteLocalChange(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .discard)
        XCTAssertTrue(ledger.refreshStorageIDs.contains(id))

        // A published re-read dropped before delivery is read once more.
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)
        XCTAssertFalse(ledger.refreshStorageIDs.contains(id))
        ledger.requestReread(storageID: id)
        XCTAssertTrue(ledger.refreshStorageIDs.contains(id))
    }

    func testCatalogRevisionMismatchRefreshesShownPair() throws {
        var ledger = JournalEntryHydrationLedger()
        let locator = try StorageLocator(legacyStorageBasename: "2026-07-19-lj-catalog")
        let entryID = EntryID()
        let shown = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: String(repeating: "a", count: 64)
        )
        let newer = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: String(repeating: "b", count: 64)
        )
        let id = locator.storageBasename
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: shown), .publish)

        XCTAssertFalse(ledger.noteListedRevision(shown, storageID: id))
        XCTAssertTrue(ledger.noteListedRevision(newer, storageID: id))
        XCTAssertTrue(ledger.refreshStorageIDs.contains(id))
    }

    func testStaleLocalCopyWaitsForDownloadThenFallsBack() {
        var ledger = JournalEntryHydrationLedger(
            policy: .init(staleCopyGracePeriod: 10)
        )
        let id = "2026-07-19-lj-stale"
        let start = Date(timeIntervalSince1970: 1_000)
        ledger.observe(stale(1), half: .markdown, storageID: id, now: start)
        ledger.observe(current(1), half: .sidecar, storageID: id, now: start)
        XCTAssertTrue(ledger.isBlocked(storageID: id, now: start.addingTimeInterval(5)))
        XCTAssertTrue(ledger.blockedStorageIDs(now: start).contains(id))

        // Offline: after the grace period the older copy beats nothing.
        XCTAssertFalse(ledger.isBlocked(storageID: id, now: start.addingTimeInterval(11)))
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)

        // The newer version finishes downloading: read it again.
        XCTAssertEqual(
            ledger.observe(
                current(2),
                half: .markdown,
                storageID: id,
                now: start.addingTimeInterval(20)
            ),
            .refresh
        )
        XCTAssertFalse(ledger.isBlocked(storageID: id, now: start.addingTimeInterval(20)))
    }

    func testDownloadCompletionClearsRetryBackoff() {
        var ledger = JournalEntryHydrationLedger()
        let id = "2026-07-19-lj-arriving"
        let now = Date(timeIntervalSince1970: 1_000)
        ledger.observe(notDownloaded(), half: .markdown, storageID: id, now: now)
        ledger.beginRead(storageID: id)
        guard case .retry(let notBefore) = ledger.failRead(
            storageID: id,
            filesPresent: true,
            metadataComplete: true,
            now: now,
            isBootstrap: false
        ) else {
            return XCTFail("A first failure must back off, not give up.")
        }
        XCTAssertGreaterThan(notBefore, now)
        XCTAssertTrue(ledger.isBlocked(storageID: id, now: now))

        XCTAssertEqual(
            ledger.observe(current(1), half: .markdown, storageID: id, now: now),
            .retryNow
        )
        XCTAssertFalse(ledger.isBlocked(storageID: id, now: now))
    }

    func testUnreadablePairStopsCountingAsLoadingAfterBoundedRetries() {
        var ledger = JournalEntryHydrationLedger(
            policy: .init(giveUpAfterAttempts: 3, giveUpAfterInterval: 30)
        )
        let id = "2026-07-19-lj-stuck"
        let start = Date(timeIntervalSince1970: 1_000)
        ledger.observe(notDownloaded(), half: .markdown, storageID: id, now: start)
        var outcomes: [JournalEntryHydrationLedger.ReadCompletion] = []
        for offset in [0.0, 10, 20, 40] {
            ledger.beginRead(storageID: id)
            outcomes.append(
                ledger.failRead(
                    storageID: id,
                    filesPresent: true,
                    metadataComplete: true,
                    now: start.addingTimeInterval(offset),
                    isBootstrap: false
                )
            )
        }
        // Three attempts within 30 s are not enough; both bounds must hold.
        XCTAssertFalse(outcomes.prefix(3).contains(.gaveUpUnreadable))
        XCTAssertEqual(outcomes.last, .gaveUpUnreadable)
        XCTAssertTrue(ledger.unreadableStorageIDs.contains(id))
        XCTAssertFalse(ledger.hydratedStorageIDs.contains(id))

        // A visible row still gets one immediate try without re-entering
        // the loading count.
        ledger.clearBackoff(storageID: id)
        XCTAssertFalse(ledger.isBlocked(storageID: id, now: start.addingTimeInterval(41)))
        XCTAssertTrue(ledger.unreadableStorageIDs.contains(id))

        // The files change: it is a fresh pending pair again.
        ledger.observe(
            current(1),
            half: .markdown,
            storageID: id,
            now: start.addingTimeInterval(50)
        )
        XCTAssertFalse(ledger.unreadableStorageIDs.contains(id))
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)
    }

    func testPairWithNoFilesIsMissingOnlyOnceMetadataIsComplete() {
        var ledger = JournalEntryHydrationLedger()
        let id = "2026-07-19-lj-deleted-elsewhere"
        let now = Date(timeIntervalSince1970: 1_000)
        ledger.beginRead(storageID: id)
        guard case .retry = ledger.failRead(
            storageID: id,
            filesPresent: false,
            metadataComplete: false,
            now: now,
            isBootstrap: true
        ) else {
            return XCTFail("Absence before metadata gathered proves nothing.")
        }
        // A new catalog row can sync before its files: not missing yet.
        ledger.beginRead(storageID: id)
        guard case .retry = ledger.failRead(
            storageID: id,
            filesPresent: false,
            metadataComplete: true,
            now: now.addingTimeInterval(5),
            isBootstrap: false
        ) else {
            return XCTFail("A briefly absent pair must not be hidden yet.")
        }
        ledger.beginRead(storageID: id)
        XCTAssertEqual(
            ledger.failRead(
                storageID: id,
                filesPresent: false,
                metadataComplete: true,
                now: now.addingTimeInterval(25),
                isBootstrap: false
            ),
            .gaveUpMissing
        )
        XCTAssertTrue(ledger.missingStorageIDs.contains(id))

        // The pair arrives after all.
        XCTAssertEqual(
            ledger.observe(
                current(1),
                half: .markdown,
                storageID: id,
                now: now.addingTimeInterval(30)
            ),
            .retryNow
        )
        XCTAssertFalse(ledger.missingStorageIDs.contains(id))
    }

    func testRemovedShownPairCanBeConfirmedMissing() {
        var ledger = JournalEntryHydrationLedger()
        let id = "2026-07-19-lj-removed"
        let now = Date(timeIntervalSince1970: 1_000)
        ledger.observe(current(1), half: .markdown, storageID: id, now: now)
        ledger.observe(current(1), half: .sidecar, storageID: id, now: now)
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)

        XCTAssertEqual(
            ledger.observe(nil, half: .markdown, storageID: id, now: now),
            .none
        )
        XCTAssertEqual(
            ledger.observe(nil, half: .sidecar, storageID: id, now: now),
            .vanished
        )
        XCTAssertFalse(ledger.hasObservedFile(storageID: id))
        ledger.markMissing(storageID: id, now: now)
        XCTAssertFalse(ledger.hydratedStorageIDs.contains(id))
        XCTAssertFalse(ledger.refreshStorageIDs.contains(id))
        XCTAssertTrue(ledger.missingStorageIDs.contains(id))
        XCTAssertTrue(ledger.isBlocked(storageID: id, now: now.addingTimeInterval(1)))
    }

    func testFailingRereadKeepsTheShownVersion() {
        var ledger = JournalEntryHydrationLedger(
            policy: .init(giveUpAfterAttempts: 2, giveUpAfterInterval: 5)
        )
        let id = "2026-07-19-lj-reread-fails"
        let now = Date(timeIntervalSince1970: 1_000)
        ledger.observe(current(1), half: .markdown, storageID: id, now: now)
        ledger.beginRead(storageID: id)
        XCTAssertEqual(ledger.completeRead(storageID: id, revision: nil), .publish)
        ledger.observe(current(2), half: .markdown, storageID: id, now: now)

        ledger.beginRead(storageID: id)
        guard case .retry = ledger.failRead(
            storageID: id,
            filesPresent: true,
            metadataComplete: true,
            now: now,
            isBootstrap: false
        ) else {
            return XCTFail("A failing re-read retries first.")
        }
        XCTAssertTrue(ledger.hydratedStorageIDs.contains(id))
        ledger.beginRead(storageID: id)
        XCTAssertEqual(
            ledger.failRead(
                storageID: id,
                filesPresent: true,
                metadataComplete: true,
                now: now.addingTimeInterval(6),
                isBootstrap: false
            ),
            .keptPrevious
        )
        XCTAssertTrue(ledger.hydratedStorageIDs.contains(id))
        XCTAssertFalse(ledger.refreshStorageIDs.contains(id))
    }

    private func current(_ version: Int) -> JournalEntryFileObservation {
        JournalEntryFileObservation(
            contentChangeDate: Date(timeIntervalSince1970: Double(version)),
            size: 100 + version,
            availability: .current
        )
    }

    private func stale(_ version: Int) -> JournalEntryFileObservation {
        JournalEntryFileObservation(
            contentChangeDate: Date(timeIntervalSince1970: Double(version)),
            size: 100 + version,
            availability: .staleLocalCopy
        )
    }

    private func evicted(_ version: Int) -> JournalEntryFileObservation {
        JournalEntryFileObservation(
            contentChangeDate: Date(timeIntervalSince1970: Double(version)),
            size: 100 + version,
            availability: .notDownloaded
        )
    }

    private func notDownloaded() -> JournalEntryFileObservation {
        JournalEntryFileObservation(
            contentChangeDate: nil,
            size: nil,
            availability: .notDownloaded
        )
    }

    private func ordered(
        _ locators: [StorageLocator],
        priorities: [String: Int],
        visibleIDs: Set<String>
    ) -> [StorageLocator] {
        JournalEntryHydrationOrdering.highestPriorityUnhydratedLocators(
            locators,
            limit: 16,
            eligibleStorageIDs: Set(locators.map(\.storageBasename)),
            hydratedStorageIDs: [],
            selectedStorageID: locators.last?.storageBasename,
            visibleStorageIDs: visibleIDs,
            priorityByStorageID: priorities
        )
    }

    private func makeLocators(count: Int) throws -> [StorageLocator] {
        try (0..<count).map { index in
            try StorageLocator(
                legacyStorageBasename: String(
                    format: "2026-07-19-hydration-%05d",
                    index
                )
            )
        }
    }

    private func percentile95(_ durations: [Duration]) -> Duration {
        let ordered = durations.sorted()
        let nearestRank = (ordered.count * 95 + 99) / 100
        return ordered[nearestRank - 1]
    }
}
