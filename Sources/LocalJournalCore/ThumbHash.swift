import Foundation

/// ThumbHash (https://evanw.github.io/thumbhash/, MIT): a ~25-byte DCT summary
/// of an image that decodes into a small blurred preview with roughly the
/// right colours and aspect ratio. LocalJournal syncs it as a placeholder so
/// another device can paint something before iCloud Photos delivers the asset.
public enum ThumbHash {
    public static let maximumInputDimension = 100

    public enum EncodeError: Error, Equatable, Sendable {
        case invalidDimensions
        case invalidPixelBuffer
    }

    /// Encodes straight (non-premultiplied) RGBA8 pixels, at most 100×100.
    public static func encode(width w: Int, height h: Int, rgba: [UInt8]) throws -> Data {
        guard w > 0, h > 0, w <= maximumInputDimension, h <= maximumInputDimension else {
            throw EncodeError.invalidDimensions
        }
        guard rgba.count == w * h * 4 else { throw EncodeError.invalidPixelBuffer }

        let pixelCount = w * h
        var avgR = 0.0, avgG = 0.0, avgB = 0.0, avgA = 0.0
        for i in 0..<pixelCount {
            let j = i * 4
            let alpha = Double(rgba[j + 3]) / 255
            avgR += alpha / 255 * Double(rgba[j])
            avgG += alpha / 255 * Double(rgba[j + 1])
            avgB += alpha / 255 * Double(rgba[j + 2])
            avgA += alpha
        }
        if avgA > 0 {
            avgR /= avgA
            avgG /= avgA
            avgB /= avgA
        }

        let hasAlpha = avgA < Double(pixelCount)
        let lLimit = hasAlpha ? 5.0 : 7.0
        let longest = Double(max(w, h))
        let lx = max(1, Int(round(lLimit * Double(w) / longest)))
        let ly = max(1, Int(round(lLimit * Double(h) / longest)))

        var l = [Double](repeating: 0, count: pixelCount)
        var p = [Double](repeating: 0, count: pixelCount)
        var q = [Double](repeating: 0, count: pixelCount)
        var a = [Double](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount {
            let j = i * 4
            let alpha = Double(rgba[j + 3]) / 255
            let r = avgR * (1 - alpha) + alpha / 255 * Double(rgba[j])
            let g = avgG * (1 - alpha) + alpha / 255 * Double(rgba[j + 1])
            let b = avgB * (1 - alpha) + alpha / 255 * Double(rgba[j + 2])
            l[i] = (r + g + b) / 3
            p[i] = (r + g) / 2 - b
            q[i] = r - g
            a[i] = alpha
        }

        func encodeChannel(_ channel: [Double], _ nx: Int, _ ny: Int) -> (dc: Double, ac: [Double], scale: Double) {
            var dc = 0.0
            var ac: [Double] = []
            var scale = 0.0
            var fx = [Double](repeating: 0, count: w)
            for cy in 0..<ny {
                var cx = 0
                while cx * ny < nx * (ny - cy) {
                    var f = 0.0
                    for x in 0..<w {
                        fx[x] = cos(Double.pi / Double(w) * Double(cx) * (Double(x) + 0.5))
                    }
                    for y in 0..<h {
                        let fy = cos(Double.pi / Double(h) * Double(cy) * (Double(y) + 0.5))
                        for x in 0..<w {
                            f += channel[x + y * w] * fx[x] * fy
                        }
                    }
                    f /= Double(pixelCount)
                    if cx > 0 || cy > 0 {
                        ac.append(f)
                        scale = max(scale, abs(f))
                    } else {
                        dc = f
                    }
                    cx += 1
                }
            }
            if scale > 0 {
                ac = ac.map { 0.5 + 0.5 / scale * $0 }
            }
            return (dc, ac, scale)
        }

        let lChannel = encodeChannel(l, max(3, lx), max(3, ly))
        let pChannel = encodeChannel(p, 3, 3)
        let qChannel = encodeChannel(q, 3, 3)
        let aChannel = hasAlpha ? encodeChannel(a, 5, 5) : nil

        let isLandscape = w > h
        let header24 = Int(round(63 * lChannel.dc))
            | (Int(round(31.5 + 31.5 * pChannel.dc)) << 6)
            | (Int(round(31.5 + 31.5 * qChannel.dc)) << 12)
            | (Int(round(31 * lChannel.scale)) << 18)
            | ((hasAlpha ? 1 : 0) << 23)
        let header16 = (isLandscape ? ly : lx)
            | (Int(round(63 * pChannel.scale)) << 3)
            | (Int(round(63 * qChannel.scale)) << 9)
            | ((isLandscape ? 1 : 0) << 15)

        var hash: [UInt8] = [
            UInt8(header24 & 255),
            UInt8((header24 >> 8) & 255),
            UInt8((header24 >> 16) & 255),
            UInt8(header16 & 255),
            UInt8((header16 >> 8) & 255),
        ]
        if let aChannel {
            hash.append(UInt8(Int(round(15 * aChannel.dc)) | (Int(round(15 * aChannel.scale)) << 4)))
        }
        let acStart = hasAlpha ? 6 : 5
        var acIndex = 0
        let acs = [lChannel.ac, pChannel.ac, qChannel.ac] + (aChannel.map { [$0.ac] } ?? [])
        for ac in acs {
            for f in ac {
                let byteIndex = acStart + (acIndex >> 1)
                while hash.count <= byteIndex { hash.append(0) }
                hash[byteIndex] |= UInt8(Int(round(15 * f)) << ((acIndex & 1) << 2))
                acIndex += 1
            }
        }
        return Data(hash)
    }

    /// Width / height of the encoded image, quantised by the hash.
    public static func approximateAspectRatio(_ hash: Data) -> Double? {
        let bytes = [UInt8](hash)
        guard bytes.count >= 5 else { return nil }
        let header = Int(bytes[3])
        let hasAlpha = (bytes[2] & 0x80) != 0
        let isLandscape = (bytes[4] & 0x80) != 0
        let lx = isLandscape ? (hasAlpha ? 5 : 7) : header & 7
        let ly = isLandscape ? header & 7 : (hasAlpha ? 5 : 7)
        guard lx > 0, ly > 0 else { return nil }
        return Double(lx) / Double(ly)
    }

    /// Decodes into straight RGBA8 pixels, at most 32×32. Returns nil for a
    /// malformed hash instead of trapping on synced data.
    public static func decode(_ hash: Data) -> (width: Int, height: Int, rgba: [UInt8])? {
        let bytes = [UInt8](hash)
        guard bytes.count >= 5 else { return nil }
        let header24 = Int(bytes[0]) | (Int(bytes[1]) << 8) | (Int(bytes[2]) << 16)
        let header16 = Int(bytes[3]) | (Int(bytes[4]) << 8)
        let lDC = Double(header24 & 63) / 63
        let pDC = Double((header24 >> 6) & 63) / 31.5 - 1
        let qDC = Double((header24 >> 12) & 63) / 31.5 - 1
        let lScale = Double((header24 >> 18) & 31) / 31
        let hasAlpha = (header24 >> 23) != 0
        let pScale = Double((header16 >> 3) & 63) / 63
        let qScale = Double((header16 >> 9) & 63) / 63
        let isLandscape = (header16 >> 15) != 0
        let lx = max(3, isLandscape ? (hasAlpha ? 5 : 7) : header16 & 7)
        let ly = max(3, isLandscape ? header16 & 7 : (hasAlpha ? 5 : 7))
        if hasAlpha && bytes.count < 6 { return nil }
        let aDC = hasAlpha ? Double(bytes[5] & 15) / 15 : 1
        let aScale = hasAlpha ? Double(bytes[5] >> 4) / 15 : 0

        let acStart = hasAlpha ? 6 : 5
        var acIndex = 0
        var malformed = false
        func decodeChannel(_ nx: Int, _ ny: Int, _ scale: Double) -> [Double] {
            var ac: [Double] = []
            for cy in 0..<ny {
                var cx = cy > 0 ? 0 : 1
                while cx * ny < nx * (ny - cy) {
                    let byteIndex = acStart + (acIndex >> 1)
                    guard byteIndex < bytes.count else {
                        malformed = true
                        return ac
                    }
                    let nibble = (Int(bytes[byteIndex]) >> ((acIndex & 1) << 2)) & 15
                    ac.append((Double(nibble) / 7.5 - 1) * scale)
                    acIndex += 1
                    cx += 1
                }
            }
            return ac
        }
        let lAC = decodeChannel(lx, ly, lScale)
        let pAC = decodeChannel(3, 3, pScale * 1.25)
        let qAC = decodeChannel(3, 3, qScale * 1.25)
        let aAC = hasAlpha ? decodeChannel(5, 5, aScale) : []
        guard !malformed, let ratio = approximateAspectRatio(hash) else { return nil }

        let w = Int(round(ratio > 1 ? 32 : 32 * ratio))
        let h = Int(round(ratio > 1 ? 32 / ratio : 32))
        guard w > 0, h > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var fx = [Double](repeating: 0, count: max(lx, hasAlpha ? 5 : 3))
        var fy = [Double](repeating: 0, count: max(ly, hasAlpha ? 5 : 3))
        var i = 0
        for y in 0..<h {
            for x in 0..<w {
                var l = lDC, p = pDC, q = qDC, a = aDC
                for cx in 0..<fx.count {
                    fx[cx] = cos(Double.pi / Double(w) * (Double(x) + 0.5) * Double(cx))
                }
                for cy in 0..<fy.count {
                    fy[cy] = cos(Double.pi / Double(h) * (Double(y) + 0.5) * Double(cy))
                }
                var j = 0
                for cy in 0..<ly {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx * ly < lx * (ly - cy) {
                        l += lAC[j] * fx[cx] * fy2
                        j += 1
                        cx += 1
                    }
                }
                j = 0
                for cy in 0..<3 {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx < 3 - cy {
                        let f = fx[cx] * fy2
                        p += pAC[j] * f
                        q += qAC[j] * f
                        j += 1
                        cx += 1
                    }
                }
                if hasAlpha {
                    j = 0
                    for cy in 0..<5 {
                        var cx = cy > 0 ? 0 : 1
                        let fy2 = fy[cy] * 2
                        while cx < 5 - cy {
                            a += aAC[j] * fx[cx] * fy2
                            j += 1
                            cx += 1
                        }
                    }
                }
                let b = l - 2.0 / 3.0 * p
                let r = (3 * l - b + q) / 2
                let g = r - q
                rgba[i] = clampByte(r)
                rgba[i + 1] = clampByte(g)
                rgba[i + 2] = clampByte(b)
                rgba[i + 3] = clampByte(a)
                i += 4
            }
        }
        return (w, h, rgba)
    }

    private static func clampByte(_ value: Double) -> UInt8 {
        UInt8(max(0, 255 * min(1, value)))
    }
}
