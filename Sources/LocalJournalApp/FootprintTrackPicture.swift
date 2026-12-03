import LocalJournalCore
import MapKit
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Routes and places laid out for a still picture of a given size, over a map
/// snapshot or over nothing.
struct FootprintTrackPicture: @unchecked Sendable {
    var size: CGSize
    var scale: CGFloat
    /// Nil when no map was asked for, or none could be fetched.
    var map: CGImage?
    var lines: [[CGPoint]]
    var dots: [CGPoint]

    var isEmpty: Bool { lines.isEmpty && dots.isEmpty }

    @MainActor
    static func make(
        lines: [[FootprintCoordinate]], dots: [FootprintCoordinate],
        size: CGSize, scale: CGFloat, showsMap: Bool
    ) async -> FootprintTrackPicture {
        let drawn = lines.filter { $0.count >= 2 }
        var picture = FootprintTrackPicture(size: size, scale: scale, map: nil, lines: [], dots: [])
        guard let bounds = FootprintBounds(drawn.flatMap { $0 } + dots) else { return picture }
        if showsMap, let snapshot = await snapshot(bounds, size: size, scale: scale) {
            picture.map = cgImage(snapshot.image)
            // AppKit counts from the bottom; ask which way is up.
            let north = snapshot.point(for: CLLocationCoordinate2D(latitude: bounds.center.latitude + 0.001, longitude: bounds.center.longitude))
            let south = snapshot.point(for: CLLocationCoordinate2D(latitude: bounds.center.latitude - 0.001, longitude: bounds.center.longitude))
            let flipped = north.y > south.y
            func place(_ coordinate: FootprintCoordinate) -> CGPoint {
                let point = snapshot.point(for: coordinate.mapCoordinate)
                return CGPoint(x: point.x, y: flipped ? size.height - point.y : point.y)
            }
            if picture.map != nil {
                picture.lines = drawn.map { $0.map(place) }
                picture.dots = dots.map(place)
                return picture
            }
        }
        func place(_ coordinate: FootprintCoordinate) -> CGPoint {
            let point = bounds.project(coordinate, width: size.width, height: size.height, inset: 24)
            return CGPoint(x: point.x, y: point.y)
        }
        picture.lines = drawn.map { $0.map(place) }
        picture.dots = dots.map(place)
        return picture
    }

    @MainActor
    private static func snapshot(_ bounds: FootprintBounds, size: CGSize, scale: CGFloat) async -> MKMapSnapshotter.Snapshot? {
        // A map cannot show much more than this at once.
        guard bounds.longitudeSpan < 200, bounds.latitudeSpan < 120 else { return nil }
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(
            center: bounds.center.mapCoordinate,
            span: MKCoordinateSpan(
                latitudeDelta: max(bounds.latitudeSpan * 1.35, 0.008),
                longitudeDelta: max(bounds.longitudeSpan * 1.35, 0.008)
            )
        )
        options.size = size
        let configuration = MKStandardMapConfiguration(emphasisStyle: .muted)
        configuration.pointOfInterestFilter = .excludingAll
        options.preferredConfiguration = configuration
        #if os(iOS)
        options.traitCollection = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: .dark), UITraitCollection(displayScale: scale),
        ])
        #else
        options.appearance = NSAppearance(named: .darkAqua)
        #endif
        let snapshotter = MKMapSnapshotter(options: options)
        // Offline, the snapshot can wait far too long.
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            snapshotter.cancel()
        }
        defer { timeout.cancel() }
        return try? await snapshotter.start()
    }

    #if os(iOS)
    private static func cgImage(_ image: UIImage) -> CGImage? { image.cgImage }
    #else
    private static func cgImage(_ image: NSImage) -> CGImage? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    #endif
}

/// The picture itself, drawn at its own size.
struct FootprintTrackPictureView: View {
    var picture: FootprintTrackPicture
    /// 0…1 of the routes drawn so far.
    var drawn: Double = 1

    var body: some View {
        ZStack {
            if let map = picture.map {
                Image(decorative: map, scale: picture.scale)
                    .resizable()
                    .frame(width: picture.size.width, height: picture.size.height)
            } else {
                Color.white.opacity(0.05)
            }
            FootprintTrackShape(lines: picture.lines)
                .trim(from: 0, to: drawn)
                .stroke(Trail.gradient, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            Canvas { context, _ in
                for dot in picture.dots {
                    context.fill(
                        Path(ellipseIn: CGRect(x: dot.x - 3, y: dot.y - 3, width: 6, height: 6)),
                        with: .color(FootprintPalette.gold)
                    )
                }
            }
        }
        .frame(width: picture.size.width, height: picture.size.height)
        .clipped()
    }
}

private struct FootprintTrackShape: Shape {
    var lines: [[CGPoint]]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for line in lines { path.addLines(line) }
        return path
    }
}
