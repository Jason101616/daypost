import Foundation

/// A stretch between two places of a day that nothing recorded: how one got
/// there can only be inferred. Inferred routes are shown, never counted.
public struct FootprintLeg: Equatable, Identifiable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case walk, drive, flight
    }

    public var from: FootprintStay
    public var to: FootprintStay
    public var start: Date { from.departure }
    public var end: Date { max(to.arrival, from.departure) }
    public var duration: TimeInterval { end.timeIntervalSince(start) }
    public var straightDistance: Double { from.center.distance(to: to.center) }
    public var id: String { "leg-" + from.id + "-" + to.id }
    public var mode: Mode { Self.mode(distance: straightDistance, duration: duration) }
    public var cacheKey: String { Self.cacheKey(from.center, to.center, mode: mode) }

    /// Closer than this, two places need no line between them.
    static let shortest = 150.0
    /// Farther than this, a road is not asked for.
    public static let longestRoad = 300_000.0

    /// From the speed implied by a straight line: strolling, driving (or a
    /// train), or only possible by air.
    public static func mode(distance: Double, duration: TimeInterval) -> Mode {
        guard duration > 0 else { return distance > longestRoad ? .flight : .drive }
        let kilometresPerHour = distance / duration * 3.6
        // Over a short way a speed like this is a bad fix or a fast train.
        if kilometresPerHour > 250, distance >= 150_000 { return .flight }
        // A short hop with a long wait is still a walk; a long one is not.
        return kilometresPerHour <= 6 && distance <= 5_000 ? .walk : .drive
    }

    /// Stable across rebuilds of the same places, to about ten metres.
    public static func cacheKey(_ a: FootprintCoordinate, _ b: FootprintCoordinate, mode: Mode) -> String {
        String(format: "%.4f,%.4f>%.4f,%.4f|%@", a.latitude, a.longitude, b.latitude, b.longitude, mode.rawValue)
    }

    /// Consecutive places with no route of any kind between them.
    public static func gaps(in day: FootprintDay) -> [FootprintLeg] {
        let stays = day.stays.sorted { $0.arrival < $1.arrival }
        return zip(stays, stays.dropFirst()).compactMap { a, b in
            let leg = FootprintLeg(from: a, to: b)
            guard leg.straightDistance > shortest,
                  leg.duration >= 60 || leg.straightDistance >= 1_000 else { return nil }
            let covered = day.trips.contains { $0.start < leg.end && leg.start < $0.end }
            return covered ? nil : leg
        }
    }
}

public struct FootprintInferredRoute: Codable, Equatable, Sendable {
    /// [latitude, longitude] pairs.
    public var path: [[Double]]
    /// Metres along the path.
    public var distance: Double
    /// True when no road was found and the path is the great circle.
    public var isArc: Bool

    public init(path: [[Double]], distance: Double, isArc: Bool) {
        self.path = path
        self.distance = distance
        self.isArc = isArc
    }

    public var coordinates: [FootprintCoordinate] {
        path.compactMap { $0.count == 2 ? FootprintCoordinate(latitude: $0[0], longitude: $0[1]) : nil }
    }

    public static func arc(from a: FootprintCoordinate, to b: FootprintCoordinate, steps: Int = 48) -> FootprintInferredRoute {
        func vector(_ c: FootprintCoordinate) -> (Double, Double, Double) {
            let lat = c.latitude * .pi / 180, lon = c.longitude * .pi / 180
            return (cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
        }
        let p = vector(a), q = vector(b)
        let angle = acos(min(1, max(-1, p.0 * q.0 + p.1 * q.1 + p.2 * q.2)))
        var path = [[a.latitude, a.longitude]]
        if angle > 1e-9 {
            for step in 1..<steps {
                let t = Double(step) / Double(steps)
                let i = sin((1 - t) * angle) / sin(angle), j = sin(t * angle) / sin(angle)
                let x = i * p.0 + j * q.0, y = i * p.1 + j * q.1, z = i * p.2 + j * q.2
                path.append([atan2(z, (x * x + y * y).squareRoot()) * 180 / .pi, atan2(y, x) * 180 / .pi])
            }
        }
        path.append([b.latitude, b.longitude])
        return FootprintInferredRoute(path: path, distance: a.distance(to: b), isArc: true)
    }
}

/// Looked-up routes, kept on this device; they can always be asked for again.
public struct FootprintInferredCache: Sendable {
    public let url: URL

    public init(rootURL: URL, directory: URL = FootprintPointDatabase.directory) {
        let name = FootprintPointDatabase.defaultURL(journalRootURL: rootURL)
            .deletingPathExtension().lastPathComponent
        url = directory.appendingPathComponent(name + ".routes.json")
    }

    public func load() -> [String: FootprintInferredRoute] {
        (try? JSONDecoder().decode([String: FootprintInferredRoute].self, from: Data(contentsOf: url))) ?? [:]
    }

    public func save(_ routes: [String: FootprintInferredRoute]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(routes).write(to: url, options: .atomic)
    }
}
