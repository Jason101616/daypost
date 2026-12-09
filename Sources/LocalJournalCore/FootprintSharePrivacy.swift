import Foundation

/// Keeps home, work and the places slept at out of a picture someone else
/// will see: routes are cut where they come within the radius, and places
/// inside it are neither marked nor named.
public struct FootprintSharePrivacy: Equatable, Sendable {
    public static let radius = 500.0
    /// Centres this close together are one.
    private static let sameSpot = 25.0

    public private(set) var centers: [FootprintCoordinate] = []

    public static let none = FootprintSharePrivacy(centers: [])

    public init(centers: [FootprintCoordinate]) {
        for center in centers where center.isValid {
            if !self.centers.contains(where: { $0.distance(to: center) <= Self.sameSpot }) {
                self.centers.append(center)
            }
        }
    }

    /// - Parameters:
    ///   - shared: the dates being shared.
    ///   - history: every saved day. The days either side of a shared one
    ///     count too, so the hotel left in the morning is covered.
    public init(
        shared: Set<String>,
        history: [FootprintDay],
        frequentPlaces: [FootprintFrequentPlace],
        names: [JournalLocationName]
    ) {
        var found = frequentPlaces.map(\.coordinate)
        found += names.compactMap { record in
            guard Self.isPrivateName(record.name), let parsed = FootprintPlaceNames.parse(record.clusterKey) else { return nil }
            return parsed.coordinate
        }
        let days = history.filter { $0.deletedAt == nil }.sorted { $0.date < $1.date }
        var recurring = FootprintSpotClusters(radius: 200)
        for (index, day) in days.enumerated() {
            let nights = day.nightStays
            for stay in nights { recurring.add(stay, day: day.date) }
            let nearShared = shared.contains(day.date)
                || (index > 0 && shared.contains(days[index - 1].date))
                || (index + 1 < days.count && shared.contains(days[index + 1].date))
            if nearShared { found += nights.map(\.center) }
        }
        found += recurring.spots.filter { $0.days.count >= FootprintHome.nightsNeeded }.map(\.center)
        found += days.filter { shared.contains($0.date) }.compactMap { Self.wakingStay(of: $0)?.center }
        // Stays the user or the source calls home or work.
        for day in days where shared.contains(day.date) {
            found += day.stays.filter { stay in
                FootprintPlaceNames.title(for: stay, in: names).map(Self.isPrivateName) == true
            }.map(\.center)
        }
        self.init(centers: found)
    }

    /// Where a day began in the morning is where the night was spent, even
    /// when nothing recorded the night itself.
    static func wakingStay(of day: FootprintDay) -> FootprintStay? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: day.timeZone) ?? .current
        guard let first = day.stays.min(by: { $0.arrival < $1.arrival }),
              !day.trips.contains(where: { $0.start < first.arrival }),
              calendar.component(.hour, from: first.arrival) < 10
        else { return nil }
        return first
    }

    static func isPrivateName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        return FootprintHome.isHomeName(name) || ["work", "office", "公司", "单位"].contains(name)
    }

    public func hides(_ coordinate: FootprintCoordinate) -> Bool {
        centers.contains { $0.distance(to: coordinate) < Self.radius }
    }

    /// The parts of the routes outside every circle. A straight stretch that
    /// merely passes through one is cut as well, and the two sides are not
    /// joined back up.
    public func trimmed(_ lines: [[FootprintCoordinate]]) -> [[FootprintCoordinate]] {
        centers.reduce(lines) { pieces, center in pieces.flatMap { Self.cut($0, around: center) } }
    }

    private static func cut(_ line: [FootprintCoordinate], around center: FootprintCoordinate) -> [[FootprintCoordinate]] {
        guard line.count >= 2 else {
            return line.filter { $0.distance(to: center) >= radius }.map { [$0] }
        }
        let metres = 6_371_000.0 * .pi / 180
        let squeeze = cos(center.latitude * .pi / 180)
        func local(_ point: FootprintCoordinate) -> (x: Double, y: Double) {
            var east = point.longitude - center.longitude
            if east > 180 { east -= 360 }
            if east < -180 { east += 360 }
            return (east * squeeze * metres, (point.latitude - center.latitude) * metres)
        }
        func between(_ a: FootprintCoordinate, _ b: FootprintCoordinate, _ t: Double) -> FootprintCoordinate {
            var east = b.longitude - a.longitude
            if east > 180 { east -= 360 }
            if east < -180 { east += 360 }
            var longitude = a.longitude + east * t
            if longitude > 180 { longitude -= 360 }
            if longitude < -180 { longitude += 360 }
            return FootprintCoordinate(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: longitude)
        }
        // A hair wider, so a cut end never rounds back inside.
        let reach = radius + 1
        var pieces: [[FootprintCoordinate]] = []
        var piece: [FootprintCoordinate] = []
        func close() {
            if piece.count >= 2 { pieces.append(piece) }
            piece = []
        }
        for (a, b) in zip(line, line.dropFirst()) {
            let p = local(a), q = local(b)
            let dx = q.x - p.x, dy = q.y - p.y
            let square = dx * dx + dy * dy
            let half = p.x * dx + p.y * dy
            let outside = p.x * p.x + p.y * p.y - reach * reach
            let root = square > 0 ? half * half - square * outside : -1
            // The share of the segment that lies inside the circle.
            var inside: (from: Double, to: Double)?
            if root > 0 {
                let from = (-half - root.squareRoot()) / square
                let to = (-half + root.squareRoot()) / square
                if to > 0, from < 1 { inside = (from, to) }
            } else if square == 0, outside < 0 {
                inside = (0, 1)
            }
            guard let inside else {
                if piece.isEmpty { piece = [a] }
                piece.append(b)
                continue
            }
            if inside.from > 0 {
                if piece.isEmpty { piece = [a] }
                piece.append(between(a, b, inside.from))
            }
            close()
            if inside.to < 1 { piece = [between(a, b, inside.to), b] }
        }
        close()
        return pieces
    }

    /// Whether a photo may be shown. One without a position of its own is
    /// judged by where the day says it was taken; unknown means no.
    public func allowsPhoto(
        coordinate: FootprintCoordinate?, taken: Date?, days: [FootprintDay]
    ) -> Bool {
        guard !centers.isEmpty else { return true }
        if let coordinate, coordinate.isValid { return !hides(coordinate) }
        guard let taken,
              let day = days.first(where: { $0.span.map { $0.start <= taken && taken <= $0.end } == true }),
              let position = day.position(at: taken) else { return false }
        return !hides(position)
    }
}

/// What a shared picture may show of some days.
public struct FootprintShareTrack: Equatable, Sendable {
    public var lines: [[FootprintCoordinate]] = []
    public var dots: [FootprintCoordinate] = []
    /// Places by time spent there, most first.
    public var placeNames: [String] = []

    /// - Parameter trip: only this route of the days, with no places.
    public init(
        days: [FootprintDay],
        trip: String? = nil,
        privacy: FootprintSharePrivacy,
        names: [JournalLocationName]
    ) {
        var routes: [[FootprintCoordinate]] = []
        var time: [String: TimeInterval] = [:]
        var seen = Set<String>()
        for day in days where day.deletedAt == nil {
            // Photo-to-photo lines were never travelled.
            for item in day.trips where item.source != .photo && (trip == nil || item.id == trip) {
                routes.append(item.drawnCoordinates)
            }
            guard trip == nil else { continue }
            for stay in day.stays where !privacy.hides(stay.center) {
                if seen.insert(String(format: "%.3f,%.3f", stay.center.latitude, stay.center.longitude)).inserted {
                    dots.append(stay.center)
                }
                if let name = FootprintPlaceNames.title(for: stay, in: names) { time[name, default: 0] += max(stay.duration, 1) }
            }
        }
        lines = privacy.trimmed(routes.filter { $0.count >= 2 })
        placeNames = time.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
    }
}
