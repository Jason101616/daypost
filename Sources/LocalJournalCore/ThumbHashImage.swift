import CoreGraphics
import Foundation

/// CoreGraphics bridges for ThumbHash, shared by the app and its tests.
public enum ThumbHashImage {
    /// Longest side of the bitmap fed to ThumbHash. The hash keeps only a
    /// handful of DCT terms, so a 32 px source loses nothing visible.
    public static let sourceDimension = 32

    /// Downscales an image to ≤32 px and hashes it as an opaque photo.
    public static func hash(for image: CGImage) -> Data? {
        let longest = max(image.width, image.height)
        guard longest > 0 else { return nil }
        let scale = min(1, Double(sourceDimension) / Double(longest))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }
        // Photos are opaque; force alpha so a premultiplied edge cannot flip
        // the hash into its (larger) alpha variant.
        for index in stride(from: 3, to: pixels.count, by: 4) {
            pixels[index] = 255
        }
        return try? ThumbHash.encode(width: width, height: height, rgba: pixels)
    }

    /// Decodes a hash into a small blurred image, or nil for a bad hash.
    public static func image(for hash: Data) -> CGImage? {
        guard let decoded = ThumbHash.decode(hash),
              let provider = CGDataProvider(data: Data(decoded.rgba) as CFData) else { return nil }
        return CGImage(
            width: decoded.width,
            height: decoded.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: decoded.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
