import Foundation

/// A day laid out on a playback clock: every stay gets a short pause and every
/// move a time that grows gently with its length, so a replay glides at a
/// readable pace instead of following the wall clock.
public struct FootprintReplayTrack: Sendable {
    public struct Segment: Sendable, Identifiable {
        public var id: String
        public var isMove: Bool
        /// Guessed from places alone: drawn lighter.
        public var isEstimated: Bool
        public var path: [FootprintCoordinate]
        /// Metres along `path` up to each point.
        public var reached: [Double]
        public var start: Date
        public var end: Date
        /// Seconds into the playback at 1×.
        public var begins = 0.0
        public var lasts = 0.0
        /// The stretch of travel between two stops that this move is part of:
        /// its clock, its length and the metres of it before this move.
        var run = (begins: 0.0, lasts: 0.0, distance: 0.0, offset: 0.0)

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
    /// The share of a stretch spent pulling away, and again coming to rest.
    static let ramp = 0.15
    private static let joinPrefix = "join-"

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
        items = Self.joined(items)
        // A stop is a short pause; the travel between two stops is one stretch,
        // however many pieces it was recorded in.
        var stretches: [Range<Int>] = []
        for index in items.indices {
            if items[index].isMove, let last = stretches.last, items[last.lowerBound].isMove {
                stretches[stretches.count - 1] = last.lowerBound..<(index + 1)
            } else {
                stretches.append(index..<(index + 1))
            }
        }
        let wanted = stretches.map { range in
            guard items[range.lowerBound].isMove else { return Self.pause }
            let distance = items[range].reduce(0) { $0 + $1.distance }
            return min(1.5 + 1.5 * log10(1 + distance / 1_000), 6)
        }
        let total = wanted.reduce(0, +)
        guard total > 0 else { return }
        duration = min(max(total, Self.shortest), Self.longest)
        var begins = 0.0
        for (range, share) in zip(stretches, wanted) {
            let lasts = share * duration / total
            let distance = items[range].reduce(0) { $0 + $1.distance }
            var offset = 0.0
            for index in range {
                let from = distance > 0 ? offset / distance : Double(index - range.lowerBound) / Double(range.count)
                let to = distance > 0 ? (offset + items[index].distance) / distance
                    : Double(index - range.lowerBound + 1) / Double(range.count)
                // When the eased marker reaches each end of this piece.
                let enters = items[index].isMove ? Self.uneased(from) : from
                let leaves = items[index].isMove ? Self.uneased(to) : to
                items[index].begins = begins + lasts * enters
                items[index].lasts = lasts * (leaves - enters)
                items[index].run = (begins, lasts, distance, offset)
                offset += items[index].distance
            }
            begins += lasts
        }
        segments = items
    }

    /// Makes one unbroken line of the day: every move starts where the one
    /// before it ended, and reaches the place it arrives at. Short gaps are
    /// part of the move; long ones become an estimated piece of their own.
    private static func joined(_ items: [Segment]) -> [Segment] {
        let limit = FootprintParser.Configuration().connectDistance
        var result: [Segment] = []
        var at: FootprintCoordinate?
        for (index, original) in items.enumerated() {
            var item = original
            if let from = at, let first = item.path.first, from.distance(to: first) > 1 {
                let gap = from.distance(to: first)
                if item.isMove, gap <= limit {
                    item.path.insert(from, at: 0)
                } else {
                    let left = min(result.last?.end ?? item.start, item.start)
                    let path = gap > FootprintLeg.longestRoad
                        ? FootprintInferredRoute.arc(from: from, to: first).coordinates : [from, first]
                    result.append(segment(
                        id: joinPrefix + item.id, isMove: true, isEstimated: true, path: path,
                        start: left, end: item.start
                    ))
                }
            }
            if item.isMove, index + 1 < items.count, !items[index + 1].isMove,
               let place = items[index + 1].path.first, let last = item.path.last,
               place.distance(to: last) > 1, place.distance(to: last) <= limit {
                item.path.append(place)
            }
            item.reached = lengths(item.path)
            result.append(item)
            at = item.path.last
        }
        return result
    }

    /// The pieces a still map has to add to a day's routes so they read as one
    /// line, without laying out a whole replay.
    public static func joins(
        day: FootprintDay, estimated: [(leg: FootprintLeg, route: FootprintInferredRoute)] = []
    ) -> [[FootprintCoordinate]] {
        var ends: [(start: Date, isMove: Bool, first: FootprintCoordinate, last: FootprintCoordinate)] = day.stays.map {
            ($0.arrival, false, $0.center, $0.center)
        }
        for trip in day.trips {
            let path = trip.drawnCoordinates
            if path.count >= 2 { ends.append((trip.start, true, path[0], path[path.count - 1])) }
        }
        for item in estimated {
            let path = item.route.coordinates
            if path.count >= 2 { ends.append((item.leg.start, true, path[0], path[path.count - 1])) }
        }
        ends.sort { ($0.start, $0.isMove ? 1 : 0) < ($1.start, $1.isMove ? 1 : 0) }
        return zip(ends, ends.dropFirst()).compactMap { before, after in
            before.last.distance(to: after.first) > 1 ? [before.last, after.first] : nil
        }
    }

    /// Constant speed, eased only at the two ends of a stretch.
    static func eased(_ time: Double) -> Double {
        let speed = 1 / (1 - ramp)
        if time < ramp { return speed * time * time / (2 * ramp) }
        if time > 1 - ramp { return 1 - speed * (1 - time) * (1 - time) / (2 * ramp) }
        return speed * (time - ramp / 2)
    }

    static func uneased(_ share: Double) -> Double {
        let share = min(max(share, 0), 1)
        let speed = 1 / (1 - ramp)
        let corner = speed * ramp / 2
        if share < corner { return (2 * ramp * share / speed).squareRoot() }
        if share > 1 - corner { return 1 - (2 * ramp * (1 - share) / speed).squareRoot() }
        return share / speed + ramp / 2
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
        var fraction = linear
        if segment.isMove, segment.distance > 0, segment.run.lasts > 0 {
            let along = segment.run.distance * Self.eased(min(max((second - segment.run.begins) / segment.run.lasts, 0), 1))
            fraction = min(max((along - segment.run.offset) / segment.distance, 0), 1)
        }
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
