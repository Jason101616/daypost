import Foundation
import LocalJournalCore
import Photos

public struct PhotoLibraryChangeEvent: Equatable, Sendable {
    public var sequence: UInt64

    public init(sequence: UInt64) {
        self.sequence = sequence
    }
}

public final class PhotoKitMediaLibrary: NSObject, @unchecked Sendable {
    private let assetCache = NSCache<NSString, PHAsset>()
    private let missingAssetLock = NSLock()
    private var missingAssetDates: [String: Date] = [:]
    private let changeObserverLock = NSLock()
    private var changeContinuations: [
        UUID: AsyncStream<PhotoLibraryChangeEvent>.Continuation
    ] = [:]
    private var isRegisteredForPhotoChanges = false
    private var photoChangeSequence: UInt64 = 0

    public override init() {
        super.init()
        // Timeline reuse and media-grid scrolling commonly ask for the same
        // asset several times. Cache resolved PhotoKit objects, not images (the
        // bounded thumbnail cache owns those), so cloud-ID mapping and the
        // conservative metadata fallback are paid at most once per session.
        assetCache.countLimit = 2_048
    }

    deinit {
        let snapshot = changeObserverLock.withLock { () -> (
            Bool,
            [AsyncStream<PhotoLibraryChangeEvent>.Continuation]
        ) in
            let continuations = Array(changeContinuations.values)
            changeContinuations.removeAll()
            let wasRegistered = isRegisteredForPhotoChanges
            isRegisteredForPhotoChanges = false
            return (wasRegistered, continuations)
        }
        if snapshot.0 {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
        snapshot.1.forEach { $0.finish() }
    }

    /// Emits coalescible signals when Photos changes. The stream is started by
    /// the app only after it already has readable Photos permission, so merely
    /// observing never owns or triggers the system consent sheet.
    public func changeEvents(
        allowsUITestPhotoChangeFixture: Bool = false
    ) -> AsyncStream<PhotoLibraryChangeEvent> {
        if Self.isDisabledForIsolatedTesting {
            return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
                #if UI_TEST_SUPPORT
                guard allowsUITestPhotoChangeFixture,
                      ProcessInfo.processInfo.environment[
                    "LOCALJOURNAL_UI_TEST_PHOTO_CHANGE_MEDIA"
                ] == "1" else {
                    continuation.finish()
                    return
                }
                let producerTask = Task {
                    do {
                        try await Task.sleep(nanoseconds: 1_100_000_000)
                    } catch {
                        continuation.finish()
                        return
                    }
                    guard !Task.isCancelled else { return }
                    continuation.yield(PhotoLibraryChangeEvent(sequence: 1))
                    continuation.finish()
                }
                continuation.onTermination = { _ in
                    producerTask.cancel()
                }
                #else
                continuation.finish()
                #endif
            }
        }

        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let identifier = UUID()
            let shouldRegister = changeObserverLock.withLock { () -> Bool in
                changeContinuations[identifier] = continuation
                guard !isRegisteredForPhotoChanges else { return false }
                isRegisteredForPhotoChanges = true
                return true
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.changeObserverLock.withLock {
                    self?.changeContinuations.removeValue(forKey: identifier)
                }
            }
            if shouldRegister {
                PHPhotoLibrary.shared().register(self)
            }

        }
    }

    public func authorizationState() -> PhotoPermissionState {
        guard !Self.isDisabledForIsolatedTesting else { return .denied }
        return Self.bestReadableState(
            Self.map(PHPhotoLibrary.authorizationStatus(for: .readWrite)),
            Self.map(PHPhotoLibrary.authorizationStatus())
        )
    }

    public func requestAuthorization(timeoutSeconds: TimeInterval = 12) async -> PhotoPermissionState {
        guard !Self.isDisabledForIsolatedTesting else { return .denied }
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current != .notDetermined {
            return authorizationState()
        }
        let answer: PhotoPermissionState = await withCheckedContinuation { continuation in
            let box = PhotoAuthorizationContinuationBox(continuation)
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                box.resume(
                    Self.bestReadableState(
                        Self.map(status),
                        Self.map(PHPhotoLibrary.authorizationStatus())
                    )
                )
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
                box.resume(
                    Self.bestReadableState(
                        Self.map(PHPhotoLibrary.authorizationStatus(for: .readWrite)),
                        Self.map(PHPhotoLibrary.authorizationStatus())
                    )
                )
            }
        }
        if answer.canRead || answer == .denied {
            let result: AnalyticsPermissionResult = answer == .limited ? .limited : answer.canRead ? .granted : .denied
            Analytics.shared.log(.permissionResult(kind: .photos, result: result))
        }
        return answer
    }

    /// Time and place of every located photo or video in the range, for the
    /// footprint. Reads library metadata only; no originals are touched.
    public func footprintPoints(
        in interval: DateInterval? = nil, modifiedSince: Date? = nil,
        scanned: (@Sendable (Int) -> Void)? = nil
    ) async -> [FootprintPoint] {
        guard !Self.isDisabledForIsolatedTesting, authorizationState().canRead else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            if let interval {
                options.predicate = NSPredicate(
                    format: "creationDate >= %@ AND creationDate < %@",
                    interval.start as NSDate, interval.end as NSDate
                )
            } else if let modifiedSince {
                // Newly added photos count as modified, whatever their age.
                options.predicate = NSPredicate(format: "modificationDate >= %@", modifiedSince as NSDate)
            }
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            var points: [FootprintPoint] = []
            PHAsset.fetchAssets(with: options).enumerateObjects { asset, index, stop in
                if Task.isCancelled { stop.pointee = true }
                if (index + 1) % 500 == 0 { scanned?(index + 1) }
                guard let time = asset.creationDate, let location = asset.location else { return }
                points.append(FootprintPoint(
                    time: time,
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    horizontalAccuracy: nil,
                    source: .photo
                ))
            }
            return points
        }.value
    }

    public func mediaRefs(on date: Date, calendar: Calendar = .current) async -> [MediaRef] {
        guard !Self.isDisabledForIsolatedTesting else { return [] }
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }

        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", start as NSDate, end as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)

        var assets: [PHAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            assets.append(asset)
        }
        return mediaRefs(for: assets, includeCloudIdentifiers: false)
    }

    public func hydrateOriginal(
        for ref: MediaRef,
        timeoutSeconds: TimeInterval = 45,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> MediaAvailabilityResult {
        guard !Self.isDisabledForIsolatedTesting else {
            return MediaAvailabilityResult(
                status: .unavailable,
                detail: "PhotoKit disabled for isolated testing"
            )
        }
        if let externalPath = ref.externalPath {
            let exists = FileManager.default.fileExists(atPath: externalPath)
            return MediaAvailabilityResult(
                status: exists ? .localOriginal : .unavailable,
                progress: exists ? 1 : nil,
                detail: exists ? nil : "External file is unavailable"
            )
        }

        guard let asset = fetchAsset(for: ref) else {
            return MediaAvailabilityResult(
                status: .unavailable,
                detail: "Photos asset is not available on this device yet"
            )
        }

        let isLocal = await originalDataAvailable(
            for: asset,
            networkAccessAllowed: false,
            timeoutSeconds: min(timeoutSeconds, 8),
            progress: nil
        )
        if isLocal {
            return MediaAvailabilityResult(status: .localOriginal, progress: 1)
        }

        progress?(0)
        let hydrated = await originalDataAvailable(
            for: asset,
            networkAccessAllowed: true,
            timeoutSeconds: timeoutSeconds,
            progress: progress
        )
        return MediaAvailabilityResult(
            status: hydrated ? .localOriginal : .lowRes,
            progress: hydrated ? 1 : nil,
            detail: hydrated ? nil : "Original did not hydrate before timeout"
        )
    }

    /// The iCloud Photos identifier for a ref: the persisted one when present,
    /// otherwise mapped from this device's local identifier. Nil until the
    /// asset has been uploaded to iCloud Photos.
    public func cloudIdentifier(for ref: MediaRef) -> String? {
        if let cloudIdentifier = ref.cloudIdentifier, !cloudIdentifier.isEmpty {
            return cloudIdentifier
        }
        guard !Self.isDisabledForIsolatedTesting,
              let localIdentifier = resolveLocalIdentifier(for: ref) else { return nil }
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(
            forLocalIdentifiers: [localIdentifier]
        )
        if case .success(let identifier)? = mappings[localIdentifier] {
            return identifier.stringValue
        }
        return nil
    }

    public func resolveLocalIdentifier(for ref: MediaRef) -> String? {
        guard !Self.isDisabledForIsolatedTesting else { return nil }
        let cacheKey = ref.stableKey as NSString
        if let cached = assetCache.object(forKey: cacheKey) {
            return cached.localIdentifier
        }
        guard let asset = fetchAssetUsingIdentifiers(for: ref) else { return nil }
        cacheResolvedAsset(asset, for: ref)
        return asset.localIdentifier
    }

    private func fetchAssetUsingIdentifiers(for ref: MediaRef) -> PHAsset? {
        if let localIdentifier = ref.localIdentifier(forDeviceID: DeviceIdentity.currentID), !localIdentifier.isEmpty {
            let result = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
            if let asset = result.firstObject {
                return asset
            }
        }

        guard let cloudIdentifier = ref.cloudIdentifier, !cloudIdentifier.isEmpty else {
            return nil
        }
        let mappings = PHPhotoLibrary.shared().localIdentifierMappings(
            for: [PHCloudIdentifier(stringValue: cloudIdentifier)]
        )
        for mapping in mappings.values {
            if case .success(let localIdentifier) = mapping {
                let result = PHAsset.fetchAssets(
                    withLocalIdentifiers: [localIdentifier],
                    options: nil
                )
                if let asset = result.firstObject {
                    return asset
                }
            }
        }
        return nil
    }

    public func resolveMediaRef(_ ref: MediaRef) -> MediaRef {
        guard !Self.isDisabledForIsolatedTesting else {
            return ref.withAvailability(
                MediaAvailabilityResult(
                    status: .unavailable,
                    detail: "PhotoKit disabled for isolated testing"
                )
            )
        }
        guard let asset = fetchAsset(for: ref),
              let enriched = mediaRefs(for: [asset], includeCloudIdentifiers: true).first
        else {
            return ref.withAvailability(
                MediaAvailabilityResult(
                    status: .unavailable,
                    detail: "Waiting for this device's Photos library to sync"
                )
            )
        }
        return ref.mergedPreferringCurrentDeviceData(with: enriched)
    }

    public func fetchAsset(for ref: MediaRef) -> PHAsset? {
        guard !Self.isDisabledForIsolatedTesting else { return nil }
        let cacheKey = ref.stableKey as NSString
        if let cached = assetCache.object(forKey: cacheKey) {
            return cached
        }
        guard !hasFreshMissingAssetRecord(for: ref.stableKey) else { return nil }
        if let asset = fetchAssetUsingIdentifiers(for: ref) ?? fetchAssetByMetadata(for: ref) {
            cacheResolvedAsset(asset, for: ref)
            return asset
        }
        missingAssetLock.withLock {
            missingAssetDates[ref.stableKey] = Date()
            if missingAssetDates.count > 2_048 {
                let cutoff = Date().addingTimeInterval(-8)
                missingAssetDates = missingAssetDates.filter { $0.value >= cutoff }
            }
        }
        return nil
    }

    private func cacheResolvedAsset(_ asset: PHAsset, for ref: MediaRef) {
        assetCache.setObject(asset, forKey: ref.stableKey as NSString)
        _ = missingAssetLock.withLock {
            missingAssetDates.removeValue(forKey: ref.stableKey)
        }
    }

    private func hasFreshMissingAssetRecord(for key: String) -> Bool {
        missingAssetLock.withLock {
            guard let recordedAt = missingAssetDates[key] else { return false }
            if Date().timeIntervalSince(recordedAt) < 8 {
                return true
            }
            missingAssetDates.removeValue(forKey: key)
            return false
        }
    }

    private func mediaRefs(for assets: [PHAsset], includeCloudIdentifiers: Bool) -> [MediaRef] {
        let localIdentifiers = assets.map(\.localIdentifier)
        let cloudMappings = includeCloudIdentifiers
            ? PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: localIdentifiers)
            : [:]

        return assets.map { asset in
            var cloudIdentifier: String?
            if let mapping = cloudMappings[asset.localIdentifier],
               case .success(let identifier) = mapping {
                cloudIdentifier = identifier.stringValue
            }

            let resource = PHAssetResource.assetResources(for: asset).first
            return MediaRef(
                cloudIdentifier: cloudIdentifier,
                localIdentifier: asset.localIdentifier,
                creationDate: asset.creationDate,
                mediaType: Self.mediaType(asset.mediaType),
                duration: asset.mediaType == .video ? asset.duration : nil,
                filename: resource?.originalFilename,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                latitude: asset.location?.coordinate.latitude,
                longitude: asset.location?.coordinate.longitude,
                availabilityStatus: .iCloud,
                availabilityUpdatedAt: Date()
            )
        }
    }

    private func originalDataAvailable(
        for asset: PHAsset,
        networkAccessAllowed: Bool,
        timeoutSeconds: TimeInterval,
        progress: (@Sendable (Double) -> Void)?
    ) async -> Bool {
        switch asset.mediaType {
        case .image:
            return await imageOriginalDataAvailable(
                for: asset,
                networkAccessAllowed: networkAccessAllowed,
                timeoutSeconds: timeoutSeconds,
                progress: progress
            )
        case .video:
            return await videoOriginalDataAvailable(
                for: asset,
                networkAccessAllowed: networkAccessAllowed,
                timeoutSeconds: timeoutSeconds,
                progress: progress
            )
        default:
            return false
        }
    }

    private func imageOriginalDataAvailable(
        for asset: PHAsset,
        networkAccessAllowed: Bool,
        timeoutSeconds: TimeInterval,
        progress: (@Sendable (Double) -> Void)?
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let box = MediaAvailabilityContinuationBox(continuation)
            let options = PHImageRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .none
            options.isNetworkAccessAllowed = networkAccessAllowed
            options.progressHandler = { value, _, _, _ in
                progress?(value)
            }
            let requestID = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                let didCancel = (info?[PHImageCancelledKey] as? Bool) ?? false
                let hasError = info?[PHImageErrorKey] != nil
                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                if data != nil || didCancel || hasError || (inCloud && !networkAccessAllowed) {
                    box.resume(returning: data != nil)
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                PHImageManager.default().cancelImageRequest(requestID)
                box.resume(returning: false)
            }
        }
    }

    private func videoOriginalDataAvailable(
        for asset: PHAsset,
        networkAccessAllowed: Bool,
        timeoutSeconds: TimeInterval,
        progress: (@Sendable (Double) -> Void)?
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let box = MediaAvailabilityContinuationBox(continuation)
            let options = PHVideoRequestOptions()
            options.deliveryMode = .automatic
            options.isNetworkAccessAllowed = networkAccessAllowed
            options.progressHandler = { value, _, _, _ in
                progress?(value)
            }
            let requestID = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                let didCancel = (info?[PHImageCancelledKey] as? Bool) ?? false
                let hasError = info?[PHImageErrorKey] != nil
                if avAsset != nil || didCancel || hasError {
                    box.resume(returning: avAsset != nil)
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                PHImageManager.default().cancelImageRequest(requestID)
                box.resume(returning: false)
            }
        }
    }

    private func fetchAssetByMetadata(for ref: MediaRef) -> PHAsset? {
        guard let creationDate = ref.creationDate else { return nil }

        let start = creationDate.addingTimeInterval(-90)
        let end = creationDate.addingTimeInterval(90)
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "creationDate >= %@ AND creationDate <= %@",
            start as NSDate,
            end as NSDate
        )
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        let result = PHAsset.fetchAssets(with: options)
        var candidates: [PHAsset] = []
        candidates.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            guard Self.mediaType(asset.mediaType) == ref.mediaType else { return }
            if let pixelWidth = ref.pixelWidth, asset.pixelWidth != pixelWidth { return }
            if let pixelHeight = ref.pixelHeight, asset.pixelHeight != pixelHeight { return }
            if let duration = ref.duration, abs(asset.duration - duration) > 0.75 { return }
            candidates.append(asset)
        }

        guard !candidates.isEmpty else { return nil }
        if let filename = ref.filename?.lowercased(), !filename.isEmpty {
            let filenameMatches = candidates.filter { asset in
                PHAssetResource.assetResources(for: asset).contains {
                    $0.originalFilename.lowercased() == filename
                }
            }
            guard filenameMatches.count <= 1 else { return nil }
            if let filenameMatch = filenameMatches.first { return filenameMatch }
        }
        // Metadata without a cloud/current-device identifier is deliberately
        // conservative. Burst frames and duplicate imports can share time,
        // dimensions, duration, and filename; guessing would bind the wrong
        // asset and persist a false local identifier.
        guard candidates.count == 1 else { return nil }
        return candidates[0]
    }

    private static func mediaType(_ mediaType: PHAssetMediaType) -> JournalMediaType {
        switch mediaType {
        case .image:
            return .photo
        case .video:
            return .video
        default:
            return .unknown
        }
    }

    private static func map(_ status: PHAuthorizationStatus) -> PhotoPermissionState {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .limited:
            return .limited
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .unknown
        }
    }

    private static func bestReadableState(
        _ primary: PhotoPermissionState,
        _ fallback: PhotoPermissionState
    ) -> PhotoPermissionState {
        if primary.canRead { return primary }
        if fallback.canRead { return fallback }
        if primary != .notDetermined { return primary }
        return fallback
    }

    private static var isDisabledForIsolatedTesting: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1"
        #else
        false
        #endif
    }
}

extension PhotoKitMediaLibrary: PHPhotoLibraryChangeObserver {
    public func photoLibraryDidChange(_ changeInstance: PHChange) {
        assetCache.removeAllObjects()
        missingAssetLock.withLock {
            missingAssetDates.removeAll()
        }
        let eventAndContinuations = changeObserverLock.withLock { () -> (
            PhotoLibraryChangeEvent,
            [AsyncStream<PhotoLibraryChangeEvent>.Continuation]
        ) in
            if photoChangeSequence < UInt64.max {
                photoChangeSequence += 1
            }
            return (
                PhotoLibraryChangeEvent(sequence: photoChangeSequence),
                Array(changeContinuations.values)
            )
        }
        eventAndContinuations.1.forEach { continuation in
            continuation.yield(eventAndContinuations.0)
        }
    }
}

extension PhotoKitMediaLibrary: MediaOriginalHydrating {
    public func hydrateOriginal(
        for ref: MediaRef,
        progress: (@Sendable (Double) -> Void)?
    ) async -> MediaAvailabilityResult {
        await hydrateOriginal(
            for: ref,
            timeoutSeconds: 45,
            progress: progress
        )
    }
}

private final class PhotoAuthorizationContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PhotoPermissionState, Never>?

    init(_ continuation: CheckedContinuation<PhotoPermissionState, Never>) {
        self.continuation = continuation
    }

    func resume(_ state: PhotoPermissionState) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        if let continuation {
            continuation.resume(returning: state)
        }
    }
}

private final class MediaAvailabilityContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: Bool) {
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
