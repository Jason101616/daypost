import CoreText
import Foundation
import LocalJournalCore
import MapKit
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum DayDetailSheet: String, Identifiable {
    case entryTools
    case mediaTools
    case aiDraft

    var id: String { rawValue }
}

enum JournalTypography {
    static let railIcon = Font.system(size: 13, weight: .regular)
    static let railTitle = Font.system(size: 14, weight: .regular)
    static let railCount = Font.system(size: 12, weight: .regular)
    static let chromeIcon = Font.system(size: 13, weight: .semibold)
    static let monthHeader = Font.system(size: 15, weight: .semibold)
    static let timelineTitle = Font.system(size: 13.5, weight: .semibold)
    static let timelineExcerpt = Font.system(size: 12.2, weight: .regular)
    static let timelineMeta = Font.system(size: 10.8, weight: .regular)
    static let dateBadgeWeekday = Font.system(size: 9.5, weight: .semibold)
    static let dateBadgeDay = Font.system(size: 24, weight: .semibold)
    static let editorHeader = Font.system(size: 13, weight: .medium)
    static let editorTitle = Font.custom(JournalFonts.editorFamily, size: 24).weight(.bold)
    static let editorBody = JournalFonts.editorBody(size: 17)
    static let footerMeta = Font.system(size: 12.5, weight: .medium)
    static let mobileHeaderTitle = Font.system(size: 34, weight: .bold)
    static let mobileHeaderSubtitle = Font.system(size: 13, weight: .regular)
    static let mobileTab = Font.system(size: 15, weight: .medium)
    static let mobileTabSelected = Font.system(size: 15, weight: .semibold)
    static let mobileRowTitle = Font.system(size: 15, weight: .semibold)
    static let mobileRowBody = Font.system(size: 15, weight: .regular)
    static let mobileRowMeta = Font.system(size: 13.5, weight: .regular)
    static let mobileDateWeekday = Font.system(size: 11, weight: .medium)
    static let mobileDateDay = Font.system(size: 18, weight: .regular)
    static let mobileBottomIcon = Font.system(size: 18, weight: .semibold)
    static let mobileBottomLabel = Font.system(size: 12, weight: .semibold)
}

/// The editor writes in Lato (UI chrome stays SF Pro). The
/// bundled Lato files (SIL OFL 1.1, Fonts/OFL.txt) register on first use; if
/// that ever fails, `Font.custom` falls back to the system font.
enum JournalFonts {
    static let editorFamily: String = {
        let urls = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []
        for url in urls where url.lastPathComponent.hasPrefix("Lato-") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return "Lato"
    }()

    /// Editor line height is about 1.45x the font size.
    static func editorLineSpacing(size: CGFloat) -> CGFloat {
        (size * 0.25).rounded()
    }

    static func editorBody(size: CGFloat) -> Font {
        .custom(editorFamily, size: size)
    }
}

#if os(iOS)
@MainActor
#endif

struct ContentView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    #if os(iOS)
    @State private var selectedTab: JournalRootTab = .journals
    @State private var mobileUnderlyingTab: JournalRootTab = .journals
    /// Tabs are built on first visit, then kept.
    @State private var visitedTabs: Set<JournalRootTab> = [.journals]
    @SceneStorage("mobile.tab") private var storedTab = ""
    @State private var didRestoreTab = false
    @State private var footprintRouter = FootprintRouter.shared
    @State private var showingOnboarding = false
    @State private var mobileEditorAutofocus = false
    @State private var mobileEditorInitialSheet: DayDetailSheet?
    @State private var mobileEditorInitialSnippet: String?
    @State private var mobileEditorPresentationOffset: CGFloat = 0
    @State private var showingMobileNewEntryDatePicker = false
    @State private var mobileNewEntryJournalID = JournalBook.defaultID
    @State private var mobileNewEntryDate = Calendar.current.startOfDay(for: Date())
    @State private var isCreatingMobileEntry = false
    @State private var mobileNewEntryFailureMessage: String?
    #else
    @State private var macEditorInitialSheet: DayDetailSheet?
    @State private var macShowsEditor = true
    private let macShowNewEntryOnAppear: Bool
    #endif

    init() {
        let scenario = InstalledVisualAcceptanceProbe.requestedScenario
        _showSettings = State(initialValue: scenario == .settings)
        #if os(iOS)
        // Prompts live inside today's entry now (issue #7).
        let opensEditor = scenario == .editor || scenario == .entryTools
            || scenario == .mediaTools || scenario == .prompts
        _selectedTab = State(initialValue: opensEditor ? .editor : .journals)
        _mobileEditorInitialSheet = State(
            initialValue: scenario == .entryTools
                ? .entryTools
                : (scenario == .mediaTools ? .mediaTools : nil)
        )
        _showingMobileNewEntryDatePicker = State(
            initialValue: scenario == .newEntry
        )
        #else
        _macEditorInitialSheet = State(
            initialValue: scenario == .entryTools || scenario == .prompts
                ? .entryTools
                : (scenario == .mediaTools ? .mediaTools : nil)
        )
        macShowNewEntryOnAppear = scenario == .newEntry
        #endif
    }

    var body: some View {
        root
            .userNoticeOverlay(model)
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    .environment(model)
                    .settingsSheetSizing()
            }
            .modifier(JournalSafetyMonitoring(model: model, scenePhase: scenePhase))
            .modifier(AnalyticsSessionTracking())
            .modifier(FootprintPresentation())
            #if os(macOS)
            .modifier(TripsPresentation())
            #endif
            #if os(iOS)
            .modifier(FootprintSurfaces(openFootprint: { selectMobileTab(.footprint) }))
            #endif
            .onReceive(
                NotificationCenter.default.publisher(
                    for: .NSUbiquityIdentityDidChange
                )
                // Not documented to arrive on the main thread.
                .receive(on: DispatchQueue.main)
            ) { _ in
                Task { await model.reconcileICloudIdentityIfChanged() }
            }
            #if os(macOS)
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSApplication.didBecomeActiveNotification
                )
            ) { _ in
                // Coming back to the Mac shows what other devices wrote.
                model.scheduleExternalEntryChangeCheck()
            }
            #endif
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active else { return }
                Task {
                    // A suspended app can miss the account-change notice.
                    await model.reconcileICloudIdentityIfChanged()
                    await model.refreshProductionAccess()
                }
                #if os(iOS)
                if model.isOfficialICloudJournalUnavailable {
                    model.resumeBackgroundICloudSyncIfNeeded()
                }
                Task {
                    await model.refreshForegroundSelectedDayMedia()
                }
                #endif
            }
    }

    @ViewBuilder
    private var root: some View {
        #if os(iOS)
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                tabContent
                MobileTabBar(selected: mobileUnderlyingTab, select: selectMobileTab)
            }
            .ignoresSafeArea(.keyboard)
            .allowsHitTesting(selectedTab != .editor)
            .accessibilityHidden(selectedTab == .editor)

            if selectedTab == .editor {
                // The Timeline remains rendered so a pull-down reveals real
                // content, but it must not accept row taps while a closing
                // editor is waiting for its save terminal.
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .accessibilityHidden(true)
                    .ignoresSafeArea()
                    .zIndex(5)
            }

            if selectedTab == .editor {
                NavigationStack {
                    DayDetailView(
                        onClose: {
                            mobileEditorAutofocus = false
                            mobileEditorInitialSheet = nil
                            mobileEditorInitialSnippet = nil
                            model.finishEditingFirstInstallDraftIfNeeded()
                            selectedTab = mobileUnderlyingTab
                            mobileEditorPresentationOffset = 0
                        },
                        editorPresentationOffset: $mobileEditorPresentationOffset,
                        autofocusBodyOnAppear: mobileEditorAutofocus,
                        initialSheet: mobileEditorInitialSheet,
                        initialSnippet: mobileEditorInitialSnippet,
                        onConsumeInitialSnippet: {
                            mobileEditorInitialSnippet = nil
                        }
                    )
                }
                .offset(y: mobileEditorPresentationOffset)
                .transition(
                    .asymmetric(
                        insertion: .move(edge: .bottom),
                        removal: .identity
                    )
                )
                .zIndex(10)
            }

        }
        .animation(
            .spring(response: 0.38, dampingFraction: 0.88),
            value: selectedTab == .editor
        )
        #if UI_TEST_SUPPORT
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                if model.isUITestOrphanedTimelineInventoryWaiting {
                    Button {
                        model.releaseUITestOrphanedTimelineInventory()
                    } label: {
                        Image(systemName: "checkmark.circle")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Release orphaned timeline inventory")
                    .accessibilityIdentifier(
                        "ui-test-release-orphaned-timeline-inventory"
                    )
                } else if model.shouldExposeUITestOrphanedTimelineInventoryInjection {
                    Button {
                        model.injectUITestOrphanedTimelineInventory()
                    } label: {
                        Image(systemName: "plus.circle")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Inject orphaned timeline inventory")
                    .accessibilityIdentifier(
                        "ui-test-inject-orphaned-timeline-inventory"
                    )
                }
            }
        }
        #endif
        // The footprint's "Write entry": that day, whether or not it has
        // an entry yet.
        .onChange(of: FootprintRouter.shared.writeEntryDate) { _, date in
            guard let date else { return }
            FootprintRouter.shared.writeEntryDate = nil
            Task { @MainActor in
                await model.select(date: date)
                guard Calendar.current.isDate(model.selectedDate, inSameDayAs: date) else { return }
                openMobileEditor()
            }
        }
        .modifier(AssistantPresentation(model: model))
        .modifier(MobileTabRouting(
            router: footprintRouter,
            isEditing: selectedTab == .editor,
            showFootprint: { selectMobileTab(.footprint) },
            openEntry: { entry in
                Task { @MainActor in
                    await model.select(entry: entry, refreshMedia: false)
                    openMobileEditor()
                }
            }
        ))
        .onAppear {
            guard !didRestoreTab else { return }
            didRestoreTab = true
            let tab = JournalRootTab.initial(stored: storedTab)
            if InstalledVisualAcceptanceProbe.requestedScenario == .onThisDay {
                Task { await model.openTodayMemories() }
            }
            show(tab)
            showingOnboarding = AppOnboarding.isNeeded
        }
        .onChange(of: footprintRouter.showsWelcome) {
            guard footprintRouter.showsWelcome else { return }
            footprintRouter.showsWelcome = false
            showingOnboarding = true
        }
        .fullScreenCover(isPresented: $showingOnboarding) {
            if #available(iOS 18.0, *) {
                AppOnboardingView {
                    showingOnboarding = false
                    selectMobileTab(.journals)
                }
                .environment(model)
                .preferredColorScheme(.light)
            }
        }
        .sheet(isPresented: $showingMobileNewEntryDatePicker) {
            MobileNewEntryDateSheet(
                selectedDate: $mobileNewEntryDate,
                journalID: $mobileNewEntryJournalID,
                isCreating: isCreatingMobileEntry,
                statusMessage: mobileNewEntryFailureMessage
            ) { selectedDate in
                openMobileEntryFromDatePicker(selectedDate)
            } onCreateToday: {
                openMobileEntryFromDatePicker(Date())
            }
            // The journal picker row needs a little more than half height.
            .presentationDetents([model.hasMultipleJournals ? .height(520) : .medium])
            .presentationDragIndicator(.visible)
        }
        #else
        HStack(spacing: 0) {
            MacJournalSidebarShell(
                showSettings: $showSettings,
                onOpenEntry: {
                    macShowsEditor = true
                    InstalledLaunchPerformanceProbe.shared
                        .markEntryOpenCommitted()
                },
                onShowAllEntries: {
                    macShowsEditor = false
                }
            )
                .frame(width: MacJournalChromeMetrics.sidebarWidth, alignment: .leading)
            Divider()
            Group {
                if macShowsEditor {
                    DayDetailView(
                        onClose: {
                            macShowsEditor = false
                        },
                        initialSheet: macEditorInitialSheet,
                        onOpenSettings: {
                            showSettings = true
                        },
                        showNewEntryOnAppear: macShowNewEntryOnAppear
                    )
                } else {
                    MacAllEntriesOverview()
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.easeOut(duration: 0.14), value: macShowsEditor)
        .onChange(of: FootprintRouter.shared.writeEntryDate) { _, date in
            guard let date else { return }
            FootprintRouter.shared.writeEntryDate = nil
            Task { @MainActor in
                await model.select(date: date)
                guard Calendar.current.isDate(model.selectedDate, inSameDayAs: date) else { return }
                macShowsEditor = true
            }
        }
        .modifier(AssistantPresentation(model: model))
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 920, minHeight: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        #endif
    }

    #if os(iOS)
    private func openMobileEditor(
        date: Date? = nil,
        autofocus: Bool = false,
        initialSheet: DayDetailSheet? = nil
    ) {
        mobileEditorAutofocus = autofocus
        mobileEditorInitialSheet = initialSheet
        mobileEditorInitialSnippet = nil
        mobileEditorPresentationOffset = uiTestEditorPresentationOffset
        if let date {
            Task { await model.select(date: date) }
        }
        selectedTab = .editor
    }

    private var uiTestEditorPresentationOffset: CGFloat {
        #if UI_TEST_SUPPORT
        guard let rawValue = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_EDITOR_PRESENTATION_OFFSET_POINTS"
        ],
        let value = Double(rawValue),
        value.isFinite
        else { return 0 }
        return min(max(CGFloat(value), 0), 600)
        #else
        return 0
        #endif
    }

    private var tabContent: some View {
        ZStack {
            // The journal list is always built: opening the journal and its
            // warm-up hang off it.
            NavigationStack {
                MobileEntriesView(
                    showSettings: $showSettings,
                    onOpenEntry: {
                        openMobileEditor()
                        InstalledLaunchPerformanceProbe.shared
                            .markEntryOpenCommitted()
                    },
                    onOpenToday: {
                        openTodayMobileEditor(autofocus: true)
                    },
                    onAdd: {
                        // The add button is a writing action, not a sync retry.
                        // + always creates a distinct entry identity. The model
                        // routes it to the durable local draft store while
                        // iCloud is unavailable.
                        mobileNewEntryDate = Calendar.current.startOfDay(for: Date())
                        mobileNewEntryJournalID = model.newEntryDefaultJournalID
                        showingMobileNewEntryDatePicker = true
                    },
                    showsAddButton: selectedTab != .editor,
                    onShowEntryMap: {
                        footprintRouter.showsEntries = true
                        selectMobileTab(.footprint)
                    }
                )
            }
            .tabVisibility(mobileUnderlyingTab == .journals)

            if visitedTabs.contains(.today) {
                TodayView(
                    isActive: mobileUnderlyingTab == .today && selectedTab != .editor,
                    openFootprint: { selectMobileTab(.footprint) },
                    openImport: { text in
                        TripsRouter.shared.pendingImport = text
                        selectMobileTab(.trips)
                    },
                    write: { withDraft in
                        if withDraft {
                            footprintRouter.write(date: Calendar.current.startOfDay(for: Date()), withDraft: true)
                        } else {
                            openTodayMobileEditor(autofocus: true)
                        }
                    },
                    openEntry: { footprintRouter.entryToOpen = $0 },
                    openTrip: { id in
                        TripsRouter.shared.requestedTripID = id
                        selectMobileTab(.trips)
                    }
                )
                .tabVisibility(mobileUnderlyingTab == .today)
            }
            if visitedTabs.contains(.trips) {
                TripsView(
                    isActive: mobileUnderlyingTab == .trips && selectedTab != .editor,
                    connectAI: { selectMobileTab(.me) }
                )
                    .tabVisibility(mobileUnderlyingTab == .trips)
            }
            if visitedTabs.contains(.footprint) {
                FootprintScreen(isActive: mobileUnderlyingTab == .footprint && selectedTab != .editor)
                    .tabVisibility(mobileUnderlyingTab == .footprint)
            }
            if visitedTabs.contains(.me) {
                SettingsView(isTab: true)
                    .background(Color(uiColor: .systemGroupedBackground))
                    .tabVisibility(mobileUnderlyingTab == .me)
            }
        }
        // The zero minimums matter: without them a tab too tall for the space
        // left by the editor's keyboard grows this stack, and the editor over
        // it slides up under the status bar.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }

    /// Brings a list tab forward and remembers it.
    private func show(_ tab: JournalRootTab) {
        guard tab != .editor else { return }
        visitedTabs.insert(tab)
        mobileUnderlyingTab = tab
        selectedTab = tab
        storedTab = tab.rawValue
        Analytics.shared.tabViewed(AnalyticsTab(tab))
    }

    private func openTodayMobileEditor(
        autofocus: Bool = false,
        initialSnippet: String? = nil
    ) {
        Task { @MainActor in
            let openedToday = await model.openTodayEntry()
            guard openedToday else {
                model.statusMessage = "Finish the current draft before opening Today."
                model.postUserNotice("Finish the current draft before opening Today.")
                return
            }
            mobileEditorAutofocus = autofocus
            mobileEditorInitialSheet = nil
            mobileEditorInitialSnippet = initialSnippet
            mobileEditorPresentationOffset = 0
            selectedTab = .editor
        }
    }

    private func selectMobileTab(_ tab: JournalRootTab) {
        guard tab != .editor else {
            openMobileEditor()
            return
        }
        mobileEditorAutofocus = false
        mobileEditorInitialSheet = nil
        mobileEditorInitialSnippet = nil
        mobileEditorPresentationOffset = 0
        // Tapping Journal while on it returns to the full list.
        if tab == .journals, mobileUnderlyingTab == .journals { model.showJournalEntries() }
        show(tab)
    }

    private func openMobileEntryFromDatePicker(_ date: Date) {
        guard !isCreatingMobileEntry else { return }
        let targetDate = Calendar.current.startOfDay(for: date)
        isCreatingMobileEntry = true
        mobileNewEntryFailureMessage = nil
        Task { @MainActor in
            defer { isCreatingMobileEntry = false }
            let opened = await model.createNewEntry(
                on: targetDate,
                inJournal: mobileNewEntryJournalID
            )
            guard opened else {
                mobileNewEntryFailureMessage = model.statusMessage
                return
            }
            showingMobileNewEntryDatePicker = false
            mobileEditorAutofocus = true
            mobileEditorInitialSheet = nil
            mobileEditorInitialSnippet = nil
            mobileEditorPresentationOffset = 0
            selectedTab = .editor
        }
    }
    #endif
}

#if os(macOS)
private struct MacAllEntriesOverview: View {
    @Environment(JournalAppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.stack.fill")
                .font(.system(size: 48, weight: .medium))
                .foregroundStyle(.secondary)
            Text("All Entries")
                .font(.title.bold())
            Text(dateRangeLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 0) {
                metric(title: "ENTRIES", value: model.entries.count)
                Divider().frame(height: 38)
                metric(title: "MEDIA", value: mediaCount)
                Divider().frame(height: 38)
                metric(title: "DAYS", value: dayCount)
            }
            .frame(maxWidth: 430)
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        #if UI_TEST_SUPPORT
        .overlay(alignment: .topLeading) {
            Text(
                model.statusMessage.isEmpty
                    ? "No status message"
                    : model.statusMessage
            )
            .frame(width: 1, height: 1)
            .clipped()
            .accessibilityIdentifier("mac-ui-test-status-message")
        }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mac-all-entries-overview")
    }

    private func metric(title: String, value: Int) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value.formatted())
                .font(.headline)
        }
        .frame(maxWidth: .infinity)
    }

    private var mediaCount: Int {
        model.entries.reduce(0) {
            $0 + $1.sidebarMediaSummary.totalMediaCount
        }
    }

    private var dayCount: Int {
        Set(model.entries.map(\.dateString)).count
    }

    private var dateRangeLabel: String {
        guard let newest = model.entries.map(\.date).max(),
              let oldest = model.entries.map(\.date).min()
        else { return "Your journal overview" }
        return "\(oldest.formatted(.dateTime.year()))–\(newest.formatted(.dateTime.year()))"
    }
}
#endif

/// Keeps the journal safety answer (issue #4) fresh while the app is in
/// front and right after saves.
private struct JournalSafetyMonitoring: ViewModifier {
    var model: JournalAppModel
    var scenePhase: ScenePhase

    func body(content: Content) -> some View {
        content
            .task {
                model.startJournalSafetyMonitoring()
            }
            .onChange(of: model.lastSavedAt) { _, _ in
                Task { await model.refreshJournalSafetyScan() }
            }
            #if os(iOS)
            // From the start, so a launch into background watches nothing.
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                model.setICloudWatchingSuspended(newPhase == .background)
            }
            #endif
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .background:
                    model.stopJournalSafetyMonitoring()
                    // Next launch paints this immediately instead of waiting
                    // for iCloud to stream every entry again.
                    model.persistStreamedStartupSnapshotIfChanged()
                case .active:
                    model.startJournalSafetyMonitoring()
                default:
                    break
                }
            }
    }
}

#if os(iOS)
private extension View {
    /// A kept-alive tab that is not showing stays out of touch and VoiceOver.
    func tabVisibility(_ isVisible: Bool) -> some View {
        opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
            .zIndex(isVisible ? 1 : 0)
    }
}

/// Requests from elsewhere in the app that change the tab or open an entry.
private struct MobileTabRouting: ViewModifier {
    @Bindable var router: FootprintRouter
    var isEditing: Bool
    var showFootprint: () -> Void
    var openEntry: (JournalEntry) -> Void

    func body(content: Content) -> some View {
        content
            // An open editor saves and closes before the tab changes.
            .onChange(of: router.isPresented, initial: true) { consume() }
            .onChange(of: isEditing) { consume() }
            .onChange(of: router.entryToOpen?.id) {
                guard let entry = router.entryToOpen else { return }
                router.entryToOpen = nil
                openEntry(entry)
            }
    }

    private func consume() {
        guard router.isPresented, !isEditing else { return }
        router.isPresented = false
        showFootprint()
    }
}
#endif

extension View {
    @ViewBuilder
    func settingsSheetSizing() -> some View {
        #if os(macOS)
        self.frame(minWidth: 560, minHeight: 440)
        #else
        self
            .presentationDetents([.large])
            .presentationDragIndicator(.hidden)
            .presentationBackground(Color(uiColor: .systemGroupedBackground))
        #endif
    }

    @ViewBuilder
    func mediaPickerSheetSizing() -> some View {
        #if os(macOS)
        self.frame(minWidth: 860, idealWidth: 980, minHeight: 680, idealHeight: 760)
        #else
        self.presentationDetents([.large])
        #endif
    }
}


private extension Text {
    func entryTagChipStyle(isSelected: Bool) -> some View {
        self
            .font(.caption.weight(.medium))
            .foregroundStyle(isSelected ? Color.white : Color.secondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                isSelected ? Color.accentColor : Color.secondary.opacity(0.12),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? Color.clear : Color.secondary.opacity(0.2))
            )
    }
}

#if os(macOS)
enum MacJournalChromeMetrics {
    static let railWidth: CGFloat = 164
    static let timelineWidth: CGFloat = 294
    static let dividerWidth: CGFloat = 1
    static let sidebarWidth: CGFloat = railWidth + timelineWidth + dividerWidth
}












#endif









#if os(iOS)























#endif



enum JournalMediaDensity {
    static let sidebarRowSpacing: CGFloat = 0
    static let sidebarRowInset: CGFloat = 0.04
    static let sidebarCardSpacing: CGFloat = 0.05
    static let sidebarSidePadding: CGFloat = 0.22
    static let sidebarPhotoCardHeight: CGFloat = 50
    static let sidebarPhotoCardHeightDense: CGFloat = 30
    static let sidebarCollageSpacing: CGFloat = 0.04
    static let sidebarCollageSideWidth: CGFloat = 25
    static let sidebarBadgeWidth: CGFloat = 30
    static let inlineMediaStripSpacing: CGFloat = 0.03
    static let inlineMediaStripTile: CGFloat = 10
    static let inlineMediaRailSpacing: CGFloat = 0.03
    static let inlineMediaRailTile: CGFloat = 33
    static let mediaStripSpacing: CGFloat = 0.025
    static let mediaStripTile: CGFloat = 46
    static let mediaStripTileDense: CGFloat = 22
    static let mediaGridMinimum: CGFloat = 50
    static let mediaGridTile: CGFloat = 64
    static let mediaGridSpacing: CGFloat = 1.3
    static let mediaActionBadgeSize: CGFloat = 4.2
    static let mediaActionButtonSize: CGFloat = 8.8
    static let macHeaderPadding: CGFloat = 4.2
    static let dayContentPadding: CGFloat = 0.48
    static let detailSectionGap: CGFloat = 0.48
    static let cardPaddingSmall: CGFloat = 0.5
    static let cardPaddingMedium: CGFloat = 1.2
    static let sidebarTopPadding: CGFloat = 0.08
    static let sidebarHorizontalPadding: CGFloat = 0.58
    static let tagChipSpacing: CGFloat = 1.0
    static let cardCornerRadius: CGFloat = 2.8
}




extension View {
    @ViewBuilder
    func journalPillButton(isEnabled: Bool = true) -> some View {
        if isEnabled {
            self
                .padding(.horizontal, JournalMediaDensity.cardPaddingSmall)
                .padding(.vertical, 1.3)
                .background(
                    Capsule()
                        .fill(Color.secondary.opacity(0.08))
                )
                .overlay(
                    Capsule()
                        .stroke(Color.secondary.opacity(0.16), lineWidth: 0.55)
                )
                .foregroundStyle(.secondary)
        } else {
            self
                .padding(.horizontal, JournalMediaDensity.cardPaddingSmall)
                .padding(.vertical, 1.3)
                .background(
                    Capsule()
                        .fill(Color.secondary.opacity(0.04))
                )
                .overlay(
                    Capsule()
                        .stroke(Color.secondary.opacity(0.12), lineWidth: 0.5)
                )
                .foregroundStyle(.secondary.opacity(0.55))
        }
    }
}

private extension View {
    @ViewBuilder
    func journalSidebarRowSelection(isSelected: Bool) -> some View {
        self
            .background(
                isSelected ? Color.accentColor.opacity(0.025) : Color.clear,
                in: RoundedRectangle(cornerRadius: 3.2)
            )
            .overlay(
                isSelected
                    ? RoundedRectangle(cornerRadius: 3.2)
                        .stroke(Color.accentColor.opacity(0.05), lineWidth: 0.15)
                    : nil
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.45))
                        .frame(width: 1.2)
                        .padding(.vertical, 1.4)
                }
            }
    }
}

private extension View {
    @ViewBuilder
    func journalPanel(opacity: Double = 0.08, stroke: Bool = true) -> some View {
        self
            .overlay {
                if stroke {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(opacity), lineWidth: 0.2)
                }
            }
    }
}

private extension View {
    func journalSidebarListRow() -> some View {
        self
            .padding(.vertical, 0.28)
            .listRowInsets(
                EdgeInsets(
                    top: 0,
                    leading: JournalMediaDensity.sidebarSidePadding,
                    bottom: 0,
                    trailing: JournalMediaDensity.sidebarSidePadding
                )
            )
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

























#if os(iOS)
#endif
















































extension Image {
    func mediaTileActionStyle() -> some View {
        self
            .font(.system(size: JournalMediaDensity.mediaActionBadgeSize, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: JournalMediaDensity.mediaActionButtonSize, height: JournalMediaDensity.mediaActionButtonSize)
            .background(.black.opacity(0.58), in: Circle())
    }
}








extension Array where Element == MediaRef {
    func sorted(using sort: MediaInboxSort) -> [MediaRef] {
        sorted { lhs, rhs in
            switch sort {
            case .oldest:
                return Self.compareChronologically(lhs, rhs, ascending: true)
            case .newest:
                return Self.compareChronologically(lhs, rhs, ascending: false)
            case .videosFirst:
                return Self.compareByMediaType(lhs, rhs, preferred: .video)
                    ?? Self.compareChronologically(lhs, rhs, ascending: true)
            case .photosFirst:
                return Self.compareByMediaType(lhs, rhs, preferred: .photo)
                    ?? Self.compareChronologically(lhs, rhs, ascending: true)
            }
        }
    }

    private static func compareByMediaType(_ lhs: MediaRef, _ rhs: MediaRef, preferred: JournalMediaType) -> Bool? {
        let lhsPreferred = lhs.mediaType == preferred
        let rhsPreferred = rhs.mediaType == preferred
        if lhsPreferred != rhsPreferred { return lhsPreferred }
        return nil
    }

    private static func compareChronologically(_ lhs: MediaRef, _ rhs: MediaRef, ascending: Bool) -> Bool {
        switch (lhs.creationDate, rhs.creationDate) {
        case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
            return ascending ? lhsDate < rhsDate : lhsDate > rhsDate
        case (.some, nil):
            return true
        case (nil, .some):
            return false
        default:
            return (lhs.filename ?? lhs.stableKey) < (rhs.filename ?? rhs.stableKey)
        }
    }
}

extension MediaRef {
    var mediaTypeSymbol: String {
        switch mediaType {
        case .photo:
            return "photo"
        case .video:
            return "video"
        case .unknown:
            return "doc"
        }
    }

    func secondaryMetadataLine(locationTitle: String?) -> String? {
        var parts: [String] = [sourceLabel]
        if let fileSize = externalFileSize, fileSize > 0 {
            parts.append(Self.format(bytes: fileSize))
        }
        if let creationDate {
            parts.append(creationDate.formatted(date: .omitted, time: .shortened))
        }
        if let locationTitle, !locationTitle.isEmpty {
            parts.append(locationTitle)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    func journalSummaryLine(locationTitle: String?) -> String {
        var parts: [String] = [mediaTypeTitle]
        if let filename, !filename.isEmpty {
            parts.append(filename)
        }
        if let creationDate {
            parts.append(creationDate.formatted(date: .omitted, time: .shortened))
        }
        if mediaType == .video, let duration, duration > 0 {
            parts.append(Self.format(duration: duration))
        }
        if let size = pixelSizeLabel {
            parts.append(size)
        }
        if let locationTitle, !locationTitle.isEmpty {
            parts.append(locationTitle)
        }
        parts.append(sourceLabel)
        return parts.joined(separator: " - ")
    }

    var sourceBadgeSymbol: String {
        if externalPath != nil {
            return "externaldrive"
        }
        if localIdentifier != nil || cloudIdentifier != nil {
            return "photo.on.rectangle"
        }
        return "doc"
    }


    private var mediaTypeTitle: String {
        switch mediaType {
        case .photo:
            return "Photo"
        case .video:
            return "Video"
        case .unknown:
            return "Media"
        }
    }

    var sourceLabel: String {
        if externalPath != nil {
            return "External"
        }
        if localIdentifier != nil || cloudIdentifier != nil {
            return "Photos"
        }
        return "File"
    }

    private var pixelSizeLabel: String? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        return "\(pixelWidth)x\(pixelHeight)"
    }

    private static func format(duration: TimeInterval) -> String {
        let totalSeconds = max(0, Int(duration.rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes >= 60 {
            let hours = minutes / 60
            let remainingMinutes = minutes % 60
            return "\(hours)h \(remainingMinutes)m"
        }
        return "\(minutes):\(String(format: "%02d", seconds))"
    }

    private static func format(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}




extension View {
    @ViewBuilder
    func mediaPreviewPresenter(
        presentation: Binding<MountedMediaPreviewPresentation?>,
        model: JournalAppModel
    ) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: presentation) { item in
            MediaPreviewView(
                ref: item.ref,
                entryContext: item.entryContext
            )
                .environment(model)
        }
        #else
        self.sheet(item: presentation) { item in
            MediaPreviewView(
                ref: item.ref,
                entryContext: item.entryContext
            )
                .environment(model)
        }
        #endif
    }
}


/// Shows `JournalAppModel.userNotice` as a short toast. Apply it to every
/// root that can cover the main window (the app root and each sheet), since
/// a sheet hides an overlay on the view beneath it.
private struct UserNoticeOverlay: ViewModifier {
    let model: JournalAppModel

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let text = model.userNotice {
                    Text(text)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.black.opacity(0.85)))
                        .padding(.horizontal, 24)
                        // Above the floating tab bar and its + button.
                        .padding(.bottom, 150)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("app-user-notice")
                }
            }
            .animation(.easeInOut(duration: 0.2), value: model.userNotice)
    }
}

extension View {
    func userNoticeOverlay(_ model: JournalAppModel) -> some View {
        modifier(UserNoticeOverlay(model: model))
    }
}
