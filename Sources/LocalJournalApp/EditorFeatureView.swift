import Foundation
import LocalJournalCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(iOS)
@MainActor
private final class DraftBackgroundSaveCoordinator: Sendable {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var task: Task<Void, Never>?
    private var auxiliaryTasks: [UUID: Task<Void, Never>] = [:]
    private var expirationAction: (@MainActor @Sendable () -> Void)?
    private var endAction: (@MainActor @Sendable () -> Void)?
    private var primaryOperationCompleted = false
    private var didEnd = false

    func start(
        operation: @escaping @MainActor @Sendable () async -> Void,
        onExpiration: @escaping @MainActor @Sendable () -> Void,
        onEnd: @escaping @MainActor @Sendable () -> Void
    ) {
        guard task == nil, identifier == .invalid, !didEnd else { return }
        expirationAction = onExpiration
        endAction = onEnd
        identifier = UIApplication.shared.beginBackgroundTask(
            withName: "Save LocalJournal draft"
        ) { [weak self] in
            Task { @MainActor in
                self?.expire()
            }
        }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            await operation()
            self.primaryOperationCompleted = true
            self.task = nil
            self.endIfComplete()
        }
    }

    /// Runs recovery-only work immediately under the same iOS background-task
    /// lease while the primary canonical save is suspended. The coordinator
    /// does not end its lease until every admitted recovery task completes.
    @discardableResult
    func startAuxiliary(
        _ operation: @escaping @MainActor @Sendable () async -> Void
    ) -> Bool {
        guard !didEnd, identifier != .invalid else { return false }
        let operationID = UUID()
        auxiliaryTasks[operationID] = Task { @MainActor [weak self] in
            guard let self else { return }
            await operation()
            self.auxiliaryOperationCompleted(operationID)
        }
        return true
    }

    func cancel() {
        task?.cancel()
        auxiliaryTasks.values.forEach { $0.cancel() }
        auxiliaryTasks.removeAll()
        endOnce()
    }

    private func expire() {
        expirationAction?()
        task?.cancel()
        auxiliaryTasks.values.forEach { $0.cancel() }
        auxiliaryTasks.removeAll()
        endOnce()
    }

    private func auxiliaryOperationCompleted(_ operationID: UUID) {
        auxiliaryTasks.removeValue(forKey: operationID)
        endIfComplete()
    }

    private func endIfComplete() {
        guard primaryOperationCompleted, auxiliaryTasks.isEmpty else { return }
        endOnce()
    }

    private func endOnce() {
        guard !didEnd else { return }
        didEnd = true
        let identifierToEnd = identifier
        identifier = .invalid
        expirationAction = nil
        task = nil
        auxiliaryTasks.removeAll()
        if identifierToEnd != .invalid {
            UIApplication.shared.endBackgroundTask(identifierToEnd)
        }
        let action = endAction
        endAction = nil
        action?()
    }
}
#endif

#if os(iOS)
/// Observe the ScrollView's existing native pan recognizer. Adding a second
/// SwiftUI drag recognizer made ordinary scrolling compete with pull-to-close,
/// which was especially visible while iCloud was publishing entry updates.
private struct EditorNativeScrollOffsetObserver: UIViewRepresentable {
    var isPullToCloseEnabled: Bool
    var onPullToCloseProgress: @MainActor (CGFloat) -> Void
    var onPullToCloseEnd: @MainActor (_ translation: CGFloat, _ velocity: CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isPullToCloseEnabled: isPullToCloseEnabled,
            onPullToCloseProgress: onPullToCloseProgress,
            onPullToCloseEnd: onPullToCloseEnd
        )
    }

    func makeUIView(context: Context) -> HierarchyProbeView {
        let view = HierarchyProbeView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: HierarchyProbeView, context: Context) {
        context.coordinator.isPullToCloseEnabled = isPullToCloseEnabled
        context.coordinator.onPullToCloseProgress = onPullToCloseProgress
        context.coordinator.onPullToCloseEnd = onPullToCloseEnd
        context.coordinator.attach(toAncestorOf: uiView)
    }

    static func dismantleUIView(
        _ uiView: HierarchyProbeView,
        coordinator: Coordinator
    ) {
        coordinator.detach()
    }

    final class HierarchyProbeView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            coordinator?.attach(toAncestorOf: self)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.attach(toAncestorOf: self)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var isPullToCloseEnabled: Bool
        var onPullToCloseProgress: @MainActor (CGFloat) -> Void
        var onPullToCloseEnd: @MainActor (_ translation: CGFloat, _ velocity: CGFloat) -> Void
        private weak var observedScrollView: UIScrollView?
        private var beganAtTop = false

        init(
            isPullToCloseEnabled: Bool,
            onPullToCloseProgress: @escaping @MainActor (CGFloat) -> Void,
            onPullToCloseEnd: @escaping @MainActor (_ translation: CGFloat, _ velocity: CGFloat) -> Void
        ) {
            self.isPullToCloseEnabled = isPullToCloseEnabled
            self.onPullToCloseProgress = onPullToCloseProgress
            self.onPullToCloseEnd = onPullToCloseEnd
        }

        func attach(toAncestorOf view: UIView) {
            var ancestor = view.superview
            while let current = ancestor, !(current is UIScrollView) {
                ancestor = current.superview
            }
            guard let scrollView = ancestor as? UIScrollView,
                  scrollView !== observedScrollView else { return }
            detach()
            observedScrollView = scrollView
            scrollView.panGestureRecognizer.addTarget(
                self,
                action: #selector(handlePan(_:))
            )
        }

        func detach() {
            observedScrollView?.panGestureRecognizer.removeTarget(
                self,
                action: #selector(handlePan(_:))
            )
            observedScrollView = nil
            beganAtTop = false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let scrollView = observedScrollView else { return }
            switch pan.state {
            case .began:
                let distanceFromTop = max(
                    scrollView.contentOffset.y
                        + scrollView.adjustedContentInset.top,
                    0
                )
                beganAtTop = isPullToCloseEnabled && distanceFromTop <= 2

            case .changed:
                guard beganAtTop else { return }
                let translation = pan.translation(in: scrollView)
                let isMostlyVertical = abs(translation.x)
                    <= max(translation.y * 0.65, 18)
                guard translation.y > 0, isMostlyVertical else {
                    beganAtTop = false
                    onPullToCloseProgress(0)
                    return
                }
                // Once the gesture is admitted as dismissal, keep the native
                // scroll content pinned at its top boundary. Otherwise UIKit's
                // rubber-band and the editor's presentation offset both move,
                // making the body travel roughly twice as far as the header.
                scrollView.contentOffset.y = -scrollView.adjustedContentInset.top
                onPullToCloseProgress(translation.y)

            case .ended:
                guard beganAtTop else { return }
                let translation = pan.translation(in: scrollView)
                let velocity = pan.velocity(in: scrollView)
                beganAtTop = false
                onPullToCloseEnd(translation.y, velocity.y)

            case .cancelled, .failed:
                guard beganAtTop else { return }
                beganAtTop = false
                onPullToCloseEnd(0, 0)

            case .possible:
                break

            @unknown default:
                beganAtTop = false
                onPullToCloseEnd(0, 0)
            }
        }
    }
}
#endif

/// Reference identity lets UIKit-held bindings observe an in-place generation
/// rebind while a later entry/root load can replace the fence and leave
/// callbacks from the old native control stale.
private final class MountedEditorDraftMutationFence {
    var rootID: JournalRootID?
    var rootSessionGeneration: UInt64

    init(rootID: JournalRootID? = nil, rootSessionGeneration: UInt64 = 0) {
        self.rootID = rootID
        self.rootSessionGeneration = rootSessionGeneration
    }

    func rebind(rootID: JournalRootID?, rootSessionGeneration: UInt64) {
        self.rootID = rootID
        self.rootSessionGeneration = rootSessionGeneration
    }

}

struct DayDetailView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onClose: (() -> Void)? = nil
    @Binding private var editorPresentationOffset: CGFloat
    var autofocusBodyOnAppear = false
    var initialSheet: DayDetailSheet?
    var initialSnippet: String? = nil
    var onConsumeInitialSnippet: (() -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil

    init(
        onClose: (() -> Void)? = nil,
        editorPresentationOffset: Binding<CGFloat> = .constant(0),
        autofocusBodyOnAppear: Bool = false,
        initialSheet: DayDetailSheet? = nil,
        initialSnippet: String? = nil,
        onConsumeInitialSnippet: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        showNewEntryOnAppear: Bool = false
    ) {
        self.onClose = onClose
        _editorPresentationOffset = editorPresentationOffset
        self.autofocusBodyOnAppear = autofocusBodyOnAppear
        self.initialSheet = initialSheet
        self.initialSnippet = initialSnippet
        self.onConsumeInitialSnippet = onConsumeInitialSnippet
        self.onOpenSettings = onOpenSettings
        _showingNewEntryDatePicker = State(
            initialValue: showNewEntryOnAppear
        )
    }
    @State private var draftTitle = ""
    @State private var draft = ""
    @State private var todayPromptSkips = 0
    @AppStorage(DayDetailView.todayPromptHiddenDayKey) private var todayPromptHiddenDay = ""
    @State private var draftDate = Calendar.current.startOfDay(for: Date())
    @State private var loadedDraftTitle = ""
    @State private var loadedDraftBody = ""
    @State private var loadedDraftEntryID = ""
    @State private var loadedDraftVersion: VersionedEntry?
    @State private var draftLogicalEntryID = EntryID()
    @State private var loadedDraftRootID: JournalRootID?
    @State private var loadedDraftRootSessionGeneration: UInt64 = 0
    @State private var mountedDraftMutationFence =
        MountedEditorDraftMutationFence()
    @State private var loadedDraftInstanceID = UUID()
    @State private var pendingDraftLogicalID: EntryID?
    @State private var pendingDraftOperationID: UUID?
    @State private var pendingDraftSnapshot: DraftSnapshot?
    @State private var pendingDraftSaveKind: PendingDraftSaveKind = .canonical
    @State private var conflictCopyURL: URL?
    @State private var conflictCopyBaseVersion: VersionedEntry?
    @State private var showingReloadConfirmation = false
    @State private var mediaPreviewPresentation: MountedMediaPreviewPresentation?
    @State private var autosaveTask: Task<Void, Never>?
    @State private var draftRecoveryTask: Task<Void, Never>?
    @State private var draftRecoveryGeneration: UInt64 = 0
    @State private var durableDraftRecoveryGeneration: UInt64 = 0
    @State private var draftRecoveryUpdatedAt = Date.distantPast
    @State private var recoveryCandidate: JournalDraftRecoveryRecord?
    @State private var forceRecoveredDraftConflictCopy = false
    @State private var isApplyingDraftRecovery = false
    @State private var didDiscardDraftRecoveryFloorForUITest = false
    @State private var activeDraftSave: DraftSaveFlight?
    @State private var queuedDraftSave: QueuedDraftSave?
    #if os(iOS)
    @State private var backgroundDraftSaveCoordinator: DraftBackgroundSaveCoordinator?
    #endif
    @State private var isClosing = false
    @State private var draftSaveState: DraftSaveState = .clean
    @State private var activeSheet: DayDetailSheet?
    @State private var activeSheetOrigin: PendingEditorSheetOrigin?
    @State private var isMediaMutationInFlight = false
    @State private var selectingJournalRoot = false
    @State private var pendingMoveToTrashConfirmation: PendingEditorTrashMove?
    @State private var pendingPermanentDeleteTarget: MountedEntryLifecycleTarget?
    #if UI_TEST_SUPPORT
    @State private var copiedMarkdownProbe: String?
    @State private var staleDraftBodyInputBindingForUITest: Binding<String>?
    @State private var staleDraftBodyValueForUITest = ""
    #endif
    @State private var showingDateEditor = false
    @State private var pendingEntryDate = Calendar.current.startOfDay(for: Date())
    @State private var pendingDateEditorAction: PendingEditorDateAction?
    @State private var showingNewEntryDatePicker = false
    @State private var newEntryDate = Calendar.current.startOfDay(for: Date())
    @State private var isCreatingNewEntry = false
    @State private var newEntryFailureMessage: String?
    @State private var didApplyInitialPresentation = false
    @FocusState private var focusedEditorField: EditorFocusField?
    #if os(iOS)
    @State private var editorViewportHeight: CGFloat = 0
    #endif

    private var editorBaseView: some View {
        VStack(spacing: 0) {
            header
            if model.isShowingTrash && !model.hasSelectedTrashEntry {
                TrashEmptyDetailState()
            } else if model.shouldShowSetupPanel && !model.isShowingTrash {
                JournalFolderRecoveryDetailView(
                    statusTitle: model.hasEntryLoadAccessIssue ? "Choose Journal Folder" : "Journal Folder Needed",
                    statusDetail: model.entryLoadError ?? model.journalFolderHealth.detail,
                    folderPath: model.store.rootURL.path,
                    onChooseFolder: {
                        chooseJournalRootFolder()
                    },
                    onRetry: {
                        Task {
                            await model.reloadAll()
                            await model.select(date: model.selectedDate)
                        }
                    }
                )
            } else if model.isSelectedTimelineCatalogPlaceholder {
                ICloudEntryDownloadDetailState(date: model.selectedEntry.date)
                    .task(id: model.selectedEntry.id) {
                        model.requestTimelinePlaceholderDownload(
                            model.selectedEntry
                        )
                    }
            } else if model.isShowingTodayMemories {
                MacTodayMemoryDetailView(
                    anchorDate: model.selectedDate,
                    sections: model.filteredEntrySections,
                    points: model.filteredMapPoints,
                    onSelectEntry: { entry in
                        Task { await model.selectMemoryEntry(entry, anchorDate: model.selectedDate) }
                    }
                )
            } else {
                entryStoryPage {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            #if os(iOS)
                            EditorNativeScrollOffsetObserver(
                                isPullToCloseEnabled: onClose != nil
                                    && !isClosing
                                    && activeSheet == nil
                                    && mediaPreviewPresentation == nil
                                    && focusedEditorField == nil,
                                onPullToCloseProgress: { offset in
                                    editorPresentationOffset =
                                        resistedPullToCloseOffset(offset)
                                },
                                onPullToCloseEnd: { translation, velocity in
                                    let projected = translation
                                        + max(velocity, 0) * 0.16
                                    let threshold = min(
                                        max(editorViewportHeight * 0.16, 108),
                                        168
                                    )
                                    if projected >= threshold {
                                        closeEditorAfterSaving(
                                            downwardVelocity: velocity
                                        )
                                    } else {
                                        resetPullToClose(animated: true)
                                    }
                                }
                            )
                            .frame(width: 1, height: 1)
                            .padding(.bottom, -1)
                            #endif
                            let bodyMediaRefs = model.visibleDayMedia
                            let bodyIsEmpty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            #if os(iOS)
                            if !model.isShowingTrash {
                                // The same safety answer as the list header,
                                // narrowed to this entry when it was written
                                // before iCloud was ready (issue #4).
                                JournalSafetyStatusButton(
                                    scope: .editor(model.selectedFirstInstallDraftID),
                                    openEntrySave: draftSaveState.journalSafetySaveState,
                                    accessibilityIdentifier: "entry-sync-status-button"
                                )
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.top, 6)
                            }
                            #endif
                            #if os(macOS)
                            if !model.isShowingTrash
                                && !model.isEditingFirstInstallDraft
                                && !model.canMutateJournal {
                                let isWaitingForICloud = model.isUpdatingProductionAccess
                                    || model.isProductionAccessWaitingForICloud
                                EditingSafetyReadOnlyNotice(
                                    title: isWaitingForICloud
                                        ? "Finishing iCloud sync…"
                                        : "Journal needs attention",
                                    detail: isWaitingForICloud
                                        ? "You can edit now. Changes are protected on this device and upload automatically after the small writing-safety metadata finishes downloading."
                                        : model.productionAccessSnapshot?.blockers
                                            .first?.plainMessage,
                                    isWaiting: isWaitingForICloud,
                                    onOpenSettings: isWaitingForICloud
                                        ? nil
                                        : onOpenSettings
                                )
                                .padding(.top, 18)
                                .padding(.bottom, 2)
                            }
                            #endif
                            if !model.isShowingTrash,
                               !model.isEditingFirstInstallDraft,
                               model.canMutateJournal,
                               let hold = model.selectedEntryHold {
                                // Only this entry waits; every other entry
                                // keeps saving to iCloud.
                                EditingSafetyReadOnlyNotice(
                                    title: hold.editorTitle,
                                    detail: hold.editorDetail,
                                    isWaiting: hold == .arriving,
                                    onOpenSettings: hold == .branchConflict
                                        ? onOpenSettings
                                        : nil
                                )
                                .padding(.top, 18)
                                .padding(.bottom, 2)
                            }
                            JournalTitleEditorField(
                                text: draftTitleInputBinding,
                                focusedField: $focusedEditorField,
                                isDisabled: model.isShowingTrash || !model.canEditSelectedEntry
                            )
                            .padding(.top, 22)
                            .padding(.bottom, 6)

                            if showsTodayPrompt(bodyIsEmpty: bodyIsEmpty) {
                                TodayPromptCard(
                                    prompt: todayPrompt,
                                    onAnswer: {
                                        insertSnippet(todayPrompt.snippet)
                                    },
                                    onAnother: {
                                        todayPromptSkips += 1
                                    },
                                    onHide: {
                                        todayPromptHiddenDay = DateFormatting
                                            .dayString(from: model.selectedDate)
                                    }
                                )
                                .padding(.vertical, 6)
                                .transition(.opacity)
                            }

                            let dayMediaScanState = model.isShowingTrash
                                ? DayMediaScanState.idle
                                : model.selectedDayMediaScanState
                            // A scan placeholder holds the media strip's place
                            // so the body does not jump when thumbnails land.
                            let reservesMediaArea = !bodyMediaRefs.isEmpty
                                || dayMediaScanState != .idle
                            JournalBodyEditorField(
                                text: draftBodyInputBinding,
                                focusedField: $focusedEditorField,
                                showsPlaceholder: !model.isShowingTrash,
                                minHeight: editorBodyMinHeight(hasMedia: reservesMediaArea, isBodyEmpty: bodyIsEmpty),
                                lineLimit: editorBodyLineLimit(hasMedia: reservesMediaArea, isBodyEmpty: bodyIsEmpty),
                                isDisabled: model.isShowingTrash || !model.canEditSelectedEntry
                            )

                            if !bodyMediaRefs.isEmpty {
                                EntryBodyMediaBlock(
                                    refs: bodyMediaRefs,
                                    allowsEditing: !model.isShowingTrash,
                                    isRemovalAvailable: model.canMutateSelectedEntryMedia,
                                    onPreview: { ref in
                                        presentMediaPreview(ref)
                                    },
                                    onRemove: { ref in
                                        // The remove control stays in
                                        // place; while writing is still starting
                                        // the photo is hidden at once and removed
                                        // when it is ready.
                                        model.requestMediaRemoval(ref)
                                    }
                                )
                                .id(model.selectedEntry.id)
                                .padding(.top, 12)
                                .transition(.opacity)

                                Color.clear
                                    .frame(height: 22)
                            } else if dayMediaScanState != .idle {
                                DayMediaScanStatusView(
                                    state: dayMediaScanState,
                                    onRetry: { model.refreshSelectedMedia() },
                                    onOpenSettings: { PlatformOpen.openPhotoSettings() }
                                )
                                .padding(.top, 12)
                                .transition(.opacity)

                                Color.clear
                                    .frame(height: 22)
                            }

                            #if os(iOS)
                            if !model.isShowingTrash {
                                EditorFootprintSection(date: model.selectedDate)
                                    .padding(.top, 12)
                            }
                            #endif

                            if let recoveryCandidate {
                                DraftRecoveryNotice(
                                    entryLabel: draftRecoveryLabel(
                                        for: recoveryCandidate
                                    ),
                                    updatedAt: recoveryCandidate.updatedAt,
                                    onRestoreAsCopy: {
                                        restoreRecoveryCandidateAsConflictCopy()
                                    },
                                    onDiscard: {
                                        discardRecoveryCandidate()
                                    }
                                )
                            }

                            if case .failed(let message) = model.draftRecoveryHealth {
                                DraftRecoveryUnavailableNotice(message: message)
                            } else if case .requiresRestart(let message) = model.draftRecoveryHealth {
                                DraftRecoveryUnavailableNotice(message: message)
                            }

                            if let conflictCopyURL {
                                ConflictDraftNotice(
                                    fileName: conflictCopyURL.lastPathComponent,
                                    shareURL: conflictCopyURL,
                                    onReveal: canRevealConflictCopy ? { revealConflictCopy(conflictCopyURL) } : nil,
                                    onReload: {
                                        showingReloadConfirmation = true
                                    }
                                )
                            }

                        }
                        .frame(maxWidth: editorContentMaxWidth, alignment: .leading)
                        .padding(.horizontal, editorContentHorizontalPadding)
                        .padding(.bottom, 24)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    #if os(iOS)
                    .scrollDismissesKeyboard(.interactively)
                    .accessibilityIdentifier("entry-story-scroll")
                    #endif
                    if model.isShowingTrash {
                        TrashPreviewFooterView(
                            locationTitle: model.displayLocationTitle(for: model.selectedEntry),
                            onRestore: {
                                let target = mountedLifecycleTarget
                                Task { await model.restoreMountedEntryFromTrash(target) }
                            },
                            onDelete: {
                                pendingPermanentDeleteTarget = mountedLifecycleTarget
                            }
                        )
                        .disabled(!model.canMutateTrashEntry(model.selectedEntry))
                    }
                    #if os(macOS)
                    if !model.isShowingTrash {
                        EntryCanvasFooterView(
                            locationTitle: model.displayLocationTitle(for: model.selectedEntry),
                            saveState: draftSaveState,
                            statusMessage: model.statusMessage,
                            lastSavedAt: model.lastSavedAt,
                            mediaCount: model.visibleDayMedia.count,
                            removedMediaCount: model.selectedEntry.sidecar.hiddenMedia.count,
                            allowsEntryTools: model.canEditSelectedEntry,
                            allowsMediaEditing: model.canMutateSelectedEntryMedia,
                            allowsTextEditing: model.canEditSelectedEntry,
                            onShowEntryTools: {
                                presentSheet(.entryTools)
                            },
                            onShowMediaTools: {
                                presentSheet(.mediaTools)
                            },
                            onApplyFormatting: { action in
                                applyTextFormatting(action)
                            }
                        )
                    }
                    #endif
                }
            }
        }
        .allowsHitTesting(!isClosing)
        #if UI_TEST_SUPPORT
        .overlay(alignment: .topLeading) {
            if ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE"
            ] == "1" {
                Text(draftSaveState.displayText(lastSavedAt: model.lastSavedAt))
                    .frame(width: 1, height: 1)
                    .clipped()
                    .accessibilityIdentifier("ui-test-editor-save-state")
            }
            if model.shouldExposeUITestRootCloseTimeoutControl {
                Text(uiTestEditorLifecycleState)
                    .frame(width: 1, height: 1)
                    .clipped()
                    .accessibilityIdentifier("ui-test-editor-lifecycle-state")
            }
            if model.isUITestPendingTerminalBarrierWaiting {
                Text("Waiting")
                    .frame(width: 1, height: 1)
                    .clipped()
                    .accessibilityIdentifier(
                        "ui-test-pending-terminal-barrier-waiting"
                    )
            }
        }
        .overlay(alignment: .topLeading) {
            if ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_SYSTEM_ACTION_PROBE"
            ] == "1",
               let copiedMarkdownProbe {
                Text(copiedMarkdownProbe)
                    .frame(width: 1, height: 1)
                    .clipped()
                    .accessibilityIdentifier("ui-test-copied-markdown")
            }
        }
        #endif
        #if os(iOS)
        .background(Color(uiColor: .systemBackground))
        .background(
            Color(red: 0.15, green: 0.18, blue: 0.20)
                .ignoresSafeArea(edges: .top)
        )
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .mediaPreviewPresenter(
            presentation: $mediaPreviewPresentation,
            model: model
        )
        .fileImporter(
            isPresented: $selectingJournalRoot,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                switchJournalRoot(to: url)
            }
        }
        .sheet(item: activeSheetBinding, content: activeSheetContent)
    }

    private var editorLifecycleView: some View {
        editorBaseView
        .onAppear {
            model.setEditorInteractionActive(true)
            loadDraftFromSelectedEntry()
            applyInitialPresentationIfNeeded()
        }
        .task(id: "\(loadedDraftEntryID)|\(model.canEditSelectedEntry)|\(FootprintRouter.shared.draftRequest != nil)") {
            guard FootprintRouter.shared.draftRequest != nil, model.canEditSelectedEntry else { return }
            // The footprint screen is still closing.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, model.canEditSelectedEntry,
                  FootprintRouter.shared.takeDraftRequest(for: draftDate) else { return }
            presentSheet(.aiDraft)
        }
        .task(id: "\(loadedDraftEntryID)|\(model.canEditSelectedEntry)|\(FootprintRouter.shared.insertRequest != nil)") {
            guard FootprintRouter.shared.insertRequest != nil, model.canEditSelectedEntry else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, model.canEditSelectedEntry,
                  let text = FootprintRouter.shared.takeInsertRequest(for: draftDate) else { return }
            Analytics.shared.log(draft.isEmpty ? .entryCreated(source: .aiDraft) : .entryEdited(source: .aiDraft))
            insertSnippet(text)
            saveDraft(quiet: true)
        }
        .onChange(of: model.selectedEntry.id) { _, newEntryID in
            guard newEntryID != loadedDraftEntryID else { return }
            guard !shouldPreserveDraftAcrossRootTransition else { return }
            dismissActiveSheet()
            autosaveTask?.cancel()
            loadDraftFromSelectedEntry()
        }
        .onChange(of: model.isSelectedTimelineCatalogPlaceholder) {
            wasPlaceholder,
            isPlaceholder in
            guard wasPlaceholder,
                  !isPlaceholder,
                  !shouldPreserveDraftAcrossRootTransition else { return }
            dismissActiveSheet()
            autosaveTask?.cancel()
            loadDraftFromSelectedEntry()
        }
        .onChange(of: model.selectedEntryExternalRefreshGeneration) { _, _ in
            // Another device changed the open entry. Show its newer text only
            // when nothing here is unsaved or in flight, and no sheet works
            // on the old version; otherwise the next save reports the
            // conflict and keeps the draft.
            guard activeSheet == nil,
                  loadedDraftEntryID == model.selectedEntry.id,
                  !model.isEditingFirstInstallDraft,
                  !shouldPreserveDraftAcrossRootTransition
            else { return }
            autosaveTask?.cancel()
            loadDraftFromSelectedEntry()
        }
        .onChange(of: model.journalRootSessionGeneration) { _, newGeneration in
            autosaveTask?.cancel()
            dismissActiveSheet()
            if mediaPreviewPresentation != nil {
                mediaPreviewPresentation = nil
                model.statusMessage =
                    "The journal changed. Reopen the media preview to continue."
            }
            if model.isEditingFirstInstallDraft {
                // The iCloud container can become available while the user is
                // typing. Rebind the independent local draft to the new root
                // fence instead of replacing the editor with the freshly
                // loaded canonical projection.
                loadedDraftRootID = model.currentJournalRootID
                loadedDraftRootSessionGeneration = newGeneration
                mountedDraftMutationFence.rebind(
                    rootID: loadedDraftRootID,
                    rootSessionGeneration: newGeneration
                )
                updateModelDraftDirty(hasUnsavedChanges(currentDraftSnapshot()))
                scheduleDraftRecoveryPersistence()
                scheduleAutosave()
                return
            }
            if loadedDraftRootID != nil,
               loadedDraftRootID == model.currentJournalRootID,
               loadedDraftEntryID == model.selectedEntry.id {
                // Closing a root publishes its generation fence before the
                // admission drain completes. Keep the same mounted editor
                // instance even when it is clean at that exact instant: the
                // user may begin typing while the drain is in flight, and that
                // native input must remain attached to the draft whose dirty
                // state can veto the close.
                loadedDraftRootSessionGeneration = newGeneration
                mountedDraftMutationFence.rebind(
                    rootID: loadedDraftRootID,
                    rootSessionGeneration: newGeneration
                )
                let preservesPendingWork = shouldPreserveDraftAcrossRootTransition
                updateModelDraftDirty(preservesPendingWork)
                if preservesPendingWork {
                    scheduleDraftRecoveryPersistence()
                    scheduleAutosave()
                }
                return
            }
            if shouldPreserveDraftAcrossRootTransition,
               loadedDraftRootID == model.currentJournalRootID {
                // A close publishes its fence before awaiting admitted writes.
                // Keep the mounted editor intact. If the exact same root is
                // reopened after a cancelled/timed-out drain, rebind the draft
                // to the new fence so the user can retry its CAS save.
                loadedDraftRootSessionGeneration = newGeneration
                mountedDraftMutationFence.rebind(
                    rootID: loadedDraftRootID,
                    rootSessionGeneration: newGeneration
                )
                updateModelDraftDirty(true)
                return
            }
            loadDraftFromSelectedEntry()
        }
        .onChange(of: draftTitle) { _, _ in
            scheduleDraftRecoveryPersistence()
            scheduleAutosave()
        }
        .onChange(of: draft) { _, _ in
            scheduleDraftRecoveryPersistence()
            scheduleAutosave()
        }
        .onChange(of: model.draftRecoveryChangeGeneration) { _, _ in
            applyAvailableDraftRecoveryIfNeeded()
        }
        .onChange(of: model.repositoryMutationCompletionGeneration) { _, _ in
            reconcilePendingDraftSaveIfNeeded()
            rebaseMountedDraftAfterDisjointMutationIfNeeded()
        }
        .onChange(of: model.canMutateJournal) { wasWritable, isWritable in
            guard !wasWritable,
                  isWritable,
                  !isClosing,
                  hasUnsavedChanges(currentDraftSnapshot()) else { return }
            // A local-only checkpoint already owns the exact canonical base.
            // Promote it as soon as iCloud writing becomes available without
            // requiring another keystroke or reopening the entry.
            saveDraft(quiet: true)
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase != .active else { return }
            autosaveTask?.cancel()
            persistCurrentDraftForBackground()
        }
        .onDisappear {
            model.setEditorInteractionActive(false)
            autosaveTask?.cancel()
            draftRecoveryTask?.cancel()
            guard !isClosing else { return }
            persistDraftRecoveryIfNeeded()
            persistCurrentDraftIfNeeded()
        }
    }

    var body: some View {
        editorLifecycleView
        .confirmationDialog("Reload this day from disk?", isPresented: $showingReloadConfirmation) {
            Button("Reload File", role: .destructive) {
                reloadCurrentDayFromDisk()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current draft has already been saved as a conflict copy. Reloading replaces the editor with the canonical file on disk.")
        }
        .confirmationDialog(
            "Move this entry to Trash?",
            isPresented: moveToTrashConfirmationIsPresented,
            presenting: pendingMoveToTrashConfirmation
        ) { pending in
            Button("Move to Trash", role: .destructive) {
                pendingMoveToTrashConfirmation = nil
                moveCurrentEntryToTrash(pending)
            }
            Button("Cancel", role: .cancel) {
                pendingMoveToTrashConfirmation = nil
            }
        } message: {
            _ in
            Text("The entry stays recoverable in Trash until it is permanently deleted.")
        }
        .confirmationDialog(
            "Delete this entry permanently?",
            isPresented: permanentDeleteConfirmationIsPresented,
            presenting: pendingPermanentDeleteTarget
        ) { target in
            Button("Delete Permanently", role: .destructive) {
                pendingPermanentDeleteTarget = nil
                Task { await model.permanentlyDeleteMountedEntry(target) }
            }
            Button("Cancel", role: .cancel) {
                pendingPermanentDeleteTarget = nil
            }
        } message: {
            _ in
            Text("This removes the Daypost markdown and sidecar files for this day. This cannot be undone.")
        }
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if focusedEditorField != nil {
                keyboardAccessoryBar
            }
        }
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear {
                        editorViewportHeight = geometry.size.height
                    }
                    .onChange(of: geometry.size.height) { _, height in
                        editorViewportHeight = height
                    }
            }
        }
        #endif
    }

    private var moveToTrashConfirmationIsPresented: Binding<Bool> {
        Binding(
            get: { pendingMoveToTrashConfirmation != nil },
            set: { isPresented in
                if !isPresented {
                    pendingMoveToTrashConfirmation = nil
                }
            }
        )
    }

    private var permanentDeleteConfirmationIsPresented: Binding<Bool> {
        Binding(
            get: { pendingPermanentDeleteTarget != nil },
            set: { isPresented in
                if !isPresented {
                    pendingPermanentDeleteTarget = nil
                }
            }
        )
    }

    @MainActor
    private func chooseJournalRootFolder() {
        #if os(macOS)
        if let url = PlatformOpen.chooseFolder(
            title: "Choose Journal Folder",
            message: "Choose the LocalJournal folder that contains your Markdown entries and sidecar JSON files.",
            defaultURL: model.store.rootURL
        ) {
            switchJournalRoot(to: url)
        }
        #else
        switchJournalRoot(to: nil)
        #endif
    }

    private func switchJournalRoot(to url: URL?) {
        autosaveTask?.cancel()
        let snapshot = currentDraftSnapshot()
        Task { @MainActor in
            let saved = await saveDraftSnapshot(
                snapshot,
                quiet: true,
                updateVisibleState: true
            )
            guard saved else {
                model.statusMessage = "Finish or resolve the current draft before switching journals."
                return
            }
            if let url {
                await model.setJournalRoot(url)
            } else {
                await model.resetJournalRoot()
            }
        }
    }

    private var draftTitleInputBinding: Binding<String> {
        let mutationFence = mountedDraftMutationFence
        return Binding(
            get: { draftTitle },
            set: { newValue in
                guard mutationFence === mountedDraftMutationFence else {
                    return
                }
                draftTitle = newValue
                updateModelDraftDirty(
                    draft != loadedDraftBody
                        || newValue.trimmingCharacters(in: .whitespacesAndNewlines) != loadedDraftTitle,
                    mutationFence: mutationFence
                )
            }
        )
    }

    private var draftBodyInputBinding: Binding<String> {
        let mutationFence = mountedDraftMutationFence
        return Binding(
            get: { draft },
            set: { newValue in
                guard mutationFence === mountedDraftMutationFence else {
                    return
                }
                draft = newValue
                updateModelDraftDirty(
                    newValue != loadedDraftBody
                        || draftTitle.trimmingCharacters(in: .whitespacesAndNewlines) != loadedDraftTitle,
                    mutationFence: mutationFence
                )
            }
        )
    }

    private func dismissEditorKeyboard() {
        focusedEditorField = nil
        #if os(iOS)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        #endif
    }

    #if os(iOS)
    private var keyboardAccessoryBar: some View {
        HStack(spacing: 0) {
            keyboardAccessoryButton(
                systemImage: EntryFormattingAction.heading.systemImage,
                label: EntryFormattingAction.heading.title,
                identifier: "entry-keyboard-format-heading"
            ) {
                applyTextFormatting(.heading)
            }
            keyboardAccessoryButton(
                systemImage: EntryFormattingAction.bold.systemImage,
                label: EntryFormattingAction.bold.title,
                identifier: "entry-keyboard-format-bold"
            ) {
                applyTextFormatting(.bold)
            }
            keyboardAccessoryButton(
                systemImage: EntryFormattingAction.italic.systemImage,
                label: EntryFormattingAction.italic.title,
                identifier: "entry-keyboard-format-italic"
            ) {
                applyTextFormatting(.italic)
            }
            keyboardAccessoryButton(
                systemImage: EntryFormattingAction.bulletList.systemImage,
                label: EntryFormattingAction.bulletList.title,
                identifier: "entry-keyboard-format-bullet-list"
            ) {
                applyTextFormatting(.bulletList)
            }
            keyboardAccessoryButton(
                systemImage: EntryFormattingAction.checklist.systemImage,
                label: EntryFormattingAction.checklist.title,
                identifier: "entry-keyboard-format-checklist"
            ) {
                applyTextFormatting(.checklist)
            }
            keyboardAccessoryButton(
                systemImage: "square.and.arrow.down",
                label: "Save",
                identifier: "entry-keyboard-save"
            ) {
                saveDraft(quiet: false)
            }
            keyboardAccessoryButton(
                systemImage: "keyboard.chevron.compact.down",
                label: "Done",
                identifier: "entry-keyboard-done"
            ) {
                dismissEditorKeyboard()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
        // A first-install draft is intentionally editable before the iCloud
        // repository writer is available. Keep text-only controls wired to
        // that local editor instead of disabling the entire accessory bar.
        .disabled(!model.canEditSelectedEntry)
    }

    private func keyboardAccessoryButton(
        systemImage: String,
        label: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
    #endif

    @ViewBuilder
    private func entryStoryPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
    }

    @ViewBuilder
    private func activeSheetContent(_ sheet: DayDetailSheet) -> some View {
        switch sheet {
        case .entryTools:
            EntryToolsSheet(
                dailyPrompt: dailyPrompt,
                hasText: hasDraftText,
                isStarred: model.selectedEntry.sidecar.isStarred,
                visibleMediaCount: model.visibleDayMedia.count,
                characterCount: draftCharacterCount,
                nonEmptyLineCount: draftNonEmptyLineCount,
                streakSummary: model.journalStreakSummary,
                syncReady: model.journalFolderHealth.isWritable,
                allowsMediaRefresh: model.canMutateSelectedEntryMedia,
                isLoadingMedia: model.isLoadingDayMedia,
                mediaRefreshSummary: model.mediaRefreshSummary,
                onInsertDailyPrompt: {
                    guard validateActiveSheetOrigin() else { return }
                    insertDailyPrompt()
                    saveDraft(quiet: true)
                    dismissActiveSheet()
                },
                onInsertRecap: {
                    guard validateActiveSheetOrigin() else { return }
                    insertPrompt(.recap)
                    saveDraft(quiet: true)
                    dismissActiveSheet()
                },
                customTemplates: model.customTemplates,
                onInsertSection: { prompt in
                    guard validateActiveSheetOrigin() else { return }
                    insertPrompt(prompt)
                    saveDraft(quiet: true)
                    dismissActiveSheet()
                },
                onInsertTemplate: { template in
                    guard validateActiveSheetOrigin() else { return }
                    insertTemplate(template)
                    saveDraft(quiet: true)
                    dismissActiveSheet()
                },
                onRefreshMedia: {
                    guard validateActiveSheetOrigin() else { return }
                    model.refreshSelectedMedia()
                },
                onSelectMemory: { entry in
                    guard validateActiveSheetOrigin() else { return }
                    dismissActiveSheet()
                    changeEntry(to: entry)
                },
                onDone: {
                    dismissActiveSheet()
                }
            )
        case .mediaTools:
            MediaToolsSheet(
                mediaRefs: model.selectedEntry.sidecar.mediaRefs.sorted(using: .oldest),
                removedMediaRefs: model.selectedEntry.sidecar.hiddenMedia.sorted(using: .oldest),
                totalMediaCount: model.selectedEntry.sidecar.mediaRefs.count,
                selected: [],
                hidden: Set(model.selectedEntry.sidecar.hiddenMedia.map(\.stableKey)),
                onToggleSelected: { ref in
                    performMediaSheetMutation { target in
                        await model.removeMediaFromEntryAndWait(
                            ref,
                            target: target
                        )
                    }
                },
                onSelectAll: { refs in
                    performMediaSheetMutation { target in
                        await model.removeMediaFromEntryAndWait(
                            refs,
                            target: target
                        )
                    }
                },
                onClearSelected: { refs in
                    performMediaSheetMutation { target in
                        await model.removeMediaFromEntryAndWait(
                            refs,
                            target: target
                        )
                    }
                },
                onHide: { ref in
                    performMediaSheetMutation { target in
                        await model.removeMediaFromEntryAndWait(
                            ref,
                            target: target
                        )
                    }
                },
                onHideShown: { refs in
                    performMediaSheetMutation { target in
                        await model.removeMediaFromEntryAndWait(
                            refs,
                            target: target
                        )
                    }
                },
                onUnhide: { ref in
                    performMediaSheetMutation { target in
                        await model.restoreMediaToEntryAndWait(
                            ref,
                            target: target
                        )
                    }
                },
                onUnhideShown: { refs in
                    performMediaSheetMutation { target in
                        await model.restoreMediaToEntryAndWait(
                            refs,
                            target: target
                        )
                    }
                },
                onAddSelectedToEntry: { refs in
                    performMediaSheetMutation(dismissOnSuccess: true) { target in
                        await model.addMediaToEntryAndWait(
                            refs,
                            target: target
                        )
                    }
                },
                onDone: {
                    dismissActiveSheet()
                },
                isMutationInFlight: isMediaMutationInFlight
            )
        case .aiDraft:
            DiaryDraftSheet(
                loadContext: {
                    try await model.diaryDraftContext(
                        day: draftDate,
                        title: draftTitle,
                        text: draft
                    )
                },
                onAdd: { text in
                    guard let origin = activeSheetOrigin,
                          activeSheetOriginMatchesCurrentEditor(origin),
                          model.canEditSelectedEntry else { return false }
                    let source = AnalyticsEntrySource.aiDraft
                    Analytics.shared.log(draft.isEmpty ? .entryCreated(source: source) : .entryEdited(source: source))
                    insertSnippet(text)
                    saveDraft(quiet: true)
                    dismissActiveSheet()
                    return true
                },
                onClose: {
                    dismissActiveSheet()
                }
            )
        }
    }

    private var activeSheetBinding: Binding<DayDetailSheet?> {
        Binding {
            activeSheet
        } set: { newValue in
            activeSheet = newValue
            if newValue == nil {
                activeSheetOrigin = nil
            }
        }
    }

    private func presentSheet(_ sheet: DayDetailSheet) {
        let target = mountedLifecycleTarget
        let canPresent: Bool
        switch sheet {
        case .entryTools, .aiDraft:
            canPresent = model.canEditSelectedEntry
        case .mediaTools:
            canPresent = model.canMutateSelectedEntryMedia
                && model.mountedEntry(for: target) != nil
        }
        guard canPresent else {
            model.statusMessage =
                "This entry changed before its tools could open."
            return
        }
        activeSheetOrigin = PendingEditorSheetOrigin(
            editorInstanceID: loadedDraftInstanceID,
            target: target
        )
        activeSheet = sheet
    }

    private func dismissActiveSheet() {
        activeSheet = nil
        activeSheetOrigin = nil
    }

    @discardableResult
    private func validateActiveSheetOrigin() -> Bool {
        guard let origin = activeSheetOrigin,
              activeSheetOriginMatchesCurrentEditor(origin) else {
            model.statusMessage =
                "This entry changed while its tools were open."
            dismissActiveSheet()
            return false
        }
        return true
    }

    private func activeSheetOriginMatchesCurrentEditor(
        _ origin: PendingEditorSheetOrigin
    ) -> Bool {
        origin.editorInstanceID == loadedDraftInstanceID
            && origin.target.logicalID == draftLogicalEntryID
            && origin.target.storageID == loadedDraftEntryID
            && origin.target.rootID == loadedDraftRootID
            && origin.target.rootSessionGeneration
                == loadedDraftRootSessionGeneration
    }

    private func performMediaSheetMutation(
        dismissOnSuccess: Bool = false,
        operation: @escaping @MainActor (
            MountedEntryLifecycleTarget
        ) async -> Bool
    ) {
        guard !isMediaMutationInFlight,
              let origin = activeSheetOrigin,
              activeSheetOriginMatchesCurrentEditor(origin),
              model.canMutateMountedEntryMedia(origin.target) else {
            model.statusMessage =
                "This entry changed while its Media sheet was open."
            dismissActiveSheet()
            return
        }
        let target = origin.target
        isMediaMutationInFlight = true
        Task { @MainActor in
            defer { isMediaMutationInFlight = false }
            if await operation(target), dismissOnSuccess {
                dismissActiveSheet()
            }
        }
    }

    private var header: some View {
        #if os(iOS)
        HStack(alignment: .center, spacing: editorHeaderSpacing) {
            dateHeaderButton
            Spacer(minLength: 0)
            moreMenu
            Button {
                closeEditorAfterSaving()
            } label: {
                Text("Done")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 48, minHeight: editorChromeButtonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .disabled(isClosing)
            .accessibilityLabel("Done")
            // Preserve the established automation identifier while moving
            // the visible control to the right-side Done position.
            .accessibilityIdentifier("entry-close-button")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, editorHeaderHorizontalPadding)
        .padding(.vertical, 6)
        .background(Color(red: 0.24, green: 0.72, blue: 0.93))
        #if UI_TEST_SUPPORT
        .overlay(alignment: .topLeading) {
            if model.shouldExposeUITestSelectOtherEntryControl {
                Button {
                    Task { await model.selectOtherEntryForUITest() }
                } label: {
                    Image(systemName: "arrow.right")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select other entry")
                .accessibilityIdentifier("ui-test-select-other-entry")
                .padding(.leading, editorHeaderHorizontalPadding + editorCloseButtonSize + 4)
                .padding(.top, 10 + max((editorCloseButtonSize - 28) / 2, 0))
            }
        }
        #endif
        #if UI_TEST_SUPPORT
        .overlay(alignment: .bottomTrailing) {
            if ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_STALE_NATIVE_CALLBACK"
            ] == "1" {
                HStack(spacing: 8) {
                    Button("Capture stale body binding") {
                        staleDraftBodyInputBindingForUITest =
                            draftBodyInputBinding
                        staleDraftBodyValueForUITest = draft
                    }
                    .accessibilityIdentifier(
                        "ui-test-capture-stale-body-binding"
                    )
                    Button("Fire stale body callback") {
                        staleDraftBodyInputBindingForUITest?.wrappedValue =
                            staleDraftBodyValueForUITest + " 482019."
                    }
                    .accessibilityIdentifier(
                        "ui-test-fire-stale-body-callback"
                    )
                }
                .font(.caption2)
                .padding(8)
            }
        }
        #endif
        #if UI_TEST_SUPPORT
        .overlay(alignment: .topTrailing) {
            if model.shouldExposeUITestSaveEntryCallCount {
                HStack(spacing: 4) {
                    Text("\(model.uiTestSaveEntryCallCount)")
                        .font(.caption2)
                        .accessibilityIdentifier("ui-test-save-entry-call-count")
                    Text("\(model.uiTestSaveConflictCopyCallCount)")
                        .font(.caption2)
                        .accessibilityIdentifier(
                            "ui-test-save-conflict-copy-call-count"
                        )
                    if model.shouldExposeUITestDraftRecoveryDiscardFloorControl {
                        Text(model.statusMessage)
                            .font(.caption2)
                            .lineLimit(1)
                            .frame(width: 1, height: 1)
                            .clipped()
                            .accessibilityIdentifier(
                                "ui-test-draft-recovery-mutation-status"
                            )
                        if didDiscardDraftRecoveryFloorForUITest {
                            Text("Discarded")
                                .font(.caption2)
                                .accessibilityIdentifier(
                                    "ui-test-draft-recovery-floor-discarded"
                                )
                        } else if model.isUITestDraftRecoveryBarrierWaiting {
                            Button {
                                let snapshot = currentDraftSnapshot()
                                Task { @MainActor in
                                    didDiscardDraftRecoveryFloorForUITest = await model
                                        .discardDraftRecoveryAndReleaseBarrierForUITest(
                                        editorInstanceID: snapshot.editorInstanceID,
                                        throughGeneration: snapshot.recoveryGeneration
                                    )
                                }
                            } label: {
                                Image(systemName: "trash.slash")
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Discard draft recovery and release")
                            .accessibilityIdentifier(
                                "ui-test-discard-draft-recovery-and-release"
                            )
                        }
                    }
                    if model.shouldExposeUITestDraftRecoveryObservability {
                        Text("\(durableDraftRecoveryGeneration)")
                            .font(.caption2)
                            .accessibilityIdentifier(
                                "ui-test-durable-draft-recovery-generation"
                            )
                        Text("\(durableDraftRecoveryGeneration):\(draftRecoveryGeneration)")
                            .font(.caption2)
                            .accessibilityIdentifier(
                                "ui-test-draft-recovery-generations"
                            )
                    }
                    if model.shouldExposeUITestDraftRecoveryBarrierControl {
                        if model.isUITestDraftRecoveryBarrierWaiting {
                            Button {
                                persistCurrentDraftForBackground()
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Queue newer background recovery")
                            .accessibilityIdentifier(
                                "ui-test-queue-newer-background-recovery"
                            )
                        }
                        Button {
                            if model.isUITestDraftRecoveryBarrierWaiting {
                                backgroundDraftSaveCoordinator?.cancel()
                                model.releaseUITestDraftRecoveryBarrier()
                            } else {
                                autosaveTask?.cancel()
                                persistCurrentDraftForBackground()
                            }
                        } label: {
                            Image(
                                systemName: model.isUITestDraftRecoveryBarrierWaiting
                                    ? "xmark.circle"
                                    : "externaldrive.badge.timemachine"
                            )
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            model.isUITestDraftRecoveryBarrierWaiting
                                ? "Expire background recovery save"
                                : "Start background recovery save"
                        )
                        .accessibilityIdentifier(
                            model.isUITestDraftRecoveryBarrierWaiting
                                ? "ui-test-expire-background-save"
                                : "ui-test-start-background-save"
                        )
                    }
                }
                .padding(.trailing, editorHeaderHorizontalPadding + 88)
                .padding(.top, 10 + max((editorCloseButtonSize - 28) / 2, 0))
            } else if model.shouldExposeUITestMetadataAdmissionBarrierControl {
                HStack(spacing: 4) {
                    if model.isUITestMetadataAdmissionBarrierWaiting {
                        Text("Waiting")
                            .font(.caption2)
                            .accessibilityIdentifier(
                                "ui-test-metadata-admission-waiting"
                            )
                    } else if model.didUITestMetadataAdmissionRejectDirtyDraft {
                        Text("Rejected dirty draft")
                            .font(.caption2)
                            .accessibilityIdentifier(
                                "ui-test-metadata-admission-rejected"
                            )
                    }
                    Button {
                        model.releaseUITestMetadataAdmissionBarrier()
                    } label: {
                        Image(systemName: "play.circle")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.isUITestMetadataAdmissionBarrierWaiting)
                    .accessibilityLabel("Release metadata admission")
                    .accessibilityIdentifier(
                        "ui-test-release-metadata-admission"
                    )
                }
                .padding(.trailing, editorHeaderHorizontalPadding + 96)
                .padding(.top, 10 + max((editorCloseButtonSize - 28) / 2, 0))
            } else if model.shouldExposeUITestRootCloseTimeoutControl {
                HStack(spacing: 4) {
                    Text("\(model.journalRootSessionGeneration)")
                        .font(.caption2)
                        .accessibilityIdentifier("ui-test-root-session-generation")
                    Button {
                        Task { await model.forceRootCloseDrainTimeoutForUITest() }
                    } label: {
                        Image(systemName: "externaldrive.badge.xmark")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Force journal close timeout")
                    .accessibilityIdentifier("ui-test-force-root-close-timeout")
                }
                .padding(.trailing, editorHeaderHorizontalPadding + 96)
                .padding(.top, 10 + max((editorCloseButtonSize - 28) / 2, 0))
            } else if model.shouldExposeUITestTimelineRootFenceControl {
                HStack(spacing: 4) {
                    Text("\(model.journalRootSessionGeneration)")
                        .font(.caption2)
                        .accessibilityIdentifier(
                            "ui-test-timeline-root-session-generation"
                        )
                    Button {
                        Task { await model.forceTimelineRootFenceForUITest() }
                    } label: {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Run timeline root fence")
                    .accessibilityIdentifier("ui-test-timeline-root-fence")
                }
                .padding(.trailing, editorHeaderHorizontalPadding + 96)
                .padding(.top, 10 + max((editorCloseButtonSize - 28) / 2, 0))
            }
        }
        #endif
        #else
        HStack(alignment: .center, spacing: editorHeaderSpacing) {
            Button {
                if onClose != nil {
                    closeEditorAfterSaving()
                } else {
                    focusedEditorField = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.medium))
                    .frame(width: editorCloseButtonSize, height: editorCloseButtonSize)
                    .background(Circle().fill(Color.secondary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(isClosing)
            .accessibilityLabel("Close entry")
            .accessibilityIdentifier("mac-entry-close-button")
            dateHeaderButton
            Spacer(minLength: 0)
            moreMenu
            if !model.isShowingTrash {
                newEntryButton
            }
        }
        .padding(.horizontal, editorHeaderHorizontalPadding)
        .padding(.vertical, 8)
        #if UI_TEST_SUPPORT
        .overlay(alignment: .topTrailing) {
            if model.shouldExposeUITestRootCloseTimeoutControl {
                HStack(spacing: 4) {
                    Text(draftSaveState.displayText(lastSavedAt: model.lastSavedAt))
                        .frame(width: 1, height: 1)
                        .clipped()
                        .accessibilityIdentifier("ui-test-editor-save-state")
                    Text("\(model.journalRootSessionGeneration)")
                        .font(.caption2)
                        .accessibilityIdentifier("ui-test-root-session-generation")
                    Button {
                        Task { await model.forceRootCloseDrainTimeoutForUITest() }
                    } label: {
                        Image(systemName: "externaldrive.badge.xmark")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Force journal close timeout")
                    .accessibilityIdentifier("ui-test-force-root-close-timeout")
                }
                .padding(.trailing, editorHeaderHorizontalPadding + 96)
                .padding(.top, 8)
            }
        }
        #endif
        #endif
    }

    private var dateHeaderButton: some View {
        Button {
            pendingEntryDate = draftDate
            pendingDateEditorAction = PendingEditorDateAction(
                snapshot: currentDraftSnapshot(),
                targetBeforeSave: mountedLifecycleTarget,
                shouldMoveEntry: hasMovableEntry
            )
            showingDateEditor = true
        } label: {
            Text(entryHeaderLine)
                .font(JournalTypography.editorHeader)
                .foregroundStyle(editorHeaderForegroundStyle)
                .lineLimit(1)
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(
            model.isShowingTrash
                || model.isShowingTodayMemories
                || model.isSelectedTimelineCatalogPlaceholder
                || (!model.canMutateJournal
                    && !model.isEditingFirstInstallDraft)
        )
        .accessibilityLabel("Entry Date")
        .accessibilityValue(entryHeaderLine)
        .accessibilityIdentifier("entry-date-button")
        .popover(
            isPresented: Binding(
                get: { showingDateEditor },
                set: { isPresented in
                    showingDateEditor = isPresented
                    if !isPresented {
                        pendingDateEditorAction = nil
                    }
                }
            ),
            arrowEdge: .top
        ) {
            EntryDateEditorPopover(
                selectedDate: $pendingEntryDate,
                currentDate: pendingDateEditorAction?.snapshot.date ?? draftDate,
                title: pendingDateEditorAction?.shouldMoveEntry == true
                    ? "Date"
                    : "Open Day"
            ) { selectedDate in
                guard let pending = pendingDateEditorAction else {
                    showingDateEditor = false
                    return
                }
                if pending.shouldMoveEntry {
                    applyEntryDateChange(to: selectedDate, pending: pending)
                } else {
                    openEntryDateFromPicker(selectedDate, pending: pending)
                }
            }
            #if os(iOS)
            // Keep the compact calendar a real popover on iPhone instead of
            // stretching it into an unlabeled full-height sheet.
            .presentationCompactAdaptation(.popover)
            #endif
        }
        .help("Entry Date")
    }

    private var editorHeaderHorizontalPadding: CGFloat { 12 }
    private var editorHeaderForegroundStyle: Color {
        #if os(iOS)
        return .white
        #else
        return Color.secondary
        #endif
    }
    private var editorCloseButtonSize: CGFloat {
        #if os(iOS)
        return 38
        #else
        return 24
        #endif
    }
    private var editorChromeButtonSize: CGFloat {
        #if os(iOS)
        return 44
        #else
        return 28
        #endif
    }
    private var editorChromeIconFont: Font {
        #if os(iOS)
        return .system(size: 19, weight: .semibold)
        #else
        return .caption.weight(.medium)
        #endif
    }
    private var editorHeaderSpacing: CGFloat {
        #if os(iOS)
        return 8
        #else
        return 10
        #endif
    }
    private var editorContentHorizontalPadding: CGFloat {
        #if os(iOS)
        return 24
        #else
        return editorHeaderHorizontalPadding + editorCloseButtonSize + editorHeaderSpacing
        #endif
    }
    private var editorContentMaxWidth: CGFloat {
        #if os(macOS)
        return 820
        #else
        return 720
        #endif
    }

    private func editorBodyMinHeight(hasMedia: Bool, isBodyEmpty: Bool) -> CGFloat {
        if !hasMedia {
            #if os(iOS)
            return 220
            #else
            return 360
            #endif
        }
        #if os(iOS)
        return isBodyEmpty ? 64 : 44
        #else
        return isBodyEmpty ? 132 : 96
        #endif
    }

    private func editorBodyLineLimit(hasMedia: Bool, isBodyEmpty: Bool) -> ClosedRange<Int> {
        if !hasMedia {
            #if os(iOS)
            return 7...120
            #else
            return 14...120
            #endif
        }
        #if os(iOS)
        return isBodyEmpty ? 2...120 : 1...120
        #else
        return isBodyEmpty ? 3...120 : 1...120
        #endif
    }

    private var entryHeaderLine: String {
        _ = model.entryCreationMetadataGeneration
        if model.isShowingTodayMemories {
            let count = model.filteredEntries.count
            let noun = count == 1 ? "entry" : "entries"
            return "On This Day: \(Self.memoryHeaderDateFormatter.string(from: model.selectedDate)) (\(count) \(noun))"
        }
        let journalDate = Self.entryHeaderDateFormatter.string(from: draftDate)
        guard let createdAt = model.verifiedCreationDate(
            for: model.selectedEntry
        ) else {
            return journalDate
        }
        let createdValue = Calendar.current.isDate(
            createdAt,
            inSameDayAs: draftDate
        )
            ? Self.entryHeaderCreatedTimeFormatter.string(from: createdAt)
            : Self.entryHeaderCreatedDateTimeFormatter.string(from: createdAt)
        return "\(journalDate)  •  Created \(createdValue)"
    }

    private static let memoryHeaderDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    private static let entryHeaderDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        #if os(iOS)
        formatter.dateFormat = "EEE, MMM d, yyyy"
        #else
        formatter.dateFormat = "EEE, MMM d, yyyy"
        #endif
        return formatter
    }()

    private static let entryHeaderCreatedTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        #if os(iOS)
        formatter.dateFormat = "HH:mm"
        #else
        formatter.dateFormat = "h:mm a zzz"
        #endif
        return formatter
    }()

    private static let entryHeaderCreatedDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        #if os(iOS)
        formatter.dateFormat = "MMM d, yyyy HH:mm"
        #else
        formatter.dateFormat = "MMM d, yyyy h:mm a zzz"
        #endif
        return formatter
    }()

    private var moreMenu: some View {
        Menu {
            if model.isShowingTrash {
                Button {
                    let target = mountedLifecycleTarget
                    Task { await model.restoreMountedEntryFromTrash(target) }
                } label: {
                    Label("Restore Entry", systemImage: "arrow.uturn.backward")
                }
                .accessibilityIdentifier("entry-more-restore-entry")
                .disabled(!model.canMutateTrashEntry(model.selectedEntry))
                Button(role: .destructive) {
                    pendingPermanentDeleteTarget = mountedLifecycleTarget
                } label: {
                    Label("Delete Permanently", systemImage: "trash")
                }
                .accessibilityIdentifier("entry-more-delete-permanently")
                .disabled(!model.canMutateTrashEntry(model.selectedEntry))
            } else {
                if let note = model.disabledMetadataActionsNote {
                    Button {} label: {
                        Label(note, systemImage: "info.circle")
                    }
                    .disabled(true)
                    .accessibilityIdentifier("entry-more-disabled-note")
                }
                Button {
                    saveDraft(quiet: false)
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("entry-more-save")
                .disabled(!model.canEditSelectedEntry)
                ShareLink(
                    item: currentExportMarkdown,
                    subject: Text(exportSubject)
                ) {
                    Label("Share Markdown", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("entry-more-share-markdown")
                Button {
                    copyCurrentMarkdown()
                } label: {
                    Label("Copy Markdown", systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("entry-more-copy-markdown")
                #if os(macOS)
                Button {
                    PlatformOpen.reveal(model.selectedEntryMarkdownURL)
                } label: {
                    Label("Reveal File", systemImage: "folder")
                }
                .disabled(!model.selectedEntryMarkdownExists)
                .accessibilityIdentifier("entry-more-reveal-file")
                #endif
                Divider()
                Button {
                    model.setSelectedEntryStarred(!model.selectedEntry.sidecar.isStarred)
                } label: {
                    Label(
                        model.selectedEntry.sidecar.isStarred ? "Unstar Entry" : "Star Entry",
                        systemImage: model.selectedEntry.sidecar.isStarred ? "star.slash" : "star"
                    )
                }
                .accessibilityIdentifier("entry-more-star")
                .disabled(!model.canMutateSelectedEntryMetadata)
                if model.hasMultipleJournals {
                    let currentJournalID = model.journal(for: model.selectedEntry)?.id
                        ?? JournalBook.defaultID
                    Menu {
                        ForEach(model.activeJournals) { journal in
                            Button {
                                let key = model.selectedEntry.journalMembershipKey
                                Task { await model.assignEntry(membershipKey: key, toJournal: journal.id) }
                            } label: {
                                if journal.id == currentJournalID {
                                    Label(journal.name, systemImage: "checkmark")
                                } else {
                                    Text(journal.name)
                                }
                            }
                            .disabled(journal.id == currentJournalID)
                            .accessibilityIdentifier("entry-move-to-journal-\(journal.id)")
                        }
                    } label: {
                        Label("Move to Journal", systemImage: "book.closed")
                    }
                    .accessibilityIdentifier("entry-more-move-to-journal")
                }
                Button {
                    presentSheet(.entryTools)
                } label: {
                    Label("Entry Tools", systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("entry-more-entry-tools")
                .disabled(!model.canEditSelectedEntry)
                Button {
                    presentSheet(.mediaTools)
                } label: {
                    Label("Media", systemImage: "paperclip")
                }
                .accessibilityIdentifier("entry-more-media")
                .disabled(!model.canMutateSelectedEntryMedia)
                Button {
                    presentSheet(.aiDraft)
                } label: {
                    Label("Draft with AI", systemImage: "sparkles")
                }
                .accessibilityIdentifier("entry-more-ai-draft")
                .disabled(!model.canEditSelectedEntry)
                #if os(iOS)
                Menu {
                    ForEach(EntryFormattingAction.allCases) { action in
                        Button {
                            applyTextFormatting(action)
                        } label: {
                            Label(action.title, systemImage: action.systemImage)
                        }
                        .accessibilityIdentifier(
                            "entry-writing-tools-\(action.rawValue)"
                        )
                    }
                } label: {
                    Label("Insert Markdown", systemImage: "textformat")
                }
                .accessibilityIdentifier("entry-writing-tools-button")
                .disabled(!model.canEditSelectedEntry)
                #endif
                Divider()
                Button(role: .destructive) {
                    pendingMoveToTrashConfirmation = PendingEditorTrashMove(
                        snapshot: currentDraftSnapshot(),
                        targetBeforeSave: mountedLifecycleTarget
                    )
                } label: {
                    Label("Move to Trash", systemImage: "trash")
                }
                .accessibilityIdentifier("entry-more-move-to-trash")
                .disabled(
                    !model.canMutateJournal
                        && !model.isEditingFirstInstallDraft
                )
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(editorChromeIconFont)
                .frame(width: editorChromeButtonSize, height: editorChromeButtonSize)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .foregroundStyle(editorHeaderForegroundStyle)
        .accessibilityLabel("More")
        .accessibilityIdentifier("entry-more-button")
        .disabled(model.isSelectedTimelineCatalogPlaceholder)
        .help("More")
    }

    private var newEntryButton: some View {
        Button {
            newEntryDate = Calendar.current.startOfDay(for: Date())
            showingNewEntryDatePicker = true
        } label: {
            Image(systemName: "plus")
                .font(editorChromeIconFont)
                .frame(width: editorChromeButtonSize, height: editorChromeButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .help("New Entry")
        .accessibilityLabel("New entry")
        .accessibilityIdentifier("entry-new-button")
        .popover(isPresented: $showingNewEntryDatePicker, arrowEdge: .top) {
            NewEntryDatePopover(
                selectedDate: $newEntryDate,
                isCreating: isCreatingNewEntry,
                statusMessage: newEntryFailureMessage
            ) { selectedDate in
                openNewEntry(on: selectedDate)
            } onCreateToday: {
                openNewEntry(on: Date())
            }
        }
    }

    private var selectedDateBinding: Binding<Date> {
        Binding {
            model.selectedDate
        } set: { newDate in
            changeDate(to: newDate)
        }
    }

    private func changeDate(by days: Int) {
        guard let date = Calendar.current.date(byAdding: .day, value: days, to: model.selectedDate) else { return }
        changeDate(to: date)
    }

    private func presentMediaPreview(_ ref: MediaRef) {
        let target = mountedLifecycleTarget
        guard let entry = model.mountedEntry(for: target) else {
            model.statusMessage =
                "This entry changed before its media preview could open."
            return
        }
        mediaPreviewPresentation = MountedMediaPreviewPresentation(
            ref: ref,
            entryContext: model.mountedMediaEntryContext(for: entry)
        )
    }

    private func changeDate(to date: Date) {
        guard !Calendar.current.isDate(model.selectedDate, inSameDayAs: date) else { return }
        autosaveTask?.cancel()
        let snapshot = currentDraftSnapshot()
        Task { @MainActor in
            let saved = await saveDraftSnapshot(
                snapshot,
                quiet: true,
                updateVisibleState: false
            )
            guard saved else { return }
            await model.select(date: date)
        }
    }

    private func changeEntry(to entry: JournalEntry) {
        let target = model.mountedLifecycleTarget(for: entry)
        guard target.storageID != loadedDraftEntryID else { return }
        autosaveTask?.cancel()
        let snapshot = currentDraftSnapshot()
        Task { @MainActor in
            var saved = await saveDraftSnapshot(
                snapshot,
                quiet: true,
                updateVisibleState: false
            )
            if case .pending = draftSaveState {
                saved = await waitForPendingDraftTerminal()
            }
            guard saved else { return }
            guard let mountedEntry = model.mountedEntry(for: target),
                  !mountedEntry.sidecar.isTrashed else {
                model.statusMessage =
                    "This On This Day entry changed before it could be opened."
                return
            }
            await model.select(entry: mountedEntry)
        }
    }

    private func openNewEntry(on date: Date) {
        guard !isCreatingNewEntry else { return }
        let targetDate = Calendar.current.startOfDay(for: date)
        isCreatingNewEntry = true
        newEntryFailureMessage = nil
        autosaveTask?.cancel()
        let snapshot = currentDraftSnapshot()
        Task { @MainActor in
            defer { isCreatingNewEntry = false }
            let saved = await saveDraftSnapshot(snapshot, quiet: true, updateVisibleState: false)
            guard saved else {
                newEntryFailureMessage = model.statusMessage.isEmpty
                    ? "Save the current draft before opening another day."
                    : model.statusMessage
                return
            }
            let opened = await model.createNewEntry(on: targetDate)
            guard opened else {
                newEntryFailureMessage = model.statusMessage
                return
            }
            showingNewEntryDatePicker = false
            newEntryFailureMessage = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                guard Calendar.current.isDate(model.selectedDate, inSameDayAs: targetDate), !model.isShowingTrash else { return }
                focusedEditorField = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .title : .body
            }
        }
    }

    private func openEntryDateFromPicker(
        _ date: Date,
        pending: PendingEditorDateAction
    ) {
        guard isCurrentDraft(pending.snapshot) else {
            model.statusMessage =
                "This entry changed while the date menu was open."
            showingDateEditor = false
            pendingDateEditorAction = nil
            return
        }
        showingDateEditor = false
        pendingDateEditorAction = nil
        changeDate(to: date)
    }

    private func applyEntryDateChange(
        to date: Date,
        pending: PendingEditorDateAction
    ) {
        let targetDate = Calendar.current.startOfDay(for: date)
        guard !Calendar.current.isDate(
            pending.snapshot.date,
            inSameDayAs: targetDate
        ) else {
            showingDateEditor = false
            pendingDateEditorAction = nil
            return
        }
        guard isCurrentDraft(pending.snapshot) else {
            model.statusMessage =
                "This entry changed while the date menu was open."
            showingDateEditor = false
            pendingDateEditorAction = nil
            return
        }

        autosaveTask?.cancel()
        Task { @MainActor in
            guard isCurrentDraft(pending.snapshot) else {
                model.statusMessage =
                    "This entry changed while the date menu was open."
                return
            }
            // Opening a popover can end text-field editing and publish a
            // newer recovery generation after the action was captured. Save
            // the latest contents from the still-mounted editor; using the
            // captured generation would be correctly rejected as stale by
            // the recovery lease.
            let (saved, snapshot) = await saveDraftForLifecycleAction(
                currentDraftSnapshot()
            )
            guard saved else { return }
            guard let target = mountedLifecycleTargetAfterSaving(
                snapshot,
                targetBeforeSave: pending.targetBeforeSave
            ) else { return }
            let moved = await model.moveMountedEntry(target, to: targetDate)
            guard moved else {
                model.postUserNotice("Couldn't change the date yet. Try again in a moment.")
                return
            }
            showingDateEditor = false
            pendingDateEditorAction = nil
            pendingEntryDate = targetDate
            loadDraftFromSelectedEntry()
        }
    }

    private func moveCurrentEntryToTrash(_ pending: PendingEditorTrashMove) {
        guard isCurrentDraft(pending.snapshot) else {
            model.statusMessage =
                "This entry changed while the Trash confirmation was open."
            return
        }
        autosaveTask?.cancel()
        Task { @MainActor in
            guard isCurrentDraft(pending.snapshot) else {
                model.statusMessage =
                    "This entry changed while the Trash confirmation was open."
                return
            }
            // Dismissing the menu/confirmation can flush a final binding
            // update and advance the durable recovery generation. Preserve
            // the captured identity fence, but save the latest snapshot from
            // that same mounted editor so the recovery lease is not stale.
            let (saved, snapshot) = await saveDraftForLifecycleAction(
                currentDraftSnapshot()
            )
            guard saved else { return }
            guard let target = mountedLifecycleTargetAfterSaving(
                snapshot,
                targetBeforeSave: pending.targetBeforeSave
            ) else { return }
            _ = await model.moveMountedEntryToTrash(target)
        }
    }

    /// A menu dismissal can publish one final recovery generation while the
    /// explicit save is suspended in the repository lease. Retry once only
    /// when that exact lease reports supersession and the mounted
    /// editor/root/content fence is otherwise unchanged.
    private func saveDraftForLifecycleAction(
        _ inputSnapshot: DraftSnapshot
    ) async -> (saved: Bool, snapshot: DraftSnapshot) {
        var snapshot = inputSnapshot
        var saved = await saveDraftSnapshot(
            snapshot,
            quiet: true,
            updateVisibleState: true
        )
        if case .pending = draftSaveState {
            saved = await waitForPendingDraftTerminal()
        }
        guard !saved,
              pendingDraftOperationID == nil,
              !draftMutationRequiresRestart,
              model.wasDraftRepositorySaveSuperseded(
                editorInstanceID: snapshot.editorInstanceID,
                rootID: snapshot.rootID,
                attemptedGeneration: snapshot.recoveryGeneration
              )
        else { return (saved, snapshot) }

        switch draftSaveState {
        case .pending, .recoveryRequired, .restartRequired:
            return (false, snapshot)
        default:
            break
        }

        let latestSnapshot = currentDraftSnapshot()
        guard latestSnapshot.recoveryGeneration > snapshot.recoveryGeneration,
              isCurrentDraft(snapshot),
              isCurrentDraft(latestSnapshot),
              hasSameDraftContents(snapshot, latestSnapshot),
              snapshot.logicalEntryID == latestSnapshot.logicalEntryID,
              snapshot.entryID == latestSnapshot.entryID,
              snapshot.rootID == latestSnapshot.rootID,
              snapshot.rootSessionGeneration
                == latestSnapshot.rootSessionGeneration
        else { return (false, snapshot) }

        snapshot = latestSnapshot
        saved = await saveDraftSnapshot(
            snapshot,
            quiet: true,
            updateVisibleState: true
        )
        if case .pending = draftSaveState {
            saved = await waitForPendingDraftTerminal()
        }
        return (saved, snapshot)
    }

    /// A brand-new editor starts with a date-based temporary storage ID. Its
    /// first canonical save assigns the real locator, so the Trash action must
    /// rebind that storage component without weakening the entry/root fence
    /// captured before the save began.
    private func mountedLifecycleTargetAfterSaving(
        _ snapshot: DraftSnapshot,
        targetBeforeSave: MountedEntryLifecycleTarget
    ) -> MountedEntryLifecycleTarget? {
        guard snapshot.editorInstanceID == loadedDraftInstanceID,
              snapshot.rootID == model.currentJournalRootID,
              snapshot.rootSessionGeneration
                == model.journalRootSessionGeneration,
              loadedDraftRootID == snapshot.rootID,
              loadedDraftRootSessionGeneration
                == snapshot.rootSessionGeneration,
              draftLogicalEntryID == snapshot.logicalEntryID,
              Calendar.current.isDate(
                draftDate,
                inSameDayAs: snapshot.date
              ),
              conflictCopyURL == nil else {
            model.statusMessage =
                "This entry changed while it was being saved. It was not moved to Trash."
            return nil
        }

        if let savedVersion = loadedDraftVersion {
            guard savedVersion.id == snapshot.logicalEntryID,
                  loadedDraftEntryID
                    == savedVersion.locator.storageBasename else {
                model.statusMessage =
                    "The saved entry could not be matched safely. It was not moved to Trash."
                return nil
            }
            return MountedEntryLifecycleTarget(
                logicalID: savedVersion.id,
                storageID: savedVersion.locator.storageBasename,
                rootID: snapshot.rootID,
                rootSessionGeneration: snapshot.rootSessionGeneration
            )
        }

        guard targetBeforeSave.logicalID == snapshot.logicalEntryID,
              model.mountedEntry(for: targetBeforeSave) != nil else {
            model.statusMessage =
                "The saved entry is no longer mounted. It was not moved to Trash."
            return nil
        }
        return targetBeforeSave
    }

    private var mountedLifecycleTarget: MountedEntryLifecycleTarget {
        MountedEntryLifecycleTarget(
            logicalID: draftLogicalEntryID,
            storageID: loadedDraftEntryID,
            rootID: loadedDraftRootID,
            rootSessionGeneration: loadedDraftRootSessionGeneration
        )
    }

    private func scheduleAutosave() {
        guard !model.isShowingTrash else {
            draftSaveState = .clean
            updateModelDraftDirty(false)
            return
        }
        if draftMutationRequiresRestart {
            autosaveTask?.cancel()
            draftSaveState = .restartRequired
            updateModelDraftDirty(true)
            return
        }
        // A repository operation awaiting confirmation owns the visible state
        // until reconcilePendingDraftSaveIfNeeded() consumes its terminal
        // result, which it only does while the state is `.pending`. A root
        // close publishes its generation fence before draining and reschedules
        // autosave here; relabeling the pending save as `.edited` (including
        // through the UI-test seams below) would strand the operation and turn
        // every later Save tap into a no-op.
        if case .pending = draftSaveState {
            autosaveTask?.cancel()
            updateModelDraftDirty(true)
            return
        }
        if model.shouldDisableAutosaveForUITesting {
            autosaveTask?.cancel()
            if isDraftClean {
                draftSaveState = .clean
                updateModelDraftDirty(false)
            } else {
                draftSaveState = .edited
                updateModelDraftDirty(true)
            }
            return
        }
        // This isolated UI seam must control the exact moment the background
        // recovery save starts. Letting the normal autosave race the control
        // can enter (and release) the test barrier before XCTest can cancel
        // the background task, which no longer validates cancellation before
        // the canonical mutation boundary.
        if model.shouldExposeUITestDraftRecoveryBarrierControl {
            autosaveTask?.cancel()
            draftSaveState = .edited
            updateModelDraftDirty(true)
            return
        }
        autosaveTask?.cancel()
        guard !isDraftClean else {
            if draftRecoveryGeneration > durableDraftRecoveryGeneration {
                draftSaveState = .saving
                updateModelDraftDirty(true)
                return
            }
            draftSaveState = .clean
            updateModelDraftDirty(false)
            return
        }
        draftSaveState = .edited
        updateModelDraftDirty(true)
        Analytics.shared.logOncePerSession(.entryEdited(source: .manual))
        autosaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            await saveDraftSnapshot(currentDraftSnapshot(), quiet: true, updateVisibleState: true)
        }
    }

    private func saveDraft(quiet: Bool) {
        autosaveTask?.cancel()
        let snapshot = currentDraftSnapshot()
        Task { @MainActor in
            let saved = await saveDraftSnapshot(
                snapshot,
                quiet: quiet,
                updateVisibleState: true
            )
            if !quiet {
                model.postUserNotice(
                    saved ? "Saved" : "Couldn't save yet. Your text is still here."
                )
            }
        }
    }

    @discardableResult
    private func saveDraftSnapshot(
        _ inputSnapshot: DraftSnapshot,
        quiet: Bool,
        updateVisibleState: Bool
    ) async -> Bool {
        let savesFirstInstallDraft = model.isFirstInstallDraft(
            entryID: inputSnapshot.logicalEntryID
        )
        if !savesFirstInstallDraft,
           inputSnapshot.editorInstanceID == loadedDraftInstanceID,
           draftMutationRequiresRestart {
            draftSaveState = .restartRequired
            updateModelDraftDirty(true)
            model.statusMessage = "Restart Daypost before saving this draft again."
            return false
        }
        var snapshot = inputSnapshot
        if !savesFirstInstallDraft,
           hasUnsavedChanges(snapshot),
           snapshot.recoveryGeneration == 0,
           snapshot.editorInstanceID == loadedDraftInstanceID {
            advanceDraftRecoveryGeneration()
            snapshot = currentDraftSnapshot()
        }
        if !savesFirstInstallDraft, hasUnsavedChanges(snapshot) {
            let recoveryPersisted = await ensureDraftRecoveryPersisted(snapshot)
            guard recoveryPersisted else {
                if snapshot.editorInstanceID == loadedDraftInstanceID {
                    if updateVisibleState {
                        draftSaveState = .failed
                    }
                    updateModelDraftDirty(true)
                }
                return false
            }
            guard !Task.isCancelled else {
                if snapshot.editorInstanceID == loadedDraftInstanceID {
                    updateModelDraftDirty(true)
                }
                return false
            }
        }
        if !savesFirstInstallDraft,
           hasUnsavedChanges(snapshot),
           !model.canMutateJournal {
            // Do not turn an iCloud control-plane wait into a disabled text
            // editor. The exact-base checkpoint above is already durable in
            // app-local storage. Keep the canonical base mounted so this same
            // snapshot can CAS-promote automatically once writing unlocks.
            if isCurrentDraft(snapshot) {
                if updateVisibleState {
                    draftSaveState = .locallySaved(Date())
                }
                updateModelDraftDirty(true)
                model.statusMessage = "Saved on this device; iCloud update is queued"
            }
            return true
        }
        // A repository operation that has left the active save flight is still
        // authoritative until its exact durable revision is reconciled. An
        // explicit Save tap (or another autosave) must not start a second
        // canonical mutation in that window: doing so can turn an unresolved
        // conflict-copy save into a later canonical overwrite.
        if pendingDraftOperationID != nil || {
            if case .pending = draftSaveState { return true }
            return false
        }() {
            if let pendingSnapshot = pendingDraftSnapshot,
               pendingSnapshot.editorInstanceID == snapshot.editorInstanceID,
               !hasSameDraftContents(pendingSnapshot, snapshot) {
                queuedDraftSave = QueuedDraftSave(
                    snapshot: snapshot,
                    quiet: quiet,
                    updateVisibleState: updateVisibleState
                )
            }
            // Completion can race the UI registration callback. Consume an
            // already-published terminal state here, but never let this same
            // invocation fall through into another durable mutation.
            reconcilePendingDraftSaveIfNeeded()
            if snapshot.editorInstanceID == loadedDraftInstanceID {
                updateModelDraftDirty(
                    pendingDraftOperationID != nil
                        || hasUnsavedChanges(currentDraftSnapshot())
                )
            }
            return false
        }
        if let activeDraftSave {
            let targetsSameDraft = activeDraftSave.snapshot.editorInstanceID == snapshot.editorInstanceID
            if targetsSameDraft,
               !hasSameDraftContents(activeDraftSave.snapshot, snapshot) {
                queuedDraftSave = QueuedDraftSave(
                    snapshot: snapshot,
                    quiet: quiet,
                    updateVisibleState: updateVisibleState
                )
            }
            let earlierResult = await activeDraftSave.task.value
            guard !Task.isCancelled else { return false }
            if self.activeDraftSave?.id == activeDraftSave.id {
                self.activeDraftSave = nil
            }
            guard targetsSameDraft else {
                guard earlierResult else { return false }
                guard !Task.isCancelled else { return false }
                return await saveDraftSnapshot(
                    snapshot,
                    quiet: quiet,
                    updateVisibleState: updateVisibleState
                )
            }
            guard loadedDraftInstanceID == snapshot.editorInstanceID else {
                return earlierResult
            }
            let latestSnapshot = currentDraftSnapshot()
            if !hasSameDraftContents(activeDraftSave.snapshot, latestSnapshot) {
                queuedDraftSave = QueuedDraftSave(
                    snapshot: latestSnapshot,
                    quiet: quiet,
                    updateVisibleState: updateVisibleState
                )
            }
            if case .pending = draftSaveState {
                return false
            }
            guard let queued = queuedDraftSave,
                  queued.snapshot.editorInstanceID == loadedDraftInstanceID
            else { return earlierResult }
            queuedDraftSave = nil
            let nextSnapshot = currentDraftSnapshot()
            guard hasUnsavedChanges(nextSnapshot) else { return true }
            guard !Task.isCancelled else { return false }
            return await saveDraftSnapshot(
                nextSnapshot,
                quiet: queued.quiet,
                updateVisibleState: queued.updateVisibleState
            )
        }

        guard !Task.isCancelled else { return false }
        let flightID = UUID()
        let task = Task { @MainActor in
            if savesFirstInstallDraft {
                await saveFirstInstallDraftSnapshot(
                    snapshot,
                    updateVisibleState: updateVisibleState
                )
            } else {
                await performDraftSaveSnapshot(
                    snapshot,
                    quiet: quiet,
                    updateVisibleState: updateVisibleState
                )
            }
        }
        activeDraftSave = DraftSaveFlight(id: flightID, snapshot: snapshot, task: task)
        let result = await task.value
        if activeDraftSave?.id == flightID {
            activeDraftSave = nil
        }
        guard !Task.isCancelled else { return false }
        guard loadedDraftInstanceID == snapshot.editorInstanceID else {
            return result
        }
        let latestSnapshot = currentDraftSnapshot()
        if !hasSameDraftContents(snapshot, latestSnapshot) {
            queuedDraftSave = QueuedDraftSave(
                snapshot: latestSnapshot,
                quiet: quiet,
                updateVisibleState: updateVisibleState
            )
        }
        if case .pending = draftSaveState {
            return false
        }
        if let queued = queuedDraftSave,
           queued.snapshot.editorInstanceID == loadedDraftInstanceID {
            queuedDraftSave = nil
            let rebasedSnapshot = currentDraftSnapshot()
            if hasUnsavedChanges(rebasedSnapshot) {
                guard !Task.isCancelled else { return false }
                return await saveDraftSnapshot(
                    rebasedSnapshot,
                    quiet: queued.quiet,
                    updateVisibleState: queued.updateVisibleState
                )
            }
        }
        return result
    }

    @discardableResult
    private func saveFirstInstallDraftSnapshot(
        _ snapshot: DraftSnapshot,
        updateVisibleState: Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard hasUnsavedChanges(snapshot) else {
            if isCurrentDraft(snapshot) {
                updateModelDraftDirty(false)
                if updateVisibleState {
                    draftSaveState = .clean
                }
            }
            return true
        }
        if updateVisibleState, isCurrentDraft(snapshot) {
            draftSaveState = .saving
        }
        guard let record = await model.saveFirstInstallDraft(
            entryID: snapshot.logicalEntryID,
            date: snapshot.date,
            title: snapshot.title,
            body: snapshot.body
        ) else {
            if isCurrentDraft(snapshot) {
                updateModelDraftDirty(true)
                if updateVisibleState {
                    draftSaveState = .failed
                }
            }
            return false
        }
        guard !Task.isCancelled else { return false }
        let savedTitle = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshotTitle = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedExactSnapshot = savedTitle == snapshotTitle
            && record.body == snapshot.body
        guard isCurrentDraft(snapshot) else { return savedExactSnapshot }
        draftRecoveryGeneration = max(draftRecoveryGeneration, record.generation)
        durableDraftRecoveryGeneration = max(
            durableDraftRecoveryGeneration,
            record.generation
        )
        draftRecoveryUpdatedAt = max(draftRecoveryUpdatedAt, record.updatedAt)
        if savedExactSnapshot {
            loadedDraftTitle = savedTitle
            loadedDraftBody = record.body
            let latest = currentDraftSnapshot()
            if hasSameDraftContents(snapshot, latest) {
                updateModelDraftDirty(false)
                if updateVisibleState {
                    draftSaveState = .saved(record.updatedAt)
                }
            } else {
                updateModelDraftDirty(true)
                if updateVisibleState {
                    draftSaveState = .edited
                }
                scheduleAutosave()
            }
            return true
        }
        updateModelDraftDirty(true)
        if updateVisibleState {
            draftSaveState = .edited
        }
        return false
    }

    @discardableResult
    private func performDraftSaveSnapshot(
        _ snapshot: DraftSnapshot,
        quiet: Bool,
        updateVisibleState: Bool
    ) async -> Bool {
        guard !Task.isCancelled,
              snapshot.rootSessionGeneration == model.journalRootSessionGeneration,
              snapshot.rootID == model.currentJournalRootID
        else {
            if updateVisibleState {
                draftSaveState = .failed
            }
            return false
        }
        if snapshot.editorInstanceID == loadedDraftInstanceID,
           case .restartRequired = draftSaveState {
            updateModelDraftDirty(true)
            model.statusMessage = "Restart Daypost before saving this draft again."
            return false
        }
        guard !model.isShowingTrash else {
            if isCurrentDraft(snapshot) {
                updateModelDraftDirty(false)
            }
            if updateVisibleState, isCurrentDraft(snapshot) {
                draftSaveState = .clean
                updateModelDraftDirty(false)
            }
            return true
        }
        guard hasUnsavedChanges(snapshot) else {
            if isCurrentDraft(snapshot) {
                updateModelDraftDirty(false)
            }
            if updateVisibleState, isCurrentDraft(snapshot) {
                draftSaveState = .clean
                updateModelDraftDirty(false)
            }
            return true
        }

        if updateVisibleState, isCurrentDraft(snapshot) {
            draftSaveState = .saving
        }
        guard let recoveryRecord = draftRecoveryRecord(for: snapshot) else {
            if isCurrentDraft(snapshot) {
                draftSaveState = .failed
                updateModelDraftDirty(true)
            }
            return false
        }
        let stableConflictEntryID = EntryID.recoveryConflictCopy(
            editorInstanceID: snapshot.editorInstanceID
        )
        if forceRecoveredDraftConflictCopy,
           isSameMountedDraftTarget(snapshot) {
            guard !Task.isCancelled else {
                updateModelDraftDirty(true)
                return false
            }
            let conflictOutcome = await model.saveConflictCopy(
                conflictEntryID: stableConflictEntryID,
                date: snapshot.date,
                title: snapshot.title,
                body: snapshot.body,
                knownBase: conflictCopyBaseVersion,
                recoveryRecord: recoveryRecord
            )
            guard !Task.isCancelled else {
                updateModelDraftDirty(true)
                return false
            }
            let completedVisibleSnapshot = isCurrentDraft(snapshot)
            switch conflictOutcome {
            case .saved(let conflictURL):
                forceRecoveredDraftConflictCopy = false
                conflictCopyURL = conflictURL
                conflictCopyBaseVersion = model.draftVersion(
                    logicalID: stableConflictEntryID
                )
                loadedDraftTitle = snapshot.normalizedTitle
                loadedDraftBody = snapshot.body
                finalizeDraftRecovery(for: snapshot)
                if updateVisibleState, completedVisibleSnapshot {
                    draftSaveState = .conflictSaved(conflictURL.lastPathComponent)
                    updateModelDraftDirty(false)
                }
                return true
            case .pending(let pendingSave):
                registerPendingDraftSave(
                    pendingSave,
                    snapshot: snapshot,
                    kind: .conflictCopy
                )
                return false
            case .recoveryRequired:
                if completedVisibleSnapshot {
                    draftSaveState = .restartRequired
                    updateModelDraftDirty(true)
                }
                return false
            case .failed:
                if updateVisibleState, completedVisibleSnapshot {
                    draftSaveState = .failed
                    updateModelDraftDirty(true)
                }
                return false
            }
        }
        if conflictCopyURL != nil {
            guard !Task.isCancelled else {
                updateModelDraftDirty(true)
                return false
            }
            let conflictOutcome = await model.saveConflictCopy(
                conflictEntryID: stableConflictEntryID,
                date: snapshot.date,
                title: snapshot.title,
                body: snapshot.body,
                knownBase: conflictCopyBaseVersion,
                recoveryRecord: recoveryRecord
            )
            guard !Task.isCancelled else {
                updateModelDraftDirty(true)
                return false
            }
            let completedVisibleSnapshot = isCurrentDraft(snapshot)
            switch conflictOutcome {
            case .saved(let updatedConflictURL):
                if isSameMountedDraftTarget(snapshot) {
                conflictCopyURL = updatedConflictURL
                conflictCopyBaseVersion = model.draftVersion(
                    logicalID: stableConflictEntryID
                )
                loadedDraftTitle = snapshot.normalizedTitle
                loadedDraftBody = snapshot.body
                }
                if updateVisibleState, completedVisibleSnapshot {
                    draftSaveState = .conflictSaved(updatedConflictURL.lastPathComponent)
                    updateModelDraftDirty(false)
                }
                if completedVisibleSnapshot {
                    updateModelDraftDirty(false)
                }
                finalizeDraftRecovery(for: snapshot)
                return true
            case .pending(let pendingSave):
                registerPendingDraftSave(
                    pendingSave,
                    snapshot: snapshot,
                    kind: .conflictCopy
                )
                return false
            case .recoveryRequired:
                if completedVisibleSnapshot {
                    draftSaveState = .restartRequired
                    updateModelDraftDirty(true)
                }
                return false
            case .failed:
                if updateVisibleState, completedVisibleSnapshot {
                    draftSaveState = .failed
                    updateModelDraftDirty(true)
                }
                if completedVisibleSnapshot {
                    updateModelDraftDirty(true)
                }
                return false
            }
        }
        guard !Task.isCancelled else {
            updateModelDraftDirty(true)
            return false
        }
        let outcome = await model.saveEntry(
            entryID: snapshot.entryID,
            logicalEntryID: snapshot.logicalEntryID,
            date: snapshot.date,
            title: snapshot.title,
            body: snapshot.body,
            base: snapshot.baseVersion,
            recoveryRecord: recoveryRecord,
            quiet: quiet
        )
        guard !Task.isCancelled else {
            updateModelDraftDirty(true)
            return false
        }
        if case .conflict = outcome {
            guard !Task.isCancelled else {
                updateModelDraftDirty(true)
                return false
            }
            let conflictOutcome = await model.saveConflictCopy(
                conflictEntryID: stableConflictEntryID,
                date: snapshot.date,
                title: snapshot.title,
                body: snapshot.body,
                knownBase: conflictCopyBaseVersion,
                recoveryRecord: recoveryRecord
            )
            guard !Task.isCancelled else {
                updateModelDraftDirty(true)
                return false
            }
            let completedVisibleSnapshot = isCurrentDraft(snapshot)
            switch conflictOutcome {
            case .saved(let conflictURL):
                if isSameMountedDraftTarget(snapshot) {
                conflictCopyURL = conflictURL
                conflictCopyBaseVersion = model.draftVersion(
                    logicalID: stableConflictEntryID
                )
                loadedDraftTitle = snapshot.normalizedTitle
                loadedDraftBody = snapshot.body
                }
                if updateVisibleState, completedVisibleSnapshot {
                    draftSaveState = .conflictSaved(conflictURL.lastPathComponent)
                    updateModelDraftDirty(false)
                }
                if completedVisibleSnapshot {
                    updateModelDraftDirty(false)
                }
                finalizeDraftRecovery(for: snapshot)
                return true
            case .pending(let pendingSave):
                registerPendingDraftSave(
                    pendingSave,
                    snapshot: snapshot,
                    kind: .conflictCopy
                )
                return false
            case .recoveryRequired:
                if completedVisibleSnapshot {
                    draftSaveState = .restartRequired
                    updateModelDraftDirty(true)
                }
                return false
            case .failed:
                if updateVisibleState, completedVisibleSnapshot {
                    draftSaveState = .failed
                    updateModelDraftDirty(true)
                }
                if completedVisibleSnapshot {
                    updateModelDraftDirty(true)
                }
                return false
            }
        }
        if case .recoveryRequired = outcome {
            if isCurrentDraft(snapshot) {
                draftSaveState = .restartRequired
                updateModelDraftDirty(true)
            }
            return false
        }
        if case .pending(let pendingSave) = outcome {
            registerPendingDraftSave(
                pendingSave,
                snapshot: snapshot,
                kind: .canonical
            )
            return false
        }
        let success = outcome.didSave
        let completedVisibleSnapshot = isCurrentDraft(snapshot)
        if case .saved(let savedVersion) = outcome,
           isSameMountedDraftTarget(snapshot) {
            // The user may have typed a newer revision while this flight was
            // suspended. Always advance the hidden CAS base for the same
            // mounted entry, but never replace the visible draft text.
            loadedDraftVersion = savedVersion
            loadedDraftEntryID = savedVersion.locator.storageBasename
            loadedDraftTitle = snapshot.normalizedTitle
            loadedDraftBody = snapshot.body
            pendingDraftLogicalID = nil
            pendingDraftOperationID = nil
            pendingDraftSnapshot = nil
            pendingDraftSaveKind = .canonical
            model.adoptSavedEntry(savedVersion)
            finalizeDraftRecovery(for: snapshot)
        }
        if completedVisibleSnapshot {
            updateModelDraftDirty(!success)
        }
        if updateVisibleState, completedVisibleSnapshot {
            if success {
                conflictCopyURL = nil
                conflictCopyBaseVersion = nil
                draftSaveState = .saved(Date())
                updateModelDraftDirty(false)
            } else {
                draftSaveState = draftMutationRequiresRestart
                    ? .restartRequired
                    : .failed
                updateModelDraftDirty(true)
            }
        }
        return success
    }

    private func reconcilePendingDraftSaveIfNeeded() {
        guard case .pending = draftSaveState else { return }
        guard let pendingOperationID = pendingDraftOperationID else {
            recoverPendingDraftMaterialization(retryCanonicalAsConflictCopy: false)
            return
        }
        guard let state = model.mutationState(operationID: pendingOperationID) else {
            recoverPendingDraftMaterialization(retryCanonicalAsConflictCopy: false)
            return
        }
        switch state {
            case .recoveryRequired:
                if case .canonical = pendingDraftSaveKind,
                   let logicalID = pendingDraftLogicalID
                        ?? pendingDraftSnapshot?.logicalEntryID,
                   let latest = model.draftVersion(logicalID: logicalID),
                   JournalPendingEntryMaterialization.evaluate(
                       operationID: pendingOperationID,
                       entryID: logicalID,
                       current: latest
                   ) == .exact {
                    // Cancellation of a confirmation task is unknown only
                    // until the exact operation-stamped revision can be
                    // materialized. Reuse the succeeded path below instead of
                    // creating a duplicate conflict copy for an already-
                    // committed nil-base create.
                    break
                }
                if case .conflictCopy = pendingDraftSaveKind {
                    forceRecoveredDraftConflictCopy = true
                }
                self.pendingDraftOperationID = nil
                pendingDraftLogicalID = nil
                pendingDraftSnapshot = nil
                pendingDraftSaveKind = .canonical
                draftSaveState = .recoveryRequired
                updateModelDraftDirty(true)
                return
            case .failed:
                let rejectedSnapshot = pendingDraftSnapshot
                let pendingConflict = model.mutationConflict(
                    operationID: pendingOperationID
                )
                let shouldConvertCanonicalConflictToCopy: Bool
                if case .conflictCopy = pendingDraftSaveKind {
                    forceRecoveredDraftConflictCopy = true
                    shouldConvertCanonicalConflictToCopy = false
                } else {
                    shouldConvertCanonicalConflictToCopy = pendingConflict != nil
                    if shouldConvertCanonicalConflictToCopy {
                        forceRecoveredDraftConflictCopy = true
                    }
                }
                let shouldRetryNewerDraft = rejectedSnapshot.map {
                    $0.editorInstanceID == loadedDraftInstanceID
                        && !hasSameDraftContents($0, currentDraftSnapshot())
                } ?? false
                self.pendingDraftOperationID = nil
                pendingDraftLogicalID = nil
                pendingDraftSnapshot = nil
                pendingDraftSaveKind = .canonical
                draftSaveState = .failed
                updateModelDraftDirty(true)
                if shouldRetryNewerDraft || shouldConvertCanonicalConflictToCopy {
                    queuedDraftSave = nil
                    scheduleDeferredDraftRetry(for: loadedDraftInstanceID)
                }
                return
            case .running, .pending:
                return
            case .succeeded:
                break
        }
        let logicalID = pendingDraftLogicalID ?? loadedDraftVersion?.id
        guard let logicalID else {
            recoverPendingDraftMaterialization(retryCanonicalAsConflictCopy: false)
            return
        }
        let latest = model.draftVersion(logicalID: logicalID)
        guard JournalPendingEntryMaterialization.evaluate(
            operationID: pendingOperationID,
            entryID: logicalID,
            current: latest
        ) == .exact,
              let latest
        else {
            recoverPendingDraftMaterialization(retryCanonicalAsConflictCopy: true)
            return
        }
        let persistedTitle = latest.entry.sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let persistedBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
            from: latest.entry.body,
            title: persistedTitle
        )
        let completedSaveKind = pendingDraftSaveKind
        let completedRecoverySnapshot = pendingDraftSnapshot
        pendingDraftSaveKind = .canonical
        if case .conflictCopy = completedSaveKind {
            let conflictURL = model.markdownURL(for: latest)
            conflictCopyURL = conflictURL
            conflictCopyBaseVersion = latest
            pendingDraftLogicalID = nil
            pendingDraftOperationID = nil
            pendingDraftSnapshot = nil
            loadedDraftTitle = persistedTitle
            loadedDraftBody = persistedBody
            if let completedRecoverySnapshot {
                finalizeDraftRecovery(for: completedRecoverySnapshot)
            }
            forceRecoveredDraftConflictCopy = false
            if draftTitle.trimmingCharacters(in: .whitespacesAndNewlines) == persistedTitle,
               draft == persistedBody {
                queuedDraftSave = nil
                draftSaveState = .conflictSaved(conflictURL.lastPathComponent)
                updateModelDraftDirty(false)
            } else {
                queuedDraftSave = nil
                draftSaveState = .edited
                updateModelDraftDirty(true)
                scheduleAutosave()
            }
            return
        }
        loadedDraftVersion = latest
        pendingDraftLogicalID = nil
        pendingDraftOperationID = nil
        pendingDraftSnapshot = nil
        pendingDraftSaveKind = .canonical
        loadedDraftEntryID = latest.locator.storageBasename
        loadedDraftTitle = persistedTitle
        loadedDraftBody = persistedBody
        model.adoptSavedEntry(latest)
        if let completedRecoverySnapshot {
            finalizeDraftRecovery(for: completedRecoverySnapshot)
        }
        if draftTitle.trimmingCharacters(in: .whitespacesAndNewlines) == persistedTitle,
           draft == persistedBody {
            queuedDraftSave = nil
            draftSaveState = .saved(Date())
            updateModelDraftDirty(false)
        } else {
            queuedDraftSave = nil
            draftSaveState = .edited
            updateModelDraftDirty(true)
            scheduleAutosave()
        }
    }

    private func recoverPendingDraftMaterialization(
        retryCanonicalAsConflictCopy: Bool
    ) {
        let interruptedKind = pendingDraftSaveKind
        let interruptedEditorID = pendingDraftSnapshot?.editorInstanceID
            ?? loadedDraftInstanceID
        // A missing or superseded terminal result leaves canonical identity
        // ambiguous. Any later explicit retry must preserve this draft under
        // its stable conflict-copy identity, never upgrade the ambiguity into
        // a canonical overwrite.
        forceRecoveredDraftConflictCopy = true
        pendingDraftOperationID = nil
        pendingDraftLogicalID = nil
        pendingDraftSnapshot = nil
        pendingDraftSaveKind = .canonical
        draftSaveState = .recoveryRequired
        updateModelDraftDirty(true)
        model.statusMessage = "The save completed, but its exact revision is no longer current. Your draft was preserved."
        guard retryCanonicalAsConflictCopy else { return }
        guard case .canonical = interruptedKind else { return }
        queuedDraftSave = nil
        scheduleDeferredDraftRetry(for: interruptedEditorID)
    }

    private func rebaseMountedDraftAfterDisjointMutationIfNeeded() {
        guard pendingDraftOperationID == nil,
              let loadedDraftVersion,
              let latest = model.draftVersion(logicalID: loadedDraftVersion.id),
              latest.revision != loadedDraftVersion.revision
        else { return }
        let latestTitle = latest.entry.sidecar.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let latestBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
            from: latest.entry.body,
            title: latestTitle
        )
        guard latestTitle == loadedDraftTitle,
              latestBody == loadedDraftBody
        else { return }
        self.loadedDraftVersion = latest
        loadedDraftEntryID = latest.locator.storageBasename
    }

    private func registerPendingDraftSave(
        _ pendingSave: JournalPendingEntrySave,
        snapshot: DraftSnapshot,
        kind: PendingDraftSaveKind
    ) {
        guard isSameMountedDraftTarget(snapshot) else { return }
        pendingDraftLogicalID = pendingSave.logicalID
        pendingDraftOperationID = pendingSave.operationID
        pendingDraftSnapshot = snapshot
        pendingDraftSaveKind = kind
        draftSaveState = .pending
        updateModelDraftDirty(true)
    }

    private func scheduleDeferredDraftRetry(for editorInstanceID: UUID) {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
            } catch {
                return
            }
            guard loadedDraftInstanceID == editorInstanceID,
                  hasUnsavedChanges(currentDraftSnapshot())
            else { return }
            await saveDraftSnapshot(
                currentDraftSnapshot(),
                quiet: true,
                updateVisibleState: true
            )
        }
    }

    private func insertPrompt(_ prompt: JournalPrompt) {
        insertSnippet(prompt.snippet)
    }

    private func insertTemplate(_ template: JournalTemplate) {
        insertSnippet(template.insertionSnippet)
    }

    private func insertSuggestion(_ suggestion: JournalSuggestion) {
        insertSnippet(suggestion.snippet)
    }

    private func insertDailyPrompt() {
        insertSnippet(dailyPrompt.snippet)
    }

    private func applyTextFormatting(_ action: EntryFormattingAction) {
        insertSnippet(action.snippet)
    }

    private func insertSnippet(_ snippet: String) {
        let separator = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : (draft.hasSuffix("\n") ? "\n" : "\n\n")
        draft += separator + snippet
        focusedEditorField = .body
    }

    private func insertMediaSummary() {
        let refs = model.visibleDayMedia.sorted(using: .oldest)
        guard !refs.isEmpty else { return }
        let lines = refs
            .map { "- \($0.journalSummaryLine(locationTitle: model.displayLocationTitle(for: $0)))" }
            .joined(separator: "\n")
        let separator = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : (draft.hasSuffix("\n") ? "\n" : "\n\n")
        draft += "\(separator)## Media Notes\n\(lines)"
        focusedEditorField = .body
    }

    private var isDraftClean: Bool {
        !hasUnsavedChanges(currentDraftSnapshot())
    }

    private var draftMutationRequiresRestart: Bool {
        if model.draftRecoveryRequiresRestart { return true }
        if case .restartRequired = draftSaveState { return true }
        return false
    }

    private var hasDraftText: Bool {
        !draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasMovableEntry: Bool {
        hasDraftText
        || !model.selectedEntry.sidecar.mediaRefs.isEmpty
        || !model.selectedEntry.sidecar.pinnedMedia.isEmpty
        || !model.selectedEntry.sidecar.hiddenMedia.isEmpty
    }

    private var draftCharacterCount: Int {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    private var draftNonEmptyLineCount: Int {
        draft
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .count
    }

    private var journalSuggestions: [JournalSuggestion] {
        let media = model.visibleDayMedia
        let photoCount = media.filter { $0.mediaType == .photo }.count
        let videoCount = media.filter { $0.mediaType == .video }.count
        var suggestions: [JournalSuggestion] = []

        if !media.isEmpty {
            let mediaSummary = [
                photoCount > 0 ? "\(photoCount) photos" : nil,
                videoCount > 0 ? "\(videoCount) videos" : nil
            ]
            .compactMap { $0 }
            .joined(separator: ", ")
            suggestions.append(
                JournalSuggestion(
                    title: "Photo Story",
                    systemImage: "photo.on.rectangle.angled",
                    snippet: "## Photo Story\n- What these \(mediaSummary) show:\n- Best moment:\n- What happened just before or after:\n"
                )
            )
        }

        if let locationSummary = model.displayLocationTitle(for: model.selectedEntry) {
            suggestions.append(
                JournalSuggestion(
                    title: "Place Note",
                    systemImage: "mappin.and.ellipse",
                    snippet: "## Place\n- Around \(locationSummary):\n- What it felt like:\n- Route or stop worth remembering:\n"
                )
            )
        }

        suggestions.append(
            JournalSuggestion(
                title: "Evening Review",
                systemImage: "moon.stars",
                snippet: "## Evening Review\n- Best part:\n- One surprise:\n- Something to follow up:\n"
            )
        )
        return suggestions
    }

    private var dayPreviewRefs: [MediaRef] {
        Array(model.visibleDayMedia.sorted(using: .oldest).prefix(10))
    }

    private var dailyPrompt: DailyPrompt {
        DailyPrompt.prompt(for: model.selectedDate)
    }

    private static var todayPromptHiddenDayKey: String {
        #if UI_TEST_SUPPORT
        // Each UI test journal root gets its own hidden-prompt flag.
        if let suffix = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"
        ], !suffix.isEmpty {
            return "LocalJournal.todayPromptHiddenDay.\(suffix)"
        }
        #endif
        return "LocalJournal.todayPromptHiddenDay"
    }

    private var todayPrompt: DailyPrompt {
        DailyPrompt.prompt(for: model.selectedDate, skipping: todayPromptSkips)
    }

    /// Today's prompt is offered only while today's entry is still empty and
    /// the writer has not hidden it for the day.
    private func showsTodayPrompt(bodyIsEmpty: Bool) -> Bool {
        bodyIsEmpty
            && !model.isShowingTrash
            && model.canEditSelectedEntry
            && Calendar.current.isDateInToday(model.selectedDate)
            && todayPromptHiddenDay != DateFormatting.dayString(from: model.selectedDate)
    }

    private func loadDraftFromSelectedEntry() {
        draftRecoveryTask?.cancel()
        let isInitialMount = loadedDraftEntryID.isEmpty
            && loadedDraftRootID == nil
        loadedDraftInstanceID = UUID()
        queuedDraftSave = nil
        draftRecoveryGeneration = 0
        durableDraftRecoveryGeneration = 0
        draftRecoveryUpdatedAt = .distantPast
        recoveryCandidate = nil
        forceRecoveredDraftConflictCopy = false
        didDiscardDraftRecoveryFloorForUITest = false
        draftDate = model.selectedEntry.date
        loadedDraftEntryID = model.selectedEntry.id
        loadedDraftRootID = model.currentJournalRootID
        loadedDraftRootSessionGeneration = model.journalRootSessionGeneration
        if isInitialMount {
            mountedDraftMutationFence.rebind(
                rootID: loadedDraftRootID,
                rootSessionGeneration: loadedDraftRootSessionGeneration
            )
        } else {
            mountedDraftMutationFence = MountedEditorDraftMutationFence(
                rootID: loadedDraftRootID,
                rootSessionGeneration: loadedDraftRootSessionGeneration
            )
        }
        let entryTitle = model.selectedEntry.sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? model.selectedEntry.displayTitle ?? ""
            : model.selectedEntry.sidecar.title
        let entryBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
            from: model.selectedEntry.body,
            title: entryTitle
        )
        loadedDraftTitle = entryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        loadedDraftBody = entryBody
        loadedDraftVersion = model.draftVersion(for: model.selectedEntry)
        let firstInstallRecord = model.selectedFirstInstallDraftID.flatMap {
            model.firstInstallDraftRecord(entryID: $0)
        }
        draftLogicalEntryID = firstInstallRecord?.entryID
            ?? loadedDraftVersion?.id
            ?? EntryID()
        if let firstInstallRecord {
            draftRecoveryGeneration = firstInstallRecord.generation
            durableDraftRecoveryGeneration = firstInstallRecord.generation
            draftRecoveryUpdatedAt = firstInstallRecord.updatedAt
        }
        pendingDraftLogicalID = nil
        pendingDraftOperationID = nil
        pendingDraftSnapshot = nil
        pendingDraftSaveKind = .canonical
        draftTitle = entryTitle
        draft = entryBody
        conflictCopyURL = nil
        conflictCopyBaseVersion = nil
        draftSaveState = .clean
        updateModelDraftDirty(false)
        applyAvailableDraftRecoveryIfNeeded()
    }

    private func updateModelDraftDirty(
        _ isDirty: Bool,
        mutationFence: MountedEditorDraftMutationFence? = nil
    ) {
        let mutationFence = mutationFence ?? mountedDraftMutationFence
        model.updateEditorDraftState(
            isDirty: isDirty,
            rootSessionGeneration: mutationFence.rootSessionGeneration
        )
    }

    #if UI_TEST_SUPPORT
    private var uiTestEditorLifecycleState: String {
        let focus: String
        switch focusedEditorField {
        case .title:
            focus = "title"
        case .body:
            focus = "body"
        case nil:
            focus = "none"
        }
        return "focus=\(focus);loaded=\(loadedDraftRootSessionGeneration);fence=\(mountedDraftMutationFence.rootSessionGeneration);model=\(model.journalRootSessionGeneration);dirty=\(model.hasUnsavedEditorDraft);draft=\(draft)"
    }
    #endif

    private func applyInitialPresentationIfNeeded() {
        guard !didApplyInitialPresentation else { return }
        didApplyInitialPresentation = true
        if let initialSheet {
            presentSheet(initialSheet)
        }
        if let initialSnippet,
           !initialSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !model.isShowingTrash {
            insertSnippet(initialSnippet)
            saveDraft(quiet: true)
            onConsumeInitialSnippet?()
        }
        guard autofocusBodyOnAppear, !model.isShowingTrash else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            focusedEditorField = .title
        }
    }

    private func reloadCurrentDayFromDisk() {
        autosaveTask?.cancel()
        let entry = model.selectedEntry
        Task { @MainActor in
            await model.select(entry: entry)
            loadDraftFromSelectedEntry()
        }
    }

    private var canRevealConflictCopy: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    private func revealConflictCopy(_ url: URL) {
        #if os(macOS)
        PlatformOpen.reveal(url)
        #endif
    }

    private func advanceDraftRecoveryGeneration() {
        guard draftRecoveryGeneration < UInt64.max else {
            model.statusMessage = "Local draft recovery reached its generation limit. Keep the editor open and save the journal."
            return
        }
        draftRecoveryGeneration += 1
        draftRecoveryUpdatedAt = Date()
    }

    private func scheduleDraftRecoveryPersistence() {
        // The background-cancellation UI test starts recovery explicitly from
        // its control. Suppress the ordinary 250 ms recovery task for that
        // isolated root so it cannot consume the one-shot return barrier first.
        guard !draftMutationRequiresRestart,
              !model.shouldExposeUITestDraftRecoveryBarrierControl
        else { return }
        if model.isFirstInstallDraft(entryID: draftLogicalEntryID) {
            let previousTask = draftRecoveryTask
            previousTask?.cancel()
            updateModelDraftDirty(hasUnsavedChanges(currentDraftSnapshot()))
            let snapshot = currentDraftSnapshot()
            draftRecoveryTask = Task { @MainActor in
                if let previousTask {
                    await previousTask.value
                }
                guard !Task.isCancelled else { return }
                do {
                    try await Task.sleep(nanoseconds: 200_000_000)
                } catch {
                    return
                }
                _ = await saveDraftSnapshot(
                    snapshot,
                    quiet: true,
                    updateVisibleState: true
                )
            }
            return
        }
        let currentSnapshot = currentDraftSnapshot()
        let hasUnsavedText = hasUnsavedChanges(currentSnapshot)
        let needsCleanBaselineMarker = !hasUnsavedText && (
            draftRecoveryGeneration > 0
                || durableDraftRecoveryGeneration > 0
                || activeDraftSave != nil
                || pendingDraftOperationID != nil
                || queuedDraftSave != nil
        )
        guard !isApplyingDraftRecovery,
              !model.isShowingTrash,
              hasUnsavedText || needsCleanBaselineMarker,
              loadedDraftRootID == model.currentJournalRootID,
              model.journalRepositoryRootID != nil
        else { return }
        let previousTask = draftRecoveryTask
        previousTask?.cancel()
        advanceDraftRecoveryGeneration()
        var snapshot = currentDraftSnapshot()
        snapshot.marksCleanBaseline = needsCleanBaselineMarker
        updateModelDraftDirty(true)
        draftRecoveryTask = Task { @MainActor in
            if let previousTask {
                await previousTask.value
            }
            guard !Task.isCancelled else { return }
            if !snapshot.marksCleanBaseline {
                do {
                    try await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    return
                }
            }
            let persisted = await ensureDraftRecoveryPersisted(snapshot)
            guard snapshot.editorInstanceID == loadedDraftInstanceID,
                  snapshot.recoveryGeneration == draftRecoveryGeneration
            else { return }
            if persisted {
                if !hasUnsavedChanges(currentDraftSnapshot()),
                   activeDraftSave == nil,
                   pendingDraftOperationID == nil {
                    draftSaveState = .clean
                    updateModelDraftDirty(false)
                }
            } else {
                draftSaveState = .failed
                updateModelDraftDirty(true)
            }
        }
    }

    private func draftRecoveryRecord(
        for snapshot: DraftSnapshot
    ) -> JournalDraftRecoveryRecord? {
        guard snapshot.recoveryGeneration > 0,
              let stableRootID = model.journalRepositoryRootID,
              snapshot.rootID == model.currentJournalRootID
        else { return nil }
        return JournalDraftRecoveryRecord(
            rootID: stableRootID,
            editorInstanceID: snapshot.editorInstanceID,
            generation: snapshot.recoveryGeneration,
            entryID: snapshot.logicalEntryID,
            date: snapshot.date,
            title: snapshot.title,
            body: snapshot.body,
            baseRevision: snapshot.baseVersion?.revision,
            updatedAt: snapshot.recoveryUpdatedAt,
            marksCleanBaseline: snapshot.marksCleanBaseline
        )
    }

    @discardableResult
    private func ensureDraftRecoveryPersisted(
        _ snapshot: DraftSnapshot
    ) async -> Bool {
        guard !draftMutationRequiresRestart else {
            updateModelDraftDirty(true)
            return false
        }
        guard snapshot.recoveryGeneration > durableDraftRecoveryGeneration else {
            return true
        }
        guard let record = draftRecoveryRecord(for: snapshot) else { return false }
        let saved = await model.saveDraftRecoveryRecord(record)
        if saved,
           snapshot.editorInstanceID == loadedDraftInstanceID {
            durableDraftRecoveryGeneration = max(
                durableDraftRecoveryGeneration,
                snapshot.recoveryGeneration
            )
        }
        return saved
    }

    private func persistDraftRecoveryIfNeeded() {
        guard !draftMutationRequiresRestart else {
            updateModelDraftDirty(true)
            return
        }
        guard hasUnsavedChanges(currentDraftSnapshot()) else { return }
        if model.isFirstInstallDraft(entryID: draftLogicalEntryID) {
            let snapshot = currentDraftSnapshot()
            Task { @MainActor in
                _ = await saveDraftSnapshot(
                    snapshot,
                    quiet: true,
                    updateVisibleState: false
                )
            }
            return
        }
        draftRecoveryTask?.cancel()
        advanceDraftRecoveryGeneration()
        let snapshot = currentDraftSnapshot()
        Task { @MainActor in
            _ = await ensureDraftRecoveryPersisted(snapshot)
        }
    }

    private func finalizeDraftRecovery(for snapshot: DraftSnapshot) {
        guard snapshot.recoveryGeneration > 0,
              let expectedRootID = draftRecoveryRecord(for: snapshot)?.rootID
        else { return }
        Task { @MainActor in
            _ = await model.removeDraftRecoveryRecord(
                editorInstanceID: snapshot.editorInstanceID,
                throughGeneration: snapshot.recoveryGeneration,
                expectedRootID: expectedRootID
            )
        }
    }

    private func applyAvailableDraftRecoveryIfNeeded() {
        guard !model.isShowingTrash,
              let stableRootID = model.journalRepositoryRootID,
              !model.draftRecoveryRecords.isEmpty
        else {
            if model.draftRecoveryRecords.isEmpty {
                recoveryCandidate = nil
            }
            return
        }
        if let alreadyDurableConflictCopy = model.draftRecoveryRecords.first(where: { record in
            guard record.rootID == stableRootID else { return false }
            let conflictEntryID = EntryID.recoveryConflictCopy(
                editorInstanceID: record.editorInstanceID
            )
            guard let conflictCopy = model.draftVersion(logicalID: conflictEntryID),
                  Calendar.current.isDate(conflictCopy.entry.date, inSameDayAs: record.date)
            else { return false }
            let persistedTitle = conflictCopy.entry.sidecar.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let persistedBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
                from: conflictCopy.entry.body,
                title: persistedTitle
            )
            return persistedTitle
                    == record.title.trimmingCharacters(in: .whitespacesAndNewlines)
                && persistedBody == record.body
        }) {
            if recoveryCandidate?.editorInstanceID
                == alreadyDurableConflictCopy.editorInstanceID {
                recoveryCandidate = nil
            }
            Task { @MainActor in
                _ = await model.removeDraftRecoveryRecord(
                    editorInstanceID: alreadyDurableConflictCopy.editorInstanceID,
                    throughGeneration: alreadyDurableConflictCopy.generation,
                    expectedRootID: alreadyDurableConflictCopy.rootID
                )
            }
            return
        }
        // A clean-baseline marker is a generation tombstone for an older
        // dirty draft. Once that exact text is canonical, clean it globally so
        // it cannot surface as a recovery candidate while another entry is
        // selected.
        if let completedCleanMarker = model.draftRecoveryRecords.first(where: { record in
            guard record.rootID == stableRootID,
                  record.marksCleanBaseline,
                  let entryID = record.entryID,
                  let version = model.draftVersion(logicalID: entryID)
            else { return false }
            let persistedTitle = version.entry.sidecar.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let persistedBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
                from: version.entry.body,
                title: persistedTitle
            )
            return persistedTitle
                    == record.title.trimmingCharacters(in: .whitespacesAndNewlines)
                && persistedBody == record.body
        }) {
            if recoveryCandidate?.editorInstanceID
                == completedCleanMarker.editorInstanceID {
                recoveryCandidate = nil
            }
            Task { @MainActor in
                _ = await model.removeDraftRecoveryRecord(
                    editorInstanceID: completedCleanMarker.editorInstanceID,
                    throughGeneration: completedCleanMarker.generation,
                    expectedRootID: completedCleanMarker.rootID
                )
            }
            return
        }
        if let current = model.draftRecoveryRecords.first(where: {
            $0.editorInstanceID == loadedDraftInstanceID
        }) {
            draftRecoveryGeneration = max(draftRecoveryGeneration, current.generation)
            durableDraftRecoveryGeneration = max(
                durableDraftRecoveryGeneration,
                current.generation
            )
            draftRecoveryUpdatedAt = max(draftRecoveryUpdatedAt, current.updatedAt)
            return
        }

        let selectedLogicalID = loadedDraftVersion?.id
        let selectedRecords = model.draftRecoveryRecords.filter { record in
            guard record.rootID == stableRootID else { return false }
            if let selectedLogicalID {
                return record.entryID == selectedLogicalID
            }
            return loadedDraftVersion == nil
                && record.baseRevision == nil
                && Calendar.current.isDate(record.date, inSameDayAs: draftDate)
        }
        if let cleanMarker = selectedRecords.first(where: \.marksCleanBaseline) {
            let markerTitle = cleanMarker.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if markerTitle == loadedDraftTitle,
               cleanMarker.body == loadedDraftBody {
                recoveryCandidate = nil
                Task { @MainActor in
                    _ = await model.removeDraftRecoveryRecord(
                        editorInstanceID: cleanMarker.editorInstanceID,
                        throughGeneration: cleanMarker.generation,
                        expectedRootID: cleanMarker.rootID
                    )
                }
            } else {
                // A differing canonical revision might be an older local save
                // that finished late, or it might be unrelated external work.
                // Without durable lineage proof those cases are
                // indistinguishable. Require an explicit recovery choice so A
                // can never silently CAS-overwrite external C.
                recoveryCandidate = cleanMarker
            }
            return
        }
        // The stable conflict-copy identity belongs to this editor recovery
        // lineage. If that copy exists but no longer matches the newest
        // recovery record, the record is not an ordinary canonical rebase even
        // when its old base revision still matches. Require an explicit
        // recovery choice so a relaunch cannot route D2 back over canonical or
        // silently replace the already-durable D1 copy.
        if let divergentConflictRecord = selectedRecords.first(where: { record in
            let conflictEntryID = EntryID.recoveryConflictCopy(
                editorInstanceID: record.editorInstanceID
            )
            return model.draftVersion(logicalID: conflictEntryID) != nil
        }) {
            recoveryCandidate = divergentConflictRecord
            return
        }
        if let alreadyDurable = selectedRecords.first(where: { record in
            record.entryID == selectedLogicalID
                && record.title.trimmingCharacters(in: .whitespacesAndNewlines) == loadedDraftTitle
                && record.body == loadedDraftBody
        }) {
            recoveryCandidate = nil
            Task { @MainActor in
                _ = await model.removeDraftRecoveryRecord(
                    editorInstanceID: alreadyDurable.editorInstanceID,
                    throughGeneration: alreadyDurable.generation,
                    expectedRootID: alreadyDurable.rootID
                )
            }
            return
        }
        if let exact = selectedRecords.first(where: { record in
            if let loadedDraftVersion {
                return record.entryID == loadedDraftVersion.id
                    && record.baseRevision == loadedDraftVersion.revision
            }
            return record.baseRevision == nil
                && loadedDraftVersion == nil
                && Calendar.current.isDate(record.date, inSameDayAs: draftDate)
        }) {
            applyRecoveredDraft(exact, forceConflictCopy: false)
            return
        }
        // Never offer another existing entry's checkpoint here: one tap on
        // Discard would delete that entry's unsaved writing. Only a record
        // whose entry no longer exists anywhere has no better home.
        recoveryCandidate = selectedRecords.first
            ?? model.orphanedDraftRecoveryRecord()
    }

    private func applyRecoveredDraft(
        _ record: JournalDraftRecoveryRecord,
        forceConflictCopy: Bool
    ) {
        isApplyingDraftRecovery = true
        loadedDraftInstanceID = record.editorInstanceID
        draftLogicalEntryID = record.entryID ?? EntryID()
        draftRecoveryGeneration = record.generation
        durableDraftRecoveryGeneration = record.generation
        draftRecoveryUpdatedAt = record.updatedAt
        draftDate = record.date
        draftTitle = record.title
        draft = record.body
        recoveryCandidate = nil
        forceRecoveredDraftConflictCopy = forceConflictCopy
        draftSaveState = .edited
        updateModelDraftDirty(true)
        DispatchQueue.main.async {
            isApplyingDraftRecovery = false
        }
    }

    /// Names the writing a recovery banner offers, so it can never be
    /// mistaken for the open entry when it belongs elsewhere.
    private func draftRecoveryLabel(
        for record: JournalDraftRecoveryRecord
    ) -> String {
        let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return String(title.prefix(40)) }
        let firstLine = record.body
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        if let firstLine { return String(firstLine.prefix(40)) }
        return record.date.formatted(date: .abbreviated, time: .omitted)
    }

    private func restoreRecoveryCandidateAsConflictCopy() {
        guard let recoveryCandidate else { return }
        applyRecoveredDraft(recoveryCandidate, forceConflictCopy: true)
    }

    private func discardRecoveryCandidate() {
        guard let candidate = recoveryCandidate else { return }
        recoveryCandidate = nil
        Task { @MainActor in
            _ = await model.removeDraftRecoveryRecord(
                editorInstanceID: candidate.editorInstanceID,
                throughGeneration: candidate.generation,
                expectedRootID: candidate.rootID
            )
        }
    }

    private func persistCurrentDraftIfNeeded() {
        guard !model.isShowingTrash else { return }
        let snapshot = currentDraftSnapshot()
        guard hasUnsavedChanges(snapshot) else { return }
        Task { @MainActor in
            await saveDraftSnapshot(snapshot, quiet: true, updateVisibleState: false)
        }
    }

    private func persistCurrentDraftForBackground() {
        guard !model.isShowingTrash else { return }
        guard hasUnsavedChanges(currentDraftSnapshot()) else { return }
        guard !draftMutationRequiresRestart else {
            updateModelDraftDirty(true)
            return
        }
        if model.isFirstInstallDraft(entryID: draftLogicalEntryID) {
            draftRecoveryTask?.cancel()
            let snapshot = currentDraftSnapshot()
            Task { @MainActor in
                _ = await saveDraftSnapshot(
                    snapshot,
                    quiet: true,
                    updateVisibleState: false
                )
            }
            return
        }
        let previousRecoveryTask = draftRecoveryTask
        previousRecoveryTask?.cancel()
        draftRecoveryTask = nil
        advanceDraftRecoveryGeneration()
        let snapshot = currentDraftSnapshot()
        #if os(iOS)
        if let coordinator = backgroundDraftSaveCoordinator {
            queuedDraftSave = QueuedDraftSave(
                snapshot: snapshot,
                quiet: true,
                updateVisibleState: false
            )
            let admitted = coordinator.startAuxiliary {
                if let previousRecoveryTask {
                    await previousRecoveryTask.value
                }
                guard !Task.isCancelled else { return }
                let persisted = await ensureDraftRecoveryPersisted(snapshot)
                if !persisted,
                   snapshot.editorInstanceID == loadedDraftInstanceID {
                    updateModelDraftDirty(true)
                }
            }
            if admitted { return }
        }
        let coordinator = DraftBackgroundSaveCoordinator()
        backgroundDraftSaveCoordinator = coordinator
        coordinator.start {
            if let previousRecoveryTask {
                await previousRecoveryTask.value
            }
            guard !Task.isCancelled else { return }
            _ = await saveDraftSnapshot(
                snapshot,
                quiet: true,
                updateVisibleState: false
            )
            if case .pending = draftSaveState {
                _ = await waitForPendingDraftTerminal()
            }
            guard !Task.isCancelled else { return }
            if pendingDraftOperationID == nil,
               hasUnsavedChanges(currentDraftSnapshot()) {
                _ = await saveDraftSnapshot(
                    currentDraftSnapshot(),
                    quiet: true,
                    updateVisibleState: false
                )
            }
        } onExpiration: {
            activeDraftSave?.task.cancel()
        } onEnd: {
            if backgroundDraftSaveCoordinator === coordinator {
                backgroundDraftSaveCoordinator = nil
            }
        }
        #else
        persistCurrentDraftIfNeeded()
        #endif
    }

    private func closeEditorAfterSaving(downwardVelocity: CGFloat = 0) {
        guard !isClosing else { return }
        isClosing = true
        autosaveTask?.cancel()
        // End editing before freezing the save snapshot. On iOS the native
        // text field can expose its latest accessibility value one input
        // transaction before SwiftUI publishes the binding update.
        dismissEditorKeyboard()
        #if os(iOS)
        let animationStartedAt = Date()
        let dismissalDuration = beginEditorDismissalAnimation(
            downwardVelocity: downwardVelocity
        )
        #endif
        Task { @MainActor in
            await Task.yield()
            // One short run-loop handoff is enough for UIKit to publish the
            // final marked-text transaction. The old fixed 300 ms pause made
            // every Done tap feel unresponsive even when saving was local.
            try? await Task.sleep(for: .milliseconds(45))
            let snapshot = currentDraftSnapshot()
            // Nothing to save: close right away. Running a save here used to
            // fail on unrelated state (for example a journal reopen that bumped
            // the root session) and bounce the editor back, so Done "sometimes
            // did nothing" on an entry the user had only looked at.
            let hasNoSaveInFlight: Bool = {
                if case .pending = draftSaveState { return false }
                return pendingDraftOperationID == nil && activeDraftSave == nil
            }()
            if hasNoSaveInFlight, !hasUnsavedChanges(snapshot) {
                #if os(iOS)
                await finishEditorDismissalAnimation(
                    duration: dismissalDuration,
                    startedAt: animationStartedAt
                )
                #endif
                updateModelDraftDirty(false)
                onClose?()
                return
            }
            var saved = await saveDraftSnapshot(
                snapshot,
                quiet: true,
                updateVisibleState: true
            )
            if case .pending = draftSaveState {
                saved = await waitForPendingDraftTerminal()
            }
            let reachedSafeTerminal: Bool
            switch draftSaveState {
            case .clean, .locallySaved, .saved, .conflictSaved:
                reachedSafeTerminal = true
            case .edited, .saving, .pending, .recoveryRequired,
                 .restartRequired, .failed:
                reachedSafeTerminal = false
            }
            guard saved || reachedSafeTerminal else {
                isClosing = false
                #if os(iOS)
                resetPullToClose(animated: true)
                #endif
                // Say why the editor stayed open instead of silently bouncing.
                let reason = model.statusMessage
                model.postUserNotice(
                    reason.isEmpty || reason == "Ready"
                        ? "Couldn't save this entry, so it stayed open. Try Done again."
                        : "Entry stayed open: \(reason)",
                    seconds: 5
                )
                return
            }
            #if os(iOS)
            await finishEditorDismissalAnimation(
                duration: dismissalDuration,
                startedAt: animationStartedAt
            )
            #endif
            // A canonical save is already clean; a local-only save is also
            // safe to unmount because its exact-base recovery checkpoint is
            // durable. Reopening the entry restores and promotes it.
            updateModelDraftDirty(false)
            onClose?()
        }
    }

    #if os(iOS)
    private func finishEditorDismissalAnimation(
        duration: TimeInterval,
        startedAt: Date
    ) async {
        let remaining = max(duration - Date().timeIntervalSince(startedAt), 0)
        if remaining > 0 {
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
        }
    }

    private func resistedPullToCloseOffset(_ translation: CGFloat) -> CGFloat {
        guard translation > 0 else { return 0 }
        let linearDistance = min(translation, 300)
        let overflow = max(translation - linearDistance, 0)
        return linearDistance + sqrt(overflow) * 7
    }

    @discardableResult
    private func beginEditorDismissalAnimation(
        downwardVelocity: CGFloat
    ) -> TimeInterval {
        // The measured viewport is shortened by the keyboard while it is up.
        // Done dismisses the keyboard in the same pass, so the editor grows
        // back to full height; travel by the full screen so it always leaves.
        let viewportHeight = max(
            editorViewportHeight,
            UIScreen.main.bounds.height
        )
        let targetOffset = viewportHeight + 72
        let remainingDistance = max(
            targetOffset - editorPresentationOffset,
            1
        )
        let carriedVelocity = max(downwardVelocity, 0)
        let duration: TimeInterval
        if reduceMotion {
            duration = 0.12
        } else if carriedVelocity > 80 {
            duration = min(max(remainingDistance / carriedVelocity, 0.20), 0.36)
        } else {
            duration = 0.34
        }
        let animation: Animation = reduceMotion
            ? .easeOut(duration: duration)
            : .timingCurve(0.22, 0.78, 0.18, 1, duration: duration)
        withAnimation(animation) {
            editorPresentationOffset = targetOffset
        }
        return duration
    }

    private func resetPullToClose(animated: Bool) {
        if animated {
            withAnimation(
                reduceMotion
                    ? .easeOut(duration: 0.12)
                    : .spring(response: 0.34, dampingFraction: 0.82)
            ) {
                editorPresentationOffset = 0
            }
        } else {
            editorPresentationOffset = 0
        }
    }
    #endif

    private func waitForPendingDraftTerminal(
        timeout: TimeInterval = 8
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            reconcilePendingDraftSaveIfNeeded()
            switch draftSaveState {
            case .clean, .locallySaved, .saved, .conflictSaved:
                return true
            case .recoveryRequired, .restartRequired, .failed:
                return false
            case .edited, .saving, .pending:
                break
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return false
            }
        }
        updateModelDraftDirty(true)
        model.statusMessage = "Save confirmation timed out. The editor remains open."
        return false
    }

    private func currentDraftSnapshot() -> DraftSnapshot {
        DraftSnapshot(
            editorInstanceID: loadedDraftInstanceID,
            logicalEntryID: draftLogicalEntryID,
            entryID: loadedDraftEntryID,
            date: draftDate,
            title: draftTitle,
            normalizedTitle: draftTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            body: draft,
            baseVersion: loadedDraftVersion,
            rootID: loadedDraftRootID,
            rootSessionGeneration: loadedDraftRootSessionGeneration,
            recoveryGeneration: draftRecoveryGeneration,
            recoveryUpdatedAt: draftRecoveryUpdatedAt,
            marksCleanBaseline: false
        )
    }

    private var currentExportMarkdown: String {
        var sidecar = JournalSidecar(date: DateFormatting.dayString(from: draftDate))
        sidecar.title = draftTitle
        return JournalEntry(date: draftDate, body: draft, sidecar: sidecar).exportMarkdown
    }

    private var exportSubject: String {
        let trimmedTitle = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? DateFormatting.dayString(from: draftDate) : trimmedTitle
    }

    private func copyCurrentMarkdown() {
        let markdown = currentExportMarkdown
        PlatformOpen.copyText(markdown)
        #if UI_TEST_SUPPORT
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_SYSTEM_ACTION_PROBE"
        ] == "1" {
            copiedMarkdownProbe = markdown
        }
        #endif
        model.statusMessage = "Copied Markdown for \(DateFormatting.dayString(from: draftDate))"
        model.postUserNotice("Copied Markdown")
    }

    private func hasUnsavedChanges(_ snapshot: DraftSnapshot) -> Bool {
        snapshot.body != loadedDraftBody || snapshot.normalizedTitle != loadedDraftTitle
    }

    private func hasSameDraftContents(_ lhs: DraftSnapshot, _ rhs: DraftSnapshot) -> Bool {
        lhs.editorInstanceID == rhs.editorInstanceID
            && lhs.normalizedTitle == rhs.normalizedTitle
            && lhs.body == rhs.body
            && Calendar.current.isDate(lhs.date, inSameDayAs: rhs.date)
    }

    private func isCurrentDraft(_ snapshot: DraftSnapshot) -> Bool {
        snapshot.editorInstanceID == loadedDraftInstanceID
        && snapshot.rootSessionGeneration == model.journalRootSessionGeneration
        && snapshot.rootID == model.currentJournalRootID
        && Calendar.current.isDate(draftDate, inSameDayAs: snapshot.date)
        && model.selectedEntry.id == snapshot.entryID
        && draftTitle == snapshot.title
        && draft == snapshot.body
    }

    private func isSameMountedDraftTarget(_ snapshot: DraftSnapshot) -> Bool {
        snapshot.editorInstanceID == loadedDraftInstanceID
        && snapshot.rootSessionGeneration == model.journalRootSessionGeneration
        && snapshot.rootID == model.currentJournalRootID
        && loadedDraftRootSessionGeneration == snapshot.rootSessionGeneration
        && loadedDraftRootID == snapshot.rootID
        && loadedDraftEntryID == snapshot.entryID
        && Calendar.current.isDate(draftDate, inSameDayAs: snapshot.date)
    }

    private var shouldPreserveDraftAcrossRootTransition: Bool {
        hasUnsavedChanges(currentDraftSnapshot())
            || activeDraftSave != nil
            || pendingDraftOperationID != nil
            || draftRecoveryGeneration > durableDraftRecoveryGeneration
    }

    private struct DraftSnapshot: Sendable {
        var editorInstanceID: UUID
        var logicalEntryID: EntryID
        var entryID: String
        var date: Date
        var title: String
        var normalizedTitle: String
        var body: String
        var baseVersion: VersionedEntry?
        var rootID: JournalRootID?
        var rootSessionGeneration: UInt64
        var recoveryGeneration: UInt64
        var recoveryUpdatedAt: Date
        var marksCleanBaseline: Bool
    }

    /// Confirmation and popover actions retain the editor identity that
    /// opened them. A later root transition or selection replacement must not
    /// redirect a delayed destructive/date action to another entry.
    private struct PendingEditorTrashMove {
        var snapshot: DraftSnapshot
        var targetBeforeSave: MountedEntryLifecycleTarget
    }

    private struct PendingEditorDateAction {
        var snapshot: DraftSnapshot
        var targetBeforeSave: MountedEntryLifecycleTarget
        var shouldMoveEntry: Bool
    }

    private struct PendingEditorSheetOrigin {
        var editorInstanceID: UUID
        var target: MountedEntryLifecycleTarget
    }

    private struct DraftSaveFlight {
        var id: UUID
        var snapshot: DraftSnapshot
        var task: Task<Bool, Never>
    }

    private struct QueuedDraftSave {
        var snapshot: DraftSnapshot
        var quiet: Bool
        var updateVisibleState: Bool
    }

    private enum PendingDraftSaveKind {
        case canonical
        case conflictCopy
    }

    private enum EditorFocusField: Hashable {
        case title
        case body
    }

    private struct EditingSafetyReadOnlyNotice: View {
        var title: String
        var detail: String?
        var isWaiting = false
        var onOpenSettings: (() -> Void)?

        private var accent: Color { isWaiting ? .blue : .orange }

        var body: some View {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isWaiting ? "icloud.and.arrow.down" : "lock.shield")
                    .foregroundStyle(accent)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .accessibilityIdentifier(
                            "journal-attention-notice"
                        )
                    Text(
                        detail
                            ?? "Daypost could not finish setting up this journal automatically."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    if let onOpenSettings {
                        Button("Review", action: onOpenSettings)
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                            .accessibilityIdentifier(
                                "journal-attention-review"
                            )
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(accent.opacity(0.22), lineWidth: 1)
            }
        }
    }

    /// Defensive presentation for restored navigation state or non-list entry
    /// points. Ordinary mobile row taps stay on the timeline until hydration;
    /// this prevents an inventory placeholder from ever looking like content.
    private struct ICloudEntryDownloadDetailState: View {
        var date: Date

        var body: some View {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Downloading entry")
                    .font(.title3.weight(.semibold))
                Text(
                    "This row is available from the iCloud index. Its text is downloading now."
                )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(DateFormatting.dayString(from: date))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("icloud-entry-download-state")
        }
    }

    private struct JournalTitleEditorField: View {
        @Binding var text: String
        var focusedField: FocusState<EditorFocusField?>.Binding
        var isDisabled: Bool

        var body: some View {
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text("Title")
                        .font(JournalTypography.editorTitle)
                        .foregroundStyle(.secondary.opacity(0.42))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $text)
                    .font(JournalTypography.editorTitle)
                    .textFieldStyle(.plain)
                    .focused(focusedField, equals: .title)
                    .submitLabel(.next)
                    .onSubmit {
                        guard !isDisabled else { return }
                        focusedField.wrappedValue = .body
                    }
                    .disabled(isDisabled)
                    .accessibilityLabel("Title")
                    .accessibilityIdentifier("entry-title-field")
                    .modifier(
                        NativeEditorTextSynchronizationModifier(
                            text: $text,
                            focusedField: focusedField,
                            editorField: .title,
                            accessibilityIdentifier: "entry-title-field"
                        )
                    )
            }
        }
    }

    /// `XCUIElement.typeText` and very fast hardware-keyboard input can make
    /// UIKit expose the newest `UITextField.text` one transaction before
    /// SwiftUI publishes the `TextField` binding. Saving or moving focus in
    /// that interval used to drop the final character. Mirror the native
    /// editing-change notification into the same binding; normal SwiftUI
    /// updates are idempotent, and only the requested active editor field is
    /// eligible. The body uses the same fence so a native text transaction
    /// accepted while a journal-root close is draining cannot remain invisible
    /// to the dirty-draft veto.
    private struct NativeEditorTextSynchronizationModifier: ViewModifier {
        @Binding var text: String
        var focusedField: FocusState<EditorFocusField?>.Binding
        let editorField: EditorFocusField
        let accessibilityIdentifier: String
        @State private var activeNativeFieldID: ObjectIdentifier?

        @ViewBuilder
        func body(content: Content) -> some View {
            #if os(iOS)
            content.onReceive(
                NotificationCenter.default.publisher(
                    for: UITextField.textDidChangeNotification
                )
            ) { notification in
                guard let textField = notification.object as? UITextField,
                      textField.isFirstResponder,
                      matchesActiveEditorInput(textField)
                else { return }
                activeNativeFieldID = ObjectIdentifier(textField)
                synchronizeCommittedText(from: textField)
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UITextField.textDidEndEditingNotification
                )
            ) { notification in
                guard let textField = notification.object as? UITextField,
                      activeNativeFieldID == ObjectIdentifier(textField)
                else { return }
                synchronizeCommittedText(from: textField)
                activeNativeFieldID = nil
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UITextView.textDidChangeNotification
                )
            ) { notification in
                guard let textView = notification.object as? UITextView,
                      textView.isFirstResponder,
                      matchesActiveEditorInput(textView)
                else { return }
                activeNativeFieldID = ObjectIdentifier(textView)
                synchronizeCommittedText(from: textView)
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UITextView.textDidEndEditingNotification
                )
            ) { notification in
                guard let textView = notification.object as? UITextView,
                      activeNativeFieldID == ObjectIdentifier(textView)
                else { return }
                synchronizeCommittedText(from: textView)
                activeNativeFieldID = nil
            }
            #else
            content
            #endif
        }

        #if os(iOS)
        private func matchesActiveEditorInput(_ view: UIView) -> Bool {
            activeNativeFieldID == ObjectIdentifier(view)
                || viewOrAncestor(view, hasAccessibilityIdentifier: accessibilityIdentifier)
                || focusedField.wrappedValue == editorField
        }

        private func viewOrAncestor(
            _ view: UIView,
            hasAccessibilityIdentifier identifier: String
        ) -> Bool {
            var candidate: UIView? = view
            while let current = candidate {
                if current.accessibilityIdentifier == identifier {
                    return true
                }
                candidate = current.superview
            }
            return false
        }

        private func synchronizeCommittedText(from textField: UITextField) {
            guard textField.markedTextRange == nil,
                  let nativeText = textField.text,
                  nativeText != text else { return }
            text = nativeText
        }

        private func synchronizeCommittedText(from textView: UITextView) {
            guard textView.markedTextRange == nil,
                  let nativeText = textView.text,
                  nativeText != text else { return }
            text = nativeText
        }
        #endif
    }

    /// Placeholder for the same-day media strip while it has nothing to paint:
    /// a skeleton while Photos is checked, or a clear next step when it can't
    /// be (issue #3). Never a blank gap.
    private struct DayMediaScanStatusView: View {
        var state: DayMediaScanState
        var onRetry: () -> Void
        var onOpenSettings: () -> Void

        var body: some View {
            switch state {
            case .idle:
                EmptyView()
            case .scanning:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        ForEach(0..<3, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.secondary.opacity(0.12))
                                .aspectRatio(1, contentMode: .fit)
                        }
                    }
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading this day's photos from your library…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Loading this day's photos from your library")
                .accessibilityIdentifier("entry-body-media-loading")
            case .failed:
                notice(
                    systemImage: "exclamationmark.triangle",
                    title: "Couldn't load this day's photos",
                    detail: "Photos didn't respond. Your writing is saved either way.",
                    actionTitle: "Try Again",
                    actionIdentifier: "entry-body-media-retry",
                    action: onRetry
                )
                .accessibilityIdentifier("entry-body-media-failed")
            case let .needsPhotosAccess(permission):
                let canAsk = permission == .notDetermined || permission == .unknown
                notice(
                    systemImage: "photo.on.rectangle.angled",
                    title: canAsk
                        ? "Show this day's photos?"
                        : "Photos access is off",
                    detail: canAsk
                        ? "Daypost can show the photos and videos you took on this day. Originals stay in Photos."
                        : "Allow Photos access in Settings to see this day's photos here.",
                    actionTitle: canAsk ? "Allow Access" : "Open Settings",
                    actionIdentifier: "entry-body-media-access-button",
                    action: canAsk ? onRetry : onOpenSettings
                )
                .accessibilityIdentifier("entry-body-media-needs-access")
            }
        }

        private func notice(
            systemImage: String,
            title: String,
            detail: String,
            actionTitle: String,
            actionIdentifier: String,
            action: @escaping () -> Void
        ) -> some View {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(actionTitle, action: action)
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderless)
                        .padding(.top, 2)
                        .accessibilityIdentifier(actionIdentifier)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(
                Color.secondary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .accessibilityElement(children: .contain)
        }
    }

    private struct JournalBodyEditorField: View {
        @Binding var text: String
        var focusedField: FocusState<EditorFocusField?>.Binding
        var showsPlaceholder: Bool
        var minHeight: CGFloat
        var lineLimit: ClosedRange<Int>
        var isDisabled: Bool
        @State private var isEditing = false
        // Reading and editing share one scaled type ramp so tapping the body
        // only toggles editability and never moves a baseline (issue #6).
        @ScaledMetric(relativeTo: .body) private var bodyFontSize: CGFloat = 17
        private var bodyLineSpacing: CGFloat {
            JournalFonts.editorLineSpacing(size: bodyFontSize)
        }

        private var bodyFont: Font {
            JournalFonts.editorBody(size: bodyFontSize)
        }

        var body: some View {
            ZStack(alignment: .topLeading) {
                if text.isEmpty && showsPlaceholder {
                    Text("Write what happened today...")
                        .font(bodyFont)
                        .lineSpacing(bodyLineSpacing)
                        .foregroundStyle(.secondary.opacity(0.42))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if shouldRenderMarkdown {
                    Button {
                        guard !isDisabled else { return }
                        isEditing = true
                    } label: {
                        RenderedMarkdownBody(
                            markdown: text,
                            bodyFontSize: bodyFontSize,
                            lineSpacing: bodyLineSpacing
                        )
                            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
                            .fixedSize(horizontal: false, vertical: true)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isDisabled)
                    .accessibilityLabel("Entry body")
                    .accessibilityValue(text)
                    .accessibilityIdentifier("entry-body-markdown")
                } else {
                    #if os(macOS)
                    TextEditor(text: $text)
                        .font(bodyFont)
                        .lineSpacing(bodyLineSpacing)
                        .scrollContentBackground(.hidden)
                        .background(Color.clear)
                        .focused(focusedField, equals: .body)
                        .frame(minHeight: minHeight, alignment: .topLeading)
                        .disabled(isDisabled)
                        .accessibilityLabel("Entry body")
                        .accessibilityIdentifier("entry-body-field")
                        .onAppear {
                            guard isEditing else { return }
                            Task { @MainActor in
                                focusedField.wrappedValue = .body
                            }
                        }
                    #else
                    TextField("", text: $text, axis: .vertical)
                        .font(bodyFont)
                        .lineSpacing(bodyLineSpacing)
                        .textFieldStyle(.plain)
                        .focused(focusedField, equals: .body)
                        .lineLimit(lineLimit)
                        .frame(minHeight: minHeight, alignment: .topLeading)
                        .fixedSize(horizontal: false, vertical: true)
                        .disabled(isDisabled)
                        .accessibilityLabel("Entry body")
                        .accessibilityIdentifier("entry-body-field")
                        .modifier(
                            NativeEditorTextSynchronizationModifier(
                                text: $text,
                                focusedField: focusedField,
                                editorField: .body,
                                accessibilityIdentifier: "entry-body-field"
                            )
                        )
                        .onAppear {
                            guard isEditing else { return }
                            Task { @MainActor in
                                focusedField.wrappedValue = .body
                            }
                        }
                    #endif
                }
            }
            .frame(minHeight: minHeight, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !isDisabled else { return }
                if shouldRenderMarkdown {
                    isEditing = true
                } else {
                    focusedField.wrappedValue = .body
                }
            }
            .onChange(of: focusedField.wrappedValue) { _, newValue in
                if newValue != .body {
                    isEditing = false
                }
            }
            .padding(.bottom, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 12)
        }

        private var shouldRenderMarkdown: Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isEditing
            && (isDisabled || focusedField.wrappedValue != .body)
        }
    }

    private struct RenderedMarkdownBody: View {
        var markdown: String
        var bodyFontSize: CGFloat = 17
        var lineSpacing: CGFloat = 4

        private var bodyFont: Font {
            JournalFonts.editorBody(size: bodyFontSize)
        }

        private var typeScale: CGFloat {
            bodyFontSize / 17
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Self.blocks(from: markdown)) { block in
                    blockView(block)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }

        @ViewBuilder
        private func blockView(_ block: MarkdownBlock) -> some View {
            switch block.kind {
            case let .heading(level, text):
                Text(Self.inlineMarkdown(text))
                    .font(headingFont(level: level))
                    .foregroundStyle(.primary)
                    .padding(.top, level == 1 ? 5 : 3)
                    .fixedSize(horizontal: false, vertical: true)
            case let .paragraph(text):
                Text(Self.inlineMarkdown(text))
                    .font(bodyFont)
                    .foregroundStyle(.primary)
                    .lineSpacing(lineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
            case let .bullet(text):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("•")
                        .font(bodyFont.weight(.semibold))
                    Text(Self.inlineMarkdown(text))
                        .font(bodyFont)
                        .lineSpacing(lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .fixedSize(horizontal: false, vertical: true)
            case let .task(isDone, text):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: isDone ? "checkmark.square.fill" : "square")
                        .font(bodyFont)
                        .foregroundStyle(isDone ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    Text(Self.inlineMarkdown(text))
                        .font(bodyFont)
                        .foregroundStyle(isDone ? Color.secondary : Color.primary)
                        .strikethrough(isDone)
                        .lineSpacing(lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityValue(isDone ? "Done" : "Not done")
            case let .numbered(number, text):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(number).")
                        .font(bodyFont)
                        .foregroundStyle(.secondary)
                    Text(Self.inlineMarkdown(text))
                        .font(bodyFont)
                        .lineSpacing(lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .fixedSize(horizontal: false, vertical: true)
            case let .quote(text):
                HStack(alignment: .top, spacing: 9) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.secondary.opacity(0.28))
                        .frame(width: 3)
                    Text(Self.inlineMarkdown(text))
                        .font(bodyFont)
                        .foregroundStyle(.secondary)
                        .lineSpacing(lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .fixedSize(horizontal: false, vertical: true)
            case let .code(text):
                Text(text)
                    .font(.system(size: 15 * typeScale, weight: .regular, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                    .fixedSize(horizontal: false, vertical: true)
            case .rule:
                Rectangle()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(height: 1)
                    .padding(.vertical, 5)
            }
        }

        private func headingFont(level: Int) -> Font {
            switch level {
            case 1:
                return .custom(JournalFonts.editorFamily, size: 24 * typeScale).weight(.bold)
            case 2:
                return .custom(JournalFonts.editorFamily, size: 21 * typeScale).weight(.bold)
            case 3:
                return .custom(JournalFonts.editorFamily, size: 19 * typeScale).weight(.bold)
            default:
                return bodyFont.weight(.semibold)
            }
        }

        private static func inlineMarkdown(_ text: String) -> AttributedString {
            // Preserve the writer's line breaks so the rendered paragraph wraps
            // exactly like the editable field it replaces.
            (try? AttributedString(
                markdown: text,
                options: AttributedString.MarkdownParsingOptions(
                    interpretedSyntax: .inlineOnlyPreservingWhitespace
                )
            )) ?? AttributedString(text)
        }

        private static func blocks(from markdown: String) -> [MarkdownBlock] {
            let lines = markdown.components(separatedBy: .newlines)
            var blocks: [MarkdownBlock] = []
            var paragraph: [String] = []
            var codeLines: [String] = []
            var isInCodeBlock = false

            func flushParagraph() {
                // Plain lines, including the blank lines between them, stay in
                // one text run: the editor shows them as literal rows, so the
                // reading view must give them the same rows instead of a gap.
                while paragraph.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                    paragraph.removeLast()
                }
                let text = paragraph
                    .drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: "\n")
                if !text.isEmpty {
                    blocks.append(MarkdownBlock(id: blocks.count, kind: .paragraph(text)))
                }
                paragraph.removeAll()
            }

            func appendBlock(_ kind: MarkdownBlock.Kind) {
                blocks.append(MarkdownBlock(id: blocks.count, kind: kind))
            }

            for rawLine in lines {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") {
                    if isInCodeBlock {
                        appendBlock(.code(codeLines.joined(separator: "\n")))
                        codeLines.removeAll()
                    } else {
                        flushParagraph()
                    }
                    isInCodeBlock.toggle()
                    continue
                }

                if isInCodeBlock {
                    codeLines.append(rawLine)
                    continue
                }

                if trimmed.isEmpty {
                    if !paragraph.isEmpty {
                        paragraph.append("")
                    }
                    continue
                }

                if trimmed == "---" || trimmed == "***" {
                    flushParagraph()
                    appendBlock(.rule)
                    continue
                }

                if let heading = parseHeading(trimmed) {
                    flushParagraph()
                    appendBlock(.heading(level: heading.level, text: heading.text))
                    continue
                }

                if let bullet = parseBullet(trimmed) {
                    flushParagraph()
                    if let task = parseTask(bullet) {
                        appendBlock(.task(isDone: task.isDone, text: task.text))
                    } else {
                        appendBlock(.bullet(bullet))
                    }
                    continue
                }

                if let numbered = parseNumbered(trimmed) {
                    flushParagraph()
                    appendBlock(.numbered(number: numbered.number, text: numbered.text))
                    continue
                }

                if trimmed.hasPrefix(">") {
                    flushParagraph()
                    appendBlock(.quote(
                        String(trimmed.dropFirst())
                            .trimmingCharacters(in: .whitespaces)
                    ))
                    continue
                }

                paragraph.append(rawLine)
            }

            if isInCodeBlock {
                appendBlock(.code(codeLines.joined(separator: "\n")))
            }
            flushParagraph()
            return blocks
        }

        private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
            let hashes = line.prefix { $0 == "#" }.count
            guard (1...6).contains(hashes) else { return nil }
            let afterHashes = line.dropFirst(hashes)
            guard afterHashes.first?.isWhitespace == true else { return nil }
            let text = String(afterHashes).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : (hashes, text)
        }

        private static func parseBullet(_ line: String) -> String? {
            guard line.hasPrefix("- ") || line.hasPrefix("* ") else { return nil }
            let text = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : text
        }

        /// `- [ ] text` / `- [x] text` list items, shown as checkboxes.
        private static func parseTask(_ bulletText: String) -> (isDone: Bool, text: String)? {
            let lower = bulletText.lowercased()
            for (marker, done) in [("[ ]", false), ("[x]", true)] {
                guard lower.hasPrefix(marker) else { continue }
                let rest = String(bulletText.dropFirst(marker.count))
                guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
                return (done, rest.trimmingCharacters(in: .whitespaces))
            }
            return nil
        }

        private static func parseNumbered(_ line: String) -> (number: Int, text: String)? {
            let scanner = Scanner(string: line)
            var number = 0
            guard scanner.scanInt(&number),
                  scanner.scanString(".") != nil || scanner.scanString(")") != nil
            else { return nil }
            let text = String(line[line.index(line.startIndex, offsetBy: scanner.currentIndex.utf16Offset(in: line))...])
                .trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : (number, text)
        }
    }

    private struct MarkdownBlock: Identifiable {
        enum Kind {
            case heading(level: Int, text: String)
            case paragraph(String)
            case bullet(String)
            case task(isDone: Bool, text: String)
            case numbered(number: Int, text: String)
            case quote(String)
            case code(String)
            case rule
        }

        var id: Int
        var kind: Kind
    }

}

struct EntryDateEditorPopover: View {
    @Binding var selectedDate: Date
    var currentDate: Date
    var title: String
    var onSelectDate: (Date) -> Void
    @State private var lastSubmittedDate: Date?

    private var normalizedSelectedDate: Date {
        Calendar.current.startOfDay(for: selectedDate)
    }

    private var isSameDay: Bool {
        Calendar.current.isDate(currentDate, inSameDayAs: normalizedSelectedDate)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(JournalTypography.editorHeader.weight(.semibold))
                .accessibilityIdentifier("entry-date-editor-title")

            DatePicker(
                "Date",
                selection: $selectedDate,
                displayedComponents: [.date]
            )
            .labelsHidden()
            .datePickerStyle(.graphical)
            .accessibilityIdentifier("entry-date-editor-picker")
            .onChange(of: normalizedSelectedDate) { _, newDate in
                guard !isSameDay else { return }
                guard lastSubmittedDate.map({ !Calendar.current.isDate($0, inSameDayAs: newDate) }) ?? true else {
                    return
                }
                lastSubmittedDate = newDate
                onSelectDate(newDate)
            }
        }
        .onAppear {
            lastSubmittedDate = normalizedSelectedDate
        }
        .padding(12)
        .frame(width: 270)
        .accessibilityIdentifier("entry-date-editor-popover")
    }
}

struct NewEntryDatePopover: View {
    @Binding var selectedDate: Date
    var isCreating = false
    var statusMessage: String?
    var onSelectDate: (Date) -> Void
    var onCreateToday: () -> Void
    @State private var lastSubmittedDate: Date?

    private var normalizedSelectedDate: Date {
        Calendar.current.startOfDay(for: selectedDate)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New Entry")
                .font(JournalTypography.editorHeader.weight(.semibold))
            DatePicker(
                "Date",
                selection: $selectedDate,
                displayedComponents: [.date]
            )
            .labelsHidden()
            .datePickerStyle(.graphical)
            .onChange(of: normalizedSelectedDate) { _, newDate in
                guard !isCreating else { return }
                guard lastSubmittedDate.map({ !Calendar.current.isDate($0, inSameDayAs: newDate) }) ?? true else {
                    return
                }
                lastSubmittedDate = newDate
                onSelectDate(newDate)
            }

            Button(action: onCreateToday) {
                HStack(spacing: 7) {
                    if isCreating {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "sun.max")
                    }
                    Text(isCreating ? "Preparing…" : "Create Today")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isCreating)
            .accessibilityIdentifier("new-entry-create-today")

            if let statusMessage, !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            lastSubmittedDate = normalizedSelectedDate
        }
        .padding(12)
        .frame(width: 270)
        .accessibilityIdentifier("new-entry-date-popover")
    }
}

struct MobileNewEntryDateSheet: View {
    @Environment(JournalAppModel.self) private var model
    @Binding var selectedDate: Date
    /// The journal the new entry is written to (issue #8).
    var journalID: Binding<String>? = nil
    var isCreating = false
    var statusMessage: String?
    var onSelectDate: (Date) -> Void
    var onCreateToday: () -> Void
    @State private var lastSubmittedDate: Date?

    private var normalizedSelectedDate: Date {
        Calendar.current.startOfDay(for: selectedDate)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("New Entry")
                    .font(JournalTypography.editorHeader.weight(.semibold))
                Spacer()
                Button(action: onCreateToday) {
                    HStack(spacing: 7) {
                        if isCreating {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "sun.max")
                        }
                        Text(isCreating ? "Preparing…" : "Create Today")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isCreating)
                .accessibilityIdentifier("new-entry-create-today")
            }

            if let journalID, model.hasMultipleJournals {
                JournalPickerMenu(
                    title: "Write in",
                    selectedJournalID: journalID.wrappedValue,
                    accessibilityIdentifier: "new-entry-journal-picker",
                    onSelect: { journalID.wrappedValue = $0 }
                )
                .font(.subheadline)
                .disabled(isCreating)
            }

            DatePicker(
                "Date",
                selection: $selectedDate,
                displayedComponents: [.date]
            )
            .labelsHidden()
            .datePickerStyle(.graphical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: normalizedSelectedDate) { _, newDate in
                guard !isCreating else { return }
                guard lastSubmittedDate.map({ !Calendar.current.isDate($0, inSameDayAs: newDate) }) ?? true else {
                    return
                }
                lastSubmittedDate = newDate
                onSelectDate(newDate)
            }

            if let statusMessage, !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            lastSubmittedDate = normalizedSelectedDate
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .accessibilityIdentifier("new-entry-date-popover")
    }
}

struct EntryBodyMediaBlock: View {
    var refs: [MediaRef]
    var allowsEditing: Bool
    var isRemovalAvailable = true
    var onPreview: (MediaRef) -> Void
    var onRemove: (MediaRef) -> Void
    var thumbnailOverrideForTesting: ((MediaRef) -> AnyView)? = nil
    @State private var visibleLimit = 6
    @State private var loadMoreTask: Task<Void, Never>?

    private var initialVisibleCount: Int {
        #if os(iOS)
        6
        #else
        12
        #endif
    }

    private var loadBatchSize: Int {
        #if os(iOS)
        6
        #else
        12
        #endif
    }

    private var columns: [GridItem] {
        [
            GridItem(.flexible(minimum: 120), spacing: 1),
            GridItem(.flexible(minimum: 120), spacing: 1)
        ]
    }

    private var visibleRefs: [MediaRef] {
        Array(refs.prefix(min(max(visibleLimit, initialVisibleCount), refs.count)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Group {
                if visibleRefs.count == 1, let ref = visibleRefs.first {
                    EntryBodyMediaTile(
                        ref: ref,
                        quality: .grid,
                        allowsEditing: allowsEditing,
                        isRemovalAvailable: isRemovalAvailable,
                        onPreview: {
                            onPreview(ref)
                        },
                        onRemove: {
                            onRemove(ref)
                        },
                        thumbnailOverrideForTesting: thumbnailOverrideForTesting?(ref)
                    )
                    .aspectRatio(singleTileAspectRatio, contentMode: .fit)
                } else {
                    LazyVGrid(columns: columns, spacing: 1) {
                        ForEach(visibleRefs) { ref in
                            SquareMediaGridCell {
                                EntryBodyMediaTile(
                                    ref: ref,
                                    quality: .grid,
                                    allowsEditing: allowsEditing,
                        isRemovalAvailable: isRemovalAvailable,
                                    onPreview: {
                                        onPreview(ref)
                                    },
                                    onRemove: {
                                        onRemove(ref)
                                    },
                                    thumbnailOverrideForTesting: thumbnailOverrideForTesting?(ref)
                                )
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("Entry media cell")
                            .accessibilityIdentifier("entry-body-media-cell-\(ref.stableKey)")
                            .onAppear {
                                guard ref.stableKey == visibleRefs.last?.stableKey else { return }
                                scheduleNextBatch()
                            }
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.10), lineWidth: 0.6)
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(refs.count) media")
        .accessibilityValue("\(visibleRefs.count) loaded")
        .accessibilityIdentifier("entry-body-media-block")
        .onAppear {
            visibleLimit = min(max(visibleLimit, initialVisibleCount), refs.count)
        }
        .onChange(of: refs.map(\.stableKey)) { _, _ in
            loadMoreTask?.cancel()
            loadMoreTask = nil
            visibleLimit = min(max(initialVisibleCount, visibleLimit), refs.count)
        }
        .onDisappear {
            loadMoreTask?.cancel()
            loadMoreTask = nil
        }
    }

    private func scheduleNextBatch() {
        guard loadMoreTask == nil, visibleLimit < refs.count else { return }
        loadMoreTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            visibleLimit = min(visibleLimit + loadBatchSize, refs.count)
            loadMoreTask = nil
        }
    }

    private var singleTileAspectRatio: CGFloat {
        #if os(macOS)
        1.45
        #else
        1.18
        #endif
    }
}

struct SquareMediaGridCell<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipped()
    }
}

struct EntryBodyMediaTile: View {
    var ref: MediaRef
    var quality: AssetThumbnailQuality = .bodyPreview
    var allowsEditing: Bool
    /// False while the entry cannot be changed right now (text still saving,
    /// writing paused); the button stays, dimmed, and explains on tap.
    var isRemovalAvailable = true
    var onPreview: () -> Void
    var onRemove: () -> Void
    var thumbnailOverrideForTesting: AnyView? = nil

    var body: some View {
        ZStack {
            Color.clear
                .overlay {
                    thumbnailLayer
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .clipped()

            // Photos speak for themselves: no type, duration or pixel-size
            // caption on the tile, only a play button on videos.
            if ref.mediaType == .video {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(radius: 4)
            }

            if shouldShowRemoveButton {
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        Button(action: onRemove) {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .heavy))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(.black.opacity(0.62), in: Circle())
                                .overlay(
                                    Circle()
                                        .stroke(.white.opacity(0.42), lineWidth: 0.8)
                                )
                                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .opacity(isRemovalAvailable ? 1 : 0.45)
                        .help("Remove from entry")
                        .accessibilityLabel("Remove media from entry")
                        .accessibilityIdentifier("entry-body-media-remove-\(ref.stableKey)")
                        .padding(8)
                    }
                    Spacer(minLength: 0)
                }
                .zIndex(5)
            }
        }
        .contentShape(Rectangle())
        .clipped()
        .onTapGesture(perform: onPreview)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("entry-body-media-tile-\(ref.stableKey)")
        .accessibilityLabel(ref.mediaType == .video ? "Entry video" : "Entry photo")
        .accessibilityValue(ref.availabilityDisplayName)
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var thumbnailLayer: some View {
        if let thumbnailOverrideForTesting {
            thumbnailOverrideForTesting
        } else {
            AssetThumbnailView(
                ref: ref,
                quality: quality,
                showsStatusText: quality == .bodyPreview,
                availabilityBadgeAlignment: shouldShowRemoveButton ? .topLeading : .topTrailing
            )
        }
    }

    private var shouldShowRemoveButton: Bool {
        allowsEditing
    }
}

struct ConflictDraftNotice: View {
    var fileName: String
    var shareURL: URL?
    var onReveal: (() -> Void)?
    var onReload: () -> Void

    /// On iPhone the newer version almost always came from the person's
    /// other device; "outside the app" read as something foreign. A Mac
    /// journal folder can also be edited by other apps.
    static var title: String {
        #if os(iOS)
        "Edited on another device"
        #else
        "File changed outside the app"
        #endif
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.title)
                    .font(.callout.weight(.semibold))
                // `fileName` is a storage name ("2026-09-19-lj-…md"); the
                // copy shows in the list under the same title.
                Text("Your draft was saved as a separate entry.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            if let onReveal {
                Button {
                    onReveal()
                } label: {
                    Label("Reveal", systemImage: "folder")
                }
                .controlSize(.small)
            }
            #if os(iOS)
            if let shareURL {
                ShareLink(item: shareURL) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .controlSize(.small)
            }
            #endif
            Button {
                onReload()
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(.orange.opacity(0.28))
        )
    }
}

private struct DraftRecoveryNotice: View {
    var entryLabel: String
    var updatedAt: Date
    var onRestoreAsCopy: () -> Void
    var onDiscard: () -> Void
    @State private var isConfirmingDiscard = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "lifepreserver.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Unsaved writing found")
                    .font(.callout.weight(.semibold))
                Text("“\(entryLabel)” · \(updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityIdentifier("draft-recovery-label")
            }
            Spacer(minLength: 8)
            // Discarding deletes the only copy of this writing, so it takes a
            // second, explicit confirmation like Delete Permanently.
            Button("Discard", role: .destructive) {
                isConfirmingDiscard = true
            }
            .controlSize(.small)
            .accessibilityIdentifier("draft-recovery-discard")
            Button("Restore as Copy", action: onRestoreAsCopy)
                .controlSize(.small)
                .accessibilityIdentifier("draft-recovery-restore-as-copy")
        }
        .padding(10)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("draft-recovery-notice")
        .confirmationDialog(
            "Delete this unsaved writing?",
            isPresented: $isConfirmingDiscard,
            titleVisibility: .visible
        ) {
            Button("Delete Writing", role: .destructive, action: onDiscard)
                .accessibilityIdentifier("draft-recovery-discard-confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("“\(entryLabel)” can't be recovered.")
        }
    }
}

private struct DraftRecoveryUnavailableNotice: View {
    var message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text("Local draft recovery unavailable")
                    .font(.callout.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("draft-recovery-unavailable")
    }
}

struct EntryCanvasFooterView: View {
    @Environment(JournalAppModel.self) private var model
    var locationTitle: String?
    var saveState: DraftSaveState
    var statusMessage: String
    var lastSavedAt: Date?
    var mediaCount: Int
    var removedMediaCount: Int
    var allowsEntryTools: Bool = true
    var allowsMediaEditing: Bool = true
    var allowsTextEditing: Bool = true
    var onShowEntryTools: () -> Void
    var onShowMediaTools: () -> Void
    var onApplyFormatting: (EntryFormattingAction) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 5) {
                    Text(model.journalName(for: model.selectedEntry))
                        .font(JournalTypography.footerMeta)
                        .foregroundStyle(Color.accentColor)
                    if let locationTitle {
                        Text(locationTitle)
                            .font(JournalTypography.footerMeta)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if saveState.shouldShowFooterStatus {
                        Text(saveState.displayText(lastSavedAt: lastSavedAt))
                            .font(JournalTypography.timelineMeta)
                            .foregroundStyle(saveState.tint)
                            .lineLimit(1)
                            .accessibilityIdentifier("entry-save-state")
                            .accessibilityValue(statusMessage)
                    }
                }

                Spacer(minLength: 8)

                Button(action: onShowEntryTools) {
                    Image(systemName: "tag")
                        .frame(width: 28, height: 28)
                }
                .contentShape(Rectangle())
                .help("Entry tools")
                .disabled(!allowsEntryTools)
                .opacity(allowsEntryTools ? 1 : 0.35)

                Button(action: onShowMediaTools) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "paperclip")
                            .frame(width: 28, height: 28)
                        if removedMediaCount > 0 {
                            Text("\(removedMediaCount)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .frame(minWidth: 15, minHeight: 15)
                                .padding(.horizontal, removedMediaCount > 9 ? 3 : 0)
                                .background(Color.accentColor, in: Capsule())
                                .overlay(Capsule().stroke(footerBackground, lineWidth: 1.5))
                                .offset(x: 7, y: -5)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(width: 32, height: 28)
                }
                .contentShape(Rectangle())
                .help(mediaHelpText)
                .accessibilityLabel(mediaHelpText)
                .accessibilityIdentifier("entry-media-tools-button")
                .disabled(!allowsMediaEditing)
                .opacity(allowsMediaEditing ? 1 : 0.35)

                Menu {
                    ForEach(EntryFormattingAction.allCases) { action in
                        Button {
                            onApplyFormatting(action)
                        } label: {
                            Label(action.title, systemImage: action.systemImage)
                        }
                        .accessibilityIdentifier("entry-writing-tools-\(action.rawValue)")
                    }
                } label: {
                    Image(systemName: "textformat")
                        .frame(width: 28, height: 28)
                }
                .contentShape(Rectangle())
                .help("Writing tools")
                .accessibilityLabel("Writing tools")
                .accessibilityIdentifier("entry-writing-tools-button")
                .disabled(!allowsTextEditing)
                .opacity(allowsTextEditing ? 1 : 0.35)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .background(footerBackground)
        .overlay(
            Rectangle()
                .fill(Color.secondary.opacity(0.10))
                .frame(height: 0.5),
            alignment: .top
        )
    }

    private var footerBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor).opacity(0.98)
        #else
        Color(uiColor: .systemBackground).opacity(0.98)
        #endif
    }

    private var mediaHelpText: String {
        if removedMediaCount > 0 {
            let mediaPrefix = mediaCount > 0 ? "\(mediaCount) media, " : ""
            return "\(mediaPrefix)\(removedMediaCount) removed - open Today Media to restore"
        }
        if mediaCount > 0 {
            return "\(mediaCount) media"
        }
        return "Media"
    }
}

struct TrashEmptyDetailState: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "trash")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text("Trash is empty")
                .font(.headline)
            Text("Deleted entries appear here before permanent deletion.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(34)
    }
}

struct JournalFolderRecoveryDetailView: View {
    var statusTitle: String
    var statusDetail: String
    var folderPath: String
    var onChooseFolder: () -> Void
    var onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(statusTitle)
                    .font(.title3.weight(.semibold))
                Text(statusDetail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Current folder")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(folderPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            // Retry leads: most load failures are iCloud catching up, and a
            // different folder would silently stop syncing.
            HStack(spacing: 10) {
                Button {
                    onRetry()
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    onChooseFolder()
                } label: {
                    Label("Choose Journal Folder", systemImage: "folder")
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.regular)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: 560, maxHeight: .infinity, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(34)
    }
}

struct TrashPreviewFooterView: View {
    var locationTitle: String?
    var onRestore: () -> Void
    var onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Text("Trash")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if let locationTitle {
                    Text(locationTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button(action: onRestore) {
                Label("Restore", systemImage: "arrow.uturn.backward")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .journalPillButton()

            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .journalPillButton()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .overlay(
            Rectangle()
                .fill(Color.secondary.opacity(0.14))
                .frame(height: 0.5),
            alignment: .top
        )
    }
}

struct EntryToolsSheet: View {
    @Environment(JournalAppModel.self) private var model
    var dailyPrompt: DailyPrompt
    var hasText: Bool
    var isStarred: Bool
    var visibleMediaCount: Int
    var characterCount: Int
    var nonEmptyLineCount: Int
    var streakSummary: JournalStreakSummary
    var syncReady: Bool
    var allowsMediaRefresh: Bool
    var isLoadingMedia: Bool
    var mediaRefreshSummary: String
    var onInsertDailyPrompt: () -> Void
    var onInsertRecap: () -> Void
    var customTemplates: [JournalTemplate] = []
    var onInsertSection: (JournalPrompt) -> Void = { _ in }
    var onInsertTemplate: (JournalTemplate) -> Void = { _ in }
    var onRefreshMedia: () -> Void
    var onSelectMemory: (JournalEntry) -> Void
    var onDone: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.shouldShowSetupPanel {
                        SetupStatusView()
                    }

                    DailyPromptCard(prompt: dailyPrompt, onInsert: onInsertDailyPrompt)

                    EntrySectionTemplatesView(
                        customTemplates: customTemplates,
                        onInsertSection: onInsertSection,
                        onInsertTemplate: onInsertTemplate
                    )

                    DayWorkflowView(
                        hasText: hasText,
                        isStarred: isStarred,
                        visibleMediaCount: visibleMediaCount,
                        streakSummary: streakSummary,
                        syncReady: syncReady,
                        allowsMediaRefresh: allowsMediaRefresh,
                        isLoadingMedia: isLoadingMedia,
                        mediaRefreshSummary: mediaRefreshSummary,
                        onInsertRecap: onInsertRecap,
                        onRefreshMedia: onRefreshMedia
                    )

                    DraftStatsView(
                        characterCount: characterCount,
                        nonEmptyLineCount: nonEmptyLineCount
                    )

                    // The entry being edited is on its own day, so leave it out.
                    let memories = model.onThisDayEntries.filter {
                        $0.id != model.selectedEntry.id
                    }
                    if !memories.isEmpty {
                        OnThisDayCard(entries: memories, onSelect: onSelectMemory)
                    }

                    EntryFileInfoView()
                }
                .padding(16)
            }
            .navigationTitle("Entry Tools")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
        .settingsSheetSizing()
        .accessibilityIdentifier("entry-tools-sheet")
    }
}

/// Section starters and custom templates. These used to live on the iPhone
/// Prompts tab; they now sit with the other writing tools (issue #7).
struct EntrySectionTemplatesView: View {
    var customTemplates: [JournalTemplate]
    var onInsertSection: (JournalPrompt) -> Void
    var onInsertTemplate: (JournalTemplate) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sections & Templates")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            ForEach(customTemplates) { template in
                Button {
                    onInsertTemplate(template)
                } label: {
                    Label(template.title, systemImage: "doc.text")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("mobile-template-\(template.id.uuidString)")
            }
            ForEach(JournalPrompt.allCases) { prompt in
                Button {
                    onInsertSection(prompt)
                } label: {
                    Label(prompt.title, systemImage: prompt.systemImage)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("mobile-prompt-\(prompt.rawValue)")
            }
        }
        .buttonStyle(.borderless)
    }
}

enum EntryFormattingAction: String, CaseIterable, Identifiable {
    case heading
    case bold
    case italic
    case quote
    case bulletList
    case checklist

    var id: String { rawValue }

    var title: String {
        switch self {
        case .heading:
            return "Heading"
        case .bold:
            return "Bold"
        case .italic:
            return "Italic"
        case .quote:
            return "Quote"
        case .bulletList:
            return "Bulleted List"
        case .checklist:
            return "Checklist"
        }
    }

    var systemImage: String {
        switch self {
        case .heading:
            return "textformat.size"
        case .bold:
            return "bold"
        case .italic:
            return "italic"
        case .quote:
            return "quote.opening"
        case .bulletList:
            return "list.bullet"
        case .checklist:
            return "checklist"
        }
    }

    var snippet: String {
        switch self {
        case .heading:
            return "## Heading"
        case .bold:
            return "**bold text**"
        case .italic:
            return "_italic text_"
        case .quote:
            return "> Quote"
        case .bulletList:
            return "- List item"
        case .checklist:
            return "- [ ] Task"
        }
    }
}

struct EntryFileInfoView: View {
    @Environment(JournalAppModel.self) private var model
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                EntryInfoRow(
                    title: "Saved",
                    value: model.selectedEntryEditSummary,
                    systemImage: "clock"
                )
                EntryInfoRow(
                    title: "Text",
                    value: model.selectedEntryTextSummary,
                    systemImage: "note.text"
                )
                EntryInfoRow(
                    title: "Media",
                    value: model.selectedEntryMediaSummary,
                    systemImage: "photo.on.rectangle"
                )

                #if os(macOS)
                HStack(alignment: .center, spacing: 8) {
                    EntryInfoRow(
                        title: "Markdown",
                        value: model.selectedEntryMarkdownExists ? model.selectedEntryFileSummary : "Save this day to create the Markdown file",
                        systemImage: "doc.text"
                    )
                    Button {
                        PlatformOpen.open(model.selectedEntryMarkdownURL)
                    } label: {
                        Label("Open", systemImage: "arrow.up.right.square")
                    }
                    .controlSize(.small)
                    .disabled(!model.selectedEntryMarkdownExists)
                    Button {
                        PlatformOpen.reveal(model.selectedEntryMarkdownURL)
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .controlSize(.small)
                    .disabled(!model.selectedEntryMarkdownExists)
                }
                #else
                Text("Journal files sync through the selected folder. Photo and video originals stay in Photos and are shown by capture date.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                #endif
            }
            .padding(.top, 3)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label("Details", systemImage: "info.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(compactSummary)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
        }
        .tint(.secondary)
        .padding(.vertical, 1)
        .overlay(
            Rectangle()
                .fill(Color.secondary.opacity(0.16))
                .frame(height: 0.35),
            alignment: .bottom
        )
    }

    private var compactSummary: String {
        [
            model.selectedEntryEditSummary,
            model.selectedEntryTextSummary,
            model.selectedEntryMediaSummary
        ]
        .filter { !$0.isEmpty }
        .joined(separator: " • ")
    }
}

struct EntryInfoRow: View {
    var title: String
    var value: String
    var systemImage: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

enum DraftSaveState {
    case clean
    case edited
    case saving
    case pending
    case locallySaved(Date)
    case saved(Date)
    case conflictSaved(String)
    case recoveryRequired
    case restartRequired
    case failed

    var systemImage: String {
        switch self {
        case .clean:
            return "checkmark.circle"
        case .edited:
            return "circle.dashed"
        case .saving, .pending:
            return "arrow.triangle.2.circlepath"
        case .locallySaved:
            // Saved on this device only; the safety icon explains the risk.
            return "iphone"
        case .saved:
            return "checkmark.circle.fill"
        case .conflictSaved:
            return "exclamationmark.arrow.triangle.2.circlepath"
        case .recoveryRequired, .restartRequired:
            return "arrow.clockwise.trianglebadge.exclamationmark"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .clean, .saved:
            return .secondary
        case .locallySaved:
            return .blue
        case .edited, .saving, .pending:
            return .orange
        case .conflictSaved:
            return .orange
        case .recoveryRequired, .restartRequired:
            return .orange
        case .failed:
            return .red
        }
    }

    var shouldShowFooterStatus: Bool {
        switch self {
        case .clean, .saved:
            return false
        case .edited, .saving, .pending, .locallySaved, .conflictSaved, .recoveryRequired,
             .restartRequired, .failed:
            return true
        }
    }

    func displayText(lastSavedAt: Date?) -> String {
        switch self {
        case .clean:
            if let lastSavedAt {
                return "Saved \(lastSavedAt.formatted(date: .omitted, time: .shortened))"
            }
            return "Saved"
        case .edited:
            return "Unsaved changes"
        case .saving:
            return "Saving..."
        case .pending:
            return "Confirming save..."
        case .locallySaved:
            return "Saved locally; waiting for iCloud"
        case .saved(let date):
            return "Saved \(date.formatted(date: .omitted, time: .shortened))"
        case .conflictSaved:
            // The copy is an ordinary entry with the same title; its storage
            // filename means nothing to the person reading this.
            return "Conflict copy saved as a separate entry"
        case .recoveryRequired:
            return "Reload required"
        case .restartRequired:
            return "Restart Daypost"
        case .failed:
            return "Save failed"
        }
    }

    /// What the editor's safety icon must account for: newer edits still on
    /// their way, or an edit that did not save at all.
    var journalSafetySaveState: JournalOpenEntrySaveState {
        switch self {
        case .clean, .saved, .locallySaved, .conflictSaved:
            return .settled
        case .edited, .saving, .pending:
            return .saving
        case .recoveryRequired, .restartRequired, .failed:
            return .failed
        }
    }
}

struct SetupStatusView: View {
    @Environment(JournalAppModel.self) private var model
    @State private var selectingJournalRoot = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(setupTitle)
                    .font(.headline)
                Spacer()
                Text(model.buildModeSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(setupDetail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                SetupStatusRow(
                    title: "Photos",
                    detail: photosPermissionDetail,
                    systemImage: model.permissionState.canRead ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                    tint: model.permissionState.canRead ? .green : .orange
                )

                SetupStatusRow(
                    title: "Storage",
                    detail: "\(model.storageSummary) - \(model.syncSummary)",
                    systemImage: model.needsJournalFolderSetup || !model.journalFolderHealth.isWritable ? "exclamationmark.icloud.fill" : "folder.fill",
                    tint: model.needsJournalFolderSetup || !model.journalFolderHealth.isWritable ? .orange : .blue
                )

                SetupStatusRow(
                    title: "Folder",
                    detail: model.journalFolderHealth.detail,
                    systemImage: model.journalFolderHealth.isWritable ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                    tint: model.journalFolderHealth.isWritable ? .green : .orange
                )

                SetupStatusRow(
                    title: "Entries",
                    detail: model.entries.isEmpty ? "No saved entries yet" : "\(model.entries.count) saved",
                    systemImage: model.entries.isEmpty ? "square.and.pencil" : "checkmark.circle.fill",
                    tint: model.entries.isEmpty ? .secondary : .green
                )
            }

            setupActions
        }
        .padding()
        .overlay(
            Rectangle()
                .fill(Color.secondary.opacity(0.16))
                .frame(height: 0.35),
            alignment: .bottom
        )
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

    private var setupTitle: String {
        if model.permissionState.canRead && !model.needsJournalFolderSetup && model.journalFolderHealth.isWritable {
            return "Ready"
        }
        return "Finish Setup"
    }

    private var setupDetail: String {
        if model.needsJournalFolderSetup {
            return "Use the Daypost iCloud container on iPhone and Mac so journal text stays in sync."
        }
        if !model.journalFolderHealth.isWritable {
            return "The journal folder needs a quick write check before autosave can be trusted."
        }
        if !model.permissionState.canRead {
            return "Allow Photos access so each day automatically shows its photos and videos. Originals stay in Photos."
        }
        if model.entries.isEmpty {
            return "Pick a day, write a note, then feature the best photos or videos for that day."
        }
        return "Autosave is on. Journal files sync separately from your photo and video originals."
    }

    @ViewBuilder
    private var setupActions: some View {
        if model.needsJournalFolderSetup {
            HStack {
                Button {
                    chooseJournalRootFolder()
                } label: {
                    Label("Choose iCloud Folder", systemImage: "folder.badge.plus")
                }
                Button {
                    model.verifyJournalFolder()
                } label: {
                    Label("Check", systemImage: "checkmark.circle")
                }
            }
        } else if !model.journalFolderHealth.isWritable {
            HStack {
                Button {
                    model.verifyJournalFolder()
                } label: {
                    Label("Check Folder", systemImage: "checkmark.circle")
                }
                #if os(macOS)
                Button {
                    chooseJournalRootFolder()
                } label: {
                    Label("Choose Folder", systemImage: "folder")
                }
                #else
                Button {
                    Task { await model.resetJournalRoot() }
                } label: {
                    Label("Reset Sync Folder", systemImage: "icloud.and.arrow.clockwise")
                }
                #endif
            }
        } else if !model.permissionState.canRead {
            HStack {
                Button {
                    Task { await model.refreshPhotoPermission() }
                } label: {
                    Label(model.isRequestingPhotoPermission ? "Waiting..." : "Allow Photos", systemImage: "photo.badge.plus")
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
        } else if model.entries.isEmpty {
            Label("Ready for your first entry", systemImage: "square.and.pencil")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
        } else {
            Label("Ready for daily journaling", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
        }
    }

    @MainActor
    private func chooseJournalRootFolder() {
        #if os(macOS)
        if let url = PlatformOpen.chooseFolder(
            title: "Choose Journal Folder",
            message: "Choose the LocalJournal folder that contains your Markdown entries and sidecar JSON files.",
            defaultURL: model.store.rootURL
        ) {
            Task { await model.setJournalRoot(url) }
        }
        #else
        Task { await model.resetJournalRoot() }
        #endif
    }

    private var photosPermissionDetail: String {
        if model.permissionState.canRead {
            return model.permissionState.displayName
        }
        if model.isRequestingPhotoPermission {
            return "Waiting for system prompt"
        }
        return "Needs access"
    }
}

struct SetupStatusRow: View {
    var title: String
    var detail: String
    var systemImage: String
    var tint: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .frame(width: 18)
            Text(title)
                .font(.callout.weight(.medium))
                .frame(width: 70, alignment: .leading)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }
}
