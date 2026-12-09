import Foundation

/// One workout route as read from Apple Health.
public struct FootprintWorkoutRoute: Sendable {
    public var id: String
    public var mode: FootprintTransportMode
    public var points: [FootprintPoint]

    public init(id: String, mode: FootprintTransportMode, points: [FootprintPoint]) {
        self.id = id
        self.mode = mode
        self.points = points
    }

    /// Routes split where fixes are too far apart to join.
    func trips() -> [FootprintTrip] {
        let configuration = FootprintParser.Configuration()
        var runs: [[FootprintPoint]] = [[]]
        for point in points.sorted(by: { $0.time < $1.time })
        where (point.horizontalAccuracy ?? 0) <= configuration.routeAccuracy {
            if let last = runs[runs.count - 1].last,
               last.coordinate.distance(to: point.coordinate) > configuration.connectDistance {
                runs.append([])
            }
            runs[runs.count - 1].append(point)
        }
        return runs.enumerated().compactMap { index, run in
            guard let first = run.first, let last = run.last, run.count >= 2 else { return nil }
            let distance = zip(run, run.dropFirst()).reduce(0) { $0 + $1.0.coordinate.distance(to: $1.1.coordinate) }
            let path = FootprintParser.simplify(run.map(\.coordinate), tolerance: configuration.simplificationTolerance)
            return FootprintTrip(
                id: "w-\(id)-\(index)", start: first.time, end: last.time,
                from: first.coordinate, to: last.coordinate, mode: mode, confidence: 1,
                distance: distance, path: path.map { [$0.latitude, $0.longitude] }, source: .workout
            )
        }
    }
}

/// Workout days, in Application Support: outside the journal, so neither
/// iCloud nor a journal backup ever holds health data.
public struct FootprintWorkoutStore: Sendable {
    public let url: URL

    public init(rootURL: URL, directory: URL = FootprintPointDatabase.directory) {
        let name = FootprintPointDatabase.defaultURL(journalRootURL: rootURL)
            .deletingPathExtension().lastPathComponent
        url = directory.appendingPathComponent(name + ".workouts.json")
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (stamp: Date, days: [String: FootprintDay])] = [:]

    public func days() -> [String: FootprintDay] {
        guard let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return [:] }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        if let hit = Self.cache[url.path], hit.stamp == stamp { return hit.days }
        let days = (try? JSONDecoder().decode([String: FootprintDay].self, from: Data(contentsOf: url))) ?? [:]
        Self.cache[url.path] = (stamp, days)
        return days
    }

    /// Adds or replaces routes, and forgets those Health no longer has.
    public func apply(
        _ routes: [FootprintWorkoutRoute], removing removed: [String] = [], timeZone: TimeZone = .current
    ) throws {
        var days = days()
        let gone = (removed + routes.map(\.id)).map { "w-\($0)-" }
        if !gone.isEmpty {
            for (date, var day) in days {
                day.trips.removeAll { trip in gone.contains { trip.id.hasPrefix($0) } }
                days[date] = day.isEmpty ? nil : day
            }
        }
        for trip in routes.flatMap({ $0.trips() }) {
            let date = FootprintCalendar.recordDayString(for: trip.start, in: timeZone)
            var day = days[date] ?? FootprintDay(date: date, timeZone: timeZone.identifier)
            day.trips.append(trip)
            day.trips.sort { $0.start < $1.start }
            days[date] = day
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(days).write(to: url, options: options)
        Self.lock.lock()
        Self.cache[url.path] = nil
        Self.lock.unlock()
    }

    public var counts: (workouts: Int, days: Int) {
        let days = days()
        let ids = days.values.flatMap(\.trips).map { $0.id.split(separator: "-").dropLast().joined(separator: "-") }
        return (Set(ids).count, days.count)
    }
}

extension FootprintDay {
    /// Recorder, imports and Timeline outrank a workout route; a workout route
    /// outranks a line between photos. Deletions and removed stretches hold.
    public static func laying(_ workout: FootprintDay?, over saved: FootprintDay?) -> FootprintDay? {
        guard let workout else { return saved }
        guard var day = saved else { return workout }
        guard day.deletedAt == nil else { return day }
        func overlap(_ a: (Date, Date), _ b: (Date, Date)) -> Bool { a.0 < b.1 && b.0 < a.1 }
        let stronger = day.stays.filter { $0.source > .workout }.map { ($0.arrival, $0.departure) }
            + day.trips.filter { $0.source > .workout }.map { ($0.start, $0.end) }
        let added = workout.trips.filter { trip in !stronger.contains { overlap($0, (trip.start, trip.end)) } }
        guard !added.isEmpty else { return day }
        day.trips.removeAll { trip in
            trip.source == .photo && added.contains { overlap(($0.start, $0.end), (trip.start, trip.end)) }
        }
        day.trips = (day.trips + added).sorted { $0.start < $1.start }
        day.applyCuts()
        return day
    }
}
