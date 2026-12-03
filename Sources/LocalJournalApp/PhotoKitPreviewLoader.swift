import AVFoundation
import Foundation
import Photos

/// One PhotoKit image request shape. `PHCachingImageManager` only serves a
/// preheated image when the later request passes the same target size,
/// content mode and options, so a preheater and the loader it warms must
/// share one spec instead of repeating the numbers.
struct PhotoKitImageRequestSpec: Equatable, Sendable {
    var targetSize: CGSize
    var contentMode: PHImageContentMode
    var deliveryMode: PHImageRequestOptionsDeliveryMode
    var resizeMode: PHImageRequestOptionsResizeMode
    var isNetworkAccessAllowed: Bool
    var timeoutSeconds: TimeInterval

    func makeOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = deliveryMode
        options.resizeMode = resizeMode
        options.isNetworkAccessAllowed = isNetworkAccessAllowed
        return options
    }

    /// Local high-quality tile in the media selection grid; the grid
    /// preheats exactly this spec for the visible and next page.
    static let selectionLocal = PhotoKitImageRequestSpec(
        targetSize: CGSize(width: 900, height: 900),
        contentMode: .aspectFill,
        deliveryMode: .highQualityFormat,
        resizeMode: .exact,
        isNetworkAccessAllowed: false,
        timeoutSeconds: 3
    )
}

enum PhotoKitPreviewLoader {
    private static let imageManager = PHCachingImageManager()

    static func startCachingImages(
        for assets: [PHAsset],
        spec: PhotoKitImageRequestSpec
    ) {
        guard !assets.isEmpty else { return }
        imageManager.startCachingImages(
            for: assets,
            targetSize: spec.targetSize,
            contentMode: spec.contentMode,
            options: spec.makeOptions()
        )
    }

    static func stopCachingImages(
        for assets: [PHAsset],
        spec: PhotoKitImageRequestSpec
    ) {
        guard !assets.isEmpty else { return }
        imageManager.stopCachingImages(
            for: assets,
            targetSize: spec.targetSize,
            contentMode: spec.contentMode,
            options: spec.makeOptions()
        )
    }

    static func image(
        for asset: PHAsset,
        spec: PhotoKitImageRequestSpec
    ) async -> LoadedImage {
        await image(
            for: asset,
            targetSize: spec.targetSize,
            contentMode: spec.contentMode,
            deliveryMode: spec.deliveryMode,
            resizeMode: spec.resizeMode,
            isNetworkAccessAllowed: spec.isNetworkAccessAllowed,
            timeoutSeconds: spec.timeoutSeconds
        )
    }

    static func image(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode,
        deliveryMode: PHImageRequestOptionsDeliveryMode,
        resizeMode: PHImageRequestOptionsResizeMode,
        isNetworkAccessAllowed: Bool = false,
        timeoutSeconds: TimeInterval = 8
    ) async -> LoadedImage {
        let options = PHImageRequestOptions()
        options.deliveryMode = deliveryMode
        options.resizeMode = resizeMode
        options.isNetworkAccessAllowed = isNetworkAccessAllowed

        let token = PhotoKitRequestToken()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let once = SingleResumeBox(continuation)
                token.setCancellationHandler {
                    once.resume(returning: LoadedImage(nil))
                }
                let requestID = imageManager.requestImage(
                    for: asset,
                    targetSize: targetSize,
                    contentMode: contentMode,
                    options: options
                ) { result, info in
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    let didCancel = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasError = info?[PHImageErrorKey] != nil
                    let shouldAcceptFastPreview = deliveryMode == .fastFormat && result != nil
                    if shouldAcceptFastPreview || !isDegraded || didCancel || hasError {
                        if once.resume(returning: LoadedImage(result)) {
                            token.finish(cancelRequest: false)
                        }
                    }
                }
                token.set(manager: imageManager, requestID: requestID)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                    if once.resume(returning: LoadedImage(nil)) {
                        token.finish(cancelRequest: true)
                    }
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    static func videoAsset(
        for asset: PHAsset,
        timeoutSeconds: TimeInterval = 30,
        isNetworkAccessAllowed: Bool = true
    ) async -> LoadedVideoAsset {
        let options = PHVideoRequestOptions()
        options.deliveryMode = .automatic
        options.isNetworkAccessAllowed = isNetworkAccessAllowed

        let manager = PHImageManager.default()
        let token = PhotoKitRequestToken()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let once = SingleResumeBox(continuation)
                token.setCancellationHandler {
                    once.resume(returning: LoadedVideoAsset(
                        nil,
                        detail: "Video request cancelled."
                    ))
                }
                let requestID = manager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                    if avAsset != nil || shouldFinishVideoRequest(info: info) {
                        if once.resume(returning: LoadedVideoAsset(
                            avAsset,
                            detail: videoRequestDetail(info: info, timedOut: false, timeoutSeconds: timeoutSeconds)
                        )) {
                            token.finish(cancelRequest: false)
                        }
                    }
                }
                token.set(manager: manager, requestID: requestID)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                    if once.resume(returning: LoadedVideoAsset(
                        nil,
                        detail: videoRequestDetail(info: nil, timedOut: true, timeoutSeconds: timeoutSeconds)
                    )) {
                        token.finish(cancelRequest: true)
                    }
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    static func videoPlayerItem(for asset: PHAsset, timeoutSeconds: TimeInterval = 30) async -> LoadedVideoPlayerItem {
        let options = PHVideoRequestOptions()
        options.deliveryMode = .automatic
        options.isNetworkAccessAllowed = true

        let manager = PHImageManager.default()
        let token = PhotoKitRequestToken()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let once = SingleResumeBox(continuation)
                token.setCancellationHandler {
                    once.resume(returning: LoadedVideoPlayerItem(
                        nil,
                        detail: "Video player request cancelled."
                    ))
                }
                let requestID = manager.requestPlayerItem(forVideo: asset, options: options) { item, info in
                    if once.resume(returning: LoadedVideoPlayerItem(
                        item,
                        detail: videoRequestDetail(info: info, timedOut: false, timeoutSeconds: timeoutSeconds)
                    )) {
                        token.finish(cancelRequest: false)
                    }
                }
                token.set(manager: manager, requestID: requestID)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                    if once.resume(returning: LoadedVideoPlayerItem(
                        nil,
                        detail: videoRequestDetail(info: nil, timedOut: true, timeoutSeconds: timeoutSeconds)
                    )) {
                        token.finish(cancelRequest: true)
                    }
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    private static func shouldFinishVideoRequest(info: [AnyHashable: Any]?) -> Bool {
        let didCancel = (info?[PHImageCancelledKey] as? Bool) ?? false
        let hasError = info?[PHImageErrorKey] != nil
        return didCancel || hasError
    }

    private static func videoRequestDetail(
        info: [AnyHashable: Any]?,
        timedOut: Bool,
        timeoutSeconds: TimeInterval
    ) -> String {
        var parts: [String] = []
        if timedOut {
            parts.append("Timed out after \(Int(timeoutSeconds))s waiting for Photos/iCloud.")
        }
        if let error = info?[PHImageErrorKey] as? NSError {
            parts.append("Photos error: \(error.localizedDescription)")
        } else if let error = info?[PHImageErrorKey] as? Error {
            parts.append("Photos error: \(error.localizedDescription)")
        }
        if (info?[PHImageCancelledKey] as? Bool) == true {
            parts.append("Photos cancelled the video request.")
        }
        if (info?[PHImageResultIsInCloudKey] as? Bool) == true {
            parts.append("Original appears to be in iCloud and is not playable locally yet.")
        }
        if parts.isEmpty {
            parts.append("Photos did not return a playable video item. The original may still be uploading from iPhone or downloading from iCloud.")
        }
        return parts.joined(separator: " ")
    }
}

private final class PhotoKitRequestToken: @unchecked Sendable {
    private let lock = NSLock()
    private var manager: PHImageManager?
    private var requestID: PHImageRequestID?
    private var cancellationHandler: (() -> Void)?
    private var isCancelled = false
    private var isFinished = false

    func setCancellationHandler(_ handler: @escaping () -> Void) {
        let shouldRun = lock.withLock { () -> Bool in
            guard !isCancelled else { return true }
            guard !isFinished else { return false }
            cancellationHandler = handler
            return false
        }
        if shouldRun {
            handler()
        }
    }

    func set(manager: PHImageManager, requestID: PHImageRequestID) {
        let shouldCancel = lock.withLock { () -> Bool in
            self.manager = manager
            self.requestID = requestID
            return isCancelled || isFinished
        }
        if shouldCancel {
            manager.cancelImageRequest(requestID)
        }
    }

    func cancel() {
        let cancellation = lock.withLock { () -> ((PHImageManager, PHImageRequestID)?, (() -> Void)?) in
            isCancelled = true
            let target = manager.flatMap { manager in
                requestID.map { (manager, $0) }
            }
            self.manager = nil
            self.requestID = nil
            let handler = cancellationHandler
            cancellationHandler = nil
            return (target, handler)
        }
        if let target = cancellation.0 {
            target.0.cancelImageRequest(target.1)
        }
        cancellation.1?()
    }

    func finish(cancelRequest: Bool) {
        let target = lock.withLock { () -> (PHImageManager, PHImageRequestID)? in
            isFinished = true
            cancellationHandler = nil
            guard cancelRequest, let manager, let requestID else {
                self.manager = nil
                self.requestID = nil
                return nil
            }
            self.manager = nil
            self.requestID = nil
            return (manager, requestID)
        }
        if let target {
            target.0.cancelImageRequest(target.1)
        }
    }
}

struct LoadedImage: @unchecked Sendable {
    let value: PlatformImage?

    init(_ value: PlatformImage?) {
        self.value = value
    }
}

struct LoadedVideoAsset: @unchecked Sendable {
    let value: AVAsset?
    let detail: String

    init(_ value: AVAsset?, detail: String = "") {
        self.value = value
        self.detail = detail
    }
}

struct LoadedVideoPlayerItem: @unchecked Sendable {
    let value: AVPlayerItem?
    let detail: String

    init(_ value: AVPlayerItem?, detail: String = "") {
        self.value = value
        self.detail = detail
    }
}

private final class SingleResumeBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(returning value: T) -> Bool {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        if let continuation {
            continuation.resume(returning: value)
            return true
        }
        return false
    }
}
