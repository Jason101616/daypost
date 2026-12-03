import CoreGraphics
import Foundation
import LocalJournalCore

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// App-side wrapper around `MediaPlaceholderSyncEngine` (Core, unit-tested):
/// maps refs to iCloud Photos identifiers through PhotoKit and converts
/// between platform images and ThumbHash. Best effort and disposable; it
/// never touches journal data.
actor MediaPlaceholderCoordinator {
    static let shared = MediaPlaceholderCoordinator()

    private let engine = MediaPlaceholderSyncEngine(
        cache: MediaPlaceholderCache(fileURL: MediaPlaceholderCache.defaultFileURL())
    )

    /// Records the placeholder for a photo this device just displayed.
    func record(hash: Data, for ref: MediaRef, library: PhotoKitMediaLibrary) async {
        let cloudIdentifier = ref.cloudIdentifier ?? library.cloudIdentifier(for: ref)
        await engine.record(hash: hash, cloudIdentifier: cloudIdentifier)
    }

    /// Cheap check used before deciding to hash a displayed image.
    func needsRecording(_ ref: MediaRef) async -> Bool {
        await engine.needsRecording(cloudIdentifier: ref.cloudIdentifier)
    }

    /// Placeholder hash from the cache or, failing that, the synced store.
    func hash(for ref: MediaRef) async -> Data? {
        await engine.hash(cloudIdentifier: ref.cloudIdentifier)
    }
}

enum ThumbHashPlatformImage {
    /// Hashes a displayed image. Runs on the main actor because platform
    /// images are not Sendable; the work is a 32 px draw.
    @MainActor
    static func hash(for image: PlatformImage) -> Data? {
        #if os(macOS)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #else
        guard let cgImage = image.cgImage else { return nil }
        #endif
        return ThumbHashImage.hash(for: cgImage)
    }

    @MainActor
    static func image(for hash: Data) -> PlatformImage? {
        guard let cgImage = ThumbHashImage.image(for: hash) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        return UIImage(cgImage: cgImage)
        #endif
    }
}
