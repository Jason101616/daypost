import Foundation

// MARK: Frequent places

/// A spot the user stays at often, such as home or work. Fixes that drift
/// around it while the device is slow are read as being there.
public struct FootprintFrequentPlace: Codable, Hashable, Identifiable, Sendable {
    public static let radius = 150.0
    static let driftSpeed = 2.0

    public var id: String
    public var name: String
    public var coordinate: FootprintCoordinate

    public init(id: String = UUID().uuidString, name: String, coordinate: FootprintCoordinate) {
        self.id = id
        self.name = name
        self.coordinate = coordinate
    }

    /// Applied while building a day; the stored fixes are never rewritten.
    public static func snap(_ points: [FootprintPoint], to places: [FootprintFrequentPlace]) -> [FootprintPoint] {
        guard !places.isEmpty else { return points }
        return points.map { point in
            if let speed = point.speed, speed >= driftSpeed { return point }
            let nearest = places
                .map { (place: $0, distance: $0.coordinate.distance(to: point.coordinate)) }
                .filter { $0.distance <= radius }
                .min { $0.distance < $1.distance }
            guard let nearest else { return point }
            var snapped = point
            snapped.coordinate = nearest.place.coordinate
            return snapped
        }
    }
}

// MARK: Replaying a day

extension FootprintDay {
    /// First to last moment the day knows anything about.
    public var span: DateInterval? {
        let starts = stays.map(\.arrival) + trips.map(\.start)
        let ends = stays.map(\.departure) + trips.map(\.end)
        guard let first = starts.min(), let last = ends.max(), last >= first else { return nil }
        return DateInterval(start: first, end: last)
    }

    /// Where the day puts you at a moment. Along a trip the position is
    /// proportional to distance, since the saved route carries no times.
    /// Between segments it holds the last known place.
    public func position(at time: Date) -> FootprintCoordinate? {
        if let stay = stays.first(where: { $0.arrival <= time && time <= $0.departure }) {
            return stay.center
        }
        if let trip = trips.first(where: { $0.start <= time && time <= $0.end }) {
            let fraction = trip.duration > 0 ? time.timeIntervalSince(trip.start) / trip.duration : 0
            return FootprintPath.point(along: trip.coordinates, fraction: fraction)
        }
        let past = stays.map { ($0.departure, $0.center) } + trips.map { ($0.end, $0.to) }
        if let last = past.filter({ $0.0 <= time }).max(by: { $0.0 < $1.0 }) { return last.1 }
        return stays.first?.center ?? trips.first?.from
    }
}

public enum FootprintPath {
    public static func point(along path: [FootprintCoordinate], fraction: Double) -> FootprintCoordinate? {
        guard let first = path.first else { return nil }
        let lengths = zip(path, path.dropFirst()).map { $0.distance(to: $1) }
        var remaining = lengths.reduce(0, +) * min(max(fraction, 0), 1)
        for (index, length) in lengths.enumerated() {
            if remaining <= length, length > 0 {
                let t = remaining / length
                let a = path[index], b = path[index + 1]
                return FootprintCoordinate(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t
                )
            }
            remaining -= length
        }
        return path.last ?? first
    }

    /// Cuts a route at a fraction of its length; both halves share the cut.
    public static func split(
        _ path: [FootprintCoordinate], at fraction: Double
    ) -> (played: [FootprintCoordinate], rest: [FootprintCoordinate]) {
        if fraction <= 0 || path.count < 2 { return ([], path) }
        if fraction >= 1 { return (path, []) }
        let lengths = zip(path, path.dropFirst()).map { $0.distance(to: $1) }
        let target = lengths.reduce(0, +) * fraction
        guard let cut = point(along: path, fraction: fraction) else { return ([], path) }
        var travelled = 0.0
        var index = 0
        while index < lengths.count, travelled + lengths[index] <= target {
            travelled += lengths[index]
            index += 1
        }
        return (Array(path.prefix(index + 1)) + [cut], [cut] + path.suffix(from: min(index + 1, path.count)))
    }

    /// Keeps the ends and evenly spaced points between them.
    public static func thinned(_ path: [FootprintCoordinate], to limit: Int) -> [FootprintCoordinate] {
        guard limit >= 2, path.count > limit else { return path }
        let step = Double(path.count - 1) / Double(limit - 1)
        return (0..<limit).map { path[Int((Double($0) * step).rounded())] }
    }
}

// MARK: Ranges and hours

/// How far back the totals look. Week is the last seven days; month and year
/// are the calendar ones.
public enum FootprintRange: String, CaseIterable, Sendable {
    case day, week, month, year, all

    /// The earliest logical day included, counted back from `today`.
    public func firstDay(today: String) -> String? {
        switch self {
        case .day: return today
        case .week:
            let zone = TimeZone(identifier: "UTC")!
            guard let start = FootprintCalendar.interval(ofDay: today, in: zone)?.start else { return today }
            return FootprintCalendar.dayString(for: start.addingTimeInterval(-6 * 86_400), in: zone)
        case .month: return today.prefix(7) + "-01"
        case .year: return today.prefix(4) + "-01-01"
        case .all: return nil
        }
    }

    public func includes(_ day: String, today: String) -> Bool {
        firstDay(today: today).map { day >= $0 && day <= today } ?? true
    }
}

/// One clock hour of a day, for the chart under the map.
public struct FootprintHour: Equatable, Identifiable, Sendable {
    public var hour: Int
    /// Metres of measured routes, shared out by the time spent in the hour.
    public var distance = 0.0
    /// Mean of the fixes that carried a height.
    public var altitude: Double?
    public var id: Int { hour }

    public static func buckets(day: FootprintDay?, points: [FootprintPoint], timeZone: TimeZone) -> [FootprintHour] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var hours = (0..<24).map { FootprintHour(hour: $0) }
        for trip in day?.trips ?? [] where trip.source != .photo {
            guard trip.duration > 0 else {
                hours[calendar.component(.hour, from: trip.start)].distance += trip.distance
                continue
            }
            var cursor = trip.start
            while cursor < trip.end {
                let next = calendar.dateInterval(of: .hour, for: cursor)?.end ?? trip.end
                let end = min(max(next, cursor.addingTimeInterval(1)), trip.end)
                hours[calendar.component(.hour, from: cursor)].distance
                    += trip.distance * end.timeIntervalSince(cursor) / trip.duration
                cursor = end
            }
        }
        let heights = Dictionary(grouping: points.filter { $0.altitude != nil }) {
            calendar.component(.hour, from: $0.time)
        }
        for (hour, fixes) in heights {
            hours[hour].altitude = fixes.compactMap(\.altitude).reduce(0, +) / Double(fixes.count)
        }
        return hours
    }
}

// MARK: Lifetime

public struct FootprintLifetime: Equatable, Sendable {
    public static let lineLimit = 1_500
    public static let placeLimit = 600

    public var days = 0
    /// From recorded and imported routes only.
    public var distance = 0.0
    /// Days known from photos alone, which add no distance.
    public var photoOnlyDays = 0
    public var places: [FootprintCoordinate] = []
    /// How many places there are; `places` holds only as many as the map draws.
    public var placeCount = 0
    /// Where the days were spent, busiest last.
    public var heat: [Heat] = []
    public static let heatLimit = 400

    public struct Heat: Equatable, Sendable {
        public var center: FootprintCoordinate
        /// Days with a stay in this cell.
        public var days: Int
    }
    public var lines: [[FootprintCoordinate]] = []
    public var firstDay: String?
    /// Days recorded in each calendar year, oldest first.
    public var years: [Year] = []

    public struct Year: Equatable, Identifiable, Sendable {
        public var year: String
        public var days: Int
        public var id: String { year }
    }

    public init(_ all: [FootprintDay]) {
        let filled = all.filter { $0.deletedAt == nil && !$0.isEmpty }.sorted { $0.date < $1.date }
        days = filled.count
        firstDay = filled.first?.date
        years = Dictionary(grouping: filled) { String($0.date.prefix(4)) }
            .map { Year(year: $0.key, days: $0.value.count) }
            .sorted { $0.year < $1.year }
        var seen = Set<String>()
        var cells: [String: (center: FootprintCoordinate, days: Int)] = [:]
        for day in filled {
            var today = Set<String>()
            for stay in day.stays {
                // About 500 m cells, each counted once a day.
                let key = String(format: "%.0f,%.0f", stay.center.latitude * 200, stay.center.longitude * 200)
                if today.insert(key).inserted {
                    cells[key, default: (stay.center, 0)].days += 1
                }
            }
            distance += day.totalDistance
            if !day.hasMeasuredDistance { photoOnlyDays += 1 }
            for stay in day.stays {
                // About 100 m cells, so a year at home is one dot.
                let cell = String(format: "%.3f,%.3f", stay.center.latitude, stay.center.longitude)
                if seen.insert(cell).inserted { places.append(stay.center) }
            }
            lines += day.trips.map { FootprintPath.thinned($0.drawnCoordinates, to: 24) }
        }
        heat = cells.sorted { ($0.value.days, $0.key) < ($1.value.days, $1.key) }
            .suffix(Self.heatLimit)
            .map { Heat(center: $0.value.center, days: $0.value.days) }
        placeCount = places.count
        // The map stays responsive; totals above still count everything.
        if lines.count > Self.lineLimit { lines = Array(lines.suffix(Self.lineLimit)) }
        if places.count > Self.placeLimit { places = Array(places.suffix(Self.placeLimit)) }
    }
}

// MARK: Health

public enum FootprintHealthIssue: Equatable, Sendable {
    case locationOff
    case notAlways
    case imprecise
    case recordingOff
    case lowPower
    case gap(DateInterval)
    /// Photos access was refused, so the past stays empty.
    case photosDenied
    /// The linked backup folder can no longer be opened.
    case folderLost
}

public struct FootprintHealth: Sendable {
    public var isOn: Bool
    public var locationAllowed: Bool
    /// False only once access is decided and is less than Always.
    public var hasAlways: Bool
    public var isPrecise: Bool
    public var isLowPower: Bool
    public var gap: DateInterval?
    public var photosDenied: Bool
    public var folderLost: Bool

    public init(
        isOn: Bool, locationAllowed: Bool, hasAlways: Bool, isPrecise: Bool,
        isLowPower: Bool, gap: DateInterval? = nil, photosDenied: Bool = false, folderLost: Bool = false
    ) {
        self.folderLost = folderLost
        self.isOn = isOn
        self.locationAllowed = locationAllowed
        self.hasAlways = hasAlways
        self.isPrecise = isPrecise
        self.isLowPower = isLowPower
        self.gap = gap
        self.photosDenied = photosDenied
    }

    /// Most serious first.
    public var issues: [FootprintHealthIssue] {
        let lost: [FootprintHealthIssue] = folderLost ? [.folderLost] : []
        guard isOn else { return [.recordingOff] + (photosDenied ? [.photosDenied] : []) + lost }
        var result: [FootprintHealthIssue] = []
        if !locationAllowed {
            result.append(.locationOff)
        } else {
            if !hasAlways { result.append(.notAlways) }
            if !isPrecise { result.append(.imprecise) }
        }
        if let gap { result.append(.gap(gap)) }
        if photosDenied { result.append(.photosDenied) }
        result += lost
        if isLowPower { result.append(.lowPower) }
        return result
    }

    static let movedGap: TimeInterval = 30 * 60
    static let movedDistance = 2_000.0
    static let interruptedGap: TimeInterval = 15 * 60

    /// The longest stretch since `since` where recording evidently failed:
    /// the device ended up far away with nothing in between, or the app was
    /// launched again after dying while it was still following a move.
    /// Stretches the user chose (pause, off, quiet hours) do not count.
    public static func gap(
        points: [FootprintPoint],
        trace: [FootprintTraceEvent],
        since: Date,
        settings: FootprintRecordingSettings,
        calendar: Calendar = .current
    ) -> DateInterval? {
        let recorded = points.filter { $0.source == .recorded }.sorted { $0.time < $1.time }
        var found = zip(recorded, recorded.dropFirst()).compactMap { a, b -> DateInterval? in
            guard b.time.timeIntervalSince(a.time) >= movedGap,
                  a.coordinate.distance(to: b.coordinate) >= movedDistance else { return nil }
            return DateInterval(start: a.time, end: b.time)
        }
        found += zip(trace, trace.dropFirst()).compactMap { a, b -> DateInterval? in
            guard b.event == "launch", a.phase != FootprintRecorderEngine.Phase.sleeping.rawValue,
                  b.time.timeIntervalSince(a.time) >= interruptedGap else { return nil }
            return DateInterval(start: a.time, end: b.time)
        }
        let chosen: Set<String> = ["off", "on", "paused", "resumed", "night"]
        return found
            .filter { gap in
                gap.end > since
                    && !trace.contains { chosen.contains($0.event) && gap.start <= $0.time && $0.time <= gap.end }
                    && !settings.isQuiet(at: gap.start, calendar: calendar)
            }
            .max { $0.duration < $1.duration }
    }
}

// MARK: Empty days

/// Why a day has nothing, from what this device actually knows.
public enum FootprintEmptyReason: Equatable, Sendable {
    case deleted
    case notRecordingHere
    case recordingNeverOn
    case beforeRecording(Date)
    case paused
    case needsAlways
    case waitingForFirstPoint
    case nothingArrived

    public static func explain(
        day interval: DateInterval,
        isDeleted: Bool,
        canRecord: Bool,
        settings: FootprintRecordingSettings,
        hasAlways: Bool,
        trace: [FootprintTraceEvent],
        now: Date = Date()
    ) -> FootprintEmptyReason {
        if isDeleted { return .deleted }
        guard canRecord else { return .notRecordingHere }
        let during = trace.filter { interval.start <= $0.time && $0.time < interval.end }
        if during.contains(where: { $0.event == "paused" }) { return .paused }
        guard settings.isOn, let since = settings.since else {
            return during.contains { $0.event == "off" } ? .paused : .recordingNeverOn
        }
        if since >= interval.end { return .beforeRecording(since) }
        let isCurrent = interval.start <= now && now < interval.end
        if isCurrent, settings.isPaused(at: now) { return .paused }
        if !hasAlways { return .needsAlways }
        return isCurrent ? .waitingForFirstPoint : .nothingArrived
    }
}
