// Generates the Daypost app icon ("Trail D · Midnight") for iOS and macOS.
//
// Run from the repo root:  swift scripts/generate-app-icon.swift
//
// The mark is a single continuous trail that draws a "D": the upright stroke is
// the post, the bowl is the day's route, and the bright dot at the end is today.
// All geometry is in a 0...1 unit square (y up) so every size is drawn natively.
//
// iOS images are opaque full-bleed squares (the system applies the mask).
// macOS images carry their own rounded body on the Big Sur grid: an 824/1024
// body with a soft drop shadow inside a transparent canvas.

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Platform { case iOS, macOS }

struct IconImage {
    let filename: String
    let size: Int
    let platform: Platform
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let output = root
    .appendingPathComponent("Sources/LocalJournalApp/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let images: [IconImage] = [
    IconImage(filename: "app-icon-20@2x.png", size: 40, platform: .iOS),
    IconImage(filename: "app-icon-20@3x.png", size: 60, platform: .iOS),
    IconImage(filename: "app-icon-29@2x.png", size: 58, platform: .iOS),
    IconImage(filename: "app-icon-29@3x.png", size: 87, platform: .iOS),
    IconImage(filename: "app-icon-40@2x.png", size: 80, platform: .iOS),
    IconImage(filename: "app-icon-40@3x.png", size: 120, platform: .iOS),
    IconImage(filename: "app-icon-60@2x.png", size: 120, platform: .iOS),
    IconImage(filename: "app-icon-60@3x.png", size: 180, platform: .iOS),
    IconImage(filename: "app-icon-76@1x.png", size: 76, platform: .iOS),
    IconImage(filename: "app-icon-76@2x.png", size: 152, platform: .iOS),
    IconImage(filename: "app-icon-83.5@2x.png", size: 167, platform: .iOS),
    IconImage(filename: "app-icon-16@1x.png", size: 16, platform: .macOS),
    IconImage(filename: "app-icon-16@2x.png", size: 32, platform: .macOS),
    IconImage(filename: "app-icon-32@1x.png", size: 32, platform: .macOS),
    IconImage(filename: "app-icon-32@2x.png", size: 64, platform: .macOS),
    IconImage(filename: "app-icon-128@1x.png", size: 128, platform: .macOS),
    IconImage(filename: "app-icon-128@2x.png", size: 256, platform: .macOS),
    IconImage(filename: "app-icon-256@1x.png", size: 256, platform: .macOS),
    IconImage(filename: "app-icon-256@2x.png", size: 512, platform: .macOS),
    IconImage(filename: "app-icon-512@1x.png", size: 512, platform: .macOS),
    IconImage(filename: "app-icon-512@2x.png", size: 1024, platform: .macOS),
    IconImage(filename: "app-icon-1024.png", size: 1024, platform: .iOS)
]

// MARK: - Helpers

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        red: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

func circle(_ center: CGPoint, _ radius: CGFloat) -> CGRect {
    CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations)!
}

/// Shadow offset and blur are in device pixels and ignore the CTM, so callers
/// pass unit-space values plus the current pixels-per-unit.
func setShadow(_ ctx: CGContext, pixels: CGFloat, dy: CGFloat = 0, blur: CGFloat, color: CGColor) {
    ctx.setShadow(offset: CGSize(width: 0, height: dy * pixels), blur: blur * pixels, color: color)
}

// MARK: - Palette (Midnight)

let backgroundColors = [rgb(0x23286A), rgb(0x12143A), rgb(0x07081C)]
let glowColor = rgb(0x7B5CFF)
let trailColors = [rgb(0xFFC44D), rgb(0xFF4F8B), rgb(0x8C5CFF)]
let haloColor = rgb(0xFF4FA3, 0.9)
let todayOuter = rgb(0xFFFFFF)
let todayInner = rgb(0xFFB020)
let contourColor = rgb(0xFFFFFF, 0.05)

// MARK: - Artwork

/// Draws the full-bleed artwork into the unit square. `pixels` is how many
/// device pixels one unit covers (used for shadows and detail cut-offs).
func drawArtwork(_ ctx: CGContext, pixels: CGFloat) {
    ctx.drawLinearGradient(
        gradient(backgroundColors, [0, 0.55, 1]),
        start: CGPoint(x: 0.15, y: 1),
        end: CGPoint(x: 0.85, y: 0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    let glowCenter = CGPoint(x: 0.6, y: 0.52)
    ctx.drawRadialGradient(
        gradient([glowColor.copy(alpha: 0.32)!, glowColor.copy(alpha: 0)!], [0, 1]),
        startCenter: glowCenter, startRadius: 0,
        endCenter: glowCenter, endRadius: 0.6,
        options: [.drawsAfterEndLocation]
    )

    // Faint topographic contours: a nod to the footprint map. Skipped at small
    // sizes where they would only add noise.
    if pixels >= 120 {
        ctx.saveGState()
        ctx.setStrokeColor(contourColor)
        ctx.setLineWidth(max(0.004, 1 / pixels))
        let center = CGPoint(x: 0.78, y: 0.2)
        for ring in 1...14 {
            let radius = CGFloat(ring) * 0.075
            let path = CGMutablePath()
            let steps = 120
            for step in 0...steps {
                let angle = CGFloat(step) / CGFloat(steps) * 2 * .pi
                let wobble = 1 + 0.06 * sin(3 * angle + CGFloat(ring) * 0.7) + 0.035 * sin(5 * angle - CGFloat(ring))
                let point = CGPoint(
                    x: center.x + cos(angle) * radius * wobble * 1.15,
                    y: center.y + sin(angle) * radius * wobble
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            ctx.addPath(path)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // The trail: up the post, across the top, round the bowl, back toward the post.
    let postX: CGFloat = 0.305, top: CGFloat = 0.775, bottom: CGFloat = 0.225
    let bowlRadius = (top - bottom) / 2
    let bowlCenterX: CGFloat = 0.455
    let today = CGPoint(x: 0.468, y: bottom)
    let trail = CGMutablePath()
    trail.move(to: CGPoint(x: postX, y: 0.355))
    trail.addLine(to: CGPoint(x: postX, y: top))
    trail.addLine(to: CGPoint(x: bowlCenterX, y: top))
    trail.addArc(
        center: CGPoint(x: bowlCenterX, y: 0.5),
        radius: bowlRadius,
        startAngle: .pi / 2,
        endAngle: -.pi / 2,
        clockwise: true
    )
    trail.addLine(to: today)
    let width: CGFloat = 0.12

    ctx.saveGState()
    setShadow(ctx, pixels: pixels, blur: 0.07, color: haloColor)
    ctx.addPath(trail)
    ctx.setLineWidth(width)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(haloColor)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(trail)
    ctx.setLineWidth(width)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        gradient(trailColors, [0, 0.5, 1]),
        start: CGPoint(x: 0.25, y: 0.22),
        end: CGPoint(x: 0.78, y: 0.8),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // Today.
    ctx.saveGState()
    setShadow(ctx, pixels: pixels, blur: 0.05, color: todayOuter.copy(alpha: 0.7)!)
    ctx.setFillColor(todayOuter)
    ctx.fillEllipse(in: circle(today, 0.075))
    ctx.restoreGState()
    ctx.setFillColor(todayInner)
    ctx.fillEllipse(in: circle(today, 0.034))
}

func makeContext(size: Int, opaque: Bool) -> CGContext {
    guard let context = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue
    ) else {
        fatalError("Could not create icon CGContext")
    }
    context.setShouldAntialias(true)
    context.setAllowsAntialiasing(true)
    context.interpolationQuality = .high
    return context
}

func drawIcon(size: Int, platform: Platform) -> CGImage {
    let pixels = CGFloat(size)
    let context = makeContext(size: size, opaque: platform == .iOS)
    context.scaleBy(x: pixels, y: pixels)

    switch platform {
    case .iOS:
        drawArtwork(context, pixels: pixels)
    case .macOS:
        let inset: CGFloat = 100.0 / 1024
        let body: CGFloat = 824.0 / 1024
        let rect = CGRect(x: inset, y: inset, width: body, height: body)
        let shape = CGPath(roundedRect: rect, cornerWidth: body * 0.2237, cornerHeight: body * 0.2237, transform: nil)
        context.saveGState()
        setShadow(context, pixels: pixels, dy: -0.012, blur: 0.028, color: rgb(0x000000, 0.35))
        context.addPath(shape)
        context.setFillColor(rgb(0x07081C))
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(shape)
        context.clip()
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: body, y: body)
        drawArtwork(context, pixels: pixels * body)
        context.restoreGState()
    }

    guard let image = context.makeImage() else {
        fatalError("Could not create icon CGImage")
    }
    return image
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        throw NSError(domain: "DaypostIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create PNG destination"])
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw NSError(domain: "DaypostIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not encode PNG"])
    }
}

for item in images {
    try writePNG(drawIcon(size: item.size, platform: item.platform), to: output.appendingPathComponent(item.filename))
}

let preview = root.appendingPathComponent("validation/daypost-icon-preview.png")
try FileManager.default.createDirectory(at: preview.deletingLastPathComponent(), withIntermediateDirectories: true)
try writePNG(drawIcon(size: 1024, platform: .iOS), to: preview)

print("Wrote \(images.count) app icon PNGs to \(output.path)")
print("Preview: \(preview.path)")
