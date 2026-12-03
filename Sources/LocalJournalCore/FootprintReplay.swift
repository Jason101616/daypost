import Foundation

/// A day laid out on a playback clock: every stay gets a short pause and every
/// move a time that grows gently with its length, so a replay glides at a
/// readable pace instead of following the wall clock.
public struct FootprintReplayTrack: Sendable {
    public struct Segment: Sendable, Identifiable {
        public var id: String
        public var isMove: Bool
        /// Guessed from places alone: drawn dashed.
        public var isEstimated: Bool
        public var path: [FootprintCoordinate]
        /// Metres along `path` up to each point.
        public var reached: [Double]
        public var start: Date
        public var end: Date
        /// Seconds into the playback at 1×.
        public var begins = 0.0
        public var lasts = 0.0

        public var distance: Double { reached.last ?? 0 }
    }

    public struct Sample: Sendable, Equatable {
        public var segment: Int
        /// Of the segment's length.
        public var fraction: Double
        public var coordinate: FootprintCoordinate
        public var time: Date
    }

    public static let shortest = 20.0
    public static let longest = 30.0
    static let pause = 0.9

    public private(set) var segments: [Segment] = []
    public private(set) var duration = 0.0

    public init(day: FootprintDay, estimated: [(leg: FootprintLeg, route: FootprintInferredRoute)] = []) {
        var items: [Segment] = day.stays.map {
            Self.segment(id: $0.id, isMove: false, isEstimated: false, path: [$0.center], start: $0.arrival, end: $0.departure)
        }
        items += day.trips.compactMap { trip in
            guard trip.drawnCoordinates.count >= 2 else { return nil }
            return Self.segment(
                id: trip.id, isMove: true, isEstimated: trip.source == .photo,
                path: Self.smoothed(trip.drawnCoordinates), start: trip.start, end: trip.end
            )
        }
        items += estimated.compactMap { item in
            guard item.route.coordinates.count >= 2 else { return nil }
            return Self.segment(
                id: item.leg.id, isMove: true, isEstimated: true, path: item.route.coordinates,
                start: item.leg.start, end: item.leg.end
            )
        }
        // A stay that lasts an instant still comes before the move leaving it.
        items.sort { ($0.start, $0.isMove ? 1 : 0) < ($1.start, $1.isMove ? 1 : 0) }
        // Routes meet their places, so the marker never hops between them.
        let limit = FootprintParser.Configuration().connectDistance
        for index in items.indices where items[index].isMove {
            var path = items[index].path
            if index > 0, let place = items[index - 1].path.last, let first = path.first,
               place.distance(to: first) > 1, place.distance(to: first) <= limit {
                path.insert(place, at: 0)
            }
            if index + 1 < items.count, !items[index + 1].isMove, let place = items[index + 1].path.first,
               let last = path.last, place.distance(to: last) > 1, place.distance(to: last) <= limit {
                path.append(place)
            }
            items[index].path = path
            items[index].reached = Self.lengths(path)
        }
        let wanted = items.map { $0.isMove ? min(1.5 + 1.5 * log10(1 + $0.distance / 1_000), 6) : Self.pause }
        let total = wanted.reduce(0, +)
        guard total > 0 else { return }
        duration = min(max(total, Self.shortest), Self.longest)
        var begins = 0.0
        for index in items.indices {
            items[index].begins = begins
            items[index].lasts = wanted[index] * duration / total
            begins += items[index].lasts
        }
        segments = items
    }

    private static func segment(
        id: String, isMove: Bool, isEstimated: Bool, path: [FootprintCoordinate], start: Date, end: Date
    ) -> Segment {
        Segment(
            id: id, isMove: isMove, isEstimated: isEstimated, path: path,
            reached: lengths(path), start: start, end: end
        )
    }

    private static func lengths(_ path: [FootprintCoordinate]) -> [Double] {
        var total = 0.0
        return path.indices.map { index in
            if index > 0 { total += path[index - 1].distance(to: path[index]) }
            return total
        }
    }

    /// Drops GPS jitter, then rounds the corners (Catmull-Rom).
    public static func smoothed(_ path: [FootprintCoordinate]) -> [FootprintCoordinate] {
        let points = FootprintParser.simplify(path, tolerance: 12)
        guard points.count > 2 else { return points }
        var result: [FootprintCoordinate] = []
        for index in 0..<(points.count - 1) {
            let p0 = points[max(index - 1, 0)], p1 = points[index]
            let p2 = points[index + 1], p3 = points[min(index + 2, points.count - 1)]
            // Long pieces stay straight: a curve there would leave the road.
            let steps = p1.distance(to: p2) > 400 ? 1 : 6
            for step in 0..<steps {
                let t = Double(step) / Double(steps), t2 = t * t, t3 = t2 * t
                func blend(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
                    0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (3 * b - a - 3 * c + d) * t3)
                }
                result.append(FootprintCoordinate(
                    latitude: blend(p0.latitude, p1.latitude, p2.latitude, p3.latitude),
                    longitude: blend(p0.longitude, p1.longitude, p2.longitude, p3.longitude)
                ))
            }
        }
        result.append(points[points.count - 1])
        return result
    }

    public func sample(_ progress: Double) -> Sample? {
        guard !segments.isEmpty else { return nil }
        let second = min(max(progress, 0), 1) * duration
        let index = max(0, (segments.firstIndex { $0.begins > second } ?? segments.count) - 1)
        let segment = segments[index]
        let linear = segment.lasts > 0 ? min(max((second - segment.begins) / segment.lasts, 0), 1) : 1
        // Moves ease away from one place and into the next.
        let fraction = segment.isMove ? linear * linear * (3 - 2 * linear) : linear
        let time = segment.start.addingTimeInterval(segment.end.timeIntervalSince(segment.start) * linear)
        guard segment.isMove, segment.path.count >= 2 else {
            return Sample(segment: index, fraction: fraction, coordinate: segment.path[0], time: time)
        }
        let target = segment.distance * fraction
        var low = 1, high = segment.reached.count - 1
        while low < high {
            let middle = (low + high) / 2
            if segment.reached[middle] < target { low = middle + 1 } else { high = middle }
        }
        let a = segment.path[low - 1], b = segment.path[low]
        let span = segment.reached[low] - segment.reached[low - 1]
        let t = span > 0 ? (target - segment.reached[low - 1]) / span : 1
        return Sample(segment: index, fraction: fraction, coordinate: FootprintCoordinate(
            latitude: a.latitude + (b.latitude - a.latitude) * t,
            longitude: a.longitude + (b.longitude - a.longitude) * t
        ), time: time)
    }
}
