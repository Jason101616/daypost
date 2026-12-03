import Foundation
import LocalJournalCore
import MapKit
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Names the entry being deleted the way the list does, so the confirmation
/// reads as "this one" instead of file jargon.
private func permanentDeleteMessage(for entry: JournalEntry) -> String {
    let title = entry.sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = title.isEmpty ? "the entry from \(entry.dateString)" : "“\(title)”"
    return "\(name) will be deleted for good and can't be restored. Photos and videos in your Photos library are not deleted."
}

private struct PendingTrashEntryDeletion {
    var entry: JournalEntry
    var target: MountedEntryLifecycleTarget
}

private struct PendingEntryDateMove: Identifiable {
    var id: String { entry.id }
    var entry: JournalEntry
    var target: MountedEntryLifecycleTarget
}

private func timelineCreationLabel(
    _ createdAt: Date,
    entryDate: Date
) -> String {
    if Calendar.current.isDate(createdAt, inSameDayAs: entryDate) {
        return "· \(createdAt.formatted(date: .omitted, time: .shortened))"
    }
    return "· \(createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))"
}

#if os(macOS)
struct MacJournalSidebarShell: View {
    @Environment(JournalAppModel.self) private var model
    @Binding var showSettings: Bool
    var onOpenEntry: () -> Void
    var onShowAllEntries: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            MacJournalRail(
                showSettings: $showSettings,
                onOpenDetail: onOpenEntry,
                onShowAllEntries: onShowAllEntries
            )
                .frame(width: MacJournalChromeMetrics.railWidth)
            Divider()
            MacTimelineColumn(
                showSettings: $showSettings,
                onOpenEntry: onOpenEntry
            )
                .frame(width: MacJournalChromeMetrics.timelineWidth)
        }
        .frame(width: MacJournalChromeMetrics.sidebarWidth, alignment: .leading)
        .background(Color.secondary.opacity(0.035))
    }
}

struct MacJournalRail: View {
    @Environment(JournalAppModel.self) private var model
    @Binding var showSettings: Bool
    var onOpenDetail: () -> Void
    var onShowAllEntries: () -> Void
    @State private var showingJournalsManager = false

    fileprivate enum Metrics {
        static let leadingInset: CGFloat = 32
        static let trailingInset: CGFloat = 18
        static let topInset: CGFloat = 30
        static let bottomInset: CGFloat = 16
    }

    var body: some View {
        let today = Date()
        let todayMemories = model.onThisDayEntries(for: today)

        VStack(alignment: .leading, spacing: 3) {
            if !todayMemories.isEmpty {
                MacRailButton(
                    title: "On This Day",
                    systemImage: "calendar.badge.clock",
                    count: todayMemories.count,
                    accessibilityIdentifier: "mac-rail-on-this-day"
                ) {
                    openTodayMemories(anchorDate: today)
                }

                Divider()
                    .padding(.vertical, 12)
            }

            MacRailButton(
                title: "All Entries",
                systemImage: "square.stack.fill",
                count: model.entries.count,
                accessibilityIdentifier: "mac-rail-all-entries"
            ) {
                if model.showJournalEntriesIfSafe() {
                    onShowAllEntries()
                }
            }

            JournalSwitcherMenu(onManageJournals: { showingJournalsManager = true }) {
                HStack(spacing: 6) {
                    Image(systemName: model.currentScopeJournal == nil ? "books.vertical" : "book")
                    Text(model.currentScopeJournal?.name ?? "All Journals")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .font(JournalTypography.railCount)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .padding(.top, 6)
            .sheet(isPresented: $showingJournalsManager) {
                JournalsManagerSheet(onDone: { showingJournalsManager = false })
                    .frame(minWidth: 420, minHeight: 380)
            }

            Divider()
                .padding(.vertical, 12)

            MacRailButton(
                title: "Trash",
                systemImage: "trash",
                count: model.trashEntryCount,
                accessibilityIdentifier: "mac-rail-trash"
            ) {
                showTrashDestination()
            }
            MacRailButton(
                title: "Settings",
                systemImage: "gearshape",
                accessibilityIdentifier: "mac-rail-settings"
            ) {
                showSettings = true
            }

            Spacer(minLength: 16)

            // The same answer as the iPhone header (issue #4); opens the
            // safety page.
            JournalSafetyStatusButton(
                style: .row,
                accessibilityIdentifier: "mac-rail-sync-status"
            )
            .font(JournalTypography.railCount)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, Self.Metrics.leadingInset)
        .padding(.trailing, Self.Metrics.trailingInset)
        .padding(.top, Self.Metrics.topInset)
        .padding(.bottom, Self.Metrics.bottomInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(railBackground)
    }

    private func openTodayMemories(anchorDate: Date) {
        Task { @MainActor in
            await model.openOnThisDayMemories(for: anchorDate)
            let selectedMemoryIsCurrent = model.onThisDayEntries(
                for: anchorDate
            ).contains { entry in
                entry.id == model.selectedEntry.id
            }
            guard model.isShowingTodayMemories,
                  selectedMemoryIsCurrent,
                  model.isExactSelectedEntryReadyToOpen(
                      model.selectedEntry,
                      expectsTrashed: false
                  ) else { return }
            onOpenDetail()
        }
    }

    private func showTrashDestination() {
        model.showTrash()
        guard model.isShowingTrash else { return }
        let selectedTrashEntryIsCurrent = model.filteredTrashEntries.contains {
            $0.id == model.selectedEntry.id
        }
        if selectedTrashEntryIsCurrent,
           !model.isSelectedTimelineCatalogPlaceholder {
            onOpenDetail()
        } else {
            onShowAllEntries()
        }
    }

    private var railBackground: Color {
        Color(red: 0.92, green: 0.985, blue: 0.995)
    }
}

private struct MacRailButton: View {
    var title: String
    var systemImage: String
    var count: Int?
    var accessibilityIdentifier: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(JournalTypography.railIcon)
                    .foregroundStyle(.secondary)
                    .frame(width: 20, alignment: .center)
                Text(title)
                    .font(JournalTypography.railTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.92)
                Spacer(minLength: 4)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(JournalTypography.railCount)
                        .foregroundStyle(.tertiary)
                    .lineLimit(1)
                }
            }
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct MacTimelineSnapshot {
    var sections: [MacTimelineSectionSnapshot]

    var rowCount: Int {
        sections.reduce(0) { $0 + $1.rows.count }
    }
}

private struct MacTimelineSectionSnapshot: Identifiable {
    var id: String
    var title: String
    var rows: [MacTimelineRowSnapshot]
}

private struct MacTimelineRowSnapshot: Identifiable {
    var id: String { entry.id }
    var entry: JournalEntry
    var title: String?
    var excerpt: String
    var locationTitle: String?
    var createdAt: Date?
    var previewRefs: [MediaRef]
    var totalMediaCount: Int
    var videoCount: Int

    init(
        entry: JournalEntry,
        locationTitle: String?,
        createdAt: Date? = nil
    ) {
        let mediaSummary = entry.sidebarMediaSummary
        self.entry = entry
        self.title = entry.displayTitle
        self.excerpt = entry.excerpt
        self.locationTitle = locationTitle
        self.createdAt = createdAt ?? entry.sidecar.createdAt
        self.previewRefs = Array(mediaSummary.previewRefs.prefix(4))
        self.totalMediaCount = mediaSummary.totalMediaCount
        self.videoCount = mediaSummary.videoCount
    }
}

struct MacTimelineColumn: View {
    @Environment(JournalAppModel.self) private var model
    @Binding var showSettings: Bool
    var onOpenEntry: () -> Void
    @State private var isSearchVisible = false
    @State private var selectingJournalRoot = false
    @State private var contextMoveEntry: PendingEntryDateMove?
    @State private var contextMoveDate = Calendar.current.startOfDay(for: Date())
    @State private var pendingPermanentDeleteEntry: PendingTrashEntryDeletion?

    var body: some View {
        VStack(spacing: 0) {
            header
            if isSearchVisible {
                TextField(
                    "Search entries",
                    text: Binding(
                        get: { model.searchText },
                        set: { model.searchText = $0 }
                    )
                )
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 7)
            }
            Divider()
            browseContent
                .transition(.opacity.combined(with: .offset(y: 4)))
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.72))
        .animation(.easeOut(duration: 0.16), value: model.journalBrowseMode)
        .animation(.easeOut(duration: 0.16), value: model.isShowingTrash)
        .popover(item: $contextMoveEntry, arrowEdge: .leading) { pending in
            EntryDateEditorPopover(
                selectedDate: $contextMoveDate,
                currentDate: pending.entry.date,
                title: "Move Date"
            ) { newDate in
                let target = pending.target
                Task {
                    if await model.moveMountedEntry(target, to: newDate) {
                        contextMoveEntry = nil
                    }
                }
            }
        }
        .confirmationDialog(
            "Delete this entry permanently?",
            isPresented: Binding(
                get: { pendingPermanentDeleteEntry != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingPermanentDeleteEntry = nil
                    }
                }
            ),
            presenting: pendingPermanentDeleteEntry
        ) { pending in
            Button("Delete Permanently", role: .destructive) {
                let target = pending.target
                pendingPermanentDeleteEntry = nil
                Task { await model.permanentlyDeleteMountedEntry(target) }
            }
            Button("Cancel", role: .cancel) {
                pendingPermanentDeleteEntry = nil
            }
        } message: { pending in
            Text(permanentDeleteMessage(for: pending.entry))
        }
        .fileImporter(
            isPresented: $selectingJournalRoot,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await model.setJournalRoot(url) }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if model.isShowingTrash {
                Label("Trash", systemImage: "trash")
                    .font(JournalTypography.railTitle)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .background(Color.secondary.opacity(0.08), in: Capsule())
            } else if model.isShowingTodayMemories {
                HStack(spacing: 6) {
                    Text("On This Day")
                        .font(JournalTypography.railTitle.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(Self.memoryHeaderFormatter.string(from: model.selectedDate))
                        .font(JournalTypography.railCount.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.10), in: Capsule())
                }
                .frame(height: 30)
            } else {
                HStack(spacing: 3) {
                    ForEach(model.availableBrowseModes) { mode in
                        Button {
                            model.journalBrowseMode = mode
                            if mode == .photos {
                                model.entryListFilter = .all
                            }
                        } label: {
                            Image(systemName: mode.systemImage)
                                .font(JournalTypography.chromeIcon)
                                .foregroundStyle(mode == model.journalBrowseMode ? .primary : .secondary)
                                .frame(width: 24, height: 24)
                                .background(
                                    mode == model.journalBrowseMode ? Color.secondary.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(mode.title)
                    }
                }
                .padding(3)
                .background(Color.secondary.opacity(0.08), in: Capsule())
            }

            Spacer(minLength: 6)

            Button {
                isSearchVisible.toggle()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(JournalTypography.chromeIcon)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Search")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private static let memoryHeaderFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    @ViewBuilder
    private var browseContent: some View {
        if model.isShowingTrash {
            trashContent
        } else if model.isShowingTodayMemories {
            MacTodaySidebarView(
                anchorDate: model.selectedDate,
                sections: model.filteredEntrySections,
                streakSummary: model.journalStreakSummary
            ) { entry in
                Task {
                    await model.selectTimelineEntry(entry)
                    guard model.isExactSelectedEntryReadyToOpen(
                        entry,
                        expectsTrashed: false
                    ) else {
                        return
                    }
                    onOpenEntry()
                }
            }
        } else if model.filteredEntries.isEmpty {
            MacTimelineEmptyView {
                // Retry, not a new folder: a load failure is usually iCloud
                // catching up, and another folder would stop syncing.
                Task { await model.reloadAll() }
            }
            .padding(18)
            Spacer(minLength: 0)
        } else {
            switch model.journalBrowseMode {
            case .timeline:
                timelineContent
            case .photos:
                MacMediaTimelineBrowseView(entries: model.filteredEntries) { entry in
                    Task {
                        await model.select(entry: entry)
                        guard model.isExactSelectedEntryReadyToOpen(
                            entry,
                            expectsTrashed: false
                        ) else {
                            return
                        }
                        onOpenEntry()
                    }
                }
            case .map:
                MacCompactMapBrowseView(
                    points: model.filteredMapPoints,
                    selectedDate: model.selectedDate,
                    onSelectEntry: { entry in
                        Task {
                            await model.select(entry: entry)
                            guard model.isExactSelectedEntryReadyToOpen(
                                entry,
                                expectsTrashed: false
                            ) else {
                                return
                            }
                            onOpenEntry()
                        }
                    }
                )
            case .calendar:
                calendarContent
            }
        }
    }

    private var timelineContent: some View {
        let snapshot = timelineSnapshot
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(snapshot.sections) { section in
                    MacBrowseMonthTitle(title: section.title)
                    ForEach(section.rows) { row in
                        Button {
                            selectTimelineEntry(row.entry)
                        } label: {
                            MacTimelineRow(
                                snapshot: row,
                                isSelected: model.isEntrySelected(row.entry)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if !model.isFirstInstallDraftEntry(row.entry),
                               !model.isTimelinePlaceholder(row.entry) {
                                activeEntryContextMenu(for: row.entry)
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 12)
        }
        .background(
            InstalledTimelineScrollResolver(rowCount: snapshot.rowCount)
        )
    }

    private var timelineSnapshot: MacTimelineSnapshot {
        // `filteredEntrySections` is cached behind a projection generation.
        // Observe repository completion directly, then fence every cached row
        // against its current mounted revision. `entries` is a presentation
        // projection (and can include catalog placeholders), so it cannot by
        // itself prove that a canonical row is still active.
        _ = model.repositoryMutationCompletionGeneration
        _ = model.entryCreationMetadataGeneration
        return MacTimelineSnapshot(
            sections: model.filteredEntrySections.compactMap { section in
                let visibleEntries = section.entries.filter { entry in
                    model.isCurrentlyActiveTimelineEntry(entry)
                }
                guard !visibleEntries.isEmpty else { return nil }
                return MacTimelineSectionSnapshot(
                    id: section.id,
                    title: section.title,
                    rows: visibleEntries.map { entry in
                        MacTimelineRowSnapshot(
                            entry: entry,
                            locationTitle: model.displayLocationTitle(for: entry),
                            createdAt: model.verifiedCreationDate(for: entry)
                        )
                    }
                )
            }
        )
    }

    private var calendarContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(model.filteredEntrySections) { section in
                    MacBrowseMonthTitle(title: section.title)
                    SidebarCalendarMonthView(
                        section: section,
                        selectedDate: model.selectedDate
                    ) { date in
                        Task {
                            await model.select(date: date)
                            guard !model.isShowingTrash,
                                  !model.isShowingTodayMemories,
                                  Calendar.current.isDate(
                                      model.selectedDate,
                                      inSameDayAs: date
                                  ),
                                  model.isExactSelectedEntryReadyToOpen(
                                      model.selectedEntry,
                                      expectsTrashed: false
                                  ) else { return }
                            onOpenEntry()
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private var trashContent: some View {
        if model.filteredTrashEntries.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text("Trash is empty")
                    .font(.headline)
                Text("Deleted entries appear here before permanent deletion.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            Spacer(minLength: 0)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    MacBrowseMonthTitle(title: "Trash")
                    ForEach(model.filteredTrashEntries) { entry in
                        let row = Button {
                            selectTrashTimelineEntry(entry)
                        } label: {
                            MacTimelineRow(
                                entry: entry,
                                isSelected: model.isEntrySelected(entry),
                                locationTitle: model.displayLocationTitle(for: entry)
                            )
                        }
                        .buttonStyle(.plain)
                        if model.isTimelinePlaceholder(entry) {
                            row
                        } else {
                            row.contextMenu {
                                trashEntryContextMenu(for: entry)
                            }
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
    }

    private func selectTimelineEntry(_ entry: JournalEntry) {
        InstalledLaunchPerformanceProbe.shared.markEntryOpenStarted()
        Task {
            await model.selectTimelineEntry(
                entry,
                extendingRange: currentClickExtendsSelection
            )
            guard model.isExactSelectedEntryReadyToOpen(
                entry,
                expectsTrashed: false
            ) else {
                InstalledLaunchPerformanceProbe.shared.markEntryOpenAborted()
                return
            }
            onOpenEntry()
        }
    }

    private func selectTrashTimelineEntry(_ entry: JournalEntry) {
        Task {
            await model.selectTrashTimelineEntry(
                entry,
                extendingRange: currentClickExtendsSelection
            )
            guard model.isExactSelectedEntryReadyToOpen(
                entry,
                expectsTrashed: true
            ) else { return }
            onOpenEntry()
        }
    }

    private func openTrashTimelineEntry(_ entry: JournalEntry) {
        Task { @MainActor in
            await model.selectTrashEntry(entry: entry)
            guard model.isShowingTrash,
                  model.isExactSelectedEntryReadyToOpen(
                      entry,
                      expectsTrashed: true
                  ) else { return }
            onOpenEntry()
        }
    }

    private var currentClickExtendsSelection: Bool {
        #if os(macOS)
        NSEvent.modifierFlags.contains(.shift)
        #else
        false
        #endif
    }

    @ViewBuilder
    private func activeEntryContextMenu(for entry: JournalEntry) -> some View {
        let lifecycleTarget = model.mountedLifecycleTarget(for: entry)
        let trashTargets = model.capturedContextTrashLifecycleTargets(anchor: entry)
        Button {
            Task {
                guard model.mountedEntry(for: lifecycleTarget) != nil else {
                    model.statusMessage = "This entry changed while the menu was open."
                    return
                }
                await model.select(entry: entry)
                guard model.isExactSelectedEntryReadyToOpen(
                    entry,
                    expectsTrashed: false
                ) else { return }
                onOpenEntry()
            }
        } label: {
            Label("Open Entry", systemImage: "doc.text")
        }
        Button {
            contextMoveDate = entry.date
            contextMoveEntry = PendingEntryDateMove(
                entry: entry,
                target: lifecycleTarget
            )
        } label: {
            Label("Move Date", systemImage: "calendar")
        }
        .disabled(!model.canMutateJournal || model.hasUnsavedEditorDraft)
        Divider()
        Button {
            Task {
                await model.setMountedEntryStarred(
                    !entry.sidecar.isStarred,
                    target: lifecycleTarget
                )
            }
        } label: {
            Label(entry.sidecar.isStarred ? "Unstar Entry" : "Star Entry", systemImage: entry.sidecar.isStarred ? "star.slash" : "star")
        }
        .disabled(!model.canMutateJournal || model.hasUnsavedEditorDraft)
        Button {
            Task { @MainActor in
                if let markdown = await model.markdownText(for: lifecycleTarget) {
                    PlatformOpen.copyText(markdown)
                    model.statusMessage = "Copied Markdown for \(entry.dateString)"
                }
            }
        } label: {
            Label("Copy Markdown", systemImage: "doc.on.doc")
        }
        Button {
            if let url = model.markdownURL(for: lifecycleTarget) {
                PlatformOpen.reveal(url)
            }
        } label: {
            Label("Reveal File", systemImage: "folder")
        }
        .disabled(!model.markdownExists(for: lifecycleTarget))
        Divider()
        Button(role: .destructive) {
            Task { await model.moveMountedEntriesToTrash(trashTargets) }
        } label: {
            Label(
                trashTargets.count > 1
                    ? "Move \(trashTargets.count) Entries to Trash"
                    : "Move to Trash",
                systemImage: "trash"
            )
        }
        .disabled(!model.canMoveContextEntriesToTrash(anchor: entry))
    }

    @ViewBuilder
    private func trashEntryContextMenu(for entry: JournalEntry) -> some View {
        let lifecycleTarget = model.mountedLifecycleTarget(for: entry)
        Button {
            guard model.mountedEntry(for: lifecycleTarget) != nil else {
                model.statusMessage = "This entry changed while the menu was open."
                return
            }
            openTrashTimelineEntry(entry)
        } label: {
            Label("Preview", systemImage: "doc.text.magnifyingglass")
        }
        Button {
            Task { await model.restoreMountedEntryFromTrash(lifecycleTarget) }
        } label: {
            Label("Restore Entry", systemImage: "arrow.uturn.backward")
        }
        .accessibilityIdentifier("mobile-trash-restore-entry")
        .disabled(!model.canMutateTrashEntry(entry))
        Divider()
        Button(role: .destructive) {
            pendingPermanentDeleteEntry = PendingTrashEntryDeletion(
                entry: entry,
                target: lifecycleTarget
            )
        } label: {
            Label("Delete Permanently", systemImage: "trash")
        }
        .accessibilityIdentifier("mobile-trash-delete-permanently")
        .disabled(!model.canMutateTrashEntry(entry))
    }
}

private struct MacBrowseMonthTitle: View {
    var title: String

    var body: some View {
        Text(title)
            .font(JournalTypography.monthHeader)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 5)
    }
}

private struct MacMediaTimelineBrowseView: View {
    @Environment(JournalAppModel.self) private var model
    var entries: [JournalEntry]
    var onSelectEntry: (JournalEntry) -> Void

    @State private var visibleLimit = 24
    private let pageSize = 24

    var body: some View {
        let allEntries = mediaEntries
        let displayedEntries = Array(allEntries.prefix(visibleLimit))

        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(displayedEntries) { entry in
                    Button {
                        onSelectEntry(entry)
                    } label: {
                        MacTimelineRow(
                            entry: entry,
                            isSelected: entry.id == model.selectedEntry.id,
                            locationTitle: model.displayLocationTitle(for: entry)
                        )
                    }
                    .buttonStyle(.plain)
                }

                if visibleLimit < allEntries.count {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.vertical, 10)
                        .onAppear {
                            visibleLimit = min(visibleLimit + pageSize, allEntries.count)
                        }
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .onChange(of: entries.map(\.id)) { _, _ in
            visibleLimit = pageSize
        }
    }

    private var mediaEntries: [JournalEntry] {
        entries.filter { entry in
            let summary = entry.sidebarMediaSummary
            return summary.totalMediaCount > 0 || !summary.previewRefs.isEmpty
        }
    }
}

private struct MacCompactMapBrowseView: View {
    var points: [EntryMapPoint]
    var selectedDate: Date
    var onSelectEntry: (JournalEntry) -> Void

    var body: some View {
        if points.isEmpty {
            VStack(spacing: 14) {
                JournalMapEmptyState()
                FootprintEntryButton()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    FootprintEntryButton()
                        .padding([.horizontal, .top], 8)

                    JournalMapPanel(
                        points: points,
                        selectedDate: selectedDate,
                        presentation: .mobileClean,
                        onSelectEntry: onSelectEntry
                    )
                    .frame(height: 420)
                    .padding(.horizontal, 8)
                    .padding(.top, 8)

                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(points.prefix(12)) { point in
                            Button {
                                if let entry = point.entries.first {
                                    onSelectEntry(entry)
                                }
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: "mappin.circle.fill")
                                        .foregroundStyle(.cyan)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(point.title)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                        Text(point.summary)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 12)
                }
            }
        }
    }
}

struct MacTimelineRow: View {
    @Environment(JournalAppModel.self) private var model
    private var snapshot: MacTimelineRowSnapshot
    var isSelected: Bool

    var entry: JournalEntry { snapshot.entry }

    init(
        entry: JournalEntry,
        isSelected: Bool,
        locationTitle: String? = nil
    ) {
        self.snapshot = MacTimelineRowSnapshot(
            entry: entry,
            locationTitle: locationTitle
        )
        self.isSelected = isSelected
    }

    fileprivate init(snapshot: MacTimelineRowSnapshot, isSelected: Bool) {
        self.snapshot = snapshot
        self.isSelected = isSelected
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            MacTimelineDateBadge(
                date: entry.date,
                isSelected: isSelected
            )
            .frame(width: 44)

            VStack(alignment: .leading, spacing: 3) {
                if let title = snapshot.title {
                    Text(title)
                        .font(JournalTypography.timelineTitle)
                        .foregroundStyle(primaryTextStyle)
                        .lineLimit(2)
                }
                if !snapshot.excerpt.isEmpty {
                    Text(snapshot.excerpt)
                        .font(JournalTypography.timelineExcerpt)
                        .foregroundStyle(secondaryTextStyle)
                        .lineLimit(2)
                }
                HStack(spacing: 4) {
                    JournalEntrySyncBadge(entry: entry)
                    Text(model.journalName(for: entry))
                        .foregroundStyle(journalTextStyle)
                    if let createdAt = snapshot.createdAt {
                        Text(timelineCreationLabel(createdAt, entryDate: entry.date))
                    }
                    if let location = snapshot.locationTitle {
                        Text("· \(location)")
                    }
                }
                .font(JournalTypography.timelineMeta)
                .foregroundStyle(metaTextStyle)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, snapshot.title == nil && snapshot.excerpt.isEmpty ? 3 : 0)

            if !snapshot.previewRefs.isEmpty {
                MacTimelineMediaMosaic(
                    refs: snapshot.previewRefs,
                    extraCount: max(
                        snapshot.totalMediaCount - snapshot.previewRefs.count,
                        0
                    ),
                    totalMediaCount: snapshot.totalMediaCount,
                    videoCount: snapshot.videoCount
                )
                .frame(width: 58, height: 58)
                .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, minHeight: 82, alignment: .leading)
        .background(
            rowBackground,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            Rectangle()
                .fill(isSelected ? Color.clear : Color.secondary.opacity(0.09))
                .frame(height: 0.5),
            alignment: .bottom
        )
        .padding(.horizontal, 7)
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .onAppear {
            InstalledLaunchPerformanceProbe.shared.markFirstTimelineOutlineDrawn()
            model.ensureTimelineMediaIndexed(for: entry)
        }
    }

    private var rowBackground: Color {
        isSelected ? Color.accentColor : Color.clear
    }

    private var primaryTextStyle: Color {
        isSelected ? .white : .primary
    }

    private var secondaryTextStyle: Color {
        isSelected ? .white.opacity(0.92) : .secondary
    }

    private var metaTextStyle: Color {
        isSelected ? .white.opacity(0.82) : .secondary.opacity(0.58)
    }

    private var journalTextStyle: Color {
        isSelected ? .white : Color.accentColor
    }
}

struct MacTimelineDateBadge: View {
    var date: Date
    var isSelected: Bool

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE"
        formatter.locale = .autoupdatingCurrent
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            Text(Self.weekdayFormatter.string(from: date).uppercased())
                .font(JournalTypography.dateBadgeWeekday)
                .foregroundStyle(isSelected ? Color.accentColor.opacity(0.82) : Color.secondary)
            Text("\(Calendar.current.component(.day, from: date))")
                .font(JournalTypography.dateBadgeDay)
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        }
        .frame(width: 42, height: 52)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.white.opacity(0.96) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? Color.white.opacity(0.72) : Color.secondary.opacity(0.13), lineWidth: 0.6)
        )
    }
}

struct MacTimelineMediaMosaic: View {
    var refs: [MediaRef]
    var extraCount: Int
    var totalMediaCount: Int
    var videoCount: Int

    private let mosaicSize: CGFloat = 58
    private let tileSpacing: CGFloat = 1

    private var tileSize: CGFloat {
        (mosaicSize - tileSpacing) / 2
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if refs.count <= 1, let first = refs.first {
                MacTimelineMediaTile(ref: first)
                    .frame(width: mosaicSize, height: mosaicSize)
            } else {
                VStack(spacing: 1) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: 1) {
                            ForEach(0..<2, id: \.self) { column in
                                let index = row * 2 + column
                                if index < refs.count {
                                    MacTimelineMediaTile(ref: refs[index])
                                        .frame(width: tileSize, height: tileSize)
                                } else {
                                    Rectangle()
                                        .fill(Color.secondary.opacity(0.10))
                                        .frame(width: tileSize, height: tileSize)
                                }
                            }
                        }
                        .frame(width: mosaicSize, height: tileSize)
                    }
                }
                .frame(width: mosaicSize, height: mosaicSize)
            }

            LinearGradient(
                colors: [.clear, .black.opacity(0.34)],
                startPoint: .top,
                endPoint: .bottom
            )

            timelineMediaBadges
                .padding(4)
        }
        .frame(width: mosaicSize, height: mosaicSize)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .clipped()
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color.white.opacity(0.82), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var timelineMediaBadges: some View {
        let total = max(totalMediaCount, refs.count + extraCount)
        let videos = videoCount
        if total > 1 || videos > 1 {
            HStack(spacing: 3) {
                if total > 1 {
                    countBadge(systemImage: "photo.on.rectangle", count: total)
                }
                if videos > 0 {
                    countBadge(systemImage: "video.fill", count: videos)
                }
            }
        }
    }

    private func countBadge(systemImage: String, count: Int) -> some View {
        HStack(spacing: 2) {
            Image(systemName: systemImage)
                .font(.system(size: 8, weight: .bold))
            Text("\(count)")
                .font(.system(size: 8.5, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 4.5)
        .padding(.vertical, 2.5)
        .background(.black.opacity(0.58), in: Capsule())
    }
}

struct MacTimelineMediaTile: View {
    var ref: MediaRef

    var body: some View {
        ZStack {
            AssetThumbnailView(ref: ref, quality: .timeline, showsAvailabilityBadge: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            if ref.mediaType == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                }
        }
        .aspectRatio(1, contentMode: .fill)
        .clipped()
    }
}

struct MacTimelineEmptyView: View {
    @Environment(JournalAppModel.self) private var model
    var onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
            if hasFolderFailure {
                Button("Retry") {
                    onRetry()
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        if model.isLoadingEntries {
            return "Loading Entries"
        }
        if hasFolderFailure {
            return "Choose Journal Folder"
        }
        return "No Entries"
    }

    private var detail: String {
        if model.isLoadingEntries {
            return "Reading local journal files."
        }
        if let entryLoadError = model.entryLoadError {
            return entryLoadError
        }
        if hasFolderFailure {
            return model.journalFolderHealth.detail
        }
        return "Use + to start a day."
    }

    private var hasFolderFailure: Bool {
        if model.hasEntryLoadAccessIssue {
            return true
        }
        if case .failed = model.journalFolderHealth {
            return true
        }
        return false
    }
}
#endif

#if os(iOS)
private struct MobileTimelineSnapshot {
    var sections: [MobileTimelineSectionSnapshot]

    static let empty = MobileTimelineSnapshot(sections: [])

    var rows: [MobileTimelineRowSnapshot] {
        sections.flatMap(\.rows)
    }

    var isEmpty: Bool {
        sections.allSatisfy { $0.rows.isEmpty }
    }
}

private struct MobileTimelineSectionSnapshot: Identifiable {
    var id: String
    var title: String
    var rows: [MobileTimelineRowSnapshot]
}

private struct MobileTimelineRowSnapshot: Identifiable {
    var id: String { entry.id }
    var entry: JournalEntry
    var title: String?
    var excerpt: String
    var locationTitle: String?
    var createdAt: Date?
    var previewRefs: [MediaRef]
    var totalMediaCount: Int
    var videoCount: Int
    /// The list shows the date column only on a day's first entry, and draws
    /// the separator under a day's last entry full width.
    var showsDate = true
    var isLastOfDay = true

    init(
        entry: JournalEntry,
        locationTitle: String?,
        createdAt: Date? = nil
    ) {
        let mediaSummary = entry.sidebarMediaSummary
        self.entry = entry
        self.title = entry.displayTitle
        self.excerpt = entry.excerpt
        self.locationTitle = locationTitle
        self.createdAt = createdAt ?? entry.sidecar.createdAt
        self.previewRefs = Array(mediaSummary.previewRefs.prefix(4))
        self.totalMediaCount = mediaSummary.totalMediaCount
        self.videoCount = mediaSummary.videoCount
    }
}

/// Keeps row-appearance bookkeeping out of SwiftUI state. Mutating several
/// `@State` collections for every newly visible row forces the entire timeline
/// to re-evaluate while the user's finger is moving.
@MainActor
private final class MobileTimelineIndexScheduler {
    private var pendingEntriesByID: [String: JournalEntry] = [:]
    private var task: Task<Void, Never>?

    func schedule(
        rows: [MobileTimelineRowSnapshot],
        snapshotRows: [MobileTimelineRowSnapshot],
        onBatch: @escaping @MainActor ([JournalEntry]) -> Void
    ) {
        guard !rows.isEmpty else { return }
        for row in rows {
            pendingEntriesByID[row.id] = row.entry
        }
        task?.cancel()
        let pendingIDs = Set(pendingEntriesByID.keys)
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            let visibleIndexes = snapshotRows.indices.filter {
                pendingIDs.contains(snapshotRows[$0].id)
            }
            let batch: [JournalEntry]
            if let first = visibleIndexes.min(),
               let last = visibleIndexes.max() {
                let end = min(last + 6, snapshotRows.count - 1)
                batch = Array(snapshotRows[first...end].map(\.entry))
            } else {
                batch = pendingIDs.compactMap { self.pendingEntriesByID[$0] }
            }
            for id in pendingIDs {
                self.pendingEntriesByID.removeValue(forKey: id)
            }
            self.task = nil
            if !batch.isEmpty {
                onBatch(batch)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        pendingEntriesByID.removeAll()
    }
}

private enum MobilePerformanceLog {
    static func log(_ message: String) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_PERF_LOGS"] == "1" else { return }
        print("[LocalJournal iOS Perf] \(message)")
        #endif
    }
}

struct MobileEntriesView: View {
    @Environment(JournalAppModel.self) private var model
    @Binding var showSettings: Bool
    var onOpenEntry: () -> Void
    var onOpenToday: () -> Void = {}
    var onAdd: () -> Void = {}
    /// False while the editor covers the list.
    var showsAddButton = true
    /// Journal's Map view lives on the Footprint tab.
    var onShowEntryMap: () -> Void = {}
    @State private var isSearching = false
    @State private var isSelectingEntries = false
    @State private var contextMoveEntry: PendingEntryDateMove?
    @State private var contextMoveDate = Calendar.current.startOfDay(for: Date())
    @State private var pendingPermanentDeleteEntry: PendingTrashEntryDeletion?
    @State private var pendingPermanentDeleteSelection: [MountedEntryLifecycleTarget] = []
    @State private var showingAllTags = false
    @State private var canLoadTimelineThumbnails = false
    @State private var canIndexVisibleTimelineRows = false
    @State private var startupWarmupTask: Task<Void, Never>?
    @State private var timelineSnapshotRefreshTask: Task<Void, Never>?
    @State private var timelineSnapshot: MobileTimelineSnapshot = .empty
    @State private var timelineIndexScheduler = MobileTimelineIndexScheduler()
    @State private var showingJournalsManager = false
    /// The big title folds away once the list scrolls; it returns at the top.
    @State private var isHeaderCollapsed = false
    /// A row tapped before its entry downloaded; it opens once it arrives.
    @State private var pendingPlaceholderOpenID: String?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(red: 0.18, green: 0.22, blue: 0.26)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                mobileHeader
                entrySheet
            }

            if isSelectingEntries {
                mobileSelectionToolbar
                    .padding(.horizontal, 18)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.16), value: isSelectingEntries)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(item: $contextMoveEntry) { pending in
            EntryDateEditorPopover(
                selectedDate: $contextMoveDate,
                currentDate: pending.entry.date,
                title: "Move Date"
            ) { newDate in
                let target = pending.target
                Task {
                    if await model.moveMountedEntry(target, to: newDate) {
                        contextMoveEntry = nil
                    }
                }
            }
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .modifier(
            MobileJournalsPresentation(
                showingJournalsManager: $showingJournalsManager,
                journalScope: model.journalScope,
                journalLibraryGeneration: model.journalLibraryGeneration,
                onJournalsChanged: refreshTimelineSnapshot
            )
        )
        .sheet(isPresented: $showingAllTags) {
            MobileTagPickerSheet(tags: model.availableTags) { tag in
                showingAllTags = false
                showTag(tag)
            } onDismiss: {
                showingAllTags = false
            }
        }
        .confirmationDialog(
            "Delete this entry permanently?",
            isPresented: Binding(
                get: { pendingPermanentDeleteEntry != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingPermanentDeleteEntry = nil
                    }
                }
            ),
            presenting: pendingPermanentDeleteEntry
        ) { pending in
            Button("Delete Permanently", role: .destructive) {
                let target = pending.target
                pendingPermanentDeleteEntry = nil
                Task { await model.permanentlyDeleteMountedEntry(target) }
            }
            Button("Cancel", role: .cancel) {
                pendingPermanentDeleteEntry = nil
            }
        } message: { pending in
            Text(permanentDeleteMessage(for: pending.entry))
        }
        .confirmationDialog(
            "Delete selected entries permanently?",
            isPresented: Binding(
                get: { !pendingPermanentDeleteSelection.isEmpty },
                set: { isPresented in
                    if !isPresented {
                        pendingPermanentDeleteSelection = []
                    }
                }
            )
        ) {
            Button("Delete \(pendingPermanentDeleteSelection.count) Entries", role: .destructive) {
                let targets = pendingPermanentDeleteSelection
                pendingPermanentDeleteSelection = []
                Task { @MainActor in
                    if await model.permanentlyDeleteMountedEntries(targets) {
                        stopSelectingEntries()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the selected Daypost markdown and sidecar files. Photos originals are not deleted.")
        }
        .onChange(of: model.isShowingTrash) { _, _ in
            stopSelectingEntries()
            isHeaderCollapsed = false
            clearSearch()
        }
        .onChange(of: model.journalBrowseMode) { _, _ in
            stopSelectingEntries()
            isHeaderCollapsed = false
        }
        .onChange(of: model.isShowingTodayMemories) { _, _ in
            isHeaderCollapsed = false
            clearSearch()
        }
        .onChange(of: model.entryListFilter) { _, _ in
            isHeaderCollapsed = false
        }
        .onDisappear {
            startupWarmupTask?.cancel()
            timelineSnapshotRefreshTask?.cancel()
            timelineSnapshotRefreshTask = nil
            timelineIndexScheduler.cancel()
            stopSelectingEntries()
        }
        .onAppear {
            refreshTimelineSnapshot()
            scheduleStartupWarmupIfNeeded()
        }
        .onChange(of: model.entries) { _, _ in
            scheduleTimelineSnapshotRefresh()
        }
        .onChange(of: model.firstInstallDraftsProjectionGeneration) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.entryCreationMetadataGeneration) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.searchText) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.searchResultGeneration) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.entryListFilter) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.selectedTag) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.journalBrowseMode) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.isShowingTodayMemories) { _, _ in
            refreshTimelineSnapshot()
        }
        .onChange(of: model.optimisticallyTrashedStorageIDs) { _, _ in
            refreshTimelineSnapshot()
        }
    }

    private var mobileHeader: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Spacer()

                HStack(spacing: 16) {
                    // Always visible: answers whether the journal would
                    // survive losing this iPhone (issues #1 and #4).
                    JournalSafetyStatusButton(
                        accessibilityIdentifier: "mobile-sync-status-button"
                    )
                    if model.isShowingTrash {
                        Button {
                            beginSelectingEntries()
                        } label: {
                            Text("Select")
                                .font(.callout.weight(.semibold))
                        }
                        .disabled(model.filteredTrashEntries.isEmpty)
                        .opacity(model.filteredTrashEntries.isEmpty ? 0.35 : 1)
                        .accessibilityIdentifier("mobile-trash-select")
                    } else {
                        Button {
                            // A hidden search field must not keep filtering.
                            if isSearching { model.searchText = "" }
                            isSearching.toggle()
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 22, weight: .medium))
                        }
                        .accessibilityLabel("Search")
                        .accessibilityIdentifier("mobile-header-search")
                    }
                    Menu {
                        mobileMoreMenu
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 22, weight: .medium))
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("mobile-header-more-menu")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.white.opacity(0.86)))

                if !model.isShowingTrash && showsAddButton {
                    Button(action: onAdd) {
                        Image(systemName: "plus")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(FootprintPalette.night)
                            .frame(width: 40, height: 40)
                            .background(FootprintPalette.gold, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New entry")
                    .accessibilityIdentifier("mobile-add-button")
                }
            }

            if !isHeaderCollapsed {
                VStack(alignment: .leading, spacing: 2) {
                    Text(mobileHeaderTitle)
                        .font(JournalTypography.mobileHeaderTitle)
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("mobile-header-title")
                    Text(mobileHeaderSubtitle)
                        .font(JournalTypography.mobileHeaderSubtitle)
                        .foregroundStyle(.white.opacity(0.62))
                }
                .transition(.opacity)
            }

            if isSearching {
                TextField(
                    "Search entries",
                    text: Binding(
                        get: { model.searchText },
                        set: { model.searchText = $0 }
                    )
                )
                    .textFieldStyle(.roundedBorder)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, isHeaderCollapsed ? 8 : 18)
        .padding(.bottom, isHeaderCollapsed ? 12 : 24)
        .animation(.easeOut(duration: 0.2), value: isHeaderCollapsed)
    }

    private func clearSearch() {
        guard isSearching || !model.searchText.isEmpty else { return }
        model.searchText = ""
        isSearching = false
    }

    /// `top` is minus the scroll offset; `slack` is how far the content can
    /// still scroll. Folding grows the viewport, so only fold when there is
    /// room to spare, or the clamped offset would unfold it again.
    private func updateHeaderCollapse(top: CGFloat?, slack: CGFloat?) {
        guard let top else { return }
        if !isHeaderCollapsed, top < -60, (slack ?? .infinity) > 200 {
            isHeaderCollapsed = true
        } else if isHeaderCollapsed, top > -1 {
            isHeaderCollapsed = false
        }
    }

    @ViewBuilder
    private var entrySheet: some View {
        Group {
            if model.isShowingTrash {
                nativeTrashList
            } else if model.journalBrowseMode == .timeline {
                nativeTimelineList
            } else {
                nonTimelineBrowseScroll
            }
        }
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 34, topTrailingRadius: 34)
                .fill(Color.white)
        )
        .foregroundStyle(.black)
        .clipShape(
            UnevenRoundedRectangle(topLeadingRadius: 34, topTrailingRadius: 34)
        )
        .ignoresSafeArea(edges: .bottom)
    }

    private var nonTimelineBrowseScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                browseTabs
                    .padding(.top, 18)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)

                Divider()

                activeRows
            }
            .padding(.bottom, 24)
        }
        .trackingHeaderCollapse { updateHeaderCollapse(top: $0, slack: $1) }
    }

    private var nativeTimelineList: some View {
        List {
            browseControlsListRows

            if timelineSnapshot.isEmpty {
                MobileEmptyEntriesView()
                    .padding(20)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.white)
                    .accessibilityIdentifier("mobile-browse-content-empty")
            } else {
                ForEach(timelineSnapshot.sections) { section in
                    MobileMonthHeader(title: section.title)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.white)
                    ForEach(section.rows) { row in
                        nativeTimelineRow(row)
                    }
                }
            }

            Color.white
                .frame(height: 24)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.white)
                .accessibilityHidden(true)
        }
        .listStyle(.plain)
        .trackingHeaderCollapse { updateHeaderCollapse(top: $0, slack: $1) }
        .listRowSpacing(0)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollContentBackground(.hidden)
        .background(Color.white)
        // Bind the installed scroll gate to the real native Timeline List.
        // A resolver on `nonTimelineBrowseScroll` can start while a remembered
        // Photos/Calendar projection is still being replaced.
        .background(
            InstalledTimelineScrollResolver(
                rowCount: timelineSnapshot.rows.count
            )
        )
        .onChange(of: downloadedPendingPlaceholder?.id) { _, _ in
            guard let entry = downloadedPendingPlaceholder else { return }
            pendingPlaceholderOpenID = nil
            openTimelineEntry(entry)
        }
        .accessibilityIdentifier("mobile-browse-content-list")
    }

    /// The tapped not-yet-downloaded row, once its entry has arrived.
    private var downloadedPendingPlaceholder: JournalEntry? {
        guard let id = pendingPlaceholderOpenID,
              let entry = model.entries.first(where: { $0.id == id }),
              !model.isTimelinePlaceholder(entry) else { return nil }
        return entry
    }

    @ViewBuilder
    private var browseControlsListRows: some View {
        VStack(spacing: 0) {
            browseTabs
                .padding(.top, 18)
                .padding(.horizontal, 18)
                .padding(.bottom, 8)

            Divider()
        }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.white)

    }

    private func nativeTimelineRow(
        _ row: MobileTimelineRowSnapshot
    ) -> some View {
        let target = model.mountedLifecycleTarget(for: row.entry)
        let canMoveToTrash = model.canMoveEntryToTrash(row.entry)
        return Button {
            if isSelectingEntries {
                model.toggleManualEntrySelection(row.entry)
            } else {
                openTimelineEntry(row.entry)
            }
        } label: {
            selectableEntryRow(row: row, inTrash: false)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(
            "mobile-entry-row-\(row.entry.entryID.lowercased())"
        )
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.white)
        .swipeActions(
            edge: .trailing,
            allowsFullSwipe: canMoveToTrash
        ) {
            if !isSelectingEntries,
               !model.isTimelinePlaceholder(row.entry) {
                Button(role: .destructive) {
                    Task {
                        let moved = await model.requestMoveMountedEntriesToTrash([target])
                        if !moved {
                            model.postUserNotice(
                                model.trashFailureNotice
                                    ?? "Couldn't move this entry to Trash yet. Try again in a moment."
                            )
                        }
                    }
                } label: {
                    Label("Trash", systemImage: "trash.fill")
                }
                .accessibilityIdentifier("mobile-entry-swipe-trash")
            }
        }
        .contextMenu {
            if !model.isFirstInstallDraftEntry(row.entry),
               !model.isTimelinePlaceholder(row.entry) {
                activeEntryContextMenu(for: row.entry)
            }
        }
        .onAppear {
            InstalledLaunchPerformanceProbe.shared.markFirstTimelineOutlineDrawn()
            noteVisibleTimelineRow(row, isVisible: true)
        }
        .onDisappear {
            noteVisibleTimelineRow(row, isVisible: false)
        }
    }

    private var nativeTrashList: some View {
        List {
            if model.filteredTrashEntries.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Trash is empty")
                        .font(.headline)
                    Text("Deleted entries appear here before permanent deletion.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.white)
            } else {
                MobileMonthHeader(
                    section: EntryMonthSection(
                        id: "mobile-trash",
                        title: "Trash",
                        entries: model.filteredTrashEntries
                    )
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.white)

                ForEach(model.filteredTrashEntries) { entry in
                    let row = Button {
                        if isSelectingEntries {
                            model.toggleManualEntrySelection(entry, inTrash: true)
                        } else {
                            openTrashEntry(entry)
                        }
                    } label: {
                        selectableEntryRow(entry: entry, inTrash: true)
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.white)
                    if model.isTimelinePlaceholder(entry) {
                        row
                    } else {
                        row
                            .swipeActions(
                                edge: .leading,
                                allowsFullSwipe: true
                            ) {
                                Button {
                                    let target = model.mountedLifecycleTarget(
                                        for: entry
                                    )
                                    Task {
                                        await model
                                            .restoreMountedEntryFromTrash(target)
                                    }
                                } label: {
                                    Label(
                                        "Restore",
                                        systemImage: "arrow.uturn.backward"
                                    )
                                }
                                .tint(.blue)
                                .accessibilityIdentifier(
                                    "mobile-trash-swipe-restore"
                                )
                                .disabled(!model.canMutateTrashEntry(entry))
                            }
                            .swipeActions(
                                edge: .trailing,
                                allowsFullSwipe: false
                            ) {
                                Button(role: .destructive) {
                                    pendingPermanentDeleteEntry =
                                        PendingTrashEntryDeletion(
                                            entry: entry,
                                            target: model
                                                .mountedLifecycleTarget(
                                                    for: entry
                                                )
                                        )
                                } label: {
                                    Label(
                                        "Delete Permanently",
                                        systemImage: "trash"
                                    )
                                }
                                .accessibilityIdentifier(
                                    "mobile-trash-swipe-delete-permanently"
                                )
                                .disabled(!model.canMutateTrashEntry(entry))
                            }
                            .contextMenu {
                                trashEntryContextMenu(for: entry)
                            }
                    }
                }
            }

            Color.white
                .frame(height: 24)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.white)
                .accessibilityHidden(true)
        }
        .trackingHeaderCollapse { updateHeaderCollapse(top: $0, slack: $1) }
        .listStyle(.plain)
        .listRowSpacing(0)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollContentBackground(.hidden)
        .background(Color.white)
    }

    @ViewBuilder
    private var activeRows: some View {
        if model.journalBrowseMode == .map {
            Button("Open Map", action: onShowEntryMap)
                .padding(24)
        } else if model.journalBrowseMode == .photos {
            MobileMediaBrowseSheet(rows: timelineSnapshot.rows) { entry in
                openTimelineEntry(entry)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mobile-browse-content-media")
        } else if timelineSnapshot.isEmpty {
            MobileEmptyEntriesView()
                .padding(20)
                .accessibilityIdentifier("mobile-browse-content-empty")
        } else if model.journalBrowseMode == .calendar {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.filteredEntrySections) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        MobileMonthHeader(section: section)
                        SidebarCalendarMonthView(
                            section: section,
                            selectedDate: model.selectedDate
                        ) { date in
                            openTimelineDate(date)
                        }
                        .padding(.horizontal, 18)
                    }
                }
            }
            .accessibilityIdentifier("mobile-browse-content-calendar")
        } else {
            EmptyView()
        }
    }

    private func openTimelineEntry(_ entry: JournalEntry) {
        // A row that has not downloaded yet shows a spinner and opens by
        // itself once it arrives, instead of ignoring the tap.
        guard !model.requestTimelinePlaceholderDownload(entry) else {
            pendingPlaceholderOpenID = entry.id
            return
        }
        pendingPlaceholderOpenID = nil
        InstalledLaunchPerformanceProbe.shared.markEntryOpenStarted()
        Task { @MainActor in
            await model.select(entry: entry, refreshMedia: false)
            guard model.isExactSelectedEntryReadyToOpen(
                entry,
                expectsTrashed: false
            ) else {
                InstalledLaunchPerformanceProbe.shared.markEntryOpenAborted()
                return
            }
            onOpenEntry()
        }
    }

    private func openTimelineDate(_ date: Date) {
        Task { @MainActor in
            await model.select(date: date, refreshMedia: false)
            guard Calendar.current.isDate(
                model.selectedDate,
                inSameDayAs: date
            ), !model.isShowingTrash,
               !model.isShowingTodayMemories,
               model.isExactSelectedEntryReadyToOpen(
                   model.selectedEntry,
                   expectsTrashed: false
               ) else { return }
            onOpenEntry()
        }
    }

    private func openTrashEntry(_ entry: JournalEntry) {
        guard !model.requestTimelinePlaceholderDownload(entry) else { return }
        Task { @MainActor in
            await model.selectTrashEntry(entry: entry)
            guard model.isShowingTrash,
                  model.isExactSelectedEntryReadyToOpen(
                      entry,
                      expectsTrashed: true
                  ) else { return }
            onOpenEntry()
        }
    }

    @ViewBuilder
    private var mobileMoreMenu: some View {
        Button {
            onOpenToday()
        } label: {
            Label("Today's Entry", systemImage: "sun.max")
        }
        .accessibilityIdentifier("mobile-more-open-today")
        Button {
            showAllEntries()
        } label: {
            Label("All Entries", systemImage: "square.stack.fill")
        }
        .accessibilityIdentifier("mobile-more-all-entries")
        // Always offered: it replaced a tab of its own.
        Button {
            openOnThisDay()
        } label: {
            Label("On This Day", systemImage: "calendar.badge.clock")
        }
        .accessibilityIdentifier("mobile-more-on-this-day")

        Divider()

        Button {
            showFilteredEntries(.starred)
        } label: {
            Label("Starred", systemImage: "star")
        }
        .accessibilityIdentifier("mobile-more-starred")
        Button {
            showFilteredEntries(.media)
        } label: {
            Label("Days With Media", systemImage: "photo.on.rectangle")
        }
        .accessibilityIdentifier("mobile-more-media-days")
        Button {
            showFilteredEntries(.textOnly)
        } label: {
            Label("Text Only", systemImage: "text.alignleft")
        }
        .accessibilityIdentifier("mobile-more-text-only")

        if !model.availableTags.isEmpty {
            Menu {
                Button {
                    showAllEntries()
                } label: {
                    Label("All Tags", systemImage: "tag")
                }
                .accessibilityIdentifier("mobile-more-tag-all")
                ForEach(model.availableTags.prefix(12)) { tag in
                    Button {
                        showTag(tag.tag)
                    } label: {
                        Label(tag.displayTitle, systemImage: "tag")
                    }
                    .accessibilityIdentifier("mobile-more-tag-\(tag.tag)")
                }
                if model.availableTags.count > 12 {
                    Divider()
                    Button {
                        showingAllTags = true
                    } label: {
                        Label("Browse All Tags…", systemImage: "list.bullet")
                    }
                    .accessibilityIdentifier("mobile-more-tags-browse-all")
                }
            } label: {
                Label("Tags", systemImage: "tag")
            }
            .accessibilityIdentifier("mobile-more-tags")
        }

        Divider()

        Button {
            showTrash()
        } label: {
            Label("Trash", systemImage: "trash")
        }
        .accessibilityIdentifier("mobile-more-trash")
        if model.availableBrowseModes.contains(.map) {
            Button {
                showLocationHistory()
            } label: {
                Label("Location History", systemImage: "location")
            }
            .accessibilityIdentifier("mobile-more-location-history")
        }
        Button {
            showSettings = true
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .accessibilityIdentifier("mobile-more-settings")
    }

    private var mobileHeaderTitle: String {
        if model.isShowingTrash {
            return "Trash"
        }
        if model.isShowingTodayMemories {
            return "On This Day"
        }
        switch model.entryListFilter {
        case .all:
            if let selectedTag = model.selectedTag {
                return selectedTag
            }
            return model.currentScopeJournal?.name ?? "All Entries"
        case .starred:
            return "Starred"
        case .media:
            return "Days With Media"
        case .textOnly:
            return "Text Only"
        }
    }

    private var mobileHeaderSubtitle: String {
        if model.isShowingTrash {
            return trashSubtitle
        }
        if model.isShowingTodayMemories {
            return Self.mobileMemoryFormatter.string(from: model.selectedDate)
        }
        return entryYearRange
    }

    private static let mobileMemoryFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMMM d"
        return formatter
    }()

    private func showAllEntries() {
        model.showJournalEntries()
    }

    private func openOnThisDay() {
        Task { await model.openOnThisDayMemories(for: Date()) }
    }

    private func showFilteredEntries(_ filter: EntryListFilter) {
        model.isShowingTrash = false
        model.isShowingTodayMemories = false
        model.entryListFilter = filter
        model.selectedTag = nil
        model.journalBrowseMode = .timeline
    }

    private func showTag(_ tag: String) {
        model.isShowingTrash = false
        model.isShowingTodayMemories = false
        model.entryListFilter = .all
        model.selectedTag = tag
        model.journalBrowseMode = .timeline
    }

    private func showLocationHistory() {
        onShowEntryMap()
    }

    private func showTrash() {
        model.showTrash()
    }

    @ViewBuilder
    private var trashRows: some View {
        if model.filteredTrashEntries.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Trash is empty")
                    .font(.headline)
                    .foregroundStyle(.black)
                Text("Deleted entries appear here before permanent deletion.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        } else {
            MobileMonthHeader(section: EntryMonthSection(id: "mobile-trash", title: "Trash", entries: model.filteredTrashEntries))
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.filteredTrashEntries) { entry in
                    let row = Button {
                        if isSelectingEntries {
                            model.toggleManualEntrySelection(entry, inTrash: true)
                        } else {
                            openTrashEntry(entry)
                        }
                    } label: {
                        selectableEntryRow(entry: entry, inTrash: true)
                    }
                    .buttonStyle(.plain)
                    if model.isTimelinePlaceholder(entry) {
                        row
                    } else {
                        row.contextMenu {
                            trashEntryContextMenu(for: entry)
                        }
                    }
                }
            }
        }
    }

    private var browseTabs: some View {
        HStack(spacing: 8) {
            JournalSwitcherMenu(onManageJournals: { showingJournalsManager = true }) {
                Image(systemName: model.currentScopeJournal == nil ? "books.vertical" : "book")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(.black.opacity(0.64))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }

            SlidingSegments(
                items: mobileBrowseModes.map {
                    (value: $0, title: $0.mobileTitle, id: "mobile-browse-tab-\($0.mobileAccessibilityID)")
                },
                selection: model.journalBrowseMode
            ) { mode in
                guard mode != .map else {
                    onShowEntryMap()
                    return
                }
                model.journalBrowseMode = mode
                if mode == .photos {
                    model.entryListFilter = .all
                }
            }
            .padding(.trailing, 12)
        }
    }

    private var mobileBrowseModes: [JournalBrowseMode] {
        let available = Set(model.availableBrowseModes)
        return [.timeline, .calendar, .photos, .map].filter { available.contains($0) }
    }

    private var entryYearRange: String {
        let years = model.filteredEntries.map { Calendar.current.component(.year, from: $0.date) }
        guard let minYear = years.min(), let maxYear = years.max() else {
            return String(Calendar.current.component(.year, from: Date()))
        }
        return minYear == maxYear ? "\(minYear)" : "\(minYear)–\(maxYear)"
    }

    private var trashSubtitle: String {
        let count = model.trashEntryCount
        return count == 1 ? "1 entry" : "\(count) entries"
    }

    private var selectedVisibleEntryCount: Int {
        let visibleEntries = model.isShowingTrash ? model.filteredTrashEntries : model.filteredEntries
        let visibleIDs = Set(visibleEntries.map(\.id))
        return model.selectedEntryIDs.intersection(visibleIDs).count
    }

    private var visibleEntryCount: Int {
        model.isShowingTrash ? model.filteredTrashEntries.count : model.filteredEntries.count
    }

    private var hasSelectedAllVisibleEntries: Bool {
        visibleEntryCount > 0 && selectedVisibleEntryCount == visibleEntryCount
    }

    private var mobileSelectionToolbar: some View {
        HStack(spacing: 12) {
            Button {
                stopSelectingEntries()
            } label: {
                Text("Cancel")
                    .font(.callout.weight(.semibold))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("mobile-selection-cancel")

            Text("\(selectedVisibleEntryCount) selected")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .accessibilityIdentifier("mobile-selection-count")

            Spacer(minLength: 8)

            Menu {
                Button {
                    model.selectAllVisibleEntries(inTrash: model.isShowingTrash)
                } label: {
                    Label("Select All", systemImage: "checkmark.circle")
                }
                .disabled(visibleEntryCount == 0 || hasSelectedAllVisibleEntries)
                .accessibilityIdentifier("mobile-selection-select-all")

                Button {
                    model.clearManualEntrySelection()
                } label: {
                    Label("Clear Selection", systemImage: "xmark.circle")
                }
                .disabled(selectedVisibleEntryCount == 0)
                .accessibilityIdentifier("mobile-selection-clear-selection")
            } label: {
                Label("Select", systemImage: "checklist")
            }
            .accessibilityLabel("Selection actions")
            .accessibilityIdentifier("mobile-selection-actions")

            if model.isShowingTrash {
                Button {
                    let targets = model.capturedSelectedTrashLifecycleTargets()
                    Task { @MainActor in
                        if await model.restoreMountedEntriesFromTrash(targets) {
                            stopSelectingEntries()
                        }
                    }
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .disabled(
                    selectedVisibleEntryCount == 0
                        || !model.canMutateSelectedTrashEntries
                )
                .accessibilityIdentifier("mobile-selection-restore")

                Button(role: .destructive) {
                    pendingPermanentDeleteSelection =
                        model.capturedSelectedTrashLifecycleTargets()
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(
                    selectedVisibleEntryCount == 0
                        || !model.canMutateSelectedTrashEntries
                )
                .accessibilityIdentifier("mobile-selection-delete-permanently")
            } else {
                Button(role: .destructive) {
                    let targets = model.capturedSelectedActiveLifecycleTargets()
                    Task { @MainActor in
                        if await model.moveMountedEntriesToTrash(targets) {
                            stopSelectingEntries()
                        }
                    }
                } label: {
                    Label("Move to Trash", systemImage: "trash")
                }
                .disabled(
                    selectedVisibleEntryCount == 0
                        || !model.canMoveSelectedEntriesToTrash
                )
                .accessibilityIdentifier("mobile-selection-move-to-trash")
            }
        }
        .font(.callout.weight(.semibold))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color.black.opacity(0.08), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mobile-selection-toolbar")
    }

    private func beginSelectingEntries(with entry: JournalEntry) {
        isSelectingEntries = true
        model.beginManualEntrySelection(with: entry)
    }

    private func beginSelectingEntries() {
        model.clearManualEntrySelection()
        isSelectingEntries = true
    }

    private func stopSelectingEntries() {
        isSelectingEntries = false
        model.clearManualEntrySelection()
    }

    private func selectableEntryRow(entry: JournalEntry, inTrash: Bool) -> some View {
        selectableEntryRow(
            row: MobileTimelineRowSnapshot(
                entry: entry,
                locationTitle: model.displayLocationTitle(for: entry),
                createdAt: model.verifiedCreationDate(for: entry)
            ),
            inTrash: inTrash
        )
    }

    private func selectableEntryRow(row: MobileTimelineRowSnapshot, inTrash: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            MobileEntryRow(
                row: row,
                shouldLoadMedia: canLoadTimelineThumbnails,
                isOpening: pendingPlaceholderOpenID == row.entry.id
            )
                .overlay(
                    Rectangle()
                        .fill(model.isEntrySelected(row.entry) && isSelectingEntries ? Color.accentColor.opacity(0.08) : Color.clear)
                )

            if isSelectingEntries {
                Image(systemName: model.isEntrySelected(row.entry) ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 24, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(
                        model.isEntrySelected(row.entry) ? Color.accentColor : Color.gray.opacity(0.82),
                        Color.white
                    )
                    .padding(.top, 10)
                    .padding(.trailing, 12)
            }
        }
        .contentShape(Rectangle())
    }

    private func scheduleStartupWarmupIfNeeded() {
        guard !isPhotoKitDisabledForTesting,
              startupWarmupTask == nil,
              (!canLoadTimelineThumbnails || !canIndexVisibleTimelineRows)
        else { return }
        startupWarmupTask = Task { @MainActor in
            var waitIterations = 0
            while model.iCloudTextHydrationTotal > 0,
                  model.iCloudTextHydrationCompleted
                    < min(model.iCloudTextHydrationTotal, 6),
                  waitIterations < 50 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
                waitIterations += 1
            }
            if !canLoadTimelineThumbnails {
                // Text owns startup priority. Media begins only after the first
                // viewport is verified (or a bounded wait for a broken pair),
                // then gets an additional idle debounce.
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                canLoadTimelineThumbnails = true
            }
            if !canIndexVisibleTimelineRows {
                try? await Task.sleep(nanoseconds: 750_000_000)
                guard !Task.isCancelled else { return }
                canIndexVisibleTimelineRows = true
                scheduleTimelineIndex(for: Array(timelineSnapshot.rows.prefix(6)))
            }
            startupWarmupTask = nil
        }
    }

    private static func groupedByDay(
        _ rows: [MobileTimelineRowSnapshot]
    ) -> [MobileTimelineRowSnapshot] {
        var rows = rows
        let calendar = Calendar.current
        for index in rows.indices {
            let date = rows[index].entry.date
            rows[index].showsDate = index == rows.startIndex
                || !calendar.isDate(rows[index - 1].entry.date, inSameDayAs: date)
            rows[index].isLastOfDay = index == rows.index(before: rows.endIndex)
                || !calendar.isDate(rows[index + 1].entry.date, inSameDayAs: date)
        }
        return rows
    }

    private func refreshTimelineSnapshot() {
        let sections = model.filteredEntrySections.map { section in
            MobileTimelineSectionSnapshot(
                id: section.id,
                title: section.title,
                rows: Self.groupedByDay(section.entries.map { entry in
                    MobileTimelineRowSnapshot(
                        entry: entry,
                        locationTitle: model.displayLocationTitle(for: entry),
                        createdAt: model.verifiedCreationDate(for: entry)
                    )
                })
            )
        }
        timelineSnapshot = MobileTimelineSnapshot(sections: sections)
        MobilePerformanceLog.log("timeline snapshot rows=\(timelineSnapshot.rows.count) sections=\(timelineSnapshot.sections.count)")
    }

    /// iCloud can authenticate several entry pairs every few milliseconds.
    /// Rebuilding every month section for each pair starves List gesture
    /// frames, so publish the first useful rows immediately and coalesce later
    /// changes to at most one full projection per display-sized interval.
    private func scheduleTimelineSnapshotRefresh() {
        if timelineSnapshot.isEmpty {
            refreshTimelineSnapshot()
            return
        }
        guard timelineSnapshotRefreshTask == nil else { return }
        timelineSnapshotRefreshTask = Task { @MainActor in
            defer { timelineSnapshotRefreshTask = nil }
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            refreshTimelineSnapshot()
        }
    }

    private func noteVisibleTimelineRow(
        _ row: MobileTimelineRowSnapshot,
        isVisible: Bool
    ) {
        model.noteICloudTimelineEntryVisibility(
            row.entry,
            isVisible: isVisible
        )
        guard isVisible, canIndexVisibleTimelineRows else { return }
        scheduleTimelineIndex(for: [row])
    }

    private func scheduleTimelineIndex(for rows: [MobileTimelineRowSnapshot]) {
        timelineIndexScheduler.schedule(
            rows: rows,
            snapshotRows: timelineSnapshot.rows
        ) { batch in
            if !batch.isEmpty {
                MobilePerformanceLog.log("timeline media index batch=\(batch.count)")
                model.ensureTimelineMediaIndexed(for: batch)
            }
        }
    }

    private var isPhotoKitDisabledForTesting: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1"
        #else
        false
        #endif
    }

    @ViewBuilder
    private func activeEntryContextMenu(for entry: JournalEntry) -> some View {
        let lifecycleTarget = model.mountedLifecycleTarget(for: entry)
        let trashTargets = model.capturedContextTrashLifecycleTargets(anchor: entry)
        Button {
            beginSelectingEntries(with: entry)
        } label: {
            Label("Select", systemImage: "checkmark.circle")
        }
        Divider()
        Button {
            guard model.mountedEntry(for: lifecycleTarget) != nil else {
                model.statusMessage = "This entry changed while the menu was open."
                model.postUserNotice("This entry changed. Try again.")
                return
            }
            openTimelineEntry(entry)
        } label: {
            Label("Open Entry", systemImage: "doc.text")
        }
        if let note = model.disabledMetadataActionsNote {
            Button {} label: {
                Label(note, systemImage: "info.circle")
            }
            .disabled(true)
        }
        Button {
            contextMoveDate = entry.date
            contextMoveEntry = PendingEntryDateMove(
                entry: entry,
                target: lifecycleTarget
            )
        } label: {
            Label("Move Date", systemImage: "calendar")
        }
        .disabled(!model.canMutateJournal || model.hasUnsavedEditorDraft)
        Divider()
        Button {
            Task {
                await model.setMountedEntryStarred(
                    !entry.sidecar.isStarred,
                    target: lifecycleTarget
                )
            }
        } label: {
            Label(entry.sidecar.isStarred ? "Unstar Entry" : "Star Entry", systemImage: entry.sidecar.isStarred ? "star.slash" : "star")
        }
        .disabled(!model.canMutateJournal || model.hasUnsavedEditorDraft)
        Button {
            Task { @MainActor in
                if let markdown = await model.markdownText(for: lifecycleTarget) {
                    PlatformOpen.copyText(markdown)
                    model.statusMessage = "Copied Markdown for \(entry.dateString)"
                    model.postUserNotice("Copied Markdown")
                } else {
                    model.postUserNotice("Couldn't copy this entry yet. Try again in a moment.")
                }
            }
        } label: {
            Label("Copy Markdown", systemImage: "doc.on.doc")
        }
        Divider()
        Button(role: .destructive) {
            Task { await model.moveMountedEntriesToTrash(trashTargets) }
        } label: {
            Label(
                trashTargets.count > 1
                    ? "Move \(trashTargets.count) Entries to Trash"
                    : "Move to Trash",
                systemImage: "trash"
            )
        }
        .disabled(!model.canMoveContextEntriesToTrash(anchor: entry))
    }

    @ViewBuilder
    private func trashEntryContextMenu(for entry: JournalEntry) -> some View {
        let lifecycleTarget = model.mountedLifecycleTarget(for: entry)
        Button {
            beginSelectingEntries(with: entry)
        } label: {
            Label("Select", systemImage: "checkmark.circle")
        }
        Divider()
        Button {
            guard model.mountedEntry(for: lifecycleTarget) != nil else {
                model.statusMessage = "This entry changed while the menu was open."
                model.postUserNotice("This entry changed. Try again.")
                return
            }
            openTrashEntry(entry)
        } label: {
            Label("Preview", systemImage: "doc.text.magnifyingglass")
        }
        Button {
            Task { await model.restoreMountedEntryFromTrash(lifecycleTarget) }
        } label: {
            Label("Restore Entry", systemImage: "arrow.uturn.backward")
        }
        .accessibilityIdentifier("mobile-trash-restore-entry")
        .disabled(!model.canMutateTrashEntry(entry))
        Divider()
        Button(role: .destructive) {
            pendingPermanentDeleteEntry = PendingTrashEntryDeletion(
                entry: entry,
                target: lifecycleTarget
            )
        } label: {
            Label("Delete Permanently", systemImage: "trash")
        }
        .accessibilityIdentifier("mobile-trash-delete-permanently")
        .disabled(!model.canMutateTrashEntry(entry))
    }
}

private struct MobileTagPickerSheet: View {
    var tags: [EntryTagSummary]
    var onSelect: (String) -> Void
    var onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            List(tags) { tag in
                Button {
                    onSelect(tag.tag)
                } label: {
                    HStack {
                        Label(tag.displayTitle, systemImage: "tag")
                        Spacer()
                        Text("\(tag.count)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .accessibilityIdentifier("mobile-all-tags-\(tag.tag)")
            }
            .navigationTitle("Tags")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDismiss)
                        .accessibilityIdentifier("mobile-all-tags-done")
                }
            }
        }
        .accessibilityIdentifier("mobile-all-tags-sheet")
    }
}

private struct MobileMonthHeader: View {
    var title: String

    init(section: EntryMonthSection) {
        self.title = section.title
    }

    init(title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(JournalTypography.monthHeader.weight(.bold))
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .background(Color(red: 0.949, green: 0.949, blue: 0.969))
    }
}

private struct MobileEntryRow: View {
    @Environment(JournalAppModel.self) private var model
    var row: MobileTimelineRowSnapshot
    var shouldLoadMedia: Bool
    /// The row was tapped before its entry finished downloading.
    var isOpening = false

    /// List geometry: a narrow date column, text starting about
    /// 55 pt from the edge, and hairlines that run full width between days.
    static let leadingInset: CGFloat = 14
    static let dateColumnWidth: CGFloat = 30
    static let columnSpacing: CGFloat = 11
    static var textInset: CGFloat { leadingInset + dateColumnWidth + columnSpacing }

    var body: some View {
        HStack(alignment: .center, spacing: Self.columnSpacing) {
            MobileDateBlock(date: row.entry.date)
                .frame(width: Self.dateColumnWidth)
                .opacity(row.showsDate ? 1 : 0)
                .accessibilityHidden(!row.showsDate)

            VStack(alignment: .leading, spacing: 2) {
                if let title = row.title {
                    Text(title)
                        .font(JournalTypography.mobileRowTitle)
                        .foregroundStyle(.black)
                        .lineLimit(1)
                }
                if !row.excerpt.isEmpty {
                    Text(row.excerpt)
                        .font(JournalTypography.mobileRowBody)
                        .foregroundStyle(Color(white: 0.29))
                        .lineLimit(row.title == nil ? 3 : 2)
                }
                HStack(spacing: 4) {
                    JournalEntrySyncBadge(entry: row.entry, isOpening: isOpening)
                    Text(model.journalName(for: row.entry))
                        .foregroundStyle(Color(red: 0.24, green: 0.62, blue: 0.91))
                        .accessibilityIdentifier("mobile-entry-journal-name")
                    if let createdAt = row.createdAt {
                        Text(timelineCreationLabel(createdAt, entryDate: row.entry.date))
                            .accessibilityIdentifier("mobile-entry-created-time")
                    }
                    if let location = row.locationTitle {
                        Text("· \(location)")
                    }
                }
                .font(JournalTypography.mobileRowMeta)
                .foregroundStyle(Color(red: 0.557, green: 0.557, blue: 0.576))
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !row.previewRefs.isEmpty {
                MobileEntryMediaPreview(
                    refs: row.previewRefs,
                    totalCount: row.totalMediaCount,
                    shouldLoadMedia: shouldLoadMedia
                )
            }
        }
        .padding(.leading, Self.leadingInset)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
        .background(Color.white)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.black.opacity(0.1))
                .frame(height: 0.5)
                .padding(.leading, row.isLastOfDay ? 0 : Self.textInset)
        }
    }
}

private extension View {
    /// iOS 18+ reports the scroll offset directly; iOS 17 keeps the big title.
    @ViewBuilder
    func trackingHeaderCollapse(_ update: @escaping (CGFloat, CGFloat?) -> Void) -> some View {
        if #available(iOS 18.0, *) {
            // width = scroll offset, height = how far the content can still
            // scroll; folding grows the viewport, so short content stays put.
            onScrollGeometryChange(for: CGSize.self) { geometry in
                CGSize(
                    width: geometry.contentOffset.y + geometry.contentInsets.top,
                    height: geometry.contentSize.height
                        - geometry.containerSize.height
                        + geometry.contentInsets.top
                )
            } action: { _, metrics in
                update(-metrics.width, metrics.height)
            }
        } else {
            self
        }
    }
}

private struct MobileDateBlock: View {
    var date: Date

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE"
        formatter.locale = .autoupdatingCurrent
        return formatter
    }()

    var body: some View {
        VStack(spacing: 1) {
            Text(Self.weekdayFormatter.string(from: date).uppercased())
                .font(JournalTypography.mobileDateWeekday)
            Text(String(format: "%02d", Calendar.current.component(.day, from: date)))
                .font(JournalTypography.mobileDateDay)
                .monospacedDigit()
        }
        .foregroundStyle(.black)
    }
}

/// Row media: one square, two stacked halves, a wide tile over
/// two squares, or a 2x2 grid whose last tile counts the rest.
private struct MobileEntryMediaPreview: View {
    var refs: [MediaRef]
    var totalCount: Int
    var shouldLoadMedia: Bool

    static let size: CGFloat = 76
    private static let gap: CGFloat = 2
    private var half: CGFloat { (Self.size - Self.gap) / 2 }

    var body: some View {
        Group {
            switch refs.count {
            case 1:
                tile(refs[0], width: Self.size, height: Self.size)
            case 2:
                VStack(spacing: Self.gap) {
                    tile(refs[0], width: Self.size, height: half)
                    tile(refs[1], width: Self.size, height: half)
                }
            case 3:
                VStack(spacing: Self.gap) {
                    tile(refs[0], width: Self.size, height: half)
                    HStack(spacing: Self.gap) {
                        tile(refs[1], width: half, height: half)
                        tile(refs[2], width: half, height: half)
                    }
                }
            default:
                VStack(spacing: Self.gap) {
                    HStack(spacing: Self.gap) {
                        tile(refs[0], width: half, height: half)
                        tile(refs[1], width: half, height: half)
                    }
                    HStack(spacing: Self.gap) {
                        tile(refs[2], width: half, height: half)
                        tile(
                            refs[3],
                            width: half,
                            height: half,
                            remaining: totalCount - refs.count
                        )
                    }
                }
            }
        }
        .frame(width: Self.size, height: Self.size)
        .contentShape(Rectangle())
    }

    private func tile(
        _ ref: MediaRef,
        width: CGFloat,
        height: CGFloat,
        remaining: Int = 0
    ) -> some View {
        ZStack {
            if shouldLoadMedia {
                AssetThumbnailView(ref: ref, quality: .timeline, showsAvailabilityBadge: false)
                    .frame(width: width, height: height)
                    .clipped()
            } else {
                Color.black.opacity(0.07)
            }
            if remaining > 0 {
                Color.black.opacity(0.38)
                Text(remaining > 999 ? "999+" : "+\(remaining)")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 2)
            } else if ref.mediaType == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: min(width, height) * 0.3, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

private struct MobileMediaBrowseSheet: View {
    var rows: [MobileTimelineRowSnapshot]
    var onSelectEntry: (JournalEntry) -> Void
    @State private var visibleLimit = 45
    private let items: [MobileMediaBrowseItem]

    private static let pageSize = 45
    private let columns = Array(
        repeating: GridItem(.flexible(minimum: 0, maximum: .infinity), spacing: 3),
        count: 3
    )

    init(
        rows: [MobileTimelineRowSnapshot],
        onSelectEntry: @escaping (JournalEntry) -> Void
    ) {
        self.rows = rows
        self.onSelectEntry = onSelectEntry
        self.items = rows.flatMap { row in
            row.entry.visibleMediaRefs.enumerated().map { index, ref in
                MobileMediaBrowseItem(entry: row.entry, ref: ref, index: index)
            }
        }
    }

    var body: some View {
        if items.isEmpty {
            MobileEmptyEntriesView()
                .padding(20)
        } else {
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(visibleItems) { item in
                    Button {
                        onSelectEntry(item.entry)
                    } label: {
                        SquareMediaGridCell {
                            MobileMediaBrowseTile(item: item)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        "\(item.ref.mediaType == .video ? "Video" : "Photo") from \(item.entry.dateString)"
                    )
                    .accessibilityHint("Opens the entry")
                }
                if visibleLimit < items.count {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .gridCellColumns(3)
                        .padding(.vertical, 18)
                        .onAppear {
                            loadNextPage()
                        }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .onChange(of: rows.map { "\($0.id):\($0.totalMediaCount)" }) { _, _ in
                visibleLimit = Self.pageSize
            }
        }
    }

    private var visibleItems: [MobileMediaBrowseItem] {
        Array(items.prefix(visibleLimit))
    }

    private func loadNextPage() {
        guard visibleLimit < items.count else { return }
        visibleLimit = min(visibleLimit + Self.pageSize, items.count)
        MobilePerformanceLog.log("mobile media browse visible=\(visibleLimit) total=\(items.count)")
    }
}

private struct MobileMediaBrowseItem: Identifiable {
    var entry: JournalEntry
    var ref: MediaRef
    var index: Int

    var id: String {
        "\(entry.id)-\(index)-\(ref.stableKey)"
    }
}

private struct MobileMediaBrowseTile: View {
    var item: MobileMediaBrowseItem

    var body: some View {
        ZStack {
            AssetThumbnailView(
                ref: item.ref,
                quality: .grid,
                showsStatusText: false
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .transition(.opacity)
            LinearGradient(
                colors: [.clear, .black.opacity(0.45)],
                startPoint: .center,
                endPoint: .bottom
            )
            VStack {
                HStack {
                    if item.ref.mediaType == .video {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(.black.opacity(0.38), in: Circle())
                    }
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
        }
        .overlay(alignment: .bottomTrailing) {
            Text("\(Calendar.current.component(.day, from: item.entry.date))")
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(minWidth: 34, minHeight: 26, alignment: .center)
                .padding(.horizontal, 5)
                .background(.black.opacity(0.22), in: Capsule())
                .shadow(color: .black.opacity(0.36), radius: 2, y: 1)
                .padding(.trailing, 14)
                .padding(.bottom, 12)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Journal switching for the iPhone list (issue #8), kept out of
/// `MobileEntriesView.body` so its modifier chain stays type-checkable.
private struct MobileJournalsPresentation: ViewModifier {
    @Binding var showingJournalsManager: Bool
    var journalScope: JournalScope
    var journalLibraryGeneration: UInt64
    var onJournalsChanged: () -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingJournalsManager) {
                JournalsManagerSheet(onDone: { showingJournalsManager = false })
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            .onChange(of: journalScope) { _, _ in
                onJournalsChanged()
            }
            .onChange(of: journalLibraryGeneration) { _, _ in
                onJournalsChanged()
            }
    }
}

private struct MobileEmptyEntriesView: View {
    @Environment(JournalAppModel.self) private var model

    var body: some View {
        if isLoading {
            loadingBody
        } else if let problem {
            problemBody(problem)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private struct Problem {
        var systemImage: String
        var title: String
        var detail: String?
        var technicalDetail: String?
    }

    /// An empty list caused by a missing iCloud account or a failed load
    /// must say so, not invite a "first entry" as if the journal were gone.
    private var problem: Problem? {
        guard !model.isShowingTrash, !model.isShowingTodayMemories else { return nil }
        if model.journalUsesICloud, !model.hasICloudAccount {
            return Problem(
                systemImage: "icloud.slash",
                title: "iCloud unavailable",
                detail: "Sign in to iCloud and turn on iCloud Drive."
            )
        }
        if let error = model.entryLoadError, !error.isEmpty {
            return Problem(
                systemImage: "exclamationmark.icloud",
                title: "Couldn't load your journal",
                technicalDetail: error
            )
        }
        return nil
    }

    private func problemBody(_ problem: Problem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(problem.title, systemImage: problem.systemImage)
                .font(.headline)
                .foregroundStyle(.orange)
            if let detail = problem.detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Button {
                Task { await model.retryJournalSafety() }
            } label: {
                HStack(spacing: 6) {
                    if model.isRetryingJournalSafety {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(model.isRetryingJournalSafety ? "Checking…" : "Try Again")
                }
            }
            .buttonStyle(.bordered)
            .disabled(model.isRetryingJournalSafety)
            .accessibilityIdentifier("mobile-empty-retry-button")
            if let technicalDetail = problem.technicalDetail {
                DisclosureGroup("Details") {
                    Text(technicalDetail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// While the journal is still arriving, an empty list must not read as
    /// "you have no entries" (that looked like data loss). Writing stays
    /// available underneath.
    private var isLoading: Bool {
        model.isLoadingJournal && !model.isShowingTrash
    }

    private var loadingBody: some View {
        HStack(alignment: .top, spacing: 12) {
            ProgressView()
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text("Loading your journal from iCloud…")
                    .font(.headline)
                Text(loadingDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mobile-journal-loading")
    }

    /// Never claims entries exist: a brand-new journal also starts here.
    private var loadingDetail: String {
        if let progress = model.journalLoadingProgress {
            return "\(progress.completed) of \(progress.total) entries downloaded."
        }
        return "You can start writing now."
    }

    // On This Day lists every entry on this month and day, this year included.
    private var isFiltering: Bool {
        !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var title: String {
        if model.isShowingTodayMemories { return "No memories from this day yet" }
        return isFiltering ? "No results" : "No entries"
    }

    private var detail: String {
        if model.isShowingTodayMemories { return "Entries from this day will appear here." }
        return isFiltering
            ? "Nothing matches \u{201C}\(model.searchText)\u{201D}."
            : "Tap + to write your first entry. It appears here right away."
    }
}

#endif

struct JournalMapPanel: View {
    var points: [EntryMapPoint]
    var selectedDate: Date
    var presentation: JournalMapPresentation
    var onSelectEntry: (JournalEntry) -> Void

    @State private var position: MapCameraPosition

    init(
        points: [EntryMapPoint],
        selectedDate: Date,
        presentation: JournalMapPresentation = .standard,
        onSelectEntry: @escaping (JournalEntry) -> Void
    ) {
        self.points = points
        self.selectedDate = selectedDate
        self.presentation = presentation
        self.onSelectEntry = onSelectEntry
        _position = State(initialValue: .region(Self.region(for: points)))
    }

    var body: some View {
        Group {
            if points.isEmpty {
                JournalMapEmptyState()
            } else {
                Map(position: $position) {
                    ForEach(points) { point in
                        Annotation(presentation.annotationTitle(for: point), coordinate: point.mapCoordinate) {
                            JournalMapMarker(
                                point: point,
                                isSelected: point.entries.contains { Calendar.current.isDate($0.date, inSameDayAs: selectedDate) },
                                presentation: presentation,
                                onSelect: {
                                    if let entry = point.entries.first {
                                        onSelectEntry(entry)
                                    }
                                }
                            )
                        }
                    }
                }
                .mapStyle(.standard(elevation: .flat))
                .clipShape(RoundedRectangle(cornerRadius: presentation.cornerRadius))
                .overlay {
                    if presentation.showsBorder {
                        RoundedRectangle(cornerRadius: presentation.cornerRadius)
                            .stroke(.quaternary)
                    }
                }
                .onChange(of: mapIdentity) { _, _ in
                    position = .region(Self.region(for: points))
                }
            }
        }
    }

    private var mapIdentity: String {
        points.map(\.id).joined(separator: "|")
    }

    private static func region(for points: [EntryMapPoint]) -> MKCoordinateRegion {
        guard !points.isEmpty else {
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 39.8283, longitude: -98.5795),
                span: MKCoordinateSpan(latitudeDelta: 45, longitudeDelta: 65)
            )
        }
        let latitudes = points.map(\.coordinate.latitude)
        let longitudes = points.map(\.coordinate.longitude)
        let minLatitude = latitudes.min() ?? 0
        let maxLatitude = latitudes.max() ?? 0
        let minLongitude = longitudes.min() ?? 0
        let maxLongitude = longitudes.max() ?? 0
        let latitudeDelta = max(maxLatitude - minLatitude, 0.04) * 1.7
        let longitudeDelta = max(maxLongitude - minLongitude, 0.04) * 1.7
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: (minLatitude + maxLatitude) / 2,
                longitude: (minLongitude + maxLongitude) / 2
            ),
            span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: longitudeDelta)
        )
    }
}

enum JournalMapPresentation: Equatable {
    case standard
    case mobileClean

    var cornerRadius: CGFloat {
        switch self {
        case .standard:
            return 8
        case .mobileClean:
            return 0
        }
    }

    var showsBorder: Bool {
        self == .standard
    }

    func annotationTitle(for point: EntryMapPoint) -> String {
        switch self {
        case .standard:
            return point.title
        case .mobileClean:
            return ""
        }
    }
}

struct JournalMapMarker: View {
    var point: EntryMapPoint
    var isSelected: Bool
    var presentation: JournalMapPresentation = .standard
    var onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            if presentation == .mobileClean {
                Text("\(point.mediaCount > 0 ? point.mediaCount : point.entryCount)")
                    .font(.system(size: point.entryCount > 1 ? 14 : 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(isSelected ? Color.white : Color(red: 0.14, green: 0.62, blue: 0.86))
                    .monospacedDigit()
                    .frame(width: markerSize, height: markerSize)
                    .background(.white.opacity(0.94), in: Circle())
                    .overlay(
                        Circle()
                            .stroke(isSelected ? Color.white : Color(red: 0.14, green: 0.62, blue: 0.86), lineWidth: 2)
                    )
                    .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
            } else {
                VStack(spacing: 2) {
                    Image(systemName: point.entryCount > 1 ? "mappin.circle.fill" : "mappin.circle")
                        .font(.title3.weight(.semibold))
                    Text("\(point.entryCount)")
                        .font(.caption2.weight(.bold))
                }
                .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                .padding(6)
                .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .shadow(color: .black.opacity(0.11), radius: 2.6, y: 1.4)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(point.title), \(point.summary)")
    }

    private var markerSize: CGFloat {
        switch point.mediaCount {
        case 100...:
            return 42
        case 10...:
            return 38
        default:
            return 34
        }
    }
}

struct JournalMapEmptyState: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "map")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No located journal entries yet")
                .font(.headline)
            Text("Map view appears when photos or videos carry GPS metadata. Originals stay in Photos or your external media folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .padding(16)
    }
}

struct SidebarCalendarMonthView: View {
    var section: EntryMonthSection
    var selectedDate: Date
    var onSelectDate: (Date) -> Void

    private let calendar = Calendar.current
    private let columns = Array(repeating: GridItem(.flexible(minimum: 24), spacing: 4), count: 7)

    var body: some View {
        VStack(alignment: .leading, spacing: JournalMediaDensity.sidebarCardSpacing) {
            HStack {
                ForEach(weekdaySymbols, id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }

            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(calendarCells) { cell in
                    if let entry = cell.entry {
                        Button {
                            onSelectDate(entry.date)
                        } label: {
                            SidebarCalendarDayCell(
                                day: cell.day ?? 0,
                                entry: entry,
                                isSelected: calendar.isDate(entry.date, inSameDayAs: selectedDate)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(entry.dateString), \(entry.sidecar.mediaRefs.count) media")
                    } else if let day = cell.day {
                        Text("\(day)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, minHeight: 30)
                    } else {
                        Color.clear
                            .frame(minHeight: 30)
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var weekdaySymbols: [String] {
        let symbols = calendar.shortStandaloneWeekdaySymbols
        let firstIndex = max(calendar.firstWeekday - 1, 0)
        return Array(symbols[firstIndex...] + symbols[..<firstIndex])
    }

    private var calendarCells: [CalendarSidebarCell] {
        guard let monthDate else { return [] }
        var entryByDay: [Int: JournalEntry] = [:]
        for entry in section.entries {
            let day = calendar.component(.day, from: entry.date)
            if let existing = entryByDay[day] {
                if entry.entryID > existing.entryID {
                    entryByDay[day] = entry
                }
            } else {
                entryByDay[day] = entry
            }
        }
        guard let range = calendar.range(of: .day, in: .month, for: monthDate) else { return [] }
        let firstWeekday = calendar.component(.weekday, from: monthDate)
        let leadingBlanks = (firstWeekday - calendar.firstWeekday + 7) % 7
        let blanks = (0..<leadingBlanks).map { CalendarSidebarCell(id: "blank-\($0)", day: nil, entry: nil) }
        let days = range.map { day in
            CalendarSidebarCell(id: "\(section.id)-\(day)", day: day, entry: entryByDay[day])
        }
        return blanks + days
    }

    private var monthDate: Date? {
        let parts = section.id.split(separator: "-")
        guard parts.count == 2, let year = Int(parts[0]), let month = Int(parts[1]) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = 1
        return calendar.date(from: components)
    }
}

private struct CalendarSidebarCell: Identifiable {
    var id: String
    var day: Int?
    var entry: JournalEntry?
}

struct SidebarCalendarDayCell: View {
    var day: Int
    var entry: JournalEntry
    var isSelected: Bool

    var body: some View {
        VStack(spacing: 2) {
            Text("\(day)")
                .font(.caption.weight(isSelected ? .semibold : .regular))
            HStack(spacing: 2) {
                if entry.sidecar.isStarred {
                    Image(systemName: "star.fill")
                        .font(.system(size: 6, weight: .semibold))
                        .foregroundStyle(.yellow)
                        .frame(width: 6, height: 6)
                }
                if !entry.sidecar.mediaRefs.isEmpty {
                    Circle()
                        .fill(.blue)
                        .frame(width: 4, height: 4)
                }
                if entry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && entry.sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Circle()
                        .fill(.secondary)
                        .frame(width: 4, height: 4)
                }
            }
            .frame(height: 5)
        }
        .foregroundStyle(isSelected ? .white : .primary)
        .frame(maxWidth: .infinity, minHeight: 30)
        .background(isSelected ? Color.accentColor : Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

private extension JournalBrowseMode {
    var mobileTitle: String {
        switch self {
        case .timeline:
            return "List"
        case .photos:
            return "Media"
        case .calendar:
            return "Calendar"
        case .map:
            return "Map"
        }
    }

    var mobileSystemImage: String {
        switch self {
        case .timeline:
            return "book"
        case .photos:
            return "photo.on.rectangle"
        case .calendar:
            return "calendar"
        case .map:
            return "map"
        }
    }

    var mobileAccessibilityID: String {
        switch self {
        case .timeline:
            return "list"
        case .photos:
            return "media"
        case .calendar:
            return "calendar"
        case .map:
            return "map"
        }
    }
}

private extension EntryMapPoint {
    var mapCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

struct JournalEntrySidebarMediaSummary {
    var previewRefs: [MediaRef]
    var totalMediaCount: Int
    var videoCount: Int
}

extension JournalEntry {
    var sidebarMediaSummary: JournalEntrySidebarMediaSummary {
        let visibleRefs = visibleMediaRefs
        return JournalEntrySidebarMediaSummary(
            previewRefs: MediaPreviewSelector.previewRefs(from: visibleRefs, maxCount: 5),
            totalMediaCount: visibleRefs.count,
            videoCount: visibleRefs.lazy.filter { $0.mediaType == .video }.count
        )
    }

    var sidebarPreviewMediaRefs: [MediaRef] {
        sidebarMediaSummary.previewRefs
    }

    var sidebarTotalMediaCount: Int {
        sidebarMediaSummary.totalMediaCount
    }

    var sidebarVideoCount: Int {
        sidebarMediaSummary.videoCount
    }

    var sidebarSummaryLine: String {
        var parts: [String] = []
        if sidecar.isStarred {
            parts.append("starred")
        }
        parts.append("\(sidecar.mediaRefs.count) media")
        return parts.joined(separator: " • ")
    }
}
