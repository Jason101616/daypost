import Foundation
import XCTest
@testable import LocalJournalCore

/// Issue #8: multiple journals as containers recorded beside the entry files.
final class JournalLibraryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    func testEmptyLibraryHasOnlyTheDefaultJournal() {
        let library = JournalLibrary.empty
        XCTAssertEqual(library.activeJournals.map(\.id), [JournalBook.defaultID])
        XCTAssertEqual(library.activeJournals.first?.name, "Journal")
        XCTAssertFalse(library.hasMultipleJournals)
        XCTAssertEqual(library.journalID(forMembershipKey: "legacy-entry"), JournalBook.defaultID)
    }

    func testCreatedJournalsScopeTheirOwnEntries() throws {
        var library = JournalLibrary.empty
        let france = try library.createJournal(named: "  France trip ", id: "france", now: t0)
        XCTAssertEqual(france.name, "France trip")
        try library.assign(membershipKey: "entry-a", toJournal: "france", now: t0)

        XCTAssertEqual(library.activeJournals.map(\.id), [JournalBook.defaultID, "france"])
        XCTAssertTrue(library.includes(membershipKey: "entry-a", in: .journal("france")))
        XCTAssertFalse(library.includes(membershipKey: "entry-a", in: .journal(JournalBook.defaultID)))
        XCTAssertTrue(library.includes(membershipKey: "entry-b", in: .journal(JournalBook.defaultID)))
        XCTAssertTrue(library.includes(membershipKey: "entry-a", in: .all))
        XCTAssertTrue(library.includes(membershipKey: "entry-b", in: .all))
    }

    func testEmptyNamesAndUnknownJournalsAreRejected() {
        var library = JournalLibrary.empty
        XCTAssertThrowsError(try library.createJournal(named: "   ")) { error in
            XCTAssertEqual(error as? JournalLibraryError, .emptyName)
        }
        XCTAssertThrowsError(try library.assign(membershipKey: "a", toJournal: "missing")) { error in
            XCTAssertEqual(error as? JournalLibraryError, .unknownJournal)
        }
    }

    func testDefaultJournalCanBeRenamedButNotDeleted() throws {
        var library = JournalLibrary.empty
        try library.renameJournal(id: JournalBook.defaultID, to: "Daily", now: t0)
        XCTAssertEqual(library.activeJournals.first?.name, "Daily")
        XCTAssertThrowsError(try library.deleteJournal(id: JournalBook.defaultID)) { error in
            XCTAssertEqual(error as? JournalLibraryError, .cannotDeleteDefaultJournal)
        }
    }

    func testDeletingAJournalReturnsItsEntriesAndFallsBackToDefault() throws {
        var library = JournalLibrary.empty
        try library.createJournal(named: "Trip", id: "trip", now: t0)
        try library.assign(membershipKey: "b", toJournal: "trip", now: t0)
        try library.assign(membershipKey: "a", toJournal: "trip", now: t0)

        let removed = try library.deleteJournal(id: "trip", now: t0.addingTimeInterval(10))
        XCTAssertEqual(removed, ["a", "b"])
        XCTAssertNil(library.journal(id: "trip"))
        XCTAssertEqual(library.journalID(forMembershipKey: "a"), JournalBook.defaultID)
        XCTAssertEqual(library.validated(.journal("trip")), .all)
    }

    func testMergeKeepsNewestEditsAndDeletionsWinOverOlderCopies() throws {
        var device = JournalLibrary.empty
        try device.createJournal(named: "Trip", id: "trip", now: t0)
        try device.assign(membershipKey: "a", toJournal: "trip", now: t0)
        var other = device

        try device.renameJournal(id: "trip", to: "France", now: t0.addingTimeInterval(5))
        try other.createJournal(named: "Work", id: "work", now: t0.addingTimeInterval(6))
        try other.assign(membershipKey: "a", toJournal: "work", now: t0.addingTimeInterval(7))

        let merged = device.merged(with: other)
        XCTAssertEqual(merged.journal(id: "trip")?.name, "France")
        XCTAssertEqual(merged.journal(id: "work")?.name, "Work")
        XCTAssertEqual(merged.journalID(forMembershipKey: "a"), "work")

        var deleted = merged
        try deleted.deleteJournal(id: "work", now: t0.addingTimeInterval(20))
        let stale = merged
        XCTAssertNil(deleted.merged(with: stale).journal(id: "work"))
        XCTAssertNil(stale.merged(with: deleted).journal(id: "work"))
    }

    func testScopeStorageRoundTrip() {
        XCTAssertEqual(JournalScope(storageValue: JournalScope.all.storageValue), .all)
        XCTAssertEqual(JournalScope(storageValue: JournalScope.journal("x").storageValue), .journal("x"))
        XCTAssertEqual(JournalScope(storageValue: nil), .all)
        XCTAssertEqual(JournalScope(storageValue: "garbage"), .all)
    }

    func testStoreRoundTripsAndMergesWithTheCopyOnDisk() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "LibraryTest")

        XCTAssertEqual(try store.loadJournalLibrary(), .empty)
        let first = try store.updateJournalLibrary(merging: .empty) { library in
            try library.createJournal(named: "Trip", id: "trip", now: t0)
        }
        // A second writer that never saw "Trip" must not erase it.
        let second = try store.updateJournalLibrary(merging: .empty) { library in
            try library.createJournal(named: "Work", id: "work", now: t0)
        }
        XCTAssertNotNil(first.journal(id: "trip"))
        XCTAssertNotNil(second.journal(id: "trip"))
        XCTAssertNotNil(second.journal(id: "work"))
        XCTAssertEqual(try store.loadJournalLibrary(), second)
    }

    func testFutureSchemaIsRejectedInsteadOfOverwritten() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "LibraryTest")
        try Data(#"{"schemaVersion":99,"journals":[],"memberships":{}}"#.utf8)
            .write(to: store.journalLibraryURL())
        XCTAssertThrowsError(try store.loadJournalLibrary()) { error in
            XCTAssertEqual(error as? JournalLibraryError, .unsupportedSchema(99))
        }
    }

    func testLegacyEntryKeepsItsJournalWhenItsFirstRewriteUpgradesIt() throws {
        let day = Date(timeIntervalSince1970: 1_749_686_400)
        for basename in ["2026-06-12", "2026-06-12-lj-0f6b2a3c-6d2e-4d53-9f1a-6a5f4c3b2a10"] {
            let logicalID = try EntryID.legacyCompatible(storageBasename: basename)
            let v2 = JournalEntry(
                date: day,
                body: "Body",
                sidecar: JournalSidecar(date: "2026-06-12", title: "Old"),
                entryID: basename
            )
            var upgradedSidecar = JournalSidecar(date: "2026-06-12", title: "Old")
            upgradedSidecar.logicalEntryID = logicalID
            let v3 = JournalEntry(
                date: day,
                body: "Body",
                sidecar: upgradedSidecar,
                entryID: basename
            )
            XCTAssertEqual(v2.journalMembershipKey, v3.journalMembershipKey)
            XCTAssertEqual(v3.journalMembershipKey, logicalID.description)

            // A membership build 81 filed under the basename follows the entry.
            var library = JournalLibrary.empty
            try library.createJournal(named: "Trip", id: "trip", now: t0)
            library.memberships[basename] = JournalMembership(journalID: "trip", updatedAt: t0)
            let normalized = library.normalizingLegacyMembershipKeys()
            XCTAssertEqual(normalized.journalID(forMembershipKey: v3.journalMembershipKey), "trip")
            XCTAssertEqual(normalized.journalID(forMembershipKey: basename), "trip")

            // A newer move under the logical key is not undone by the old key.
            var moved = normalized
            try moved.createJournal(named: "Work", id: "work", now: t0)
            try moved.assign(membershipKey: basename, toJournal: "work", now: t0.addingTimeInterval(5))
            XCTAssertEqual(
                moved.normalizingLegacyMembershipKeys()
                    .journalID(forMembershipKey: v3.journalMembershipKey),
                "work"
            )
        }
    }

    func testPendingChoiceKeepsItsOwnTimeSoALaterMoveElsewhereWins() throws {
        var library = JournalLibrary.empty
        try library.createJournal(named: "Trip", id: "trip", now: t0)
        try library.createJournal(named: "Work", id: "work", now: t0)
        let offlineChoice = JournalPendingAssignment(
            membershipKey: "entry-a",
            journalID: "trip",
            chosenAt: t0.addingTimeInterval(10),
            rootScope: "/journal"
        )
        // The Mac moved the entry after the iPhone's offline choice.
        try library.assign(membershipKey: "entry-a", toJournal: "work", now: t0.addingTimeInterval(20))
        try library.applyPendingAssignment(offlineChoice)
        XCTAssertEqual(library.journalID(forMembershipKey: "entry-a"), "work")

        // With nothing newer, the choice applies with its own time, so the
        // newest-wins merge on every device keeps later moves too.
        var fresh = JournalLibrary.empty
        try fresh.createJournal(named: "Trip", id: "trip", now: t0)
        try fresh.applyPendingAssignment(offlineChoice)
        XCTAssertEqual(fresh.memberships["entry-a"]?.updatedAt, offlineChoice.chosenAt)
        var later = fresh
        try later.createJournal(named: "Work", id: "work", now: t0)
        try later.assign(membershipKey: "entry-a", toJournal: "work", now: t0.addingTimeInterval(30))
        XCTAssertEqual(fresh.merged(with: later).journalID(forMembershipKey: "entry-a"), "work")

        // An undated legacy choice only fills an unset membership.
        let legacy = JournalPendingAssignment(
            membershipKey: "entry-a",
            journalID: "trip",
            chosenAt: .distantPast,
            rootScope: nil
        )
        try later.applyPendingAssignment(legacy)
        XCTAssertEqual(later.journalID(forMembershipKey: "entry-a"), "work")

        XCTAssertTrue(offlineChoice.applies(toRootScope: "/journal"))
        XCTAssertFalse(offlineChoice.applies(toRootScope: "/other-journal"))
        XCTAssertTrue(legacy.applies(toRootScope: "/other-journal"))
        var deleted = JournalLibrary.empty
        XCTAssertThrowsError(try deleted.applyPendingAssignment(offlineChoice)) { error in
            XCTAssertEqual(error as? JournalLibraryError, .unknownJournal)
        }
    }

    func testStoreLoadReKeysBasenameMembershipsToLogicalIDs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "LibraryTest")
        var written = JournalLibrary.empty
        try written.createJournal(named: "Trip", id: "trip", now: t0)
        written.memberships["2026-06-12"] = JournalMembership(journalID: "trip", updatedAt: t0)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(written).write(to: store.journalLibraryURL())

        let logicalKey = try EntryID.legacyCompatible(storageBasename: "2026-06-12").description
        XCTAssertEqual(try store.loadJournalLibrary().journalID(forMembershipKey: logicalKey), "trip")
    }

    func testRootDocumentNotYetDownloadedIsNeitherEmptyNorOverwritten() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "LibraryTest")
        // iCloud lists all three files but has delivered only placeholders.
        for url in [store.journalLibraryURL(), store.templatesURL(), store.locationNamesURL()] {
            try Data().write(to: JournalStore.iCloudPlaceholderURL(for: url))
        }

        XCTAssertThrowsError(try store.loadJournalLibrary()) { error in
            XCTAssertEqual(error as? JournalRootDocumentError, .notYetDownloaded)
        }
        XCTAssertThrowsError(try store.updateJournalLibrary(merging: .empty) { library in
            try library.createJournal(named: "Trip", id: "trip", now: t0)
        }) { error in
            XCTAssertEqual(error as? JournalRootDocumentError, .notYetDownloaded)
        }
        XCTAssertThrowsError(try store.upsertTemplate(
            JournalTemplate(title: "Gratitude", body: "Three things")
        )) { error in
            XCTAssertEqual(error as? JournalRootDocumentError, .notYetDownloaded)
        }
        XCTAssertThrowsError(try store.upsertLocationName(
            JournalLocationName(clusterKey: "12.11,-31.19", name: "Highpoint")
        )) { error in
            XCTAssertEqual(error as? JournalRootDocumentError, .notYetDownloaded)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalLibraryURL().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.templatesURL().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.locationNamesURL().path))
    }

    func testRootDocumentEditsKeepTheOtherCopiesChanges() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "LibraryTest")
        let gratitude = JournalTemplate(title: "Gratitude", body: "Three things")
        let review = JournalTemplate(title: "Review", body: "What went well")
        try store.upsertTemplate(gratitude)
        try store.upsertTemplate(review)
        XCTAssertEqual(Set(try store.loadTemplates().map(\.id)), [gratitude.id, review.id])
        XCTAssertEqual(try store.deleteTemplate(id: gratitude.id).map(\.id), [review.id])

        try store.upsertLocationName(JournalLocationName(clusterKey: "a", name: "Home"))
        try store.upsertLocationName(JournalLocationName(clusterKey: "b", name: "Cabin"))
        XCTAssertEqual(Set(try store.loadLocationNames().map(\.clusterKey)), ["a", "b"])
        XCTAssertEqual(try store.deleteLocationName(clusterKey: "a").map(\.clusterKey), ["b"])

        // The copy iCloud parks as a conflict version is folded in, newest
        // edit per item winning, so neither device's change is dropped.
        let older = JournalTemplate(
            id: review.id,
            title: "Review (old)",
            body: "Old",
            updatedAt: t0
        )
        let newer = JournalTemplate(
            id: review.id,
            title: "Review (new)",
            body: "New",
            updatedAt: t0.addingTimeInterval(60)
        )
        let otherDevice = JournalTemplate(title: "Dreams", body: "Last night", updatedAt: t0)
        let merged = JournalStore.mergedTemplates([newer], [older, otherDevice])
        XCTAssertEqual(Set(merged.map(\.id)), [review.id, otherDevice.id])
        XCTAssertEqual(merged.first(where: { $0.id == review.id })?.title, "Review (new)")

        let place = JournalStore.mergedLocationNames(
            [JournalLocationName(clusterKey: "a", name: "Home", updatedAt: t0)],
            [
                JournalLocationName(clusterKey: "a", name: "New home", updatedAt: t0.addingTimeInterval(1)),
                JournalLocationName(clusterKey: "c", name: "Lake", updatedAt: t0),
            ]
        )
        XCTAssertEqual(place.map(\.name).sorted(), ["Lake", "New home"])
    }
}
