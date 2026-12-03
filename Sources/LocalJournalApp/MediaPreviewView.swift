import AVFoundation
import LocalJournalCore
import Photos
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

private enum MediaPreviewAudioSessionTransitionResult: Sendable, Equatable {
    case succeeded
    case superseded
    case failed(String)
}

private enum MediaPreviewEntryAction: Equatable {
    case add
    case remove
    case restore

    var title: String {
        switch self {
        case .add: "Add to Entry"
        case .remove: "Remove from Entry"
        case .restore: "Restore to Entry"
        }
    }

    var systemImage: String {
        switch self {
        case .add, .restore: "photo.badge.plus"
        case .remove: "photo.badge.minus"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .add: "media-preview-add-to-entry"
        case .remove: "media-preview-remove-from-entry"
        case .restore: "media-preview-restore-to-entry"
        }
    }
}

#if os(iOS)
private final class MediaPreviewAudioSessionController: @unchecked Sendable {
    static let shared = MediaPreviewAudioSessionController()

    private let queue = DispatchQueue(
        label: "com.example.daypost.LocalJournal.media-preview-audio-session",
        qos: .userInitiated
    )
    private var latestGenerationByOwner: [UUID: UInt64] = [:]
    private var activeOwners: [UUID: UInt64] = [:]
    private var isSessionActive = false

    private init() {}

    func activate(ownerID: UUID, generation: UInt64) async -> MediaPreviewAudioSessionTransitionResult {
        await transition(ownerID: ownerID, generation: generation, shouldActivate: true)
    }

    func deactivate(ownerID: UUID, generation: UInt64) async -> MediaPreviewAudioSessionTransitionResult {
        await transition(ownerID: ownerID, generation: generation, shouldActivate: false)
    }

    private func transition(
        ownerID: UUID,
        generation: UInt64,
        shouldActivate: Bool
    ) async -> MediaPreviewAudioSessionTransitionResult {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let latestGeneration = latestGenerationByOwner[ownerID],
                   generation < latestGeneration {
                    continuation.resume(returning: .superseded)
                    return
                }
                latestGenerationByOwner[ownerID] = generation

                if shouldActivate {
                    do {
                        let session = AVAudioSession.sharedInstance()
                        try session.setCategory(.playback, mode: .moviePlayback)
                        try session.setActive(true)
                        activeOwners[ownerID] = generation
                        isSessionActive = true
                        continuation.resume(returning: .succeeded)
                    } catch {
                        latestGenerationByOwner.removeValue(forKey: ownerID)
                        continuation.resume(returning: .failed(String(describing: error)))
                    }
                    return
                }

                activeOwners.removeValue(forKey: ownerID)
                guard activeOwners.isEmpty, isSessionActive else {
                    latestGenerationByOwner.removeValue(forKey: ownerID)
                    continuation.resume(returning: .succeeded)
                    return
                }

                do {
                    try AVAudioSession.sharedInstance().setActive(
                        false,
                        options: .notifyOthersOnDeactivation
                    )
                    isSessionActive = false
                    latestGenerationByOwner.removeValue(forKey: ownerID)
                    continuation.resume(returning: .succeeded)
                } catch {
                    scheduleDeactivationRetry(
                        ownerID: ownerID,
                        generation: generation,
                        remainingAttempts: 3
                    )
                    continuation.resume(returning: .failed(String(describing: error)))
                }
            }
        }
    }

    private func scheduleDeactivationRetry(
        ownerID: UUID,
        generation: UInt64,
        remainingAttempts: Int
    ) {
        guard remainingAttempts > 0 else {
            if latestGenerationByOwner[ownerID] == generation,
               activeOwners[ownerID] == nil {
                latestGenerationByOwner.removeValue(forKey: ownerID)
            }
            return
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(80)) { [self] in
            guard latestGenerationByOwner[ownerID] == generation else {
                return
            }
            guard activeOwners.isEmpty, isSessionActive else {
                if activeOwners[ownerID] == nil {
                    latestGenerationByOwner.removeValue(forKey: ownerID)
                }
                return
            }
            do {
                try AVAudioSession.sharedInstance().setActive(
                    false,
                    options: .notifyOthersOnDeactivation
                )
                isSessionActive = false
                latestGenerationByOwner.removeValue(forKey: ownerID)
            } catch {
                scheduleDeactivationRetry(
                    ownerID: ownerID,
                    generation: generation,
                    remainingAttempts: remainingAttempts - 1
                )
            }
        }
    }
}
#endif

private enum MediaPreviewTurnDirection: Equatable {
    case previous
    case next
}

private enum MediaPreviewZoomAction: Equatable {
    case zoomIn
    case zoomOut
    case reset
}

private struct MediaPreviewZoomCommand: Equatable {
    var generation: UInt64
    var action: MediaPreviewZoomAction
}

#if os(iOS)
private struct MediaPreviewPagerCommand: Equatable {
    var generation: UInt64
    var offset: Int
}

private struct MediaPreviewPosterWindowKey: Hashable {
    var current: String
    var previous: String?
    var next: String?
}
#endif

struct MediaPreviewView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var ref: MediaRef
    private var previewRefsOverride: [MediaRef]?
    // The preview may outlive or temporarily overlap a Timeline/editor
    // selection change. Freeze its origin once so a SwiftUI re-render cannot
    // redirect Add/Remove/Restore/Undo to the newly selected entry.
    @State private var entryContext: MountedMediaEntryContext?

    @State private var activeRef: MediaRef
    @State private var previewSequence: MediaPreviewSequence
    @State private var activePreviewIndex: Int
    @State private var hasFrozenPreviewSequence: Bool
    @State private var loadFence: MediaPreviewGenerationFence
    @State private var loadToken: MediaPreviewLoadToken
    @State private var image: PlatformImage?
    @State private var player: AVPlayer?
    @State private var playerAsset: AVAsset?
    @State private var hoverPreviewPlayer: AVPlayer?
    @State private var timeObserver: Any?
    @State private var playbackEndObserver: NSObjectProtocol?
    @State private var isPlaying = false
    @State private var isSeeking = false
    @State private var wasPlayingBeforeSeek = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var playbackRate: Float = 1
    @State private var hoverTime: Double?
    @State private var isHoverPreviewUnavailable = false
    @State private var status = "Loading"
    @State private var isExpanded = true
    @State private var mediaChromeVisible = true
    @State private var mediaChromeHideTask: Task<Void, Never>?
    @State private var mediaToastText: String?
    @State private var mediaToastTask: Task<Void, Never>?
    @State private var undoRemovedRef: MediaRef?
    @State private var undoRemovedIndex: Int?
    @State private var locallyRemovedMediaKeys: Set<String> = []
    @State private var isEntryMutationInFlight = false
    @State private var inFlightEntryAction: MediaPreviewEntryAction?
    @State private var isMediaTurnInFlight = false
    @State private var mediaTurnBoundaryOffset: CGFloat = 0
    @State private var mediaSlideOffset: CGFloat = 0
    @State private var mediaStageWidth: CGFloat = 0
    @State private var mediaZoomScale: CGFloat = 1
    @State private var mediaZoomCommand: MediaPreviewZoomCommand?
    @State private var mediaZoomCommandGeneration: UInt64 = 0
    #if os(iOS)
    @State private var audioSessionOwnerID = UUID()
    @State private var audioSessionRequestGeneration: UInt64 = 0
    @State private var pagerCommand: MediaPreviewPagerCommand?
    @State private var pagerCommandGeneration: UInt64 = 0
    @State private var posterImages: [String: PlatformImage] = [:]
    #endif
    #if os(macOS)
    @State private var keyDownMonitor: Any?
    #endif

    init(
        ref: MediaRef,
        previewRefsOverride: [MediaRef]? = nil,
        entryContext: MountedMediaEntryContext? = nil
    ) {
        self.ref = ref
        self.previewRefsOverride = previewRefsOverride
        _entryContext = State(initialValue: entryContext)
        let initialSequence = MediaPreviewSequence(
            refs: previewRefsOverride ?? [ref],
            ensuring: ref
        )
        let initialIndex = initialSequence.index(of: ref) ?? 0
        let initialRef = initialSequence.ref(at: initialIndex) ?? ref
        let initialFence = MediaPreviewGenerationFence(initialStableKey: initialRef.stableKey)
        _activeRef = State(initialValue: initialRef)
        _previewSequence = State(initialValue: initialSequence)
        _activePreviewIndex = State(initialValue: initialIndex)
        _hasFrozenPreviewSequence = State(initialValue: previewRefsOverride != nil)
        _loadFence = State(initialValue: initialFence)
        _loadToken = State(initialValue: initialFence.currentToken)
    }

    @MainActor
    private func freezePreviewSequenceIfNeeded() async {
        guard !hasFrozenPreviewSequence else { return }

        guard let entryContext else { return }
        let pinnedMedia = entryContext.entry.sidecar.pinnedMedia
        let dayMedia = entryContext.dayMedia
        let hiddenMedia = entryContext.entry.sidecar.hiddenMedia
        let initiallyActiveRef = activeRef
        let frozen = await Task.detached(priority: .userInitiated) {
            let hiddenKeys = hiddenMedia.reduce(into: Set<MediaIdentityKey>()) {
                $0.formUnion($1.identityKeys)
            }
            let visibleCandidates = (pinnedMedia + dayMedia).filter {
                hiddenKeys.isDisjoint(with: $0.identityKeys)
            }
            let visibleSequence = MediaPreviewSequence(refs: visibleCandidates)
            let candidates = visibleSequence.index(of: initiallyActiveRef) != nil
                ? visibleCandidates
                : dayMedia + hiddenMedia
            return MediaPreviewSequence.chronologicallySorted(
                refs: candidates,
                ensuring: initiallyActiveRef
            )
        }.value

        guard !Task.isCancelled,
              !hasFrozenPreviewSequence,
              activeRef.stableKey == initiallyActiveRef.stableKey else {
            return
        }

        previewSequence = frozen
        activePreviewIndex = frozen.index(of: activeRef) ?? 0
        var shouldRestartLoad = false
        if let frozenRef = frozen.ref(at: activePreviewIndex) {
            shouldRestartLoad = frozenRef != activeRef
            activeRef = frozenRef
        }
        hasFrozenPreviewSequence = true
        if shouldRestartLoad {
            loadToken = loadFence.advance(to: activeRef.stableKey)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    #if os(iOS)
                    previewCloseButton
                        .fixedSize()
                        .layoutPriority(3)
                    #endif
                    VStack(alignment: .leading, spacing: 3) {
                        Text(activeRef.filename ?? activeRef.mediaType.rawValue.capitalized)
                            .font(.headline)
                            .lineLimit(1)
                        Text(detailLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(0)
                    Spacer()
                    MediaPreviewNavigationControls(
                        currentIndex: currentPreviewIndex,
                        totalCount: previewSequence.count,
                        canGoPrevious: canGoPrevious,
                        canGoNext: canGoNext,
                        onPrevious: showPreviousMedia,
                        onNext: showNextMedia
                    )
                    .fixedSize()
                    .layoutPriority(3)
                    #if os(macOS)
                    Button(isExpanded ? "Compact" : "Full Screen") {
                        withAnimation(.easeOut(duration: 0.16)) {
                            isExpanded.toggle()
                        }
                    }
                    .keyboardShortcut("f", modifiers: [.command])
                    .fixedSize()
                    .layoutPriority(3)
                    #endif
                    #if os(macOS)
                    previewCloseButton
                        .fixedSize()
                        .layoutPriority(3)
                    #endif
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            mediaStage
            #if os(macOS)
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active:
                    revealMediaChromeTemporarily()
                case .ended:
                    scheduleMediaChromeAutoHideIfNeeded()
                }
            }
            #endif

            if shouldShowPersistentVideoControls {
                VideoPersistentControls(
                    isPlaying: isPlaying,
                    currentTime: currentTime,
                    duration: duration,
                    playbackRate: playbackRate,
                    hoverTime: hoverTime,
                    hoverPreviewPlayer: hoverPreviewPlayer,
                    isHoverPreviewUnavailable: isHoverPreviewUnavailable,
                    onTogglePlayback: togglePlayback,
                    onSeekStarted: beginSeeking,
                    onSeek: seekDuringScrub,
                    onSeekEnded: endSeeking,
                    onHover: updateHoverPreview,
                    onHoverEnded: stopHoverPreview,
                    onPlaybackRateChange: setPlaybackRate
                )
            }

            if shouldShowPreviewFooter {
                Divider()

                MediaPreviewFooter(
                    ref: activeRef,
                    entryAction: previewEntryAction,
                    onPerformEntryAction: performPreviewEntryAction
                )
            }
        }
        .previewSizing(isExpanded: isExpanded)
        .overlay(alignment: .bottom) {
            #if os(iOS)
            if let mediaToastText {
                MediaPreviewToast(
                    text: mediaToastText,
                    showsUndo: undoRemovedRef != nil,
                    isUndoEnabled: !isEntryMutationInFlight,
                    undoAction: undoLastMediaRemoval
                )
                .padding(.horizontal, 18)
                .padding(.bottom, 72)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
            #endif
        }
        #if UI_TEST_SUPPORT
        .overlay(alignment: .topTrailing) {
            if model.shouldExposeUITestSelectOtherEntryControl {
                Button {
                    Task { await model.selectOtherEntryForUITest() }
                } label: {
                    Image(systemName: "arrow.right")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select other entry behind preview")
                .accessibilityIdentifier(
                    "ui-test-preview-select-other-entry"
                )
                .padding(.top, 6)
                .padding(.trailing, 6)
            }
        }
        #endif
        .task(id: loadToken) {
            await load(ref: activeRef, token: loadToken)
        }
        .task {
            await freezePreviewSequenceIfNeeded()
        }
        #if os(iOS)
        .task(id: adjacentPosterWindowKey) {
            await prefetchAdjacentPosters(windowKey: adjacentPosterWindowKey)
        }
        #endif
        .onAppear {
            installKeyboardShortcutsIfNeeded()
        }
        .onDisappear {
            removeKeyboardShortcuts()
            resetVideoPlayback()
            mediaChromeHideTask?.cancel()
            mediaChromeHideTask = nil
            mediaToastTask?.cancel()
            mediaToastTask = nil
            _ = loadFence.advance(to: "dismissed")
        }
    }

    private var detailLine: String {
        var parts = [activeRef.mediaType.rawValue]
        if let creationDate = activeRef.creationDate {
            parts.append(creationDate.formatted(date: .abbreviated, time: .shortened))
        }
        if let pixelWidth = activeRef.pixelWidth, let pixelHeight = activeRef.pixelHeight {
            parts.append("\(pixelWidth)x\(pixelHeight)")
        }
        if let duration = activeRef.duration {
            parts.append(String(format: "%.1fs", duration))
        }
        return parts.joined(separator: " • ")
    }

    private var shouldShowPersistentVideoControls: Bool {
        guard activeRef.mediaType == .video else { return false }
        if player != nil {
            return true
        }
        #if UI_TEST_SUPPORT
        #if os(iOS)
        return ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_VIDEO_PREVIEW"] == "1"
        #else
        return false
        #endif
        #else
        return false
        #endif
    }

    private var isRemovedFromEntry: Bool {
        locallyRemovedMediaKeys.contains(activeRef.stableKey)
            || mountedPreviewEntry?.sidecar.hiddenMedia.contains {
                $0.representsSameMedia(as: activeRef)
            } == true
    }

    private var isIncludedInEntry: Bool {
        mountedPreviewEntry?.visibleMediaRefs.contains {
            $0.representsSameMedia(as: activeRef)
        } == true
    }

    private var mountedPreviewEntry: JournalEntry? {
        guard let entryContext else { return nil }
        return model.mountedEntry(for: entryContext.target)
    }

    private var previewEntryAction: MediaPreviewEntryAction? {
        guard let entryContext,
              !entryContext.entry.sidecar.isTrashed,
              model.canMutateMountedEntryMedia(entryContext.target),
              !isEntryMutationInFlight else { return nil }
        if isRemovedFromEntry { return .restore }
        return isIncludedInEntry ? .remove : .add
    }

    private var shouldShowPreviewFooter: Bool {
        #if os(iOS)
        if readableExternalURL != nil { return true }
        guard let previewEntryAction else { return false }
        return previewEntryAction != .remove
        #else
        return true
        #endif
    }

    private var readableExternalURL: URL? {
        guard let externalPath = activeRef.externalPath,
              FileManager.default.isReadableFile(atPath: externalPath) else {
            return nil
        }
        return URL(fileURLWithPath: externalPath)
    }

    private var currentPreviewIndex: Int? {
        previewSequence.refs.indices.contains(activePreviewIndex) ? activePreviewIndex : nil
    }

    #if os(iOS)
    private var adjacentPosterWindowKey: MediaPreviewPosterWindowKey {
        MediaPreviewPosterWindowKey(
            current: activeRef.stableKey,
            previous: previewSequence.ref(at: activePreviewIndex - 1)?.stableKey,
            next: previewSequence.ref(at: activePreviewIndex + 1)?.stableKey
        )
    }

    private func pagerPage(at index: Int, isCurrent: Bool) -> AnyView {
        guard let ref = previewSequence.ref(at: index) else {
            return AnyView(
                MediaPreviewPosterPage(
                    ref: activeRef,
                    image: image ?? posterImages[activeRef.stableKey]
                )
            )
        }
        if isCurrent {
            return AnyView(
                ZStack {
                    mediaContent
                        .accessibilityIdentifier("media-preview-page")
                    if activeRef.mediaType != .photo
                        || resolvedPreviewImage == nil {
                        MediaPreviewStoryTapZones(
                            canGoPrevious: canGoPrevious,
                            canGoNext: canGoNext,
                            onPrevious: showPreviousMedia,
                            onNext: showNextMedia
                        )
                    }
                }
                .background(Color.black)
            )
        }
        return AnyView(
            MediaPreviewPosterPage(
                ref: ref,
                image: posterImages[ref.stableKey]
            )
        )
    }

    @MainActor
    private func prefetchAdjacentPosters(windowKey: MediaPreviewPosterWindowKey) async {
        let keepKeys = Set([windowKey.current, windowKey.previous, windowKey.next].compactMap { $0 })
        posterImages = posterImages.filter { keepKeys.contains($0.key) }

        let previousRef = previewSequence.ref(at: activePreviewIndex - 1).flatMap {
            posterImages[$0.stableKey] == nil ? $0 : nil
        }
        let nextRef = previewSequence.ref(at: activePreviewIndex + 1).flatMap {
            posterImages[$0.stableKey] == nil ? $0 : nil
        }
        async let previousResult = loadAdjacentPoster(for: previousRef)
        async let nextResult = loadAdjacentPoster(for: nextRef)
        let results = await (previousResult, nextResult)

        guard !Task.isCancelled, adjacentPosterWindowKey == windowKey else { return }
        for result in [results.0, results.1].compactMap({ $0 }) {
            if let poster = result.image {
                posterImages[result.stableKey] = poster
            }
        }
    }

    @MainActor
    private func loadAdjacentPoster(
        for ref: MediaRef?
    ) async -> (stableKey: String, image: PlatformImage?)? {
        guard let ref,
              let asset = model.mediaLibrary.fetchAsset(for: ref) else {
            return nil
        }
        let poster = await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 900, height: 900),
            contentMode: .aspectFit,
            deliveryMode: .fastFormat,
            resizeMode: .fast,
            isNetworkAccessAllowed: true,
            timeoutSeconds: 10
        ).value
        return (ref.stableKey, poster)
    }
    #endif

    private var canGoPrevious: Bool {
        guard let currentPreviewIndex else { return false }
        return currentPreviewIndex > 0
    }

    private var canGoNext: Bool {
        guard let currentPreviewIndex else { return false }
        return currentPreviewIndex < previewSequence.count - 1
    }

    private var shouldShowMediaChrome: Bool {
        activeRef.mediaType != .video || !isPlaying || mediaChromeVisible
    }

    private var isImageZoomed: Bool {
        activeRef.mediaType == .photo && mediaZoomScale > 1.01
    }

    @ViewBuilder
    private var mediaStage: some View {
        ZStack(alignment: .topLeading) {
        #if os(iOS)
        IOSMediaPreviewPager(
            currentIndex: activePreviewIndex,
            totalCount: previewSequence.count,
            generation: loadToken.generation,
            command: pagerCommand,
            isPagingEnabled: !isImageZoomed,
            previousPage: pagerPage(at: activePreviewIndex - 1, isCurrent: false),
            currentPage: pagerPage(at: activePreviewIndex, isCurrent: true),
            nextPage: pagerPage(at: activePreviewIndex + 1, isCurrent: false),
            onCommit: activatePreview(at:)
        )
        .background(.black.opacity(0.92))
        .contentShape(Rectangle())
        .simultaneousGesture(mediaDismissDragGesture)
        .accessibilityIdentifier("media-preview-native-pager")
        .overlay(alignment: .topTrailing) {
            if previewEntryAction == .remove {
                MediaPreviewRemoveButton {
                    performPreviewEntryAction(.remove)
                }
                .padding(14)
            } else if isEntryMutationInFlight,
                      inFlightEntryAction == .remove {
                ProgressView()
                    .tint(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.58), in: Circle())
                    .padding(14)
                    .accessibilityLabel("Removing from Entry")
                    .accessibilityIdentifier(
                        "media-preview-remove-in-progress"
                    )
            }
        }
        #else
        GeometryReader { geometry in
            ZStack {
                Rectangle().fill(.black.opacity(0.92))

                mediaContent
                    .offset(
                        x: mediaSlideOffset + mediaTurnBoundaryOffset
                    )
                    .scaleEffect(mediaSlideScale)
                    .opacity(mediaSlideOpacity)
                    .animation(
                        .spring(response: 0.20, dampingFraction: 0.72),
                        value: mediaTurnBoundaryOffset
                    )
                    .accessibilityIdentifier("media-preview-page")
                    .zIndex(1)

                MediaPreviewSideNavigation(
                    canGoPrevious: canGoPrevious,
                    canGoNext: canGoNext,
                    onPrevious: showPreviousMedia,
                    onNext: showNextMedia
                )
                .opacity(shouldShowMediaChrome ? 1 : 0)
                .allowsHitTesting(shouldShowMediaChrome)
                .animation(.easeOut(duration: 0.18), value: shouldShowMediaChrome)
                .zIndex(3)
            }
            .onAppear {
                mediaStageWidth = geometry.size.width
            }
            .onChange(of: geometry.size.width) { _, width in
                mediaStageWidth = width
            }
        }
        .contentShape(Rectangle())
        #endif

        if activeRef.mediaType == .photo, resolvedPreviewImage != nil {
            MediaPreviewZoomControls(
                scale: mediaZoomScale,
                onZoomOut: { issueMediaZoomCommand(.zoomOut) },
                onReset: { issueMediaZoomCommand(.reset) },
                onZoomIn: { issueMediaZoomCommand(.zoomIn) }
            )
            .padding(14)
            .zIndex(4)
        }
        }
    }

    private var mediaSlideProgress: CGFloat {
        guard mediaTurnTravelDistance > 0 else { return 0 }
        return min(abs(mediaSlideOffset) / mediaTurnTravelDistance, 1)
    }

    private var mediaSlideScale: CGFloat {
        reduceMotion ? 1 : 1 - mediaSlideProgress * 0.018
    }

    private var mediaSlideOpacity: Double {
        reduceMotion ? 1 : Double(1 - mediaSlideProgress * 0.08)
    }

    private var mediaTurnTravelDistance: CGFloat {
        max(mediaStageWidth, 320)
    }

    @ViewBuilder
    private var mediaContent: some View {
        if activeRef.mediaType == .video, let player {
            PlatformVideoPlayerView(player: player)
                .contentShape(Rectangle())
                .onTapGesture {
                    togglePlayback()
                }
            VideoPlaybackOverlay(
                isPlaying: isPlaying,
                onTogglePlayback: togglePlayback
            )
            .opacity(shouldShowMediaChrome ? 1 : 0)
            .allowsHitTesting(shouldShowMediaChrome)
            .animation(.easeOut(duration: 0.18), value: shouldShowMediaChrome)
        } else if let image = resolvedPreviewImage {
            PlatformZoomableMediaImage(
                image: image,
                stableKey: activeRef.stableKey,
                command: mediaZoomCommand,
                canGoPrevious: canGoPrevious,
                canGoNext: canGoNext,
                onPrevious: showPreviousMedia,
                onNext: showNextMedia,
                onZoomScaleChanged: updateMediaZoomScale
            )
                .padding()
                .accessibilityLabel("Zoomable photo preview")
                .accessibilityValue("\(Int((mediaZoomScale * 100).rounded())) percent")
                .accessibilityHint("Pinch or double-tap to zoom, then drag to inspect the photo.")
                .accessibilityIdentifier("media-preview-zoomable-image")
        } else {
            VStack(spacing: 10) {
                Image(systemName: activeRef.mediaType == .video ? "play.rectangle" : "photo")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .padding(.horizontal, 24)
                if activeRef.mediaType == .video {
                    Button {
                        restartCurrentLoad()
                    } label: {
                        Label("Retry Video", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
            }
        }
    }

    @ViewBuilder
    private var previewCloseButton: some View {
        #if os(iOS)
        Button {
            dismiss()
        } label: {
            Label("Entry", systemImage: "chevron.left")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back to Entry")
        .accessibilityIdentifier("media-preview-back-to-entry")
        .keyboardShortcut("w", modifiers: [.command])
        #else
        Button("Close") { dismiss() }
            .keyboardShortcut("w", modifiers: [.command])
        #endif
    }

    private var resolvedPreviewImage: PlatformImage? {
        #if UI_TEST_SUPPORT
        #if os(iOS)
        if image == nil,
           activeRef.mediaType == .photo,
           ProcessInfo.processInfo.environment[
               "LOCALJOURNAL_UI_TEST_MEDIA_ZOOM"
           ] == "1" {
            return Self.uiTestZoomImage
        }
        #endif
        #endif
        return image
    }

    #if UI_TEST_SUPPORT
    #if os(iOS)
    private static let uiTestZoomImage: UIImage = {
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: 1_200, height: 800)
        )
        return renderer.image { context in
            UIColor(red: 0.12, green: 0.34, blue: 0.58, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
            UIColor(red: 0.86, green: 0.52, blue: 0.24, alpha: 1).setFill()
            context.fill(CGRect(x: 600, y: 0, width: 600, height: 800))
        }
    }()
    #endif
    #endif

    private func previewPixelSize(for asset: PHAsset) -> CGSize {
        let sourceSize = CGSize(
            width: max(CGFloat(asset.pixelWidth), 1),
            height: max(CGFloat(asset.pixelHeight), 1)
        )
        let longestEdge = max(sourceSize.width, sourceSize.height)
        let scale = min(4_096 / longestEdge, 1)
        return CGSize(
            width: max((sourceSize.width * scale).rounded(.up), 1),
            height: max((sourceSize.height * scale).rounded(.up), 1)
        )
    }

    @MainActor
    private func acceptsLoad(_ token: MediaPreviewLoadToken, ref requestedRef: MediaRef) -> Bool {
        !Task.isCancelled
            && loadFence.accepts(token)
            && token.stableKey == requestedRef.stableKey
            && activeRef.stableKey == requestedRef.stableKey
    }

    @MainActor
    private func restartCurrentLoad() {
        loadToken = loadFence.advance(to: activeRef.stableKey)
    }

    @MainActor
    private func load(ref requestedRef: MediaRef, token: MediaPreviewLoadToken) async {
        guard acceptsLoad(token, ref: requestedRef) else { return }
        resetVideoPlaybackState()
        #if os(iOS)
        image = posterImages[requestedRef.stableKey]
        #else
        image = nil
        #endif
        status = "Loading"

        if let externalPath = requestedRef.externalPath,
           requestedRef.localIdentifier == nil,
           requestedRef.cloudIdentifier == nil {
            await loadExternalPreview(path: externalPath, ref: requestedRef, token: token)
            return
        }

        guard let asset = model.mediaLibrary.fetchAsset(for: requestedRef) else {
            guard acceptsLoad(token, ref: requestedRef) else { return }
            status = "Media is not available on this device."
            return
        }

        if requestedRef.mediaType == .video {
            await loadVideo(asset: asset, ref: requestedRef, token: token)
        } else {
            await loadImage(asset: asset, ref: requestedRef, token: token)
        }
    }

    @MainActor
    private func loadImage(asset: PHAsset, ref requestedRef: MediaRef, token: MediaPreviewLoadToken) async {
        #if os(iOS)
        if image == nil {
            let poster = await PhotoKitPreviewLoader.image(
                for: asset,
                targetSize: CGSize(width: 900, height: 900),
                contentMode: .aspectFit,
                deliveryMode: .fastFormat,
                resizeMode: .fast,
                isNetworkAccessAllowed: false,
                timeoutSeconds: 2
            ).value
            guard acceptsLoad(token, ref: requestedRef) else { return }
            if let poster {
                posterImages[requestedRef.stableKey] = poster
                image = poster
                status = "Preview"
            }
        }
        #endif
        let result = await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: previewPixelSize(for: asset),
            contentMode: .aspectFit,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact,
            isNetworkAccessAllowed: true,
            timeoutSeconds: 20
        ).value
        guard acceptsLoad(token, ref: requestedRef) else { return }
        if let result {
            image = result
            status = "Loaded"
        } else if image == nil {
            status = "Unable to load image preview."
        }
    }

    @MainActor
    private func loadVideo(asset: PHAsset, ref requestedRef: MediaRef, token: MediaPreviewLoadToken) async {
        status = "Loading video..."
        let playable = await PhotoKitPreviewLoader.videoPlayerItem(for: asset, timeoutSeconds: 24)
        guard acceptsLoad(token, ref: requestedRef) else { return }
        if let item = playable.value {
            await configurePlayer(with: item, ref: requestedRef, token: token)
            return
        }

        status = "Retrying video asset..."
        let loaded = await PhotoKitPreviewLoader.videoAsset(for: asset, timeoutSeconds: 12)
        guard acceptsLoad(token, ref: requestedRef) else { return }
        if let asset = loaded.value {
            await configurePlayer(with: asset, ref: requestedRef, token: token)
        } else {
            status = loaded.detail.isEmpty ? playable.detail : "\(playable.detail) \(loaded.detail)"
        }
    }

    @MainActor
    private func loadExternalPreview(
        path: String,
        ref requestedRef: MediaRef,
        token: MediaPreviewLoadToken
    ) async {
        #if os(macOS)
        image = nil
        status = "Loading"

        let url = URL(fileURLWithPath: path)
        let imageExtensions = ["heic", "jpg", "jpeg", "png"]
        if imageExtensions.contains(url.pathExtension.lowercased()) {
            if let image = PlatformImage(contentsOf: url) {
                guard acceptsLoad(token, ref: requestedRef) else { return }
                self.image = image
                self.status = "Loaded"
            } else {
                guard acceptsLoad(token, ref: requestedRef) else { return }
                self.status = "Unable to load external image."
            }
        } else {
            await configurePlayer(with: AVURLAsset(url: url), ref: requestedRef, token: token)
        }
        #else
        guard acceptsLoad(token, ref: requestedRef) else { return }
        self.status = "External Mac path is not available on iPhone."
        #endif
    }

    @MainActor
    private func configurePlayer(
        with asset: AVAsset,
        ref requestedRef: MediaRef,
        token: MediaPreviewLoadToken
    ) async {
        guard acceptsLoad(token, ref: requestedRef) else { return }
        playerAsset = asset
        let item = AVPlayerItem(asset: asset)
        await configurePlayer(with: item, ref: requestedRef, token: token)
    }

    @MainActor
    private func configurePlayer(
        with item: AVPlayerItem,
        ref requestedRef: MediaRef,
        token: MediaPreviewLoadToken
    ) async {
        guard acceptsLoad(token, ref: requestedRef) else { return }
        removePlayerObservers()
        player?.pause()
        hoverPreviewPlayer?.pause()
        hoverPreviewPlayer = nil
        hoverTime = nil
        isHoverPreviewUnavailable = false
        playerAsset = item.asset
        duration = finiteSeconds(item.duration) ?? requestedRef.duration ?? 0
        currentTime = 0

        let activationResult = await activateVideoAudioSession()
        guard acceptsLoad(token, ref: requestedRef), activationResult == .succeeded else {
            isPlaying = false
            if case .failed = activationResult {
                status = "Audio session is unavailable. Try the video again."
            }
            return
        }
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.isMuted = false
        newPlayer.volume = 1
        player = newPlayer
        status = "Playing"
        isPlaying = true
        addPlayerObservers(to: newPlayer, item: item, token: token)
        newPlayer.playImmediately(atRate: playbackRate)
        revealMediaChromeTemporarily()
    }

    @MainActor
    private func togglePlayback() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            hoverPreviewPlayer?.pause()
            status = "Paused"
            isPlaying = false
            showMediaChrome()
        } else {
            Task { @MainActor in
                await playAtCurrentRate(player)
            }
        }
    }

    @MainActor
    private func beginSeeking() {
        guard player != nil else { return }
        if !isSeeking {
            wasPlayingBeforeSeek = isPlaying
            isSeeking = true
            player?.pause()
        }
    }

    @MainActor
    private func seekDuringScrub(_ time: Double) {
        seekMainPlayer(to: time, exact: false)
    }

    @MainActor
    private func endSeeking(_ time: Double) {
        seekMainPlayer(to: time, exact: true)
        isSeeking = false
        if wasPlayingBeforeSeek, let player {
            Task { @MainActor in
                await playAtCurrentRate(player)
            }
        } else {
            status = "Paused"
            isPlaying = false
        }
        wasPlayingBeforeSeek = false
    }

    @MainActor
    private func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        hoverPreviewPlayer?.rate = rate
        if isPlaying, let player {
            player.playImmediately(atRate: rate)
        }
    }

    @MainActor
    private func updateHoverPreview(_ time: Double) {
        hoverTime = clampedTime(time)
        guard let playerAsset else {
            isHoverPreviewUnavailable = true
            return
        }
        isHoverPreviewUnavailable = false
        let previewPlayer: AVPlayer
        if let hoverPreviewPlayer {
            previewPlayer = hoverPreviewPlayer
        } else {
            let item = AVPlayerItem(asset: playerAsset)
            let newPlayer = AVPlayer(playerItem: item)
            newPlayer.isMuted = true
            newPlayer.actionAtItemEnd = .pause
            hoverPreviewPlayer = newPlayer
            previewPlayer = newPlayer
        }

        let target = CMTime(seconds: clampedTime(time), preferredTimescale: 600)
        let rate = playbackRate
        previewPlayer.seek(
            to: target,
            toleranceBefore: CMTime(seconds: 0.15, preferredTimescale: 600),
            toleranceAfter: CMTime(seconds: 0.15, preferredTimescale: 600)
        ) { finished in
            guard finished else { return }
            DispatchQueue.main.async {
                previewPlayer.isMuted = true
                previewPlayer.playImmediately(atRate: rate)
            }
        }
    }

    @MainActor
    private func stopHoverPreview() {
        hoverTime = nil
        hoverPreviewPlayer?.pause()
    }

    @MainActor
    private func seekMainPlayer(to time: Double, exact: Bool) {
        let nextTime = clampedTime(time)
        currentTime = nextTime
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 0.08, preferredTimescale: 600)
        player?.seek(
            to: CMTime(seconds: nextTime, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        )
    }

    @MainActor
    private func playAtCurrentRate(_ player: AVPlayer) async {
        let activationResult = await activateVideoAudioSession()
        guard activationResult == .succeeded, self.player === player else {
            if case .failed = activationResult {
                status = "Audio session is unavailable. Try again."
                isPlaying = false
            }
            return
        }
        player.isMuted = false
        player.volume = 1
        player.playImmediately(atRate: playbackRate)
        status = "Playing"
        isPlaying = true
        revealMediaChromeTemporarily()
    }

    @MainActor
    private func activateVideoAudioSession() async -> MediaPreviewAudioSessionTransitionResult {
        #if os(iOS)
        audioSessionRequestGeneration &+= 1
        let result = await MediaPreviewAudioSessionController.shared.activate(
            ownerID: audioSessionOwnerID,
            generation: audioSessionRequestGeneration
        )
        if case .failed(let message) = result {
            #if DEBUG
            print("LocalJournal video audio session setup failed: \(message)")
            #endif
        }
        return result
        #else
        return .succeeded
        #endif
    }

    @MainActor
    private func addPlayerObservers(
        to player: AVPlayer,
        item: AVPlayerItem,
        token: MediaPreviewLoadToken
    ) {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            Task { @MainActor in
                guard self.player === player,
                      self.loadFence.accepts(token),
                      self.activeRef.stableKey == token.stableKey else {
                    return
                }
                guard !isSeeking else { return }
                if let seconds = finiteSeconds(time) {
                    currentTime = clampedTime(seconds)
                }
                if let seconds = finiteSeconds(player.currentItem?.duration), seconds > 0 {
                    duration = seconds
                }
            }
        }
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard self.player === player,
                      player.currentItem === item,
                      self.loadFence.accepts(token),
                      self.activeRef.stableKey == token.stableKey else {
                    return
                }
                currentTime = duration
                isPlaying = false
                status = "Ended"
                hoverPreviewPlayer?.pause()
                showMediaChrome()
            }
        }
    }

    @MainActor
    private func removePlayerObservers() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
        }
        playbackEndObserver = nil
    }

    @MainActor
    private func resetVideoPlayback() {
        resetVideoPlaybackState()
        scheduleVideoAudioSessionDeactivation()
    }

    @MainActor
    private func resetVideoPlaybackState() {
        removePlayerObservers()
        player?.pause()
        hoverPreviewPlayer?.pause()
        player = nil
        playerAsset = nil
        hoverPreviewPlayer = nil
        isPlaying = false
        isSeeking = false
        wasPlayingBeforeSeek = false
        currentTime = 0
        duration = 0
        hoverTime = nil
        isHoverPreviewUnavailable = false
        mediaChromeHideTask?.cancel()
        mediaChromeHideTask = nil
        mediaChromeVisible = true
    }

    @MainActor
    private func scheduleVideoAudioSessionDeactivation() {
        #if os(iOS)
        audioSessionRequestGeneration &+= 1
        let ownerID = audioSessionOwnerID
        let generation = audioSessionRequestGeneration
        Task {
            let result = await MediaPreviewAudioSessionController.shared.deactivate(
                ownerID: ownerID,
                generation: generation
            )
            Self.logVideoAudioSessionDeactivation(result)
        }
        #endif
    }

    @MainActor
    private func deactivateVideoAudioSession() async {
        #if os(iOS)
        audioSessionRequestGeneration &+= 1
        let result = await MediaPreviewAudioSessionController.shared.deactivate(
            ownerID: audioSessionOwnerID,
            generation: audioSessionRequestGeneration
        )
        Self.logVideoAudioSessionDeactivation(result)
        #endif
    }

    private static func logVideoAudioSessionDeactivation(
        _ result: MediaPreviewAudioSessionTransitionResult
    ) {
        #if os(iOS) && DEBUG
        if case .failed(let message) = result {
            print("LocalJournal video audio session teardown failed: \(message)")
        }
        #endif
    }

    private func clampedTime(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        guard duration > 0 else { return max(0, seconds) }
        return min(max(seconds, 0), duration)
    }

    private func finiteSeconds(_ time: CMTime?) -> Double? {
        guard let time, time.isNumeric else { return nil }
        let seconds = time.seconds
        return seconds.isFinite ? seconds : nil
    }

    #if os(iOS)
    private var mediaDismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onEnded { value in
                guard !isImageZoomed else { return }
                let predicted = value.predictedEndTranslation
                let translation = value.translation
                let horizontal = abs(predicted.width) > abs(translation.width)
                    ? predicted.width
                    : translation.width
                let vertical = abs(predicted.height) > abs(translation.height)
                    ? predicted.height
                    : translation.height
                if vertical > 90, abs(vertical) > abs(horizontal) * 1.15 {
                    dismiss()
                }
            }
    }
    #endif

    private func showPreviousMedia() {
        moveActivePreview(by: -1)
    }

    private func showNextMedia() {
        moveActivePreview(by: 1)
    }

    @MainActor
    private func updateMediaZoomScale(_ scale: CGFloat) {
        let clamped = min(max(scale, 1), 5)
        guard abs(mediaZoomScale - clamped) > 0.001 else { return }
        mediaZoomScale = clamped
    }

    @MainActor
    private func issueMediaZoomCommand(_ action: MediaPreviewZoomAction) {
        guard activeRef.mediaType == .photo,
              resolvedPreviewImage != nil else { return }
        mediaZoomCommandGeneration &+= 1
        mediaZoomCommand = MediaPreviewZoomCommand(
            generation: mediaZoomCommandGeneration,
            action: action
        )
    }

    @MainActor
    private func resetMediaZoom() {
        mediaZoomScale = 1
        mediaZoomCommandGeneration &+= 1
        mediaZoomCommand = MediaPreviewZoomCommand(
            generation: mediaZoomCommandGeneration,
            action: .reset
        )
    }

    private func moveActivePreview(by offset: Int) {
        let nextIndex = activePreviewIndex + offset
        let direction: MediaPreviewTurnDirection = offset > 0 ? .next : .previous
        guard previewSequence.refs.indices.contains(nextIndex) else {
            #if os(macOS)
            bumpMediaTurnBoundary(direction)
            #endif
            return
        }
        #if os(iOS)
        pagerCommandGeneration &+= 1
        pagerCommand = MediaPreviewPagerCommand(
            generation: pagerCommandGeneration,
            offset: offset > 0 ? 1 : -1
        )
        #else
        guard !isMediaTurnInFlight else { return }
        Task { @MainActor in
            await animateMediaSlide(direction) {
                activatePreview(at: nextIndex)
            }
        }
        #endif
    }

    private func performPreviewEntryAction(
        _ requestedAction: MediaPreviewEntryAction
    ) {
        guard let action = previewEntryAction,
              action == requestedAction,
              let entryContext else {
            showMediaToast("This action is no longer available")
            return
        }
        let currentRef = activeRef
        let target = entryContext.target
        isEntryMutationInFlight = true
        inFlightEntryAction = action
        Task { @MainActor in
            let committed: Bool
            switch action {
            case .restore:
                committed = await model.restoreMediaToEntryAndWait(
                    currentRef,
                    target: target
                )
            case .remove:
                committed = await model.removeMediaFromEntryAndWait(
                    currentRef,
                    target: target
                )
            case .add:
                committed = await model.addMediaToEntryAndWait(
                    currentRef,
                    target: target
                )
            }
            isEntryMutationInFlight = false
            inFlightEntryAction = nil
            guard committed else {
                let message = model.statusMessage.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                showMediaToast(
                    message.isEmpty ? "Entry was not changed" : message
                )
                return
            }
            switch action {
            case .restore:
                locallyRemovedMediaKeys.remove(currentRef.stableKey)
                showMediaToast("Restored to Entry")
            case .remove:
                locallyRemovedMediaKeys.insert(currentRef.stableKey)
                #if os(iOS)
                handleCommittedRemoval(currentRef)
                #else
                showMediaToast("Removed from Entry", undoRef: currentRef)
                #endif
            case .add:
                showMediaToast("Added to Entry")
            }
        }
    }

    private func undoLastMediaRemoval() {
        guard !isEntryMutationInFlight,
              let ref = undoRemovedRef,
              let entryContext else { return }
        let target = entryContext.target
        isEntryMutationInFlight = true
        inFlightEntryAction = .restore
        let removedIndex = undoRemovedIndex
        Task { @MainActor in
            let committed = await model.restoreMediaToEntryAndWait(
                ref,
                target: target
            )
            isEntryMutationInFlight = false
            inFlightEntryAction = nil
            guard committed else {
                let message = model.statusMessage.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                showMediaToast(
                    message.isEmpty ? "Entry was not changed" : message,
                    undoRef: ref,
                    undoIndex: removedIndex
                )
                return
            }
            locallyRemovedMediaKeys.remove(ref.stableKey)
            #if os(iOS)
            var restoredRefs = previewSequence.refs.filter {
                !$0.representsSameMedia(as: ref)
            }
            let insertionIndex = min(
                max(removedIndex ?? restoredRefs.count, 0),
                restoredRefs.count
            )
            restoredRefs.insert(ref, at: insertionIndex)
            replacePreviewSequence(
                with: restoredRefs,
                activeIndex: insertionIndex
            )
            #endif
            mediaToastTask?.cancel()
            withAnimation(.easeOut(duration: 0.16)) {
                undoRemovedRef = nil
                undoRemovedIndex = nil
                mediaToastText = "Restored to Entry"
            }
            showMediaToast("Restored to Entry")
        }
    }

    #if os(iOS)
    @MainActor
    private func handleCommittedRemoval(_ removedRef: MediaRef) {
        let removedIndex = previewSequence.index(of: removedRef)
            ?? activePreviewIndex
        let remainingRefs = previewSequence.refs.filter {
            !$0.representsSameMedia(as: removedRef)
        }
        guard !remainingRefs.isEmpty else {
            model.statusMessage =
                "Removed from Entry. Restore it in Today Media > Removed."
            dismiss()
            return
        }

        let nextIndex = min(removedIndex, remainingRefs.count - 1)
        replacePreviewSequence(
            with: remainingRefs,
            activeIndex: nextIndex
        )
        showMediaToast(
            "Removed from Entry",
            undoRef: removedRef,
            undoIndex: removedIndex
        )
    }
    #endif

    @MainActor
    private func replacePreviewSequence(
        with refs: [MediaRef],
        activeIndex: Int
    ) {
        let replacement = MediaPreviewSequence(refs: refs)
        guard let replacementRef = replacement.ref(at: activeIndex) else {
            return
        }
        previewSequence = replacement
        hasFrozenPreviewSequence = true
        showMediaChrome()
        resetMediaZoom()
        #if os(iOS)
        image = posterImages[replacementRef.stableKey]
        #else
        image = nil
        #endif
        resetVideoPlaybackState()
        status = "Loading"
        activePreviewIndex = activeIndex
        activeRef = replacementRef
        loadToken = loadFence.advance(to: replacementRef.stableKey)
    }

    @MainActor
    private func activatePreview(at index: Int) {
        guard let ref = previewSequence.ref(at: index), index != activePreviewIndex else { return }
        showMediaChrome()
        resetMediaZoom()
        #if os(iOS)
        image = posterImages[ref.stableKey]
        #else
        image = nil
        #endif
        resetVideoPlaybackState()
        status = "Loading"
        activePreviewIndex = index
        activeRef = ref
        loadToken = loadFence.advance(to: ref.stableKey)
    }

    @MainActor
    private func animateMediaSlide(
        _ direction: MediaPreviewTurnDirection,
        update: @escaping @MainActor () -> Void
    ) async {
        guard !isMediaTurnInFlight else { return }
        isMediaTurnInFlight = true
        let outgoingOffset = direction == .next
            ? -mediaTurnTravelDistance
            : mediaTurnTravelDistance
        let remainingProgress = max(
            1 - abs(mediaSlideOffset) / mediaTurnTravelDistance,
            0.18
        )
        let outgoingDuration = reduceMotion ? 0.08 : 0.20 * remainingProgress
        withAnimation(
            .timingCurve(0.32, 0.72, 0, 1, duration: outgoingDuration)
        ) {
            mediaSlideOffset = outgoingOffset
        }
        try? await Task.sleep(
            nanoseconds: UInt64(outgoingDuration * 1_000_000_000)
        )

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            update()
            mediaSlideOffset = -outgoingOffset
        }

        await Task.yield()
        let incomingDuration = reduceMotion ? 0.08 : 0.28
        withAnimation(
            reduceMotion
                ? .easeOut(duration: incomingDuration)
                : .spring(response: incomingDuration, dampingFraction: 0.88)
        ) {
            mediaSlideOffset = 0
        }
        try? await Task.sleep(
            nanoseconds: UInt64((incomingDuration + 0.05) * 1_000_000_000)
        )
        isMediaTurnInFlight = false
    }

    private func bumpMediaTurnBoundary(_ direction: MediaPreviewTurnDirection) {
        let offset: CGFloat = direction == .next ? -18 : 18
        withAnimation(.easeOut(duration: 0.08)) {
            mediaTurnBoundaryOffset = offset
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                mediaTurnBoundaryOffset = 0
                mediaSlideOffset = 0
            }
        }
    }

    private func showMediaToast(
        _ text: String,
        undoRef: MediaRef? = nil,
        undoIndex: Int? = nil
    ) {
        mediaToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            mediaToastText = text
            undoRemovedRef = undoRef
            undoRemovedIndex = undoIndex
        }
        mediaToastTask = Task {
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.2)) {
                    mediaToastText = nil
                    undoRemovedRef = nil
                    undoRemovedIndex = nil
                }
            }
        }
    }

    private func showMediaChrome() {
        mediaChromeHideTask?.cancel()
        mediaChromeHideTask = nil
        withAnimation(.easeOut(duration: 0.12)) {
            mediaChromeVisible = true
        }
    }

    private func revealMediaChromeTemporarily() {
        showMediaChrome()
        scheduleMediaChromeAutoHideIfNeeded()
    }

    private func scheduleMediaChromeAutoHideIfNeeded() {
        mediaChromeHideTask?.cancel()
        guard activeRef.mediaType == .video, isPlaying else {
            withAnimation(.easeOut(duration: 0.12)) {
                mediaChromeVisible = true
            }
            return
        }
        mediaChromeHideTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard activeRef.mediaType == .video, isPlaying else { return }
                withAnimation(.easeOut(duration: 0.22)) {
                    mediaChromeVisible = false
                }
            }
        }
    }

    private func installKeyboardShortcutsIfNeeded() {
        #if os(macOS)
        guard keyDownMonitor == nil else { return }
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.contains(.command) else { return event }
            switch event.charactersIgnoringModifiers {
            case "w", "W":
                dismiss()
                return nil
            case "[":
                showPreviousMedia()
                return nil
            case "]":
                showNextMedia()
                return nil
            default:
                return event
            }
        }
        #endif
    }

    private func removeKeyboardShortcuts() {
        #if os(macOS)
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        #endif
    }
}

#if os(iOS)
private struct MediaPreviewPosterPage: View {
    var ref: MediaRef
    var image: PlatformImage?

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding()
            } else {
                Image(systemName: ref.mediaType == .video ? "play.rectangle" : "photo")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.62))
            }
            if ref.mediaType == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(16)
                    .background(.black.opacity(0.5), in: Circle())
            }
        }
        .accessibilityHidden(true)
    }
}

private struct IOSMediaPreviewPager: UIViewControllerRepresentable {
    var currentIndex: Int
    var totalCount: Int
    var generation: UInt64
    var command: MediaPreviewPagerCommand?
    var isPagingEnabled: Bool
    var previousPage: AnyView
    var currentPage: AnyView
    var nextPage: AnyView
    var onCommit: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> IOSMediaPreviewPagerViewController {
        let viewController = IOSMediaPreviewPagerViewController()
        context.coordinator.install(in: viewController)
        return viewController
    }

    func updateUIViewController(
        _ uiViewController: IOSMediaPreviewPagerViewController,
        context: Context
    ) {
        context.coordinator.update(parent: self, in: uiViewController.containerView)
    }

    static func dismantleUIViewController(
        _ uiViewController: IOSMediaPreviewPagerViewController,
        coordinator: Coordinator
    ) {
        uiViewController.containerView.scrollView.delegate = nil
        coordinator.removeHostedControllers()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        private var parent: IOSMediaPreviewPager
        private var currentIndex: Int
        private var lastGeneration: UInt64
        private var lastCommandGeneration: UInt64 = 0
        private var isProgrammaticTurn = false
        private var hostedControllers: [UIHostingController<AnyView>] = []

        init(parent: IOSMediaPreviewPager) {
            self.parent = parent
            currentIndex = parent.currentIndex
            lastGeneration = parent.generation
            // A newly constructed representable must not replay a command
            // that an earlier coordinator already began. Commands issued
            // after installation still have a strictly newer generation.
            lastCommandGeneration = parent.command?.generation ?? 0
        }

        func install(in viewController: IOSMediaPreviewPagerViewController) {
            let container = viewController.containerView
            let pages = [parent.previousPage, parent.currentPage, parent.nextPage]
            hostedControllers = pages.enumerated().map { index, page in
                let controller = UIHostingController(rootView: page)
                controller.view.backgroundColor = .clear
                controller.view.frame = container.pageContainers[index].bounds
                controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                viewController.addChild(controller)
                container.pageContainers[index].addSubview(controller.view)
                controller.didMove(toParent: viewController)
                return controller
            }
            container.scrollView.delegate = self
            container.setNeedsLayout()
        }

        func update(parent: IOSMediaPreviewPager, in container: IOSMediaPreviewPagerContainerView) {
            self.parent = parent
            container.setPagingEnabled(parent.isPagingEnabled)
            let pages = [parent.previousPage, parent.currentPage, parent.nextPage]
            for (controller, page) in zip(hostedControllers, pages) {
                controller.rootView = page
            }

            if currentIndex != parent.currentIndex || lastGeneration != parent.generation {
                currentIndex = parent.currentIndex
                lastGeneration = parent.generation
                isProgrammaticTurn = false
                container.recenter(animated: false)
            }

            guard let command = parent.command,
                  command.generation != lastCommandGeneration else {
                return
            }
            guard parent.isPagingEnabled else { return }
            guard !container.scrollView.isDragging,
                  !container.scrollView.isDecelerating,
                  !isProgrammaticTurn else {
                return
            }
            let targetIndex = currentIndex + command.offset
            guard (0..<parent.totalCount).contains(targetIndex) else {
                lastCommandGeneration = command.generation
                return
            }
            guard container.scroll(
                toRelativePage: command.offset > 0 ? 2 : 0,
                animated: true
            ) else {
                return
            }
            lastCommandGeneration = command.generation
            isProgrammaticTurn = true
        }

        func removeHostedControllers() {
            hostedControllers.forEach {
                $0.willMove(toParent: nil)
                $0.view.removeFromSuperview()
                $0.removeFromParent()
            }
            hostedControllers.removeAll()
        }

        func scrollViewWillEndDragging(
            _ scrollView: UIScrollView,
            withVelocity velocity: CGPoint,
            targetContentOffset: UnsafeMutablePointer<CGPoint>
        ) {
            let width = max(scrollView.bounds.width, 1)
            let targetPage = Int(round(targetContentOffset.pointee.x / width))
            if (targetPage == 0 && currentIndex == 0)
                || (targetPage == 2 && currentIndex >= parent.totalCount - 1) {
                targetContentOffset.pointee.x = width
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishTurnIfNeeded(scrollView)
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            finishTurnIfNeeded(scrollView)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                finishTurnIfNeeded(scrollView)
            }
        }

        private func finishTurnIfNeeded(_ scrollView: UIScrollView) {
            let width = max(scrollView.bounds.width, 1)
            let page = Int(round(scrollView.contentOffset.x / width))
            let offset = page - 1
            guard offset != 0 else {
                isProgrammaticTurn = false
                scrollView.setContentOffset(CGPoint(x: width, y: 0), animated: false)
                if let container = scrollView.superview as? IOSMediaPreviewPagerContainerView {
                    update(parent: parent, in: container)
                }
                return
            }
            let targetIndex = currentIndex + offset
            guard (0..<parent.totalCount).contains(targetIndex) else {
                isProgrammaticTurn = false
                scrollView.setContentOffset(CGPoint(x: width, y: 0), animated: true)
                return
            }
            parent.onCommit(targetIndex)
        }
    }
}

@MainActor
private final class IOSMediaPreviewPagerViewController: UIViewController {
    let containerView = IOSMediaPreviewPagerContainerView()

    override func loadView() {
        view = containerView
    }
}

@MainActor
private final class IOSMediaPreviewPagerContainerView: UIView {
    let scrollView = UIScrollView()
    let pageContainers = [UIView(), UIView(), UIView()]
    private var lastLayoutSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        scrollView.backgroundColor = .black
        scrollView.isPagingEnabled = true
        scrollView.alwaysBounceVertical = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 1
        scrollView.contentInsetAdjustmentBehavior = .never
        addSubview(scrollView)
        pageContainers.forEach {
            $0.backgroundColor = .black
            $0.clipsToBounds = true
            scrollView.addSubview($0)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        let size = scrollView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        for (index, page) in pageContainers.enumerated() {
            page.frame = CGRect(
                x: CGFloat(index) * size.width,
                y: 0,
                width: size.width,
                height: size.height
            )
        }
        scrollView.contentSize = CGSize(width: size.width * 3, height: size.height)
        if lastLayoutSize != size,
           !scrollView.isDragging,
           !scrollView.isDecelerating {
            recenter(animated: false)
        }
        lastLayoutSize = size
    }

    func recenter(animated: Bool) {
        let width = scrollView.bounds.width
        guard width > 0 else {
            setNeedsLayout()
            return
        }
        scrollView.setContentOffset(CGPoint(x: width, y: 0), animated: animated)
    }

    func setPagingEnabled(_ isEnabled: Bool) {
        guard scrollView.isScrollEnabled != isEnabled else { return }
        if !isEnabled {
            recenter(animated: false)
        }
        scrollView.isScrollEnabled = isEnabled
    }

    @discardableResult
    func scroll(toRelativePage page: Int, animated: Bool) -> Bool {
        layoutIfNeeded()
        let width = scrollView.bounds.width
        guard width > 0 else { return false }
        scrollView.setContentOffset(CGPoint(x: CGFloat(page) * width, y: 0), animated: animated)
        return true
    }
}
#endif

#if os(iOS)
private struct PlatformZoomableMediaImage: UIViewRepresentable {
    var image: UIImage
    var stableKey: String
    var command: MediaPreviewZoomCommand?
    var canGoPrevious: Bool
    var canGoNext: Bool
    var onPrevious: () -> Void
    var onNext: () -> Void
    var onZoomScaleChanged: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> MediaPreviewZoomScrollView {
        let scrollView = MediaPreviewZoomScrollView()
        scrollView.imageView.image = image
        scrollView.isAccessibilityElement = true
        scrollView.accessibilityIdentifier = "media-preview-zoomable-image"
        scrollView.accessibilityLabel = "Zoomable photo preview"
        scrollView.accessibilityHint =
            "Pinch or double-tap to zoom, then drag to inspect the photo."
        context.coordinator.installGestures(in: scrollView)
        scrollView.delegate = context.coordinator
        return scrollView
    }

    func updateUIView(
        _ scrollView: MediaPreviewZoomScrollView,
        context: Context
    ) {
        context.coordinator.parent = self
        scrollView.imageView.image = image
        scrollView.accessibilityValue =
            "\(Int((scrollView.zoomScale * 100).rounded())) percent"

        if context.coordinator.activeStableKey != stableKey {
            context.coordinator.activeStableKey = stableKey
            context.coordinator.lastCommandGeneration =
                command?.generation ?? context.coordinator.lastCommandGeneration
            scrollView.setZoomScale(1, animated: false)
            scrollView.contentOffset = .zero
            scrollView.setNeedsLayout()
            context.coordinator.reportZoomScale(1)
            return
        }

        guard let command,
              command.generation != context.coordinator.lastCommandGeneration else {
            return
        }
        context.coordinator.lastCommandGeneration = command.generation
        context.coordinator.apply(command.action, to: scrollView)
    }

    static func dismantleUIView(
        _ scrollView: MediaPreviewZoomScrollView,
        coordinator: Coordinator
    ) {
        scrollView.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: PlatformZoomableMediaImage
        var activeStableKey: String
        var lastCommandGeneration: UInt64
        private weak var scrollView: MediaPreviewZoomScrollView?

        init(parent: PlatformZoomableMediaImage) {
            self.parent = parent
            activeStableKey = parent.stableKey
            lastCommandGeneration = parent.command?.generation ?? 0
        }

        func installGestures(in scrollView: MediaPreviewZoomScrollView) {
            self.scrollView = scrollView
            let doubleTap = UITapGestureRecognizer(
                target: self,
                action: #selector(handleDoubleTap(_:))
            )
            doubleTap.numberOfTapsRequired = 2
            let singleTap = UITapGestureRecognizer(
                target: self,
                action: #selector(handleSingleTap(_:))
            )
            singleTap.require(toFail: doubleTap)
            scrollView.addGestureRecognizer(doubleTap)
            scrollView.addGestureRecognizer(singleTap)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? MediaPreviewZoomScrollView)?.imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let scrollView = scrollView as? MediaPreviewZoomScrollView else {
                return
            }
            scrollView.centerZoomedContent()
            updatePanAvailability(in: scrollView)
            reportZoomScale(scrollView.zoomScale)
        }

        func scrollViewDidEndZooming(
            _ scrollView: UIScrollView,
            with view: UIView?,
            atScale scale: CGFloat
        ) {
            guard let scrollView = scrollView as? MediaPreviewZoomScrollView else {
                return
            }
            updatePanAvailability(in: scrollView)
            reportZoomScale(scale)
        }

        func apply(
            _ action: MediaPreviewZoomAction,
            to scrollView: MediaPreviewZoomScrollView
        ) {
            let target: CGFloat
            switch action {
            case .zoomIn:
                target = scrollView.zoomScale <= 1.01
                    ? 2
                    : min(scrollView.zoomScale * 1.5, scrollView.maximumZoomScale)
            case .zoomOut:
                target = scrollView.zoomScale <= 1.5
                    ? 1
                    : max(scrollView.zoomScale / 1.5, scrollView.minimumZoomScale)
            case .reset:
                target = 1
            }
            zoom(
                scrollView,
                to: target,
                around: CGPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY),
                animated: true
            )
        }

        func reportZoomScale(_ scale: CGFloat) {
            let callback = parent.onZoomScaleChanged
            Task { @MainActor in
                callback(scale)
            }
        }

        @objc
        private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            let target: CGFloat = scrollView.zoomScale > 1.01 ? 1 : 2.5
            zoom(
                scrollView,
                to: target,
                around: recognizer.location(in: scrollView),
                animated: true
            )
        }

        @objc
        private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView,
                  scrollView.zoomScale <= 1.01 else { return }
            let x = recognizer.location(in: scrollView).x
            if x <= scrollView.bounds.width * 0.38, parent.canGoPrevious {
                parent.onPrevious()
            } else if x >= scrollView.bounds.width * 0.62, parent.canGoNext {
                parent.onNext()
            }
        }

        private func zoom(
            _ scrollView: MediaPreviewZoomScrollView,
            to requestedScale: CGFloat,
            around point: CGPoint,
            animated: Bool
        ) {
            let scale = min(
                max(requestedScale, scrollView.minimumZoomScale),
                scrollView.maximumZoomScale
            )
            if scale <= 1.01 {
                scrollView.setZoomScale(1, animated: animated)
                return
            }
            scrollView.panGestureRecognizer.isEnabled = true
            let zoomSize = CGSize(
                width: scrollView.bounds.width / scale,
                height: scrollView.bounds.height / scale
            )
            let zoomRect = CGRect(
                x: point.x - zoomSize.width / 2,
                y: point.y - zoomSize.height / 2,
                width: zoomSize.width,
                height: zoomSize.height
            )
            scrollView.zoom(to: zoomRect, animated: animated)
        }

        private func updatePanAvailability(
            in scrollView: MediaPreviewZoomScrollView
        ) {
            scrollView.panGestureRecognizer.isEnabled = scrollView.zoomScale > 1.01
        }
    }
}

@MainActor
private final class MediaPreviewZoomScrollView: UIScrollView {
    let imageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        minimumZoomScale = 1
        maximumZoomScale = 5
        bouncesZoom = true
        alwaysBounceHorizontal = false
        alwaysBounceVertical = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        isDirectionalLockEnabled = false
        panGestureRecognizer.isEnabled = false

        imageView.backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if zoomScale <= 1.01 {
            imageView.frame = bounds
            contentSize = bounds.size
        }
        centerZoomedContent()
    }

    func centerZoomedContent() {
        let horizontalInset = max((bounds.width - contentSize.width) / 2, 0)
        let verticalInset = max((bounds.height - contentSize.height) / 2, 0)
        imageView.center = CGPoint(
            x: contentSize.width / 2 + horizontalInset,
            y: contentSize.height / 2 + verticalInset
        )
    }
}
#else
private struct PlatformZoomableMediaImage: NSViewRepresentable {
    var image: NSImage
    var stableKey: String
    var command: MediaPreviewZoomCommand?
    var canGoPrevious: Bool
    var canGoNext: Bool
    var onPrevious: () -> Void
    var onNext: () -> Void
    var onZoomScaleChanged: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> MediaPreviewZoomScrollView {
        let scrollView = MediaPreviewZoomScrollView()
        scrollView.imageView.image = image
        scrollView.onMagnificationChanged = context.coordinator.reportZoomScale
        let doubleClick = NSClickGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleClick(_:))
        )
        doubleClick.numberOfClicksRequired = 2
        scrollView.addGestureRecognizer(doubleClick)
        context.coordinator.scrollView = scrollView
        return scrollView
    }

    func updateNSView(
        _ scrollView: MediaPreviewZoomScrollView,
        context: Context
    ) {
        context.coordinator.parent = self
        scrollView.onMagnificationChanged = context.coordinator.reportZoomScale
        scrollView.imageView.image = image

        if context.coordinator.activeStableKey != stableKey {
            context.coordinator.activeStableKey = stableKey
            context.coordinator.lastCommandGeneration =
                command?.generation ?? context.coordinator.lastCommandGeneration
            scrollView.setMagnification(1, centeredAt: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollView.needsLayout = true
            context.coordinator.reportZoomScale(1)
            return
        }

        guard let command,
              command.generation != context.coordinator.lastCommandGeneration else {
            return
        }
        context.coordinator.lastCommandGeneration = command.generation
        context.coordinator.apply(command.action, to: scrollView)
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: PlatformZoomableMediaImage
        var activeStableKey: String
        var lastCommandGeneration: UInt64
        weak var scrollView: MediaPreviewZoomScrollView?

        init(parent: PlatformZoomableMediaImage) {
            self.parent = parent
            activeStableKey = parent.stableKey
            lastCommandGeneration = parent.command?.generation ?? 0
        }

        func apply(
            _ action: MediaPreviewZoomAction,
            to scrollView: MediaPreviewZoomScrollView
        ) {
            let target: CGFloat
            switch action {
            case .zoomIn:
                target = scrollView.magnification <= 1.01
                    ? 2
                    : min(scrollView.magnification * 1.5, scrollView.maxMagnification)
            case .zoomOut:
                target = scrollView.magnification <= 1.5
                    ? 1
                    : max(scrollView.magnification / 1.5, scrollView.minMagnification)
            case .reset:
                target = 1
            }
            setMagnification(target, in: scrollView)
        }

        func reportZoomScale(_ scale: CGFloat) {
            let callback = parent.onZoomScaleChanged
            Task { @MainActor in
                callback(scale)
            }
        }

        @objc
        func handleDoubleClick(_ recognizer: NSClickGestureRecognizer) {
            guard let scrollView else { return }
            let target: CGFloat = scrollView.magnification > 1.01 ? 1 : 2.5
            setMagnification(target, in: scrollView)
        }

        private func setMagnification(
            _ requestedScale: CGFloat,
            in scrollView: MediaPreviewZoomScrollView
        ) {
            let scale = min(
                max(requestedScale, scrollView.minMagnification),
                scrollView.maxMagnification
            )
            let center = NSPoint(
                x: scrollView.documentVisibleRect.midX,
                y: scrollView.documentVisibleRect.midY
            )
            scrollView.setMagnification(scale, centeredAt: center)
            reportZoomScale(scale)
        }
    }
}

@MainActor
private final class MediaPreviewZoomScrollView: NSScrollView {
    let imageView = NSImageView()
    var onMagnificationChanged: ((CGFloat) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = 5

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        documentView = imageView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        guard contentView.bounds.width > 0,
              contentView.bounds.height > 0 else { return }
        if magnification <= 1.01 {
            imageView.frame = NSRect(origin: .zero, size: contentView.bounds.size)
        }
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        onMagnificationChanged?(magnification)
    }

    override func smartMagnify(with event: NSEvent) {
        let target: CGFloat = magnification > 1.01 ? 1 : 2.5
        let center = NSPoint(
            x: documentVisibleRect.midX,
            y: documentVisibleRect.midY
        )
        setMagnification(target, centeredAt: center)
        onMagnificationChanged?(target)
    }
}
#endif

private struct MediaPreviewZoomControls: View {
    var scale: CGFloat
    var onZoomOut: () -> Void
    var onReset: () -> Void
    var onZoomIn: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            zoomButton(
                systemImage: "minus.magnifyingglass",
                label: "Zoom Out",
                identifier: "media-preview-zoom-out",
                isEnabled: scale > 1.01,
                action: onZoomOut
            )

            Button(action: onReset) {
                Text("\(Int((scale * 100).rounded()))%")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(.white)
                    .frame(minWidth: 48, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(scale <= 1.01)
            .accessibilityLabel("Reset Zoom")
            .accessibilityValue("\(Int((scale * 100).rounded())) percent")
            .accessibilityIdentifier("media-preview-zoom-reset")

            zoomButton(
                systemImage: "plus.magnifyingglass",
                label: "Zoom In",
                identifier: "media-preview-zoom-in",
                isEnabled: scale < 4.99,
                action: onZoomIn
            )
        }
        .padding(4)
        .background(.black.opacity(0.62), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 1))
        .shadow(color: .black.opacity(0.32), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("media-preview-zoom-controls")
    }

    private func zoomButton(
        systemImage: String,
        label: String,
        identifier: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.38)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

private struct MediaPreviewStoryTapZones: View {
    var canGoPrevious: Bool
    var canGoNext: Bool
    var onPrevious: () -> Void
    var onNext: () -> Void

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                storyTapZone(
                    width: proxy.size.width * 0.38,
                    accessibilityLabel: "Previous Media",
                    accessibilityIdentifier: "media-preview-tap-previous",
                    isEnabled: canGoPrevious,
                    action: onPrevious
                )

                Color.clear
                    .allowsHitTesting(false)

                storyTapZone(
                    width: proxy.size.width * 0.38,
                    accessibilityLabel: "Next Media",
                    accessibilityIdentifier: "media-preview-tap-next",
                    isEnabled: canGoNext,
                    action: onNext
                )
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func storyTapZone(
        width: CGFloat,
        accessibilityLabel: String,
        accessibilityIdentifier: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: width)
            .contentShape(Rectangle())
            .onTapGesture {
                guard isEnabled else { return }
                action()
            }
            .accessibilityLabel(accessibilityLabel)
            .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct MediaPreviewRemoveButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(.black.opacity(0.58), in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove from Entry")
        .accessibilityIdentifier("media-preview-remove-from-entry")
    }
}

private struct MediaPreviewToast: View {
    var text: String
    var showsUndo: Bool
    var isUndoEnabled: Bool
    var undoAction: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(text)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if showsUndo {
                Button("Undo", action: undoAction)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.blue)
                    .buttonStyle(.plain)
                    .disabled(!isUndoEnabled)
                    .accessibilityIdentifier("media-preview-undo-remove")
            }
        }
            .accessibilityElement(children: .contain)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.black.opacity(0.68), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
            .accessibilityIdentifier("media-preview-remove-toast")
    }
}

private struct MediaPreviewNavigationControls: View {
    var currentIndex: Int?
    var totalCount: Int
    var canGoPrevious: Bool
    var canGoNext: Bool
    var onPrevious: () -> Void
    var onNext: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onPrevious) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .disabled(!canGoPrevious)
            .keyboardShortcut("[", modifiers: [.command])
            .accessibilityLabel("Previous Media")
            .accessibilityIdentifier("media-preview-previous")

            Text(positionText)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 42)
                .accessibilityIdentifier("media-preview-position")

            Button(action: onNext) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .disabled(!canGoNext)
            .keyboardShortcut("]", modifiers: [.command])
            .accessibilityLabel("Next Media")
            .accessibilityIdentifier("media-preview-next")
        }
        .padding(4)
        .background(.secondary.opacity(0.10), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("media-preview-navigation")
    }

    private var positionText: String {
        guard totalCount > 1, let currentIndex else { return "1/1" }
        return "\(currentIndex + 1)/\(totalCount)"
    }
}

private struct MediaPreviewSideNavigation: View {
    var canGoPrevious: Bool
    var canGoNext: Bool
    var onPrevious: () -> Void
    var onNext: () -> Void

    var body: some View {
        HStack {
            sideButton(
                systemImage: "chevron.left",
                accessibilityLabel: "Previous Media",
                accessibilityIdentifier: "media-preview-side-previous",
                isEnabled: canGoPrevious,
                action: onPrevious
            )
            Spacer()
            sideButton(
                systemImage: "chevron.right",
                accessibilityLabel: "Next Media",
                accessibilityIdentifier: "media-preview-side-next",
                isEnabled: canGoNext,
                action: onNext
            )
        }
        .padding(.horizontal, 18)
    }

    private func sideButton(
        systemImage: String,
        accessibilityLabel: String,
        accessibilityIdentifier: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 64)
                .background(.black.opacity(isEnabled ? 0.42 : 0.16), in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(.white.opacity(isEnabled ? 0.24 : 0.08), lineWidth: 1)
                )
                .shadow(radius: isEnabled ? 8 : 0)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct MediaPreviewFooter: View {
    var ref: MediaRef
    var entryAction: MediaPreviewEntryAction?
    var onPerformEntryAction: (MediaPreviewEntryAction) -> Void

    var body: some View {
        #if os(iOS)
        footerActions
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        #else
        HStack {
            footerActions
            Spacer()
        }
        .padding()
        #endif
    }

    private var footerActions: some View {
        HStack(spacing: 10) {
            if let entryAction = footerEntryAction {
                Button {
                    onPerformEntryAction(entryAction)
                } label: {
                    Label(entryAction.title, systemImage: entryAction.systemImage)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier(entryAction.accessibilityIdentifier)
            }
            if let externalURL = readableExternalURL {
                Button {
                    PlatformOpen.open(externalURL)
                } label: {
                    Label("Open Original", systemImage: "arrow.up.right.square")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var footerEntryAction: MediaPreviewEntryAction? {
        #if os(iOS)
        if entryAction == .remove { return nil }
        #endif
        return entryAction
    }

    private var readableExternalURL: URL? {
        guard let externalPath = ref.externalPath,
              FileManager.default.isReadableFile(atPath: externalPath) else {
            return nil
        }
        return URL(fileURLWithPath: externalPath)
    }
}

private struct VideoPlaybackOverlay: View {
    var isPlaying: Bool
    var onTogglePlayback: () -> Void

    var body: some View {
        ZStack {
            Button(action: onTogglePlayback) {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 58, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(radius: 8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "Pause video" : "Play video")
        }
    }
}

private struct VideoPersistentControls: View {
    var isPlaying: Bool
    var currentTime: Double
    var duration: Double
    var playbackRate: Float
    var hoverTime: Double?
    var hoverPreviewPlayer: AVPlayer?
    var isHoverPreviewUnavailable: Bool
    var onTogglePlayback: () -> Void
    var onSeekStarted: () -> Void
    var onSeek: (Double) -> Void
    var onSeekEnded: (Double) -> Void
    var onHover: (Double) -> Void
    var onHoverEnded: () -> Void
    var onPlaybackRateChange: (Float) -> Void

    var body: some View {
        VStack(spacing: 10) {
            VideoTimelineScrubber(
                currentTime: currentTime,
                duration: duration,
                hoverTime: hoverTime,
                hoverPreviewPlayer: hoverPreviewPlayer,
                isHoverPreviewUnavailable: isHoverPreviewUnavailable,
                onSeekStarted: onSeekStarted,
                onSeek: onSeek,
                onSeekEnded: onSeekEnded,
                onHover: onHover,
                onHoverEnded: onHoverEnded
            )
            .disabled(duration <= 0)
            .accessibilityLabel("Video timeline")
            .accessibilityIdentifier("video-preview-persistent-timeline")

            HStack(spacing: 10) {
                Button(action: onTogglePlayback) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(.white.opacity(0.15), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "Pause video" : "Play video")
                .accessibilityIdentifier("video-preview-persistent-play-toggle")

                Text("倍速")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.82))
                PlaybackSpeedControl(
                    playbackRate: playbackRate,
                    onPlaybackRateChange: onPlaybackRateChange
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("video-preview-speed-segments")

                Spacer()
                Text(timelinePreviewHint)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.black.opacity(0.92))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("video-preview-persistent-controls")
    }

    private var timelinePreviewHint: String {
        #if os(iOS)
        return "Drag the timeline for preview"
        #else
        return "Hover the video timeline for preview"
        #endif
    }
}

private struct PlaybackSpeedControl: View {
    private let playbackRates: [Float] = [0.5, 1, 1.5, 2, 3]
    var playbackRate: Float
    var onPlaybackRateChange: (Float) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(playbackRates, id: \.self) { rate in
                Button {
                    onPlaybackRateChange(rate)
                } label: {
                    Text(speedLabel(rate))
                        .font(.caption.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected(rate) ? .black : .white)
                        .frame(minWidth: 38)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 6)
                        .background(isSelected(rate) ? .white : .white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Playback speed \(speedLabel(rate))")
                .accessibilityIdentifier("video-preview-speed-\(speedIdentifier(rate))")
            }
        }
        .fixedSize()
        .padding(3)
        .background(.black.opacity(0.36), in: Capsule())
        .overlay(
            Capsule()
                .stroke(.white.opacity(0.18), lineWidth: 0.8)
        )
    }

    private func speedLabel(_ rate: Float) -> String {
        formattedPlaybackRate(rate)
    }

    private func isSelected(_ rate: Float) -> Bool {
        abs(playbackRate - rate) < 0.01
    }
}

private struct VideoTimelineScrubber: View {
    var currentTime: Double
    var duration: Double
    var hoverTime: Double?
    var hoverPreviewPlayer: AVPlayer?
    var isHoverPreviewUnavailable: Bool
    var onSeekStarted: () -> Void
    var onSeek: (Double) -> Void
    var onSeekEnded: (Double) -> Void
    var onHover: (Double) -> Void
    var onHoverEnded: () -> Void

    @State private var hoverX: CGFloat?
    @State private var isDragging = false

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let currentProgress = CGFloat(progress(for: currentTime))
            let visibleHoverTime = hoverTime
            let visibleHoverX = hoverX ?? CGFloat(progress(for: visibleHoverTime ?? currentTime)) * width

            ZStack(alignment: .bottomLeading) {
                if let visibleHoverTime {
                    VideoHoverPreview(
                        player: hoverPreviewPlayer,
                        time: visibleHoverTime,
                        isUnavailable: isHoverPreviewUnavailable
                    )
                    .frame(width: 188, height: 116)
                    .position(x: clampedHoverX(visibleHoverX, width: width), y: -72)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }

                VStack(spacing: 6) {
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(.white.opacity(0.28))
                            .frame(height: 7)
                        Capsule()
                            .fill(.white)
                            .frame(width: max(0, min(width, currentProgress * width)), height: 7)
                        if let visibleHoverTime {
                            Rectangle()
                                .fill(.white.opacity(0.7))
                                .frame(width: 2, height: 18)
                                .offset(x: CGFloat(progress(for: visibleHoverTime)) * width)
                        }
                        Circle()
                            .fill(.white)
                            .frame(width: 16, height: 16)
                            .shadow(radius: 4)
                            .offset(x: max(0, min(width - 16, currentProgress * width - 8)))
                    }
                    HStack {
                        Text(formattedPlaybackTime(currentTime))
                        Spacer()
                        Text(formattedPlaybackTime(duration))
                    }
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.86))
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let x = min(max(value.location.x, 0), width)
                        let time = time(for: x, width: width)
                        hoverX = x
                        if !isDragging {
                            isDragging = true
                            onSeekStarted()
                        }
                        onHover(time)
                        onSeek(time)
                    }
                    .onEnded { value in
                        let x = min(max(value.location.x, 0), width)
                        let time = time(for: x, width: width)
                        onSeekEnded(time)
                        isDragging = false
                        #if os(iOS)
                        hoverX = nil
                        onHoverEnded()
                        #endif
                    }
            )
            #if os(macOS)
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    guard !isDragging else { return }
                    let x = min(max(location.x, 0), width)
                    hoverX = x
                    onHover(time(for: x, width: width))
                case .ended:
                    guard !isDragging else { return }
                    hoverX = nil
                    onHoverEnded()
                }
            }
            #endif
        }
        .frame(height: 36)
    }

    private func progress(for seconds: Double) -> Double {
        guard duration > 0, seconds.isFinite else { return 0 }
        return min(max(seconds / duration, 0), 1)
    }

    private func time(for x: CGFloat, width: CGFloat) -> Double {
        guard duration > 0 else { return 0 }
        return min(max(Double(x / max(width, 1)) * duration, 0), duration)
    }

    private func clampedHoverX(_ x: CGFloat, width: CGFloat) -> CGFloat {
        min(max(x, 94), max(94, width - 94))
    }
}

private struct VideoHoverPreview: View {
    var player: AVPlayer?
    var time: Double
    var isUnavailable: Bool

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 10)
                .fill(.black.opacity(0.94))
            if isUnavailable {
                Text("Preview unavailable")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                    .padding(10)
            } else if let player {
                PlatformVideoPlayerView(player: player)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            }
            Text(formattedPlaybackTime(time))
                .font(.caption2.monospacedDigit().weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.black.opacity(0.58), in: Capsule())
                .padding(7)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(.white.opacity(0.34), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 8)
    }
}

private func formattedPlaybackTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let remainingSeconds = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
    }
    return String(format: "%d:%02d", minutes, remainingSeconds)
}

private func formattedPlaybackRate(_ rate: Float) -> String {
    rate == 1 ? "1x" : String(format: "%gx", rate)
}

private func speedIdentifier(_ rate: Float) -> String {
    formattedPlaybackRate(rate).replacingOccurrences(of: ".", with: "-")
}

private struct PlatformVideoPlayerView: View {
    var player: AVPlayer

    var body: some View {
        PlatformVideoPlayerRepresentable(player: player)
    }
}

#if os(macOS)
private struct PlatformVideoPlayerRepresentable: NSViewRepresentable {
    var player: AVPlayer

    func makeNSView(context: Context) -> VideoPlayerContainerView {
        let view = VideoPlayerContainerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: VideoPlayerContainerView, context: Context) {
        nsView.playerLayer.player = player
    }
}

private final class VideoPlayerContainerView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }
}
#else
private struct PlatformVideoPlayerRepresentable: UIViewRepresentable {
    var player: AVPlayer

    func makeUIView(context: Context) -> VideoPlayerContainerView {
        let view = VideoPlayerContainerView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: VideoPlayerContainerView, context: Context) {
        uiView.playerLayer.player = player
    }
}

private final class VideoPlayerContainerView: UIView {
    let playerLayer = AVPlayerLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}
#endif

private extension View {
    @ViewBuilder
    func previewSizing(isExpanded: Bool) -> some View {
        #if os(macOS)
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let expandedWidth = min(max(visibleFrame.width * 0.92, 960), visibleFrame.width - 64)
        let expandedHeight = min(max(visibleFrame.height * 0.9, 720), visibleFrame.height - 56)
        let compactWidth = min(max(visibleFrame.width * 0.62, 760), visibleFrame.width - 160)
        let compactHeight = min(max(visibleFrame.height * 0.62, 560), visibleFrame.height - 140)
        self.frame(
            width: isExpanded ? expandedWidth : compactWidth,
            height: isExpanded ? expandedHeight : compactHeight
        )
        #else
        self
        #endif
    }
}
