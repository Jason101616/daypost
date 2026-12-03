import LocalJournalCore
import ImageIO
import Photos
import SwiftUI

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

struct AssetThumbnailView: View {
    @Environment(JournalAppModel.self) private var model
    var ref: MediaRef
    var quality: AssetThumbnailQuality = .compact
    var showsAvailabilityBadge = true
    var showsLocalOriginalBadge = false
    var showsStatusText = false
    var availabilityBadgeAlignment: Alignment = .topTrailing
    @State private var image: PlatformImage?
    @State private var didFail = false
    @State private var isWaitingForCloudQuality = false
    @State private var highQualityUnavailable = false
    /// Synced ThumbHash blur, shown only while the real photo is absent.
    @State private var syncedPlaceholder: PlatformImage?

    var body: some View {
        ZStack {
            if let image {
                platformImage(image)
                    .resizable()
                    .scaledToFill()
                    .transition(quality.usesThumbnailFade ? .opacity : .identity)
            } else if let syncedPlaceholder {
                syncedPlaceholderView(syncedPlaceholder)
            } else {
                placeholder
            }

            statusBadge
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(8)

            if showsAvailabilityBadge {
                MediaAvailabilityCornerBadge(
                    ref: ref,
                    showsLocalOriginal: showsLocalOriginalBadge
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: availabilityBadgeAlignment)
                    .padding(6)
            }
        }
        .clipped()
        .animation(quality.thumbnailAnimation, value: image != nil)
        .animation(.easeOut(duration: 0.18), value: isWaitingForCloudQuality)
        .animation(.easeOut(duration: 0.18), value: highQualityUnavailable)
        .animation(.easeOut(duration: 0.18), value: didFail)
        .task(id: "\(ref.stableKey)-\(quality.cacheSuffix)") {
            guard shouldLoadThumbnail else { return }
            syncedPlaceholder = nil
            await loadThumbnail()
            guard !Task.isCancelled else { return }
            await reconcileSyncedPlaceholder()
        }
        .onChange(of: image != nil) { _, hasImage in
            guard hasImage else { return }
            InstalledLaunchPerformanceProbe.shared.markFirstMediaThumbnailLoaded()
        }
    }

    private var shouldLoadThumbnail: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1" {
            return false
        }
        #endif
        if ref.externalPath != nil, ref.localIdentifier == nil {
            return true
        }
        return true
    }

    @ViewBuilder
    private var placeholder: some View {
        Rectangle()
            .fill(.quaternary.opacity(0.5))
        VStack(spacing: 7) {
            Image(systemName: placeholderSymbol)
                .font(quality.usesLargePlaceholder ? .title3.weight(.semibold) : .caption.weight(.semibold))
            if let text = placeholderText {
                Text(text)
                    .font(.caption2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
        }
        .foregroundStyle(.tertiary)
        .padding(8)
    }

    @ViewBuilder
    private func syncedPlaceholderView(_ blur: PlatformImage) -> some View {
        platformImage(blur)
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .overlay(alignment: .bottomLeading) {
                if showsStatusText && quality.showsDetailedPlaceholder {
                    Label("Syncing from iCloud Photos", systemImage: "icloud")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.45), in: Capsule())
                        .padding(8)
                }
            }
            .accessibilityLabel("Photo syncing from iCloud Photos")
            .accessibilityIdentifier("media-synced-placeholder")
    }

    /// Entry photos (timeline, body, full preview) feed the synced
    /// placeholder; the day-suggestion grid does not, so photos that were
    /// never added to an entry are not uploaded.
    private var recordsSyncedPlaceholder: Bool {
        quality == .timeline || quality == .bodyPreview || quality == .fullPreview
    }

    @MainActor
    private func reconcileSyncedPlaceholder() async {
        guard ref.externalPath == nil else { return }
        let coordinator = MediaPlaceholderCoordinator.shared
        if let image {
            guard recordsSyncedPlaceholder,
                  await coordinator.needsRecording(ref),
                  let hash = ThumbHashPlatformImage.hash(for: image) else { return }
            await coordinator.record(hash: hash, for: ref, library: model.mediaLibrary)
            return
        }
        // This device could not produce the photo: paint the synced blur.
        guard let hash = await coordinator.hash(for: ref),
              !Task.isCancelled,
              image == nil else { return }
        syncedPlaceholder = ThumbHashPlatformImage.image(for: hash)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if showsStatusText && image != nil && quality.canShowQualityStatus && (isWaitingForCloudQuality || highQualityUnavailable) {
            HStack(spacing: 4) {
                Image(systemName: statusBadgeSymbol)
                Text(statusBadgeText)
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(statusBadgeTint, in: Capsule())
        }
    }

    private var placeholderSymbol: String {
        if didFail {
            return model.permissionState.canRead ? "exclamationmark.triangle" : "photo.badge.exclamationmark"
        }
        if isWaitingForCloudQuality || ref.resolvedAvailabilityStatus == .iCloud {
            return "icloud"
        }
        return ref.mediaType == .video ? "play.rectangle" : "photo"
    }

    private var placeholderText: String? {
        guard showsStatusText && quality.showsDetailedPlaceholder else { return nil }
        if !model.permissionState.canRead {
            return "Photos unavailable"
        }
        if didFail {
            return "Thumbnail unavailable"
        }
        if isWaitingForCloudQuality {
            return "Waiting for iCloud"
        }
        switch ref.resolvedAvailabilityStatus {
        case .iCloud:
            return "Waiting for iCloud"
        case .downloading:
            return "Downloading"
        case .lowRes:
            return "Low-res preview"
        case .unavailable:
            return "Unavailable"
        case .localOriginal:
            return nil
        }
    }

    private var statusBadgeSymbol: String {
        if didFail {
            return model.permissionState.canRead ? "exclamationmark.triangle.fill" : "photo.badge.exclamationmark"
        }
        return isWaitingForCloudQuality ? "icloud.and.arrow.down" : "exclamationmark.icloud"
    }

    private var statusBadgeText: String {
        if !model.permissionState.canRead {
            return "Photos"
        }
        if didFail {
            return "Unavailable"
        }
        return isWaitingForCloudQuality ? "iCloud" : "Low-res"
    }

    private var statusBadgeTint: Color {
        if didFail {
            return Color.orange.opacity(0.82)
        }
        return Color.black.opacity(0.58)
    }

    private func platformImage(_ image: PlatformImage) -> Image {
        #if os(macOS)
        return Image(nsImage: image)
        #else
        return Image(uiImage: image)
        #endif
    }

    @MainActor
    private func loadThumbnail() async {
        image = nil
        didFail = false
        isWaitingForCloudQuality = false
        highQualityUnavailable = false
        let cacheKey = ref.thumbnailCacheKey(quality: quality)
        if let cached = ThumbnailMemoryCache.image(for: cacheKey) {
            image = cached
            return
        }

        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1" {
            // Isolated snapshot-clone lanes validate real metadata scale and
            // layout, but must not follow either Photos identifiers or absolute
            // external-media paths back into the user's libraries.
            didFail = true
            return
        }
        #endif

        if let externalPath = ref.externalPath, ref.localIdentifier == nil {
            await loadExternalThumbnail(path: externalPath, cacheKey: cacheKey)
            return
        }

        if quality == .timeline {
            let timelineResult = await PhotoKitThumbnailFetcher.timelineImage(
                for: ref,
                library: model.mediaLibrary
            )
            guard !Task.isCancelled else { return }
            image = timelineResult
            didFail = timelineResult == nil
            if let timelineResult {
                ThumbnailMemoryCache.store(timelineResult, for: cacheKey)
            }
            return
        }

        if quality == .grid {
            let library = model.mediaLibrary
            if let compactCached = ThumbnailMemoryCache.image(
                for: ref.thumbnailCacheKey(quality: .compact)
            ) {
                image = compactCached
            }
            if image == nil {
                let fastResult = await PhotoKitThumbnailFetcher.gridFastImage(
                    for: ref,
                    library: library
                )
                guard !Task.isCancelled else { return }
                image = fastResult
                didFail = fastResult == nil
                if let fastResult {
                    ThumbnailMemoryCache.store(
                        fastResult,
                        for: ref.thumbnailCacheKey(quality: .compact)
                    )
                }
            }

            let localQualityResult = await PhotoKitThumbnailFetcher
                .gridLocalQualityImage(for: ref, library: library)
            guard !Task.isCancelled else { return }
            if let localQualityResult {
                image = localQualityResult
                didFail = false
                ThumbnailMemoryCache.store(localQualityResult, for: cacheKey)
                return
            }

            isWaitingForCloudQuality = image != nil
            let cloudQualityResult = await PhotoKitThumbnailFetcher
                .gridCloudQualityImage(for: ref, library: library)
            isWaitingForCloudQuality = false
            guard !Task.isCancelled else { return }
            if let cloudQualityResult {
                image = cloudQualityResult
                didFail = false
                ThumbnailMemoryCache.store(cloudQualityResult, for: cacheKey)
            } else if image == nil {
                didFail = true
            } else {
                highQualityUnavailable = true
            }
            return
        }

        if quality != .compact,
           let compactCached = ThumbnailMemoryCache.image(for: ref.thumbnailCacheKey(quality: .compact)) {
            image = compactCached
        }

        let library = model.mediaLibrary
        if image == nil {
            let fastResult = await PhotoKitThumbnailFetcher.compactImage(
                for: ref,
                library: library
            )
            guard !Task.isCancelled else { return }
            image = fastResult
            didFail = fastResult == nil
            if let fastResult {
                ThumbnailMemoryCache.store(fastResult, for: ref.thumbnailCacheKey(quality: .compact))
                if quality == .compact {
                    return
                }
            }
        }

        guard quality != .compact else { return }

        if quality == .selection {
            let selectionResult = await PhotoKitThumbnailFetcher.selectionLocalImage(
                for: ref,
                library: library
            )
            guard !Task.isCancelled else { return }
            if let selectionResult {
                image = selectionResult
                didFail = false
                ThumbnailMemoryCache.store(selectionResult, for: cacheKey)
                return
            }

            isWaitingForCloudQuality = image != nil
            let selectionCloudResult = await PhotoKitThumbnailFetcher.selectionCloudImage(
                for: ref,
                library: library
            )
            isWaitingForCloudQuality = false
            guard !Task.isCancelled else { return }
            if let selectionCloudResult {
                image = selectionCloudResult
                didFail = false
                ThumbnailMemoryCache.store(selectionCloudResult, for: cacheKey)
            } else if image == nil {
                didFail = true
            } else {
                highQualityUnavailable = true
            }
            return
        }

        if quality == .bodyPreview {
            let bodyPreviewResult = await PhotoKitThumbnailFetcher.bodyPreviewLocalImage(
                for: ref,
                library: library
            )
            guard !Task.isCancelled else { return }
            if let bodyPreviewResult {
                image = bodyPreviewResult
                didFail = false
                ThumbnailMemoryCache.store(bodyPreviewResult, for: cacheKey)
            } else if image == nil {
                didFail = true
            } else {
                highQualityUnavailable = true
            }
            return
        }

        let localHighQualityResult = await PhotoKitThumbnailFetcher.fullPreviewLocalImage(
            for: ref,
            library: library
        )
        guard !Task.isCancelled else { return }
        if let localHighQualityResult {
            image = localHighQualityResult
            didFail = false
            ThumbnailMemoryCache.store(localHighQualityResult, for: cacheKey)
            return
        }

        isWaitingForCloudQuality = true
        let highQualityResult = await PhotoKitThumbnailFetcher.fullPreviewCloudImage(
            for: ref,
            library: library
        )
        isWaitingForCloudQuality = false
        guard !Task.isCancelled else { return }
        if let highQualityResult {
            image = highQualityResult
            didFail = false
            ThumbnailMemoryCache.store(highQualityResult, for: cacheKey)
        } else if image == nil {
            didFail = true
            highQualityUnavailable = true
        } else {
            highQualityUnavailable = true
        }
    }

    @MainActor
    private func loadExternalThumbnail(path: String, cacheKey: String) async {
        #if os(macOS)
        let url = URL(fileURLWithPath: path)
        let maxPixelSize = quality.externalThumbnailMaxPixelSize
        let loaded = await Task.detached(priority: .utility) {
            autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(
                    url as CFURL,
                    nil
                ) else {
                    return LoadedImage(nil)
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    options as CFDictionary
                ) else {
                    return LoadedImage(nil)
                }
                return LoadedImage(
                    PlatformImage(cgImage: thumbnail, size: .zero)
                )
            }
        }.value.value
        guard !Task.isCancelled else { return }
        if let loaded {
            image = loaded
            didFail = false
            ThumbnailMemoryCache.store(loaded, for: cacheKey)
        } else {
            didFail = true
        }
        #else
        didFail = true
        #endif
    }
}

private struct MediaAvailabilityCornerBadge: View {
    var ref: MediaRef
    var showsLocalOriginal: Bool

    var body: some View {
        Group {
            switch ref.resolvedAvailabilityStatus {
            case .localOriginal:
                if showsLocalOriginal {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .heavy))
                        .foregroundStyle(.white)
                        .frame(width: 19, height: 19)
                        .background(Circle().fill(Color.green.opacity(0.86)))
                }
            case .iCloud:
                Image(systemName: "icloud")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 19)
                    .background(Capsule().fill(Color.black.opacity(0.54)))
            case .downloading:
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.58))
                    ProgressView(value: ref.availabilityProgress ?? 0)
                        .progressViewStyle(.circular)
                        .controlSize(.mini)
                        .tint(.white)
                        .frame(width: 15, height: 15)
                }
                .frame(width: 22, height: 22)
            case .lowRes:
                Image(systemName: "exclamationmark.icloud")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 20)
                    .background(Capsule().fill(Color.orange.opacity(0.82)))
            case .unavailable:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 20)
                    .background(Capsule().fill(Color.red.opacity(0.82)))
            }
        }
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        .accessibilityLabel(ref.availabilityDisplayName)
    }
}

enum AssetThumbnailQuality: Equatable {
    case timeline
    case compact
    case grid
    case selection
    case bodyPreview
    case fullPreview

    var cacheSuffix: String {
        switch self {
        case .timeline:
            return "timeline"
        case .compact:
            return "compact"
        case .grid:
            return "grid"
        case .selection:
            return "selection"
        case .bodyPreview:
            return "bodyPreview"
        case .fullPreview:
            return "fullPreview"
        }
    }

    var externalThumbnailMaxPixelSize: Int {
        switch self {
        case .timeline:
            180
        case .compact:
            360
        case .grid:
            420
        case .selection, .bodyPreview:
            900
        case .fullPreview:
            2_200
        }
    }

    var usesLargePlaceholder: Bool {
        self == .bodyPreview || self == .fullPreview
    }

    var canShowQualityStatus: Bool {
        self == .bodyPreview || self == .fullPreview
    }

    var showsDetailedPlaceholder: Bool {
        self != .compact && self != .grid && self != .timeline
    }

    var usesThumbnailFade: Bool {
        #if os(iOS)
        switch self {
        case .timeline, .compact, .grid:
            return false
        case .selection, .bodyPreview, .fullPreview:
            return true
        }
        #else
        switch self {
        case .timeline:
            return false
        case .compact, .grid, .selection, .bodyPreview, .fullPreview:
            return true
        }
        #endif
    }

    var thumbnailAnimation: Animation? {
        usesThumbnailFade ? .easeOut(duration: 0.18) : nil
    }
}

private enum PhotoKitThumbnailFetcher {
    private static let viewportLimiter = BoundedAsyncWorkLimiter(
        maximumConcurrentWork: 4
    )
    private static let detailLimiter = BoundedAsyncWorkLimiter(
        maximumConcurrentWork: 2
    )
    private static let cloudLimiter = BoundedAsyncWorkLimiter(
        maximumConcurrentWork: 2
    )

    static func timelineImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await viewportLimiter.run(priority: .viewport) {
            LoadedImage(
                await TimelinePhotoKitThumbnailQueue.shared.timelineImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func compactImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await viewportLimiter.run(priority: .viewport) {
            LoadedImage(
                await GridPhotoKitThumbnailQueue.shared.compactImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func gridFastImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await viewportLimiter.run(priority: .viewport) {
            LoadedImage(
                await GridPhotoKitThumbnailQueue.shared.gridFastImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func gridLocalQualityImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await detailLimiter.run(priority: .viewport) {
            LoadedImage(
                await GridPhotoKitThumbnailQueue.shared.gridLocalQualityImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func gridCloudQualityImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await cloudLimiter.run(priority: .viewport) {
            LoadedImage(
                await GridPhotoKitThumbnailQueue.shared.gridCloudQualityImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func bodyPreviewLocalImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await detailLimiter.run(priority: .viewport) {
            LoadedImage(
                await PreviewPhotoKitThumbnailQueue.shared.bodyPreviewLocalImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func fullPreviewLocalImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await detailLimiter.run(priority: .viewport) {
            LoadedImage(
                await PreviewPhotoKitThumbnailQueue.shared.fullPreviewLocalImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func selectionLocalImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await detailLimiter.run(priority: .viewport) {
            LoadedImage(
                await PreviewPhotoKitThumbnailQueue.shared.selectionLocalImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func selectionCloudImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await cloudLimiter.run(priority: .viewport) {
            LoadedImage(
                await PreviewPhotoKitThumbnailQueue.shared.selectionCloudImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }

    static func fullPreviewCloudImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        let loaded = await cloudLimiter.run(priority: .viewport) {
            LoadedImage(
                await PreviewPhotoKitThumbnailQueue.shared.fullPreviewCloudImage(
                    for: ref,
                    library: library
                )
            )
        }
        return loaded?.value
    }
}

private actor TimelinePhotoKitThumbnailQueue {
    static let shared = TimelinePhotoKitThumbnailQueue()

    func timelineImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 180, height: 180),
            contentMode: .aspectFill,
            deliveryMode: .fastFormat,
            resizeMode: .fast,
            isNetworkAccessAllowed: false,
            timeoutSeconds: 1.5
        ).value
    }
}

private actor GridPhotoKitThumbnailQueue {
    static let shared = GridPhotoKitThumbnailQueue()

    func compactImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 360, height: 360),
            contentMode: .aspectFill,
            deliveryMode: .fastFormat,
            resizeMode: .fast,
            isNetworkAccessAllowed: false,
            timeoutSeconds: 2.5
        ).value
    }

    func gridFastImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 420, height: 420),
            contentMode: .aspectFill,
            deliveryMode: .fastFormat,
            resizeMode: .fast,
            isNetworkAccessAllowed: false,
            timeoutSeconds: 2
        ).value
    }

    func gridLocalQualityImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 420, height: 420),
            contentMode: .aspectFill,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact,
            isNetworkAccessAllowed: false,
            timeoutSeconds: 2
        ).value
    }

    func gridCloudQualityImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 420, height: 420),
            contentMode: .aspectFill,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact,
            isNetworkAccessAllowed: true,
            timeoutSeconds: 8
        ).value
    }
}

private actor PreviewPhotoKitThumbnailQueue {
    static let shared = PreviewPhotoKitThumbnailQueue()

    func bodyPreviewLocalImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 900, height: 900),
            contentMode: .aspectFill,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact,
            isNetworkAccessAllowed: false,
            timeoutSeconds: 3
        ).value
    }

    func fullPreviewLocalImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 2200, height: 2200),
            contentMode: .aspectFill,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact,
            isNetworkAccessAllowed: false,
            timeoutSeconds: 4
        ).value
    }

    func selectionLocalImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            spec: .selectionLocal
        ).value
    }

    func selectionCloudImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 900, height: 900),
            contentMode: .aspectFill,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact,
            isNetworkAccessAllowed: true,
            timeoutSeconds: 6
        ).value
    }

    func fullPreviewCloudImage(
        for ref: MediaRef,
        library: PhotoKitMediaLibrary
    ) async -> PlatformImage? {
        guard let asset = library.fetchAsset(for: ref) else {
            return nil
        }
        return await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: CGSize(width: 2200, height: 2200),
            contentMode: .aspectFill,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact,
            isNetworkAccessAllowed: true,
            timeoutSeconds: 8
        ).value
    }
}

@MainActor
enum MediaThumbnailPreheater {
    private static var cachedAssetsByKey: [String: PHAsset] = [:]
    /// Must equal the request the selection tiles make, or PhotoKit decodes
    /// the preheated images and then misses them.
    private static let spec = PhotoKitImageRequestSpec.selectionLocal

    static func updateVisibleGridRefs(_ refs: [MediaRef], library: PhotoKitMediaLibrary) {
        let nextKeys = Set(refs.map(\.stableKey))
        let oldKeys = Set(cachedAssetsByKey.keys)
        let removedKeys = oldKeys.subtracting(nextKeys)
        let addedRefs = refs.filter { !oldKeys.contains($0.stableKey) }

        let removedAssets = removedKeys.compactMap { cachedAssetsByKey.removeValue(forKey: $0) }
        if !removedAssets.isEmpty {
            PhotoKitPreviewLoader.stopCachingImages(
                for: removedAssets,
                spec: spec
            )
        }

        let addedAssets = addedRefs.compactMap { ref -> PHAsset? in
            guard let asset = library.fetchAsset(for: ref) else { return nil }
            cachedAssetsByKey[ref.stableKey] = asset
            return asset
        }
        if !addedAssets.isEmpty {
            PhotoKitPreviewLoader.startCachingImages(
                for: addedAssets,
                spec: spec
            )
        }
    }

    static func clear() {
        let assets = Array(cachedAssetsByKey.values)
        cachedAssetsByKey.removeAll()
        PhotoKitPreviewLoader.stopCachingImages(
            for: assets,
            spec: spec
        )
    }
}

private final class ThumbnailContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T?) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        if let continuation {
            continuation.resume(returning: value)
        }
    }
}

@MainActor
private enum ThumbnailMemoryCache {
    private static var images: [String: PlatformImage] = [:]
    private static var byteCosts: [String: Int] = [:]
    private static var order: [String] = []
    private static var totalBytes = 0
    #if os(iOS)
    private static let maxBytes = 72 * 1024 * 1024
    private static let maxFullPreviewCount = 2
    private static let memoryWarningObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification,
        object: nil,
        queue: .main
    ) { _ in
        Task { @MainActor in
            clear()
        }
    }
    #else
    private static let maxBytes = 110 * 1024 * 1024
    private static let maxFullPreviewCount = 4
    #endif

    static func image(for key: String) -> PlatformImage? {
        installMemoryWarningObserverIfNeeded()
        guard let image = images[key] else { return nil }
        touch(key)
        return image
    }

    static func store(_ image: PlatformImage, for key: String) {
        installMemoryWarningObserverIfNeeded()
        let cost = estimatedByteCost(of: image)
        if images[key] != nil {
            totalBytes -= byteCosts[key] ?? 0
            images[key] = image
            byteCosts[key] = cost
            totalBytes += cost
            touch(key)
            evictIfNeeded()
            return
        }
        images[key] = image
        byteCosts[key] = cost
        totalBytes += cost
        order.append(key)
        evictIfNeeded()
    }

    private static func touch(_ key: String) {
        guard let index = order.firstIndex(of: key) else { return }
        order.remove(at: index)
        order.append(key)
    }

    private static func evictIfNeeded() {
        while totalBytes > maxBytes, let oldest = order.first {
            remove(oldest)
        }
        while fullPreviewKeyCount > maxFullPreviewCount,
              let oldestFullPreview = order.first(where: { $0.contains(":fullPreview") }) {
            remove(oldestFullPreview)
        }
    }

    static func clear() {
        images.removeAll()
        byteCosts.removeAll()
        order.removeAll()
        totalBytes = 0
    }

    private static func installMemoryWarningObserverIfNeeded() {
        #if os(iOS)
        _ = memoryWarningObserver
        #endif
    }

    private static var fullPreviewKeyCount: Int {
        order.filter { $0.contains(":fullPreview") }.count
    }

    private static func remove(_ key: String) {
        images.removeValue(forKey: key)
        totalBytes -= byteCosts.removeValue(forKey: key) ?? 0
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        totalBytes = max(totalBytes, 0)
    }

    private static func estimatedByteCost(of image: PlatformImage) -> Int {
        #if os(macOS)
        let pixels = image.representations
            .map { max($0.pixelsWide, 1) * max($0.pixelsHigh, 1) }
            .max() ?? Int(max(image.size.width, 1) * max(image.size.height, 1))
        return max(pixels * 4, 1)
        #else
        let width = max(image.size.width * image.scale, 1)
        let height = max(image.size.height * image.scale, 1)
        return max(Int(width * height * 4), 1)
        #endif
    }
}

private extension MediaRef {
    func thumbnailCacheKey(quality: AssetThumbnailQuality) -> String {
        if let localIdentifier, !localIdentifier.isEmpty {
            return "photos:\(localIdentifier):\(quality.cacheSuffix)"
        }
        if let externalPath, !externalPath.isEmpty {
            return "external:\(externalPath):\(quality.cacheSuffix)"
        }
        if let cloudIdentifier, !cloudIdentifier.isEmpty {
            return "cloud:\(cloudIdentifier):\(quality.cacheSuffix)"
        }
        return "\(stableKey):\(quality.cacheSuffix)"
    }
}
