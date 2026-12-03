import LocalJournalCore
import MapKit
import Observation
import SwiftUI

/// Counts camera movements, so only the fog redraws while the map moves.
@MainActor
@Observable
final class FootprintFogCamera {
    var moves = 0
}

/// A veil over the map, lifted along recorded routes and around places.
/// Estimated routes do not lift it: nobody knows they were travelled.
struct FootprintFogLayer: View {
    var proxy: MapProxy
    var camera: FootprintFogCamera
    var lines: [[FootprintCoordinate]]
    var places: [FootprintCoordinate]

    var body: some View {
        let _ = camera.moves
        // Drawn over the whole map, status bar and all, in screen coordinates.
        GeometryReader { geometry in
            canvas(origin: geometry.frame(in: .global).origin)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Explored fog")
        .accessibilityIdentifier("footprint-fog")
    }

    private func canvas(origin: CGPoint) -> some View {
        func place(_ coordinate: FootprintCoordinate) -> CGPoint? {
            proxy.convert(coordinate.mapCoordinate, to: .global)
                .map { CGPoint(x: $0.x - origin.x, y: $0.y - origin.y) }
        }
        return Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(FootprintPalette.night.opacity(0.82)))
            context.blendMode = .destinationOut
            context.addFilter(.blur(radius: 4))
            let visible = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60)
            var routes = Path()
            for line in lines {
                let points = line.compactMap(place)
                guard points.contains(where: visible.contains) else { continue }
                routes.addLines(points)
            }
            context.stroke(routes, with: .color(.black), style: StrokeStyle(lineWidth: 18, lineCap: .round, lineJoin: .round))
            var spots = Path()
            for spot in places {
                guard let point = place(spot), visible.contains(point) else { continue }
                spots.addEllipse(in: CGRect(x: point.x - 15, y: point.y - 15, width: 30, height: 30))
            }
            context.fill(spots, with: .color(.black))
        }
    }
}

/// Warmer and more solid where more days were spent.
struct FootprintHeatContent: MapContent {
    var heat: [FootprintLifetime.Heat]

    var body: some MapContent {
        let most = Double(max(heat.last?.days ?? 1, 1))
        ForEach(Array(heat.enumerated()), id: \.offset) { _, cell in
            // Logarithmic, so home does not wash everything else out.
            let weight = log(Double(cell.days) + 1) / log(most + 1)
            let color = Color(hue: 0.14 - 0.14 * weight, saturation: 0.9, brightness: 1)
            // A faint halo around a firmer centre, so neighbours blend.
            MapCircle(center: cell.center.mapCoordinate, radius: 220 + 200 * weight)
                .foregroundStyle(color.opacity(0.10 + 0.08 * weight))
            MapCircle(center: cell.center.mapCoordinate, radius: 90 + 90 * weight)
                .foregroundStyle(color.opacity(0.18 + 0.22 * weight))
        }
    }
}
