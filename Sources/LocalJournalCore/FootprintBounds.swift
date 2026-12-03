import Foundation

/// The smallest box around some coordinates, the short way round: a trip over
/// the date line is a small box there, not one around the whole world.
public struct FootprintBounds: Equatable, Sendable {
    public var center: FootprintCoordinate
    /// Degrees.
    public var latitudeSpan: Double
    public var longitudeSpan: Double

    public init?(_ coordinates: [FootprintCoordinate]) {
        let valid = coordinates.filter(\.isValid)
        guard let south = valid.map(\.latitude).min(), let north = valid.map(\.latitude).max() else { return nil }
        func range(_ values: [Double]) -> (low: Double, high: Double) {
            (values.min() ?? 0, values.max() ?? 0)
        }
        let plain = range(valid.map(\.longitude))
        let shifted = range(valid.map { $0.longitude < 0 ? $0.longitude + 360 : $0.longitude })
        let best = shifted.high - shifted.low < plain.high - plain.low ? shifted : plain
        var middle = (best.low + best.high) / 2
        if middle > 180 { middle -= 360 }
        center = FootprintCoordinate(latitude: (south + north) / 2, longitude: middle)
        latitudeSpan = north - south
        longitudeSpan = best.high - best.low
    }

    /// Degrees east of the centre, in -180…180.
    public func eastward(_ longitude: Double) -> Double {
        var delta = longitude - center.longitude
        while delta > 180 { delta -= 360 }
        while delta < -180 { delta += 360 }
        return delta
    }

    /// Where coordinates fall in a picture of the given size without a map
    /// underneath: north up, the same scale both ways at the middle latitude.
    public func project(_ coordinate: FootprintCoordinate, width: Double, height: Double, inset: Double) -> (x: Double, y: Double) {
        let squeeze = max(cos(center.latitude * .pi / 180), 0.05)
        let across = max(longitudeSpan * squeeze, 0.002)
        let down = max(latitudeSpan, 0.002)
        let scale = min((width - 2 * inset) / across, (height - 2 * inset) / down)
        return (
            width / 2 + eastward(coordinate.longitude) * squeeze * scale,
            height / 2 - (coordinate.latitude - center.latitude) * scale
        )
    }
}
