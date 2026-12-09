import Foundation

/// A WGS-84 coordinate. Points are stored exactly as Core Location, photos
/// or imported files report them; map display offsets are MapKit's job.
public struct FootprintCoordinate: Codable, Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite
            && abs(latitude) <= 90 && abs(longitude) <= 180
            && !(latitude == 0 && longitude == 0)
    }

    /// Great-circle distance in meters.
    public func distance(to other: FootprintCoordinate) -> Double {
        let radius = 6_371_000.0
        let lat1 = latitude * .pi / 180
        let lat2 = other.latitude * .pi / 180
        let dLat = lat2 - lat1
        let dLon = (other.longitude - longitude) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * asin(min(1, sqrt(a)))
    }
}

/// Where a fix or a stay came from. Declaration order is trust order: a day
/// built from a stronger source is never replaced by a weaker one.
public enum FootprintSource: String, Codable, Sendable, CaseIterable, Comparable {
    case photo
    /// A route read from Apple Health. Kept on this device only: health data
    /// must never reach the synced day files.
    case workout
    case file
    case googleTimeline
    case recorded

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    public static func < (lhs: FootprintSource, rhs: FootprintSource) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct FootprintPoint: Codable, Hashable, Sendable {
    public var time: Date
    public var coordinate: FootprintCoordinate
    /// Meters; nil when the source reports none.
    public var horizontalAccuracy: Double?
    /// Meters per second; nil or negative when unknown.
    public var speed: Double?
    /// Metres above sea level; nil when the source reports none.
    public var altitude: Double?
    public var source: FootprintSource

    public init(
        time: Date,
        latitude: Double,
        longitude: Double,
        horizontalAccuracy: Double? = nil,
        speed: Double? = nil,
        altitude: Double? = nil,
        source: FootprintSource
    ) {
        self.time = time
        self.coordinate = FootprintCoordinate(latitude: latitude, longitude: longitude)
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.altitude = altitude
        self.source = source
    }
}

public enum FootprintTransportMode: String, Codable, Sendable, CaseIterable {
    case walk
    case run
    case cycle
    case car
    case bus
    case train
    case flight
    case unknown
}

public struct FootprintStay: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var arrival: Date
    public var departure: Date
    public var center: FootprintCoordinate
    /// Meters.
    public var radius: Double
    /// A name supplied by the source (a GPX waypoint, Google's place label).
    /// Looked-up and user names live in the location-names store instead.
    public var sourceName: String?
    public var source: FootprintSource
    public var photoCount: Int
    public var pointCount: Int
    /// Set when a photo moved the arrival earlier than the track saw it.
    public var unadjustedArrival: Date?
    /// True when this stay began before the day (or day file) it is in.
    public var continuesFromPreviousDay: Bool
    public var continuesToNextDay: Bool

    public init(
        id: String? = nil,
        arrival: Date,
        departure: Date,
        center: FootprintCoordinate,
        radius: Double = 30,
        sourceName: String? = nil,
        source: FootprintSource,
        photoCount: Int = 0,
        pointCount: Int = 0,
        unadjustedArrival: Date? = nil,
        continuesFromPreviousDay: Bool = false,
        continuesToNextDay: Bool = false
    ) {
        self.id = id ?? Self.makeID(arrival: arrival, center: center)
        self.arrival = arrival
        self.departure = departure
        self.center = center
        self.radius = radius
        self.sourceName = sourceName
        self.source = source
        self.photoCount = photoCount
        self.pointCount = pointCount
        self.unadjustedArrival = unadjustedArrival
        self.continuesFromPreviousDay = continuesFromPreviousDay
        self.continuesToNextDay = continuesToNextDay
    }

    public var duration: TimeInterval { max(0, departure.timeIntervalSince(arrival)) }

    /// Stable across re-parses of the same data, so user overrides survive.
    static func makeID(arrival: Date, center: FootprintCoordinate) -> String {
        String(
            format: "s%.0f_%.3f_%.3f",
            (arrival.timeIntervalSince1970 / 60).rounded(.down),
            center.latitude,
            center.longitude
        )
    }
}

public struct FootprintTrip: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var start: Date
    public var end: Date
    public var from: FootprintCoordinate
    public var to: FootprintCoordinate
    public var mode: FootprintTransportMode
    /// 0…1. Below 0.5 the UI shows the mode as a guess.
    public var confidence: Double
    /// Meters along the path.
    public var distance: Double
    /// Simplified route as [latitude, longitude] pairs.
    public var path: [[Double]]
    public var source: FootprintSource

    public init(
        id: String? = nil,
        start: Date,
        end: Date,
        from: FootprintCoordinate,
        to: FootprintCoordinate,
        mode: FootprintTransportMode,
        confidence: Double,
        distance: Double,
        path: [[Double]] = [],
        source: FootprintSource
    ) {
        self.id = id ?? String(format: "t%.0f", (start.timeIntervalSince1970 / 60).rounded(.down))
        self.start = start
        self.end = end
        self.from = from
        self.to = to
        self.mode = mode
        self.confidence = confidence
        self.distance = distance
        self.path = path
        self.source = source
    }

    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    /// Metres. Nothing shorter is called a flight.
    static let shortestFlight = 100_000.0
    /// Metres per second.
    static let fastestOnLand = 100.0

    /// A line longer than recording would ever draw. Photo routes are always
    /// judged; recorded and file routes only when saved before gaps were left
    /// open, since today's simplified routes may have long straight pieces.
    /// Google Timeline distances are Google's own and are judged when drawn.
    func joinsDistantFixes(savedBy parser: String) -> Bool {
        guard source != .googleTimeline, source == .photo || parser == "fp-1.0" else { return false }
        let limit = FootprintParser.Configuration().connectDistance
        return zip(coordinates, coordinates.dropFirst()).contains { $0.distance(to: $1) > limit }
    }

    /// The pieces of the route that may be drawn: a Google Timeline trip
    /// known only by its two ends is not a line.
    public var drawnCoordinates: [FootprintCoordinate] {
        let all = coordinates
        guard source == .googleTimeline, all.count == 2,
              all[0].distance(to: all[1]) > FootprintParser.Configuration().connectDistance else { return all }
        return []
    }

    public var coordinates: [FootprintCoordinate] {
        let points = path.compactMap { pair in
            pair.count == 2 ? FootprintCoordinate(latitude: pair[0], longitude: pair[1]) : nil
        }
        return points.count >= 2 ? points : [from, to]
    }
}

/// The synced, human-readable record of one logical day
/// (`footprints/YYYY/MM/YYYY-MM-DD.footprint.json`).
public struct FootprintDay: Codable, Equatable, Identifiable, Sendable {
    public static let currentSchemaVersion = 1
    public static let parserVersion = "fp-1.1"

    public var schemaVersion: Int
    public var parser: String
    /// `yyyy-MM-dd`. A saved record covers 04:00 to 04:00; a day read for
    /// showing covers midnight to midnight.
    public var date: String
    /// Time zone identifier the day was assigned in.
    public var timeZone: String
    public var updatedAt: Date
    public var stays: [FootprintStay]
    public var trips: [FootprintTrip]
    /// Stays the user removed; re-parsing the day keeps them removed.
    public var removedStayIDs: [String]
    /// Stays whose photo-adjusted arrival the user undid.
    public var uncalibratedStayIDs: [String]?
    /// The day was deleted at this time and then filled again; recording
    /// rebuilds must not infer anything from before it.
    public var clearedBefore: Date?
    /// Set when the user deleted the day. Automatic rebuilds then leave it
    /// alone; only new recording or an explicit import fills it again.
    public var deletedAt: Date?
    /// Stretches the user removed, oldest first; rebuilds keep them removed.
    public var cuts: [FootprintCut]?
    /// Single fixes the user removed, as whole Unix seconds.
    public var excludedSeconds: [Int]?

    public var id: String { date }

    public init(
        date: String,
        timeZone: String,
        updatedAt: Date = Date(),
        stays: [FootprintStay] = [],
        trips: [FootprintTrip] = [],
        removedStayIDs: [String] = [],
        deletedAt: Date? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.parser = Self.parserVersion
        self.date = date
        self.timeZone = timeZone
        self.updatedAt = updatedAt
        self.stays = stays
        self.trips = trips
        self.removedStayIDs = removedStayIDs
        self.deletedAt = deletedAt
    }

    public var isEmpty: Bool { stays.isEmpty && trips.isEmpty }

    /// The strongest source contributing to the day.
    public var strongestSource: FootprintSource? {
        (stays.map(\.source) + trips.map(\.source)).max()
    }

    /// Only routes something actually followed. A line drawn between two
    /// photos can span weeks or oceans, so it counts as neither distance nor
    /// time on the move.
    public var totalDistance: Double { measuredTrips.reduce(0) { $0 + $1.distance } }
    /// Long enough, and with somewhere to go, for a replay to show anything.
    public var isReplayable: Bool {
        (span?.duration ?? 0) > 60 && (!trips.isEmpty || stays.count > 1)
    }
    public var movingDuration: TimeInterval { measuredTrips.reduce(0) { $0 + $1.duration } }
    /// Straight-line legs between photos taken within a day of each other. A
    /// guess, so it is kept apart from what was measured; legs spanning more
    /// than a day are not travel and are left out.
    public var estimatedDistance: Double {
        trips.filter { $0.source == .photo && $0.duration <= 86_400 }.reduce(0) { $0 + $1.distance }
    }
    private var measuredTrips: [FootprintTrip] { trips.filter { $0.source != .photo } }
    /// False when photos are all the day knows, so no distance can be stated.
    public var hasMeasuredDistance: Bool { strongestSource != .photo }
    public var photoCount: Int { stays.reduce(0) { $0 + $1.photoCount } }

    mutating func applyArrivalOverrides() {
        for index in stays.indices where uncalibratedStayIDs?.contains(stays[index].id) == true {
            if let original = stays[index].unadjustedArrival {
                stays[index].arrival = original
                stays[index].unadjustedArrival = nil
            }
        }
    }

    public mutating func removeStay(id: String, at now: Date = Date()) {
        guard stays.contains(where: { $0.id == id }) else { return }
        stays.removeAll { $0.id == id }
        if !removedStayIDs.contains(id) { removedStayIDs.append(id) }
        updatedAt = now
    }
}

extension FootprintDay {
    /// The day without flights that cannot have been, which earlier versions
    /// saved for GPS jumps and high-speed trains. A mode the user chose, and
    /// Google's own, are left alone. For showing only; never save the result.
    public func tidied() -> FootprintDay {
        var day = self
        day.trips = trips.compactMap { trip in
            guard trip.mode == .flight, trip.confidence < 1,
                  trip.source != .googleTimeline, trip.source != .photo else { return trip }
            let speed = trip.distance / max(trip.duration, 1)
            if trip.distance >= FootprintTrip.shortestFlight, speed > FootprintTrip.fastestOnLand { return trip }
            // A jump of a few hundred metres in no time is not a journey.
            if trip.duration < 60, trip.distance < 1_000 { return nil }
            var other = trip
            other.mode = speed > 55 && trip.distance >= 5_000 ? .train : .unknown
            other.confidence = 0.4
            return other
        }
        return day
    }
}

/// Day arithmetic. A footprint day, as shown, runs from midnight to midnight
/// in its own time zone. The day files are still cut at 04:00 ("record
/// days"), as every version has written them; showing a day reads the files on
/// both sides of its midnight, so nothing on disk has to be rewritten.
public enum FootprintCalendar {
    public static let boundaryHour = 0
    /// Where one day file ends and the next begins.
    public static let recordBoundaryHour = 4

    public static func dayString(for date: Date, in timeZone: TimeZone) -> String {
        dayString(for: date, in: timeZone, startingAt: boundaryHour)
    }

    /// The day file a moment is saved in.
    public static func recordDayString(for date: Date, in timeZone: TimeZone) -> String {
        dayString(for: date, in: timeZone, startingAt: recordBoundaryHour)
    }

    /// `[start, end)` of a day, honouring daylight-saving changes.
    public static func interval(ofDay day: String, in timeZone: TimeZone) -> DateInterval? {
        interval(ofDay: day, in: timeZone, startingAt: boundaryHour)
    }

    public static func recordInterval(ofDay day: String, in timeZone: TimeZone) -> DateInterval? {
        interval(ofDay: day, in: timeZone, startingAt: recordBoundaryHour)
    }

    private static func dayString(for date: Date, in timeZone: TimeZone, startingAt hour: Int) -> String {
        let calendar = calendar(timeZone)
        let shifted = calendar.component(.hour, from: date) < hour
            ? calendar.date(byAdding: .day, value: -1, to: date) ?? date
            : date
        let parts = calendar.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private static func interval(ofDay day: String, in timeZone: TimeZone, startingAt hour: Int) -> DateInterval? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let calendar = calendar(timeZone)
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.hour = hour
        guard let start = calendar.date(from: components),
              let next = calendar.date(byAdding: .day, value: 1, to: start),
              next > start
        else { return nil }
        // Where midnight itself is skipped, each day still starts at its own
        // first moment.
        let end = hour == 0 ? calendar.startOfDay(for: next) : next
        return DateInterval(start: start, end: end)
    }

    /// The day string `offset` days away from `day`.
    public static func day(_ day: String, offsetBy offset: Int) -> String? {
        let zone = TimeZone(identifier: "UTC") ?? .current
        let noon = interval(ofDay: day, in: zone, startingAt: 12)?.start
        return noon.flatMap { calendar(zone).date(byAdding: .day, value: offset, to: $0) }
            .map { dayString(for: $0, in: zone, startingAt: 0) }
    }

    private static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}
