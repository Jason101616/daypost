import Foundation

/// A stretch of a day the user removed. The segments it touched are kept so
/// it can be put back, even on a device that never had the raw fixes.
public struct FootprintCut: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var start: Date
    public var end: Date
    public var stays: [FootprintStay]
    public var trips: [FootprintTrip]
}

extension FootprintDay {
    /// Fragments shorter than this left beside a cut are not worth showing.
    private static let smallestFragment: TimeInterval = 60

    public var hasRemovals: Bool {
        !(cuts ?? []).isEmpty || !(excludedSeconds ?? []).isEmpty
    }

    /// False for a fix the user removed, by itself or inside a cut.
    public func keeps(_ point: FootprintPoint) -> Bool {
        if excludedSeconds?.contains(FootprintDay.second(point.time)) == true { return false }
        return !(cuts ?? []).contains { $0.start <= point.time && point.time <= $0.end }
    }

    static func second(_ time: Date) -> Int { Int(time.timeIntervalSince1970.rounded(.down)) }

    /// Removes everything between two moments, remembering what was there.
    public mutating func cut(from: Date, to: Date, at now: Date = Date(), id: String = UUID().uuidString) {
        // Day files keep whole seconds.
        let start = Date(timeIntervalSince1970: from.timeIntervalSince1970.rounded(.down))
        let end = Date(timeIntervalSince1970: to.timeIntervalSince1970.rounded(.up))
        guard end > start else { return }
        let cut = FootprintCut(
            id: id, start: start, end: end,
            stays: stays.filter { $0.arrival < end && $0.departure > start },
            trips: trips.filter { $0.start < end && $0.end > start }
        )
        cuts = (cuts ?? []) + [cut]
        apply(cut)
        updatedAt = now
    }

    /// Puts back the latest cut, or with `all` every cut, newest first.
    public mutating func restoreCuts(all: Bool, at now: Date = Date()) {
        while let cut = cuts?.popLast() {
            // Fragments of an original lie inside its span.
            stays.removeAll { piece in
                cut.stays.contains { $0.arrival <= piece.arrival && piece.departure <= $0.departure }
            }
            trips.removeAll { piece in
                cut.trips.contains { $0.start <= piece.start && piece.end <= $0.end }
            }
            stays = (stays + cut.stays).sorted { $0.arrival < $1.arrival }
            trips = (trips + cut.trips).sorted { $0.start < $1.start }
            updatedAt = now
            if !all { break }
        }
        if cuts?.isEmpty == true { cuts = nil }
    }

    /// Re-applies every cut, for a day that has just been rebuilt.
    mutating func applyCuts() {
        for cut in cuts ?? [] { apply(cut) }
    }

    private mutating func apply(_ cut: FootprintCut) {
        stays = stays.flatMap { stay -> [FootprintStay] in
            guard stay.arrival < cut.end, stay.departure > cut.start else { return [stay] }
            var pieces: [FootprintStay] = []
            if cut.start.timeIntervalSince(stay.arrival) >= Self.smallestFragment {
                var before = stay
                before.departure = cut.start
                before.continuesToNextDay = false
                pieces.append(before)
            }
            if stay.departure.timeIntervalSince(cut.end) >= Self.smallestFragment {
                var after = stay
                after.arrival = cut.end
                after.unadjustedArrival = nil
                after.continuesFromPreviousDay = false
                after.id = FootprintStay.makeID(arrival: cut.end, center: stay.center)
                pieces.append(after)
            }
            return pieces
        }
        trips = trips.flatMap { trip -> [FootprintTrip] in
            guard trip.start < cut.end, trip.end > cut.start else { return [trip] }
            var pieces: [FootprintTrip] = []
            if cut.start.timeIntervalSince(trip.start) >= Self.smallestFragment {
                pieces.append(trip.slice(from: trip.start, to: cut.start))
            }
            if trip.end.timeIntervalSince(cut.end) >= Self.smallestFragment {
                pieces.append(trip.slice(from: cut.end, to: trip.end))
            }
            return pieces
        }
    }
}

extension FootprintTrip {
    /// Part of a trip. The route has no times, so it is divided by distance.
    func slice(from: Date, to: Date) -> FootprintTrip {
        guard duration > 0 else { return self }
        let a = min(max(from.timeIntervalSince(start) / duration, 0), 1)
        let b = min(max(to.timeIntervalSince(start) / duration, 0), 1)
        let route = coordinates
        let total = zip(route, route.dropFirst()).map { $0.distance(to: $1) }.reduce(0, +)
        var travelled = 0.0
        var inner: [FootprintCoordinate] = []
        for (index, coordinate) in route.enumerated() {
            if index > 0 { travelled += route[index - 1].distance(to: coordinate) }
            if total > 0, travelled > total * a, travelled < total * b { inner.append(coordinate) }
        }
        let first = FootprintPath.point(along: route, fraction: a) ?? self.from
        let last = FootprintPath.point(along: route, fraction: b) ?? self.to
        var part = self
        part.id = String(format: "t%.0f", (from.timeIntervalSince1970 / 60).rounded(.down))
        part.start = from
        part.end = to
        part.from = first
        part.to = last
        part.distance = distance * (b - a)
        part.path = ([first] + inner + [last]).map { [$0.latitude, $0.longitude] }
        return part
    }
}

/// Fixes that leap away faster than any airliner could take you there and
/// back. A one-way leap is left alone: that is what a flight looks like.
public struct FootprintJump: Equatable, Identifiable, Sendable {
    /// 500 km/h.
    public static let speedLimit = 500.0 / 3.6
    static let minimumDistance = 1_000.0
    static let longestRun = 20

    public var times: [Date]
    public var coordinate: FootprintCoordinate
    public var distance: Double

    public var id: Date { times.first ?? .distantPast }

    public static func find(in points: [FootprintPoint]) -> [FootprintJump] {
        let fixes = points
            .filter { $0.source != .photo && ($0.horizontalAccuracy ?? 0) <= 150 }
            .sorted { $0.time < $1.time }
        func leaps(_ a: FootprintPoint, _ b: FootprintPoint) -> Bool {
            let distance = a.coordinate.distance(to: b.coordinate)
            return distance >= minimumDistance
                && distance / max(b.time.timeIntervalSince(a.time), 1) > speedLimit
        }
        var found: [FootprintJump] = []
        var i = 1
        while i < fixes.count - 1 {
            let before = fixes[i - 1]
            guard leaps(before, fixes[i]) else {
                i += 1
                continue
            }
            let away = before.coordinate.distance(to: fixes[i].coordinate)
            let back = (i..<min(i + longestRun, fixes.count - 1)).first { j in
                leaps(fixes[j], fixes[j + 1])
                    && !leaps(before, fixes[j + 1])
                    && before.coordinate.distance(to: fixes[j + 1].coordinate) < away / 2
            }
            guard let back else {
                i += 1
                continue
            }
            found.append(FootprintJump(
                times: fixes[i...back].map(\.time), coordinate: fixes[i].coordinate, distance: away
            ))
            i = back + 2
        }
        return found
    }
}
