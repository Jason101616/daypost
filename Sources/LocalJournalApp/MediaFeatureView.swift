import Foundation
import LocalJournalCore
import SwiftUI

struct MediaToolsSheet: View {
    @Environment(JournalAppModel.self) private var model
    @State private var mediaPreviewPresentation: MountedMediaPreviewPresentation?
    @State private var sourceDate = Calendar.current.startOfDay(for: Date())
    @State private var didInitializeSourceDate = false
    @State private var alternateDateRefs: [MediaRef] = []
    @State private var selectedAlternateRefs: [String: MediaRef] = [:]
    @State private var isLoadingAlternateDate = false
    @State private var alternateDateSummary = ""
    var mediaRefs: [MediaRef]
    var removedMediaRefs: [MediaRef]
    var totalMediaCount: Int
    var selected: Set<String>
    var hidden: Set<String>
    var onToggleSelected: (MediaRef) -> Void
    var onSelectAll: ([MediaRef]) -> Void
    var onClearSelected: ([MediaRef]) -> Void
    var onHide: (MediaRef) -> Void
    var onHideShown: ([MediaRef]) -> Void
    var onUnhide: (MediaRef) -> Void
    var onUnhideShown: ([MediaRef]) -> Void
    var onAddSelectedToEntry: ([MediaRef]) -> Void
    var onDone: () -> Void
    var isMutationInFlight = false

    private var normalizedSourceDate: Date {
        Calendar.current.startOfDay(for: sourceDate)
    }

    private var isShowingEntryDateMedia: Bool {
        Calendar.current.isDate(normalizedSourceDate, inSameDayAs: model.selectedDate)
    }

    private var displayedRefs: [MediaRef] {
        isShowingEntryDateMedia ? mediaRefs : alternateDateRefs.sorted(using: .oldest)
    }

    private var displayedRemovedRefs: [MediaRef] {
        isShowingEntryDateMedia ? removedMediaRefs : []
    }

    private var displayedHiddenKeys: Set<String> {
        isShowingEntryDateMedia ? hidden : []
    }

    private var displayedSelectedKeys: Set<String> {
        isShowingEntryDateMedia ? selected : Set(selectedAlternateRefs.keys)
    }

    private var displayedTotalMediaCount: Int {
        isShowingEntryDateMedia ? totalMediaCount : displayedRefs.count
    }

    private var displayedRefreshSummary: String {
        isShowingEntryDateMedia ? model.mediaRefreshSummary : alternateDateSummary
    }

    private var isLoadingDisplayedDate: Bool {
        isShowingEntryDateMedia ? model.isLoadingDayMedia : isLoadingAlternateDate
    }

    private var isEntryMutationEnabled: Bool {
        model.canMutateSelectedEntryMedia && !isMutationInFlight
    }

    var body: some View {
        NavigationStack {
            MediaSelectionGridView(
                sourceDate: $sourceDate,
                entryDate: model.selectedDate,
                refs: displayedRefs,
                removedRefs: displayedRemovedRefs,
                totalMediaCount: displayedTotalMediaCount,
                selected: displayedSelectedKeys,
                hidden: displayedHiddenKeys,
                canManageEntryMedia: isShowingEntryDateMedia,
                isEntryMutationEnabled: isEntryMutationEnabled,
                isDoneEnabled: !isMutationInFlight,
                isLoading: isLoadingDisplayedDate,
                refreshSummary: displayedRefreshSummary,
                permissionState: model.permissionState,
                missingRefs: isShowingEntryDateMedia ? model.missingEntryMediaRefs : [],
                onPreview: { ref in
                    mediaPreviewPresentation = model.mountedMediaPreviewPresentation(
                        for: ref,
                        entry: model.selectedEntry
                    )
                },
                onToggleSelected: { ref in
                    if isShowingEntryDateMedia {
                        onToggleSelected(ref)
                    } else {
                        toggleAlternateSelection(ref)
                    }
                },
                onSelectAll: { refs in
                    if isShowingEntryDateMedia {
                        onSelectAll(refs)
                    } else {
                        for ref in refs {
                            selectedAlternateRefs[ref.stableKey] = ref
                        }
                    }
                },
                onClearSelected: { refs in
                    if isShowingEntryDateMedia {
                        onClearSelected(refs)
                    } else {
                        selectedAlternateRefs.removeAll()
                    }
                },
                onHide: onHide,
                onHideShown: onHideShown,
                onUnhide: onUnhide,
                onUnhideShown: onUnhideShown,
                onAddSelectedToEntry: { refs in
                    if isShowingEntryDateMedia {
                        onAddSelectedToEntry(refs)
                    } else {
                        onAddSelectedToEntry(Array(selectedAlternateRefs.values).sorted(using: .oldest))
                    }
                },
                onRefresh: {
                    if isShowingEntryDateMedia {
                        model.refreshSelectedMedia()
                    } else {
                        Task { await loadAlternateDateRefs() }
                    }
                },
                onJumpToEntryDate: {
                    sourceDate = model.selectedDate
                },
                onJumpToToday: {
                    sourceDate = Calendar.current.startOfDay(for: Date())
                },
                onDone: onDone
            )
            .navigationTitle("Media")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .accessibilityIdentifier("media-tools-sheet")
        .mediaPickerSheetSizing()
        .onAppear {
            if !didInitializeSourceDate {
                sourceDate = Calendar.current.startOfDay(for: model.selectedDate)
                didInitializeSourceDate = true
            }
        }
        .onChange(of: normalizedSourceDate) { _, _ in
            selectedAlternateRefs.removeAll()
            if !isShowingEntryDateMedia {
                Task { await loadAlternateDateRefs() }
            }
        }
        .mediaPreviewPresenter(
            presentation: $mediaPreviewPresentation,
            model: model
        )
    }

    private func toggleAlternateSelection(_ ref: MediaRef) {
        if selectedAlternateRefs[ref.stableKey] == nil {
            selectedAlternateRefs[ref.stableKey] = ref
        } else {
            selectedAlternateRefs.removeValue(forKey: ref.stableKey)
        }
    }

    private func loadAlternateDateRefs() async {
        guard !isShowingEntryDateMedia else { return }
        let targetDate = normalizedSourceDate
        isLoadingAlternateDate = true
        alternateDateSummary = "Checking \(DateFormatting.dayString(from: targetDate))..."
        let refs = await model.mediaRefsForPicker(on: targetDate)
        guard Calendar.current.isDate(normalizedSourceDate, inSameDayAs: targetDate) else {
            if isLoadingAlternateDate {
                isLoadingAlternateDate = false
            }
            return
        }
        alternateDateRefs = refs
        alternateDateSummary = refs.isEmpty
            ? "\(DateFormatting.dayString(from: targetDate)) • no media found"
            : "\(DateFormatting.dayString(from: targetDate)) • \(refs.count) media"
        isLoadingAlternateDate = false
    }
}

private enum MediaSelectionFilter: String, CaseIterable, Identifiable {
    case all
    case photos
    case videos
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return "All"
        case .photos:
            return "Photos"
        case .videos:
            return "Videos"
        case .hidden:
            return "Removed"
        }
    }
}

private struct MediaSourceDateControl: View {
    @Binding var date: Date
    @State private var showsCalendar = false

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()

    var body: some View {
        HStack(spacing: 2) {
            Button {
                changeDay(by: 1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.caption2.weight(.bold))
                    .frame(width: 26, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Next day")
            .accessibilityLabel("Next media day")

            Button {
                showsCalendar.toggle()
            } label: {
                Text(Self.formatter.string(from: date))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .frame(minWidth: 78, minHeight: 24)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Choose media date")
            .accessibilityIdentifier("media-source-date-picker")
            .popover(isPresented: $showsCalendar, arrowEdge: .bottom) {
                DatePicker("Media Date", selection: $date, displayedComponents: [.date])
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .padding(12)
                    .frame(minWidth: 260)
            }

            Button {
                changeDay(by: -1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .frame(width: 26, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Previous day")
            .accessibilityLabel("Previous media day")
        }
        .padding(3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private func changeDay(by delta: Int) {
        date = Calendar.current.date(byAdding: .day, value: delta, to: date) ?? date
    }
}

struct MediaSelectionGridView: View {
    @Environment(JournalAppModel.self) private var model
    @State private var filter: MediaSelectionFilter = .all
    @State private var currentPage = 0

    @Binding var sourceDate: Date
    var entryDate: Date
    var refs: [MediaRef]
    var removedRefs: [MediaRef]
    var totalMediaCount: Int
    var selected: Set<String>
    var hidden: Set<String>
    var canManageEntryMedia: Bool
    var isEntryMutationEnabled: Bool
    var isDoneEnabled: Bool
    var isLoading: Bool
    var refreshSummary: String
    var permissionState: PhotoPermissionState
    var missingRefs: [MediaRef]
    var onPreview: (MediaRef) -> Void
    var onToggleSelected: (MediaRef) -> Void
    var onSelectAll: ([MediaRef]) -> Void
    var onClearSelected: ([MediaRef]) -> Void
    var onHide: (MediaRef) -> Void
    var onHideShown: ([MediaRef]) -> Void
    var onUnhide: (MediaRef) -> Void
    var onUnhideShown: ([MediaRef]) -> Void
    var onAddSelectedToEntry: ([MediaRef]) -> Void
    var onRefresh: () -> Void
    var onJumpToEntryDate: () -> Void
    var onJumpToToday: () -> Void
    var onDone: () -> Void

    private static let pageSize = 30
    private static let preheatNextPageCount = 10

    private var isShowingEntryDateMedia: Bool {
        Calendar.current.isDate(sourceDate, inSameDayAs: entryDate)
    }

    private var availableFilters: [MediaSelectionFilter] {
        canManageEntryMedia ? MediaSelectionFilter.allCases : [.all, .photos, .videos]
    }

    private var availableRefs: [MediaRef] {
        JournalMediaRefMerge.merge(
            (refs + removedRefs).filter {
                $0.mediaType == .photo || $0.mediaType == .video
            }
        )
        .sorted(using: .oldest)
    }

    private var visibleRefs: [MediaRef] {
        availableRefs.filter { !isRemoved($0) }
    }

    private var hiddenRefs: [MediaRef] {
        availableRefs.filter { isRemoved($0) }
    }

    private var filteredRefs: [MediaRef] {
        switch filter {
        case .all:
            return visibleRefs
        case .photos:
            return visibleRefs.filter { $0.mediaType == .photo }
        case .videos:
            return visibleRefs.filter { $0.mediaType == .video }
        case .hidden:
            return hiddenRefs
        }
    }

    private var pagedRefs: [MediaRef] {
        Array(filteredRefs[pageRange])
    }

    private var nextPageRefs: [MediaRef] {
        guard currentPage + 1 < pageCount else { return [] }
        let start = (currentPage + 1) * Self.pageSize
        let end = min(start + Self.preheatNextPageCount, filteredRefs.count)
        return Array(filteredRefs[start..<end])
    }

    private var pageCount: Int {
        guard !filteredRefs.isEmpty else { return 1 }
        return (filteredRefs.count + Self.pageSize - 1) / Self.pageSize
    }

    private var pageRange: Range<Int> {
        guard !filteredRefs.isEmpty else { return 0..<0 }
        let page = min(currentPage, pageCount - 1)
        let start = page * Self.pageSize
        let end = min(start + Self.pageSize, filteredRefs.count)
        return start..<end
    }

    private var pageStartDisplay: Int {
        filteredRefs.isEmpty ? 0 : pageRange.lowerBound + 1
    }

    private var pageEndDisplay: Int {
        pageRange.upperBound
    }

    private var selectedAvailableRefs: [MediaRef] {
        visibleRefs.filter { selected.contains($0.stableKey) }
    }

    private var selectedPagedRefs: [MediaRef] {
        guard filter != .hidden else { return [] }
        return pagedRefs.filter { selected.contains($0.stableKey) }
    }

    private var shownSummary: String {
        let photos = filteredRefs.filter { $0.mediaType == .photo }.count
        let videos = filteredRefs.filter { $0.mediaType == .video }.count
        if !canManageEntryMedia {
            if photos > 0 && videos > 0 {
                return "\(photos) photos • \(videos) videos available • \(refreshSummary)"
            }
            if photos > 0 {
                return "\(photos) photos available • \(refreshSummary)"
            }
            if videos > 0 {
                return "\(videos) videos available • \(refreshSummary)"
            }
            return refreshSummary
        }
        if filter == .hidden {
            return hiddenRefs.isEmpty
                ? "No removed media"
                : "\(hiddenRefs.count) removed from this entry • originals stay in Photos • tap Restore"
        }
        if filter == .all, !refreshSummary.isEmpty {
            let removedSummary = hiddenRefs.isEmpty ? "" : " • \(hiddenRefs.count) removed"
            return "\(visibleRefs.count) shown in entry\(removedSummary) • \(refreshSummary)"
        }
        if photos > 0 && videos > 0 {
            return "\(photos) photos • \(videos) videos shown • \(refreshSummary)"
        }
        if photos > 0 {
            return "\(photos) photos shown • \(refreshSummary)"
        }
        if videos > 0 {
            return "\(videos) videos shown • \(refreshSummary)"
        }
        return refreshSummary
    }

    private var allPagedSelected: Bool {
        filter != .hidden && !pagedRefs.isEmpty && selectedPagedRefs.count == pagedRefs.count
    }

    private func isRemoved(_ ref: MediaRef) -> Bool {
        hidden.contains(ref.stableKey)
            || removedRefs.contains { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
    }

    private var columns: [GridItem] {
        #if os(macOS)
        [GridItem(.adaptive(minimum: 172, maximum: 230), spacing: 12)]
        #else
        [GridItem(.adaptive(minimum: 150, maximum: 210), spacing: 10)]
        #endif
    }

    private var gridSpacing: CGFloat {
        #if os(macOS)
        12
        #else
        10
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header

                    if permissionState == .limited {
                        LimitedPhotosAccessBanner(onSelectionChanged: onRefresh)
                    }

                    if !permissionState.canRead && totalMediaCount == 0 {
                        PermissionCalloutView(permissionState: permissionState)
                    } else if availableRefs.isEmpty && isLoading {
                        MediaLoadingPanel(refreshSummary: refreshSummary)
                    } else if availableRefs.isEmpty {
                        MediaEmptyStateView(
                            filter: emptyStateFilter,
                            hasAnyMediaForDay: totalMediaCount > 0,
                            hiddenCount: hiddenRefs.count,
                            refreshSummary: refreshSummary,
                            isRefreshEnabled: !isShowingEntryDateMedia || isEntryMutationEnabled,
                            onRefresh: onRefresh
                        )
                    } else {
                        filterBar

                        if filter == .hidden && canManageEntryMedia {
                            RemovedMediaRecoveryHint()
                        }

                        if filteredRefs.isEmpty {
                            MediaEmptyStateView(
                                filter: emptyStateFilter,
                                hasAnyMediaForDay: true,
                                hiddenCount: hiddenRefs.count,
                                refreshSummary: refreshSummary,
                                isRefreshEnabled: !isShowingEntryDateMedia || isEntryMutationEnabled,
                                onRefresh: onRefresh
                            )
                        } else {
                            LazyVGrid(columns: columns, spacing: gridSpacing) {
                                ForEach(pagedRefs) { ref in
                                    let isRemoved = isRemoved(ref)
                                    MediaSelectionTile(
                                        ref: ref,
                                        isHidden: isRemoved,
                                        isSelected: selected.contains(ref.stableKey),
                                        showsRemoveControl: canManageEntryMedia,
                                        isMutationEnabled: isEntryMutationEnabled,
                                        onToggle: {
                                            if canManageEntryMedia {
                                                if isRemoved {
                                                    if isEntryMutationEnabled {
                                                        onUnhide(ref)
                                                    }
                                                } else {
                                                    onPreview(ref)
                                                }
                                            } else {
                                                onToggleSelected(ref)
                                            }
                                        },
                                        onPreview: {
                                            onPreview(ref)
                                        },
                                        onRemove: {
                                            onHide(ref)
                                        },
                                        onUnhide: {
                                            onUnhide(ref)
                                        }
                                    )
                                    .frame(maxWidth: .infinity)
                                }
                            }
                        }
                    }

                    MissingMediaView(
                        refs: missingRefs,
                        isEntryMutationEnabled: isEntryMutationEnabled,
                        onRemove: onHideShown
                    )
                }
                .padding(18)
            }

            Divider()
            bottomBar
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("media-selection-grid")
        .onChange(of: filter) { _, _ in
            resetVisiblePage()
        }
        .onChange(of: sourceDate) { _, _ in
            resetVisiblePage()
        }
        .onChange(of: refs.map(\.stableKey)) { _, _ in
            resetVisiblePage()
        }
        .onAppear {
            preheatVisiblePage()
        }
        .onChange(of: pagedRefs.map(\.stableKey)) { _, _ in
            preheatVisiblePage()
        }
        .onDisappear {
            MediaThumbnailPreheater.clear()
        }
    }

    private var emptyStateFilter: MediaInboxFilter {
        switch filter {
        case .all:
            return .all
        case .photos:
            return .photos
        case .videos:
            return .videos
        case .hidden:
            return .hidden
        }
    }

    private var header: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 10) {
            headerTitle
            ScrollView(.horizontal, showsIndicators: false) {
                headerControls
            }
        }
        #else
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            headerTitle
            Spacer(minLength: 0)
            headerControls
        }
        #endif
    }

    private var headerTitle: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(isShowingEntryDateMedia ? "Today Media" : "Add Media")
                .font(.title3.weight(.semibold))
            Text(shownSummary)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var headerControls: some View {
        HStack(spacing: 8) {
            MediaSourceDateControl(date: $sourceDate)
            if !isShowingEntryDateMedia {
                Button("Entry Date", action: onJumpToEntryDate)
                    .controlSize(.small)
            }
            Button("Today", action: onJumpToToday)
                .controlSize(.small)
            if isLoading {
                ProgressView()
                    .controlSize(.small)
            }
            if filter != .hidden && !hiddenRefs.isEmpty {
                Button {
                    filter = .hidden
                } label: {
                    Label("\(hiddenRefs.count) Removed", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("media-show-removed")
                .help("Show media removed from this entry")
            }
            Button {
                onRefresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
            .disabled(isShowingEntryDateMedia && !isEntryMutationEnabled)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("Media", selection: $filter) {
                ForEach(availableFilters) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)
            .onChange(of: canManageEntryMedia) { _, canManage in
                if !canManage && filter == .hidden {
                    filter = .all
                }
            }

            Spacer(minLength: 0)

            pageControls

            if canManageEntryMedia {
                Button {
                    if filter == .hidden {
                        onUnhideShown(pagedRefs)
                    } else {
                        onHideShown(pagedRefs)
                    }
                } label: {
                    if filter == .hidden {
                        Label("Restore Page", systemImage: "arrow.uturn.backward")
                    } else {
                        Label("Remove Page", systemImage: "minus.circle")
                    }
                }
                .controlSize(.small)
                .disabled(pagedRefs.isEmpty || !isEntryMutationEnabled)
            } else {
                Button {
                    if allPagedSelected {
                        onClearSelected(pagedRefs)
                    } else {
                        onSelectAll(pagedRefs)
                    }
                } label: {
                    Label(allPagedSelected ? "Clear Page" : "Select Page", systemImage: allPagedSelected ? "xmark.circle" : "checkmark.circle")
                }
                .controlSize(.small)
                .disabled(pagedRefs.isEmpty)
            }
        }
    }

    private var bottomBar: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                bottomSummaryLabel
                Spacer(minLength: 0)
                if canManageEntryMedia && filter != .hidden && !hiddenRefs.isEmpty {
                    showRemovedButton
                }
            }
            HStack(spacing: 10) {
                pageControls
                Spacer(minLength: 0)
                bottomActions
            }
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        #else
        HStack(spacing: 12) {
            bottomSummaryLabel
            if canManageEntryMedia && filter != .hidden && !hiddenRefs.isEmpty {
                showRemovedButton
            }

            pageControls

            Spacer(minLength: 0)
            bottomActions
        }
        .controlSize(.regular)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        #endif
    }

    private var bottomSummaryLabel: some View {
        Text(bottomSummary)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }

    private var showRemovedButton: some View {
        Button {
            filter = .hidden
        } label: {
            Label("\(hiddenRefs.count) removed", systemImage: "arrow.uturn.backward")
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("media-bottom-show-removed")
    }

    @ViewBuilder
    private var bottomActions: some View {
        if canManageEntryMedia {
            Button {
                if filter == .hidden {
                    onUnhideShown(pagedRefs)
                } else {
                    onHideShown(pagedRefs)
                }
            } label: {
                if filter == .hidden {
                    Label("Restore Page", systemImage: "arrow.uturn.backward")
                } else {
                    Label("Remove Page", systemImage: "minus.circle")
                }
            }
            .disabled(pagedRefs.isEmpty || !isEntryMutationEnabled)
            .accessibilityIdentifier(filter == .hidden ? "media-restore-selected" : "media-remove-shown")
        } else {
            Button {
                onClearSelected(selectedAvailableRefs)
            } label: {
                Label("Clear", systemImage: "xmark.circle")
            }
            .disabled(selectedAvailableRefs.isEmpty)

            Button {
                onAddSelectedToEntry(selectedAvailableRefs)
            } label: {
                Label("Add to Entry", systemImage: "plus.square.on.square")
            }
            .disabled(selectedAvailableRefs.isEmpty || !isEntryMutationEnabled)
            .accessibilityIdentifier("media-add-other-date-to-entry")
        }

        Button("Done", action: onDone)
            .buttonStyle(.borderedProminent)
            .disabled(!isDoneEnabled)
            .accessibilityIdentifier("media-tools-done")
    }

    private var bottomSummary: String {
        let pagingPrefix = filteredRefs.count > Self.pageSize
            ? "Showing \(pageStartDisplay)-\(pageEndDisplay) of \(filteredRefs.count) • "
            : ""
        if canManageEntryMedia {
            return pagingPrefix + (filter == .hidden ? "\(hiddenRefs.count) removed" : "\(visibleRefs.count) shown in entry")
        }
        return pagingPrefix + "\(selectedAvailableRefs.count) selected"
    }

    @ViewBuilder
    private var pageControls: some View {
        if filteredRefs.count > Self.pageSize {
            HStack(spacing: 6) {
                Button {
                    goToPage(currentPage - 1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(currentPage <= 0)
                .help("Previous page")
                .accessibilityLabel("Previous page")

                Text("Page \(min(currentPage + 1, pageCount)) of \(pageCount) · \(pageStartDisplay)-\(pageEndDisplay) of \(filteredRefs.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Button {
                    goToPage(currentPage + 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(currentPage + 1 >= pageCount)
                .help("Next page")
                .accessibilityLabel("Next page")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("media-page-controls")
        }
    }

    private func resetVisiblePage() {
        currentPage = 0
    }

    private func goToPage(_ page: Int) {
        currentPage = min(max(page, 0), max(pageCount - 1, 0))
    }

    private func preheatVisiblePage() {
        MediaThumbnailPreheater.updateVisibleGridRefs(
            pagedRefs + nextPageRefs,
            library: model.mediaLibrary
        )
    }
}

private struct RemovedMediaRecoveryHint: View {
    var body: some View {
        Label(
            "Removed from this entry only. Originals stay in Photos/iCloud/external storage.",
            systemImage: "arrow.uturn.backward"
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("media-removed-recovery-hint")
    }
}

struct MediaSelectionTile: View {
    var ref: MediaRef
    var isHidden: Bool
    var isSelected: Bool = false
    var showsRemoveControl: Bool = true
    var isMutationEnabled: Bool = true
    var onToggle: () -> Void
    var onPreview: () -> Void
    var onRemove: () -> Void
    var onUnhide: () -> Void

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                tileContents
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(statusStroke)
            .overlay(alignment: .topTrailing) {
                statusBadge
            }
            .onTapGesture(perform: onToggle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ref.mediaType == .video ? "Video" : "Photo")
            .accessibilityValue(accessibilityState)
            .accessibilityIdentifier("media-tile-\(ref.stableKey)")
            .accessibilityAddTraits(.isButton)
            // The corner buttons live inside an ignored-children element, so
            // VoiceOver reaches them as actions on the tile instead.
            .accessibilityAction(
                named: showsRemoveControl
                    ? (isHidden ? "Restore to Entry" : "Remove from Entry")
                    : "Preview"
            ) {
                if showsRemoveControl {
                    guard isMutationEnabled else { return }
                    isHidden ? onUnhide() : onRemove()
                } else {
                    onPreview()
                }
            }
    }

    private var tileContents: some View {
        ZStack {
            AssetThumbnailView(ref: ref, quality: .selection, showsAvailabilityBadge: false)
                .aspectRatio(1, contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

            LinearGradient(
                colors: [.black.opacity(0.08), .black.opacity(0.0), .black.opacity(0.46)],
                startPoint: .top,
                endPoint: .bottom
            )

            if isHidden {
                Color.black.opacity(0.20)
            }

            if ref.mediaType == .video {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(radius: 4)
                    .accessibilityHidden(true)
            }

            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    MediaSourceBadge(ref: ref)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        if isHidden {
                            Label("Restore", systemImage: "arrow.uturn.backward")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.58), in: Capsule())
                        }
                    }
                    Spacer(minLength: 0)
                    if showsRemoveControl {
                        Button {
                            if isHidden {
                                onUnhide()
                            } else {
                                onRemove()
                            }
                        } label: {
                            Image(systemName: isHidden ? "arrow.uturn.backward" : "minus")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(.black.opacity(0.54), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!isMutationEnabled)
                        .help(isHidden ? "Restore to Entry" : "Remove from Entry")
                    } else {
                        Button(action: onPreview) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(.black.opacity(0.54), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Preview")
                    }
                }
                .padding(8)
            }
        }
    }

    private var accessibilityState: String {
        if isHidden {
            return "Removed from entry, \(ref.availabilityDisplayName)"
        }
        if showsRemoveControl {
            return "Shown in entry, \(ref.availabilityDisplayName)"
        }
        if isSelected {
            return "Selected to add, \(ref.availabilityDisplayName)"
        }
        return "Available to add, \(ref.availabilityDisplayName)"
    }

    @ViewBuilder
    private var statusBadge: some View {
        if isSelected {
            Image(systemName: "checkmark")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Color.accentColor, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.86), lineWidth: 2))
                .padding(8)
        } else if isHidden {
            Label("Removed", systemImage: "arrow.uturn.backward")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.black.opacity(0.64), in: Capsule())
                .padding(9)
        }
    }

    private var statusStroke: some View {
        RoundedRectangle(cornerRadius: 10)
            .stroke(statusStrokeColor, lineWidth: isSelected ? 2 : 0.8)
    }

    private var statusStrokeColor: Color {
        if isSelected {
            return .accentColor
        }
        return isHidden ? Color.secondary.opacity(0.26) : Color.secondary.opacity(0.16)
    }
}

struct MediaEmptyStateView: View {
    var filter: MediaInboxFilter
    var hasAnyMediaForDay: Bool
    var hiddenCount: Int
    var refreshSummary: String
    var isRefreshEnabled: Bool
    var onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    onRefresh()
                } label: {
                    Label("Refresh Media", systemImage: "arrow.clockwise")
                }
                .disabled(!isRefreshEnabled)
                Text(refreshSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .controlSize(.small)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            Rectangle()
                .fill(Color.secondary.opacity(0.16))
                .frame(height: 0.35),
            alignment: .bottom
        )
    }

    private var title: String {
        if !hasAnyMediaForDay {
            return "No media found for this day"
        }
        switch filter {
        case .photos:
            return "No photos in this filter"
        case .videos:
            return "No videos in this filter"
        case .hidden:
            return "No removed media"
        case .all:
            return "No visible media"
        }
    }

    private var detail: String {
        if !hasAnyMediaForDay {
            return "If you expected photos or videos, confirm the date matches the capture day, keep iCloud Photos open long enough to make metadata available, then refresh."
        }
        switch filter {
        case .photos:
            return "This day has media, but none of the visible items are photos."
        case .videos:
            return "This day has media, but none of the visible items are videos."
        case .hidden:
            return hiddenCount == 0 ? "Nothing has been removed from this entry." : "Removed items will appear here after refresh."
        case .all:
            return "All media for this day has been removed from this entry. Use Removed to restore items."
        }
    }

    private var systemImage: String {
        switch filter {
        case .videos:
            return "video"
        case .photos:
            return "photo"
        case .hidden:
            return "arrow.uturn.backward"
        default:
            return "photo.on.rectangle"
        }
    }
}

struct MediaSourceBadge: View {
    var ref: MediaRef

    var body: some View {
        Label(ref.sourceLabel, systemImage: ref.sourceBadgeSymbol)
            .labelStyle(.titleAndIcon)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.black.opacity(0.58), in: Capsule())
            .padding(4)
            .lineLimit(1)
    }
}

struct MediaLoadingPanel: View {
    var refreshSummary: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Checking today's media")
                    .font(.callout.weight(.medium))
                Text(refreshSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }
}

enum MediaInboxFilter: String, CaseIterable, Identifiable {
    case all
    case photos
    case videos
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return "All"
        case .photos:
            return "Photos"
        case .videos:
            return "Videos"
        case .hidden:
            return "Removed"
        }
    }
}

enum MediaInboxSort: String, CaseIterable, Identifiable {
    case oldest
    case newest
    case videosFirst
    case photosFirst

    var id: String { rawValue }

    var title: String {
        switch self {
        case .oldest:
            return "Oldest First"
        case .newest:
            return "Newest First"
        case .videosFirst:
            return "Videos First"
        case .photosFirst:
            return "Photos First"
        }
    }

    func summary(for refs: [MediaRef]) -> String {
        guard !refs.isEmpty else { return "Nothing shown" }
        let videos = refs.filter { $0.mediaType == .video }.count
        let photos = refs.filter { $0.mediaType == .photo }.count
        if videos > 0 && photos > 0 {
            return "\(photos) photos • \(videos) videos"
        }
        if videos > 0 {
            return "\(videos) videos"
        }
        if photos > 0 {
            return "\(photos) photos"
        }
        return "\(refs.count) media"
    }
}

/// Shown while Photos access is Limited: most days look empty because only
/// the person's chosen photos are readable, so say why and offer the system
/// selection sheet (iOS) or Settings for full access.
struct LimitedPhotosAccessBanner: View {
    var onSelectionChanged: () -> Void
    @State private var isPresentingPicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Limited Photos access", systemImage: "photo.badge.exclamationmark")
                .font(.subheadline.weight(.semibold))
            Text("Daypost only sees the photos you selected, so some days may look empty. Originals stay in Photos either way.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if PlatformOpen.canManageLimitedPhotoSelection {
                    Button {
                        presentPicker()
                    } label: {
                        Label("Select More Photos", systemImage: "plus.circle")
                    }
                    .disabled(isPresentingPicker)
                    .accessibilityIdentifier("media-limited-access-select-more")
                }
                Button {
                    PlatformOpen.openPhotoSettings()
                } label: {
                    Label("Allow Full Access", systemImage: "gearshape")
                }
                .accessibilityIdentifier("media-limited-access-settings")
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("media-limited-access-banner")
    }

    private func presentPicker() {
        #if os(iOS)
        guard !isPresentingPicker else { return }
        isPresentingPicker = true
        Task { @MainActor in
            await PlatformOpen.presentLimitedPhotoLibraryPicker()
            isPresentingPicker = false
            onSelectionChanged()
        }
        #endif
    }
}

struct PermissionCalloutView: View {
    @Environment(JournalAppModel.self) private var model
    var permissionState: PhotoPermissionState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Photos access: \(permissionState.displayName)", systemImage: "photo.badge.exclamationmark")
                .font(.headline)
            Text(message)
                .foregroundStyle(.secondary)
            HStack {
                Button {
                    Task { await model.refreshPhotoPermission() }
                } label: {
                    Label(buttonTitle, systemImage: "arrow.clockwise")
                }
                .disabled(model.isRequestingPhotoPermission)
                Button {
                    PlatformOpen.openPhotoSettings()
                } label: {
                    Label("Open Settings", systemImage: "gearshape")
                }
                if model.isRequestingPhotoPermission {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }

    private var message: String {
        if model.isRequestingPhotoPermission {
            return "Waiting for the system Photos permission prompt. If it does not appear, open Settings and allow Photos manually."
        }
        switch permissionState {
        case .notDetermined:
            return "Allow Photos access so Local Journal can show each day's photos and videos without copying originals."
        case .denied:
            return "Photos access is denied. Open Settings, enable Photos for Local Journal, then refresh this day."
        case .restricted:
            return "Photos access is restricted by system policy. Change the restriction before media can appear."
        case .unknown:
            return "Photos returned an unknown permission state. Refresh or open Settings to verify access."
        case .limited:
            return "Daypost can only see the photos you selected. Add more photos or allow full access to see every day's media."
        case .authorized:
            return "Photos access is available."
        }
    }

    private var buttonTitle: String {
        if model.isRequestingPhotoPermission {
            return "Waiting..."
        }
        return permissionState == .notDetermined ? "Allow Photos" : "Check Again"
    }
}

struct MissingMediaView: View {
    var refs: [MediaRef]
    var isEntryMutationEnabled: Bool
    var onRemove: ([MediaRef]) -> Void

    var body: some View {
        if !refs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Missing Media", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                    Spacer()
                    Button {
                        onRemove(refs)
                    } label: {
                        Label("Remove Missing", systemImage: "minus.circle")
                    }
                    .controlSize(.small)
                    .disabled(!isEntryMutationEnabled)
                    .accessibilityIdentifier("media-remove-missing")
                }
                Text("These media references no longer resolve in Photos on this device. Removing them only clears the journal reference; it does not delete any photo or video.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(refs) { ref in
                        Text(ref.filename ?? ref.stableKey)
            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .padding()
            .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
