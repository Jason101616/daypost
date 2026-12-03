import XCTest
@testable import LocalJournalCore

final class Phase4ScopedFeatureStateTests: XCTestCase {
    func testEditorSelectionAndSaveTransitionsAreCoherent() {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let entry = JournalEntry(date: day, body: "draft")
        var state = JournalEditorFeatureState(
            selectedDate: .distantPast,
            selectedEntry: JournalEntry(date: .distantPast)
        )

        state.reduce(.select(date: day, entry: entry))
        state.reduce(.setDraftDirty(true))
        XCTAssertEqual(state.selectedDate, day)
        XCTAssertEqual(state.selectedEntry, entry)
        XCTAssertTrue(state.hasUnsavedDraft)

        let savedAt = day.addingTimeInterval(5)
        state.reduce(.markSaved(savedAt))
        XCTAssertFalse(state.hasUnsavedDraft)
        XCTAssertEqual(state.lastSavedAt, savedAt)
    }

    func testEditorEmptyTransitionCannotRetainPreviousEntry() {
        let oldDay = Date(timeIntervalSince1970: 1_700_000_000)
        let newDay = oldDay.addingTimeInterval(86_400)
        var state = JournalEditorFeatureState(
            selectedDate: oldDay,
            selectedEntry: JournalEntry(date: oldDay, body: "old")
        )

        state.reduce(.showEmpty(date: newDay))

        XCTAssertEqual(state.selectedDate, newDay)
        XCTAssertEqual(
            state.selectedEntry.date,
            Calendar.current.startOfDay(for: newDay)
        )
        XCTAssertTrue(state.selectedEntry.body.isEmpty)
    }

    func testMediaRefreshPublishesRefsAndTimestampTogether() {
        let ref = MediaRef(mediaType: .photo)
        let refreshedAt = Date(timeIntervalSince1970: 1_700_000_000)
        var state = JournalMediaFeatureState()

        state.reduce(.setLoading(true))
        state.reduce(.markRefreshed(refs: [ref], at: refreshedAt))
        state.reduce(.setLoading(false))

        XCTAssertEqual(state.dayMedia, [ref])
        XCTAssertEqual(state.lastRefreshAt, refreshedAt)
        XCTAssertFalse(state.isLoadingDayMedia)
    }

    func testMediaPermissionAndRequestStateHaveTypedTransitions() {
        var state = JournalMediaFeatureState()

        state.reduce(.setRequestingPermission(true))
        state.reduce(.setPermission(.limited))
        state.reduce(.setRequestingPermission(false))

        XCTAssertEqual(state.permissionState, .limited)
        XCTAssertFalse(state.isRequestingPhotoPermission)
    }

    func testMediaProgressDoesNotMutateEntriesNavigationState() {
        var entriesState = JournalEntriesFeatureState(
            selectedEntryIDs: ["entry-a"],
            searchText: "needle",
            listFilter: .media,
            selectedTag: "travel",
            browseMode: .calendar,
            showsTrash: false
        )
        let entriesBaseline = entriesState
        var mediaState = JournalMediaFeatureState()

        mediaState.reduce(.setLoading(true))
        mediaState.reduce(.setRequestingPermission(true))
        mediaState.reduce(.setPermission(.limited))

        XCTAssertEqual(entriesState, entriesBaseline)
        XCTAssertTrue(mediaState.isLoadingDayMedia)
        XCTAssertTrue(mediaState.isRequestingPhotoPermission)
        XCTAssertEqual(mediaState.permissionState, .limited)

        // Keep the compiler enforcing that Entries remains independently
        // mutable after an unrelated Media transition.
        entriesState.reduce(.setSearchText("updated"))
        XCTAssertEqual(entriesState.searchText, "updated")
    }

    func testSettingsExternalOperationsHaveIndependentTypedState() {
        var state = JournalSettingsFeatureState()

        state.reduce(.setExternalRootPath("/isolated/media"))
        state.reduce(.setExternalBackupPath("/isolated/backup"))
        state.reduce(.setScanningExternalMedia(true))
        state.reduce(.setBackingUpJournal(true))

        XCTAssertEqual(state.externalRootPath, "/isolated/media")
        XCTAssertEqual(state.externalBackupPath, "/isolated/backup")
        XCTAssertTrue(state.isScanningExternalMedia)
        XCTAssertTrue(state.isBackingUpJournal)
    }

    func testSettingsFolderHealthTransitionDoesNotMutatePaths() {
        let checkedAt = Date(timeIntervalSince1970: 1_700_000_100)
        var state = JournalSettingsFeatureState(
            externalRootPath: "/isolated/media",
            externalBackupPath: "/isolated/backup"
        )

        state.reduce(.setJournalFolderHealth(.writable(checkedAt)))

        XCTAssertEqual(state.journalFolderHealth, .writable(checkedAt))
        XCTAssertEqual(state.externalRootPath, "/isolated/media")
        XCTAssertEqual(state.externalBackupPath, "/isolated/backup")
    }
}
