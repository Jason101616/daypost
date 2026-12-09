// What the widgets and Control Center know about today. The app writes it to
// the App Group; the widget extension compiles this one file and only reads.
// Keep it to Foundation.
import Foundation

public struct FootprintWidgetSnapshot: Codable, Equatable, Sendable {
    public enum Recording: Equatable, Sendable {
        case off, recording, paused, needsAttention
    }

    public struct Day: Codable, Equatable, Sendable {
        /// `yyyy-MM-dd` of the logical day.
        public var date: String
        public var distance: Double

        public init(date: String, distance: Double) {
            self.date = date
            self.distance = distance
        }
    }

    /// The square of the Web Mercator world (0…1 from the top left) that the
    /// saved base map shows, so a fresh track can be drawn over an older map.
    public struct MapFrame: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var side: Double

        public init(x: Double, y: Double, side: Double) {
            self.x = x
            self.y = y
            self.side = side
        }

        /// The saved image is this many frames wide and one high: wider than
        /// any tile, so its own corners never show.
        public static let imageAspect = 3.2
        /// About 400 m at the equator, so a day spent at home keeps its streets.
        static let minimumSide = 0.00001
        static let margin = 1.35

        public static func world(latitude: Double, longitude: Double) -> (x: Double, y: Double) {
            let clamped = min(max(latitude, -85.05112878), 85.05112878) * .pi / 180
            return ((longitude + 180) / 360, (1 - log(tan(clamped) + 1 / cos(clamped)) / .pi) / 2)
        }

        /// Nil when there is nowhere to show.
        public static func fitting(_ coordinates: [[Double]]) -> MapFrame? {
            let points = coordinates.filter { $0.count == 2 }.map { world(latitude: $0[0], longitude: $0[1]) }
            guard let first = points.first else { return nil }
            var (left, right, top, bottom) = (first.x, first.x, first.y, first.y)
            for point in points {
                left = min(left, point.x)
                right = max(right, point.x)
                top = min(top, point.y)
                bottom = max(bottom, point.y)
            }
            let side = min(max(max(right - left, bottom - top) * margin, minimumSide), 1)
            return MapFrame(x: (left + right - side) / 2, y: (top + bottom - side) / 2, side: side)
        }

        /// 0…1 across the frame, top left first.
        public func unit(latitude: Double, longitude: Double) -> (x: Double, y: Double) {
            let point = Self.world(latitude: latitude, longitude: longitude)
            return ((point.x - x) / side, (point.y - y) / side)
        }

        /// False once the track has left the map, or shrunk to a speck on it.
        public func suits(_ coordinates: [[Double]]) -> Bool {
            guard let wanted = Self.fitting(coordinates), wanted.side * 3 >= side else { return false }
            return coordinates.allSatisfy {
                guard $0.count == 2 else { return true }
                let point = unit(latitude: $0[0], longitude: $0[1])
                return (0...1).contains(point.x) && (0...1).contains(point.y)
            }
        }
    }

    public static let currentVersion = 1

    public var version = currentVersion
    public var updated: Date
    /// The logical day the numbers belong to, and when it ends.
    public var day: String
    public var dayEnd: Date
    public var points: Int
    public var distance: Double
    public var stays: Int
    /// Today's routes as `[latitude, longitude]` pairs, thinned for drawing.
    public var track: [[[Double]]]
    public var places: [[Double]]
    /// Seven days, oldest first, today last.
    public var week: [Day]
    public var isOn: Bool
    public var pausedUntil: Date?
    public var quietStartMinute: Int?
    public var quietEndMinute: Int?
    public var needsAttention: Bool
    /// The point database the numbers came from; another journal has another.
    public var source: String?
    public var map: MapFrame?

    public init(
        updated: Date, day: String, dayEnd: Date, points: Int = 0, distance: Double = 0, stays: Int = 0,
        track: [[[Double]]] = [], places: [[Double]] = [], week: [Day] = [], isOn: Bool = false,
        pausedUntil: Date? = nil, quietStartMinute: Int? = nil, quietEndMinute: Int? = nil,
        needsAttention: Bool = false, source: String? = nil, map: MapFrame? = nil
    ) {
        self.updated = updated
        self.day = day
        self.dayEnd = dayEnd
        self.points = points
        self.distance = distance
        self.stays = stays
        self.track = track
        self.places = places
        self.week = week
        self.isOn = isOn
        self.pausedUntil = pausedUntil
        self.quietStartMinute = quietStartMinute
        self.quietEndMinute = quietEndMinute
        self.needsAttention = needsAttention
        self.source = source
        self.map = map
    }

    public var coordinates: [[Double]] { track.flatMap { $0 } + places }

    public func recording(at now: Date, calendar: Calendar = .current) -> Recording {
        guard isOn else { return .off }
        if needsAttention { return .needsAttention }
        if let pausedUntil, pausedUntil > now { return .paused }
        if let start = quietStartMinute, let end = quietEndMinute, start != end {
            let parts = calendar.dateComponents([.hour, .minute], from: now)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            if start < end ? (start..<end).contains(minute) : minute >= start || minute < end { return .paused }
        }
        return .recording
    }

    /// The same snapshot read on a later day: today starts empty and the old
    /// numbers move back in the week.
    public func current(at now: Date, calendar: Calendar = .current) -> FootprintWidgetSnapshot {
        guard now >= dayEnd else { return self }
        var next = self
        var end = dayEnd
        var added: [Day] = []
        // A week without the app is a week of zeros; no need to walk further.
        while end <= now, added.count < 7 {
            added.append(Day(date: Self.string(end, calendar: calendar), distance: 0))
            end = calendar.date(byAdding: .day, value: 1, to: end) ?? end.addingTimeInterval(86_400)
        }
        if end <= now {
            // Long gone: count back from now (days turn over at the same hour).
            while end <= now { end = calendar.date(byAdding: .day, value: 1, to: end) ?? end.addingTimeInterval(86_400) }
            added = (1...7).reversed().map {
                let start = calendar.date(byAdding: .day, value: -$0, to: end) ?? end
                return Day(date: Self.string(start, calendar: calendar), distance: 0)
            }
        }
        next.week = Array((week + added).suffix(7))
        next.day = added.last?.date ?? day
        next.dayEnd = end
        next.points = 0
        next.distance = 0
        next.stays = 0
        next.track = []
        next.places = []
        next.map = nil
        return next
    }

    /// The date of a logical day that starts at `start`.
    private static func string(_ start: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: start)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// Where the snapshot and its base map live.
public struct FootprintWidgetStore: Sendable {
    public static var appGroup: String { DaypostIdentity.appGroup }

    public var directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Nil in builds without the App Group.
    public static var shared: FootprintWidgetStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            .map { FootprintWidgetStore(directory: $0.appendingPathComponent("Footprint", isDirectory: true)) }
    }

    public var snapshotURL: URL { directory.appendingPathComponent("widget.json") }
    public var mapURL: URL { directory.appendingPathComponent("widget-map.png") }

    public func read() -> FootprintWidgetSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL),
              let snapshot = try? JSONDecoder().decode(FootprintWidgetSnapshot.self, from: data),
              snapshot.version == FootprintWidgetSnapshot.currentVersion else { return nil }
        return snapshot
    }

    public func write(_ snapshot: FootprintWidgetSnapshot) throws {
        try write(try JSONEncoder().encode(snapshot), to: snapshotURL)
    }

    public func writeMap(_ png: Data) throws {
        try write(png, to: mapURL)
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        // Lock screen widgets read it while the phone is locked.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: url, options: options)
    }
}

/// Spaces out routine updates of a surface. A change of state goes at once.
public struct FootprintSnapshotThrottle: Equatable, Sendable {
    public static let spacing: TimeInterval = 60
    /// In background every widget write and Live Activity update wakes the
    /// extension, so they are much further apart.
    public static let backgroundWidgetSpacing: TimeInterval = 15 * 60
    public static let backgroundActivitySpacing: TimeInterval = 3 * 60

    public private(set) var last: Date?

    public init() {}

    public mutating func admit(at now: Date, spacing: TimeInterval = spacing, immediately: Bool = false) -> Bool {
        // A clock set backwards must not hold writes off for hours.
        if !immediately, let last, (0..<spacing).contains(now.timeIntervalSince(last)) { return false }
        last = now
        return true
    }
}
