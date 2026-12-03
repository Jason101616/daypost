import Foundation

public enum EntryListFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case starred
    case media
    case textOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "All"
        case .starred: "Starred"
        case .media: "Media"
        case .textOnly: "Text"
        }
    }

    public var summaryLabel: String {
        switch self {
        case .all: "saved"
        case .starred: "starred"
        case .media: "media"
        case .textOnly: "text-only"
        }
    }

    public func includes(_ entry: JournalEntry) -> Bool {
        switch self {
        case .all:
            true
        case .starred:
            entry.sidecar.isStarred
        case .media:
            !entry.visibleMediaRefs.isEmpty
        case .textOnly:
            (!entry.sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !entry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                && entry.visibleMediaRefs.isEmpty
        }
    }
}

public enum JournalBrowseMode: String, CaseIterable, Identifiable, Sendable {
    case timeline
    case photos
    case map
    case calendar

    public static var allCases: [JournalBrowseMode] {
        [.timeline, .photos, .map, .calendar]
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .timeline: "Timeline"
        case .photos: "Photos"
        case .calendar: "Calendar"
        case .map: "Map"
        }
    }

    public var systemImage: String {
        switch self {
        case .timeline: "list.bullet"
        case .photos: "photo.on.rectangle"
        case .calendar: "calendar"
        case .map: "map"
        }
    }

    public var summaryLabel: String {
        switch self {
        case .timeline: "timeline"
        case .photos: "media"
        case .calendar: "calendar"
        case .map: "map"
        }
    }

    public func includes(_ entry: JournalEntry) -> Bool {
        switch self {
        case .timeline, .calendar:
            true
        case .photos:
            !entry.visibleMediaRefs.isEmpty
        case .map:
            entry.visibleMediaRefs.contains {
                $0.latitude != nil && $0.longitude != nil
            }
        }
    }
}

public struct JournalEntriesFeatureState: Equatable, Sendable {
    public var selectedEntryIDs: Set<String>
    public var searchText: String
    public var listFilter: EntryListFilter
    public var selectedTag: String?
    public var browseMode: JournalBrowseMode
    public var showsTrash: Bool

    public init(
        selectedEntryIDs: Set<String> = [],
        searchText: String = "",
        listFilter: EntryListFilter = .all,
        selectedTag: String? = nil,
        browseMode: JournalBrowseMode = .timeline,
        showsTrash: Bool = false
    ) {
        self.selectedEntryIDs = selectedEntryIDs
        self.searchText = searchText
        self.listFilter = listFilter
        self.selectedTag = selectedTag
        self.browseMode = browseMode
        self.showsTrash = showsTrash
    }

    public mutating func reduce(_ action: JournalEntriesFeatureAction) {
        switch action {
        case .setSelectedEntryIDs(let ids):
            selectedEntryIDs = ids
        case .setSearchText(let text):
            searchText = text
        case .setListFilter(let filter):
            listFilter = filter
        case .setSelectedTag(let tag):
            selectedTag = tag
        case .setBrowseMode(let mode):
            browseMode = mode
        case .setShowsTrash(let isShowing):
            showsTrash = isShowing
            if isShowing {
                browseMode = .timeline
                listFilter = .all
                selectedTag = nil
            }
        case .showJournal:
            showsTrash = false
            browseMode = .timeline
            listFilter = .all
            selectedTag = nil
        case .prepareForMemories:
            showsTrash = false
            browseMode = .timeline
            listFilter = .all
            selectedTag = nil
        }
    }
}

public enum JournalEntriesFeatureAction: Equatable, Sendable {
    case setSelectedEntryIDs(Set<String>)
    case setSearchText(String)
    case setListFilter(EntryListFilter)
    case setSelectedTag(String?)
    case setBrowseMode(JournalBrowseMode)
    case setShowsTrash(Bool)
    case showJournal
    case prepareForMemories
}
