import XCTest
@testable import LocalJournalCore

final class Phase4FeatureStateTests: XCTestCase {
    func testTrashTransitionPublishesOneCoherentNavigationState() {
        var state = JournalEntriesFeatureState(
            selectedEntryIDs: ["entry-a"],
            searchText: "aurora",
            listFilter: .starred,
            selectedTag: "trip",
            browseMode: .map
        )

        state.reduce(.setShowsTrash(true))

        XCTAssertTrue(state.showsTrash)
        XCTAssertEqual(state.browseMode, .timeline)
        XCTAssertEqual(state.listFilter, .all)
        XCTAssertNil(state.selectedTag)
        XCTAssertEqual(state.searchText, "aurora")
        XCTAssertEqual(state.selectedEntryIDs, ["entry-a"])
    }

    func testJournalAndMemoriesPreparationCannotOverlapTrash() {
        var state = JournalEntriesFeatureState(
            listFilter: .media,
            selectedTag: "food",
            browseMode: .photos,
            showsTrash: true
        )

        state.reduce(.prepareForMemories)
        XCTAssertFalse(state.showsTrash)
        XCTAssertEqual(state.browseMode, .timeline)
        XCTAssertEqual(state.listFilter, .all)
        XCTAssertNil(state.selectedTag)

        state.reduce(.showJournal)
        XCTAssertFalse(state.showsTrash)
        XCTAssertEqual(state.browseMode, .timeline)
    }

    func testEntryListFiltersKeepTextAndMediaSemanticsDistinct() {
        var text = JournalEntry(date: Date(timeIntervalSince1970: 1_700_000_000))
        text.body = "A text-only note"
        var media = JournalEntry(date: Date(timeIntervalSince1970: 1_700_000_000))
        media.sidecar.mediaRefs = [
            MediaRef(
                globalKey: "feature-state-media",
                creationDate: media.date,
                mediaType: .photo
            )
        ]
        var starred = text
        starred.sidecar.isStarred = true

        XCTAssertTrue(EntryListFilter.textOnly.includes(text))
        XCTAssertFalse(EntryListFilter.textOnly.includes(media))
        XCTAssertTrue(EntryListFilter.media.includes(media))
        XCTAssertFalse(EntryListFilter.media.includes(text))
        XCTAssertTrue(EntryListFilter.starred.includes(starred))
        XCTAssertFalse(EntryListFilter.starred.includes(text))

        var removedOnly = media
        removedOnly.body = "Text remains after every media reference is removed."
        removedOnly.sidecar.hiddenMedia = removedOnly.sidecar.mediaRefs
        XCTAssertTrue(removedOnly.visibleMediaRefs.isEmpty)
        XCTAssertFalse(EntryListFilter.media.includes(removedOnly))
        XCTAssertTrue(EntryListFilter.textOnly.includes(removedOnly))

        var pinnedOnly = text
        pinnedOnly.sidecar.pinnedMedia = media.sidecar.mediaRefs
        XCTAssertTrue(EntryListFilter.media.includes(pinnedOnly))
        XCTAssertFalse(EntryListFilter.textOnly.includes(pinnedOnly))
    }

    func testBrowseModesPreserveTimelineCalendarMediaAndMapContract() {
        var plain = JournalEntry(date: Date(timeIntervalSince1970: 1_700_000_000))
        var media = plain
        media.sidecar.mediaRefs = [
            MediaRef(
                globalKey: "browse-mode-media",
                creationDate: media.date,
                mediaType: .video
            )
        ]

        XCTAssertTrue(JournalBrowseMode.timeline.includes(plain))
        XCTAssertTrue(JournalBrowseMode.calendar.includes(plain))
        XCTAssertFalse(JournalBrowseMode.photos.includes(plain))
        XCTAssertTrue(JournalBrowseMode.photos.includes(media))
        XCTAssertFalse(JournalBrowseMode.map.includes(plain))
        plain.sidecar.mediaRefs = [
            MediaRef(
                globalKey: "browse-mode-location",
                creationDate: plain.date,
                mediaType: .photo,
                latitude: 47.6,
                longitude: -122.3
            )
        ]
        XCTAssertTrue(JournalBrowseMode.map.includes(plain))

        var removedLocation = plain
        removedLocation.sidecar.hiddenMedia = removedLocation.sidecar.mediaRefs
        XCTAssertFalse(JournalBrowseMode.photos.includes(removedLocation))
        XCTAssertFalse(JournalBrowseMode.map.includes(removedLocation))

        var pinnedLocation = JournalEntry(
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )
        pinnedLocation.sidecar.pinnedMedia = plain.sidecar.mediaRefs
        XCTAssertTrue(JournalBrowseMode.photos.includes(pinnedLocation))
        XCTAssertTrue(JournalBrowseMode.map.includes(pinnedLocation))
    }
}
