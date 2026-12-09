import Foundation

public enum FootprintImportError: LocalizedError, Equatable {
    case unrecognized
    case unreadable
    case noTimedLocations

    public var errorDescription: String? {
        switch self {
        case .unrecognized: "This file is not a GPX, KML or Google Maps Timeline export."
        case .unreadable: "The file could not be read. It may be damaged or incomplete."
        case .noTimedLocations: "The file has no locations with times, so there is nothing to place on a day."
        }
    }
}

public struct FootprintImportSummary: Equatable, Sendable {
    public var daysWritten = 0
    public var daysUnchanged = 0
    /// Days left alone because something better was already there.
    public var daysKept = 0
    public var daysFailed = 0
    public var failedDates: [String] = []
    public var firstDay: String?
    public var lastDay: String?

    public var daysTotal: Int { daysWritten + daysUnchanged + daysKept + daysFailed }

    public init() {}

    /// `date` names the day file; `firstDay` and `lastDay` are the dates what
    /// it holds is shown on, which can be the next one.
    mutating func record(_ date: String, _ outcome: FootprintWriteOutcome?, holding day: FootprintDay? = nil) {
        switch outcome {
        case .written: daysWritten += 1
        case .unchanged: daysUnchanged += 1
        case .keptStronger, .keptDeleted: daysKept += 1
        case nil:
            daysFailed += 1
            failedDates.append(date)
        }
        let shown = day?.shownDates() ?? [date]
        firstDay = ([firstDay].compactMap { $0 } + shown).min()
        lastDay = ([lastDay].compactMap { $0 } + shown).max()
    }
}

public typealias FootprintProgress = @Sendable (_ completed: Int, _ total: Int) -> Void

/// Brings GPX, KML and Google Maps Timeline exports into day files.
public enum FootprintImporter {
    public enum Kind: Equatable, Sendable {
        case gpx, kml, csv, googleTimeline
    }

    public static func kind(of data: Data, filename: String) -> Kind? {
        switch (filename as NSString).pathExtension.lowercased() {
        case "gpx": return .gpx
        case "kml": return .kml
        case "csv": return .csv
        default: break
        }
        let head = String(decoding: data.prefix(4_096), as: UTF8.self)
        if head.contains("<gpx") { return .gpx }
        if head.contains("<kml") { return .kml }
        let trimmed = head.drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        if trimmed.first == "[" || trimmed.first == "{" { return .googleTimeline }
        return nil
    }

    public static func importFile(
        at url: URL,
        store: FootprintStore,
        database: FootprintPointDatabase,
        timeZone: TimeZone = .current,
        /// `.automatic` for files found without being picked: those never
        /// bring back a deleted day.
        origin: FootprintWriteOrigin = .userImport,
        progress: FootprintProgress? = nil
    ) throws -> FootprintImportSummary {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FootprintImportError.unreadable
        }
        switch kind(of: data, filename: url.lastPathComponent) {
        case .gpx, .kml:
            return try importTrack(
                try FootprintXMLTrack.points(in: data),
                store: store, database: database, timeZone: timeZone, origin: origin, progress: progress
            )
        case .csv:
            return try importTrack(
                FootprintExport.parseCSV(data),
                store: store, database: database, timeZone: timeZone, origin: origin, progress: progress
            )
        case .googleTimeline:
            let timeline = try GoogleTimeline.parse(data, fallbackTimeZone: timeZone)
            return try write(timeline.days(), origin: origin, store: store, progress: progress)
        case nil:
            throw FootprintImportError.unrecognized
        }
    }

    static func importTrack(
        _ points: [FootprintPoint],
        store: FootprintStore,
        database: FootprintPointDatabase,
        timeZone: TimeZone,
        origin: FootprintWriteOrigin = .userImport,
        progress: FootprintProgress?
    ) throws -> FootprintImportSummary {
        guard !points.isEmpty else { throw FootprintImportError.noTimedLocations }
        try database.insert(points)
        let dates = Set(points.map { FootprintCalendar.recordDayString(for: $0.time, in: timeZone) }).sorted()
        var summary = FootprintImportSummary()
        for (index, date) in dates.enumerated() {
            try Task.checkCancellation()
            do {
                let excluded = Set(try store.record(date)?.excludedSeconds ?? [])
                if let day = try rebuiltDay(date, database: database, excluded: excluded, timeZone: timeZone) {
                    summary.record(date, try store.write(day, origin: origin), holding: day)
                }
            } catch {
                summary.record(date, nil)
            }
            progress?(index + 1, dates.count)
        }
        return summary
    }

    /// Parses one logical day from this device's fixes, with half a day of
    /// context on each side so stays crossing 04:00 are seen whole.
    public static func rebuiltDay(
        _ date: String,
        database: FootprintPointDatabase,
        extraPoints: [FootprintPoint] = [],
        knownStays: [FootprintStay] = [],
        excluded: Set<Int> = [],
        timeZone: TimeZone
    ) throws -> FootprintDay? {
        guard let interval = FootprintCalendar.recordInterval(ofDay: date, in: timeZone) else { return nil }
        let from = interval.start.addingTimeInterval(-12 * 3600)
        let to = interval.end.addingTimeInterval(12 * 3600)
        let points = try database.points(from: from, to: to)
            + extraPoints.filter { $0.time >= from && $0.time < to }
        return FootprintParser.days(from: points.filter { !excluded.contains(FootprintDay.second($0.time)) }, knownStays: knownStays, timeZone: timeZone)
            .first { $0.date == date }
    }

    /// Rebuilds a day from this device's recording. `ongoing` is where the
    /// device is resting right now, so an unfinished stay reaches the present.
    /// A day with no recorded fixes of its own is left as it is.
    @discardableResult
    public static func rebuildRecordedDay(
        _ date: String,
        database: FootprintPointDatabase,
        store: FootprintStore,
        photos: [FootprintPoint] = [],
        ongoing: FootprintPoint? = nil,
        places: [FootprintFrequentPlace] = [],
        connectDistance: Double? = nil,
        timeZone: TimeZone = .current
    ) throws -> FootprintWriteOutcome? {
        guard let interval = FootprintCalendar.recordInterval(ofDay: date, in: timeZone) else { return nil }
        let from = interval.start.addingTimeInterval(-12 * 3600)
        let to = interval.end.addingTimeInterval(12 * 3600)
        var extra = photos
        if let ongoing { extra.append(ongoing) }
        let earlier = try database.neighbour(of: interval.start, source: .recorded, before: true)
        let later = try database.neighbour(of: interval.end, source: .recorded, before: false)
        let own = try database.points(from: interval.start, to: interval.end)
            .contains { $0.source == .recorded }
        // A day spent entirely at rest has no fix of its own, only one on
        // each side of it (or an earlier one and the present).
        let spanned = earlier != nil && (later != nil || ongoing.map { $0.time >= interval.start } == true)
        let existing = try store.record(date)
        guard own || (spanned && existing?.deletedAt == nil) else { return nil }
        extra += [earlier, later].compactMap { $0 }
        let floor = existing?.deletedAt ?? existing?.clearedBefore ?? .distantPast
        let points = (try database.points(from: from, to: to)
            + extra.filter { $0.source != .photo || ($0.time >= from && $0.time < to) })
            .filter { $0.time >= floor && existing?.excludedSeconds?.contains(FootprintDay.second($0.time)) != true }
        var configuration = FootprintParser.Configuration()
        if let connectDistance { configuration.connectDistance = connectDistance }
        guard var day = FootprintParser.days(
            from: FootprintFrequentPlace.snap(points, to: places), timeZone: timeZone, configuration: configuration
        )
            .first(where: { $0.date == date }) else { return nil }
        if let existing, existing.deletedAt == nil {
            // Imported history for hours the recording did not see survives.
            let kept = existing.stays.filter { old in
                old.source == .googleTimeline
                    && !day.stays.contains { $0.arrival < old.departure && old.arrival < $0.departure }
            }
            let keptTrips = existing.trips.filter { old in
                old.source == .googleTimeline
                    && !day.trips.contains { $0.start < old.end && old.start < $0.end }
                    && !day.stays.contains { $0.arrival < old.end && old.start < $0.departure }
            }
            day.stays = (day.stays + kept).sorted { $0.arrival < $1.arrival }
            day.trips = (day.trips + keptTrips).sorted { $0.start < $1.start }
        }
        return try store.write(day, origin: .recording)
    }

    /// Re-reads a shown day's files from this device's fixes after some were
    /// removed or put back. Days without fixes here are left as they are.
    public static func refreshAfterEdit(
        _ date: String,
        database: FootprintPointDatabase,
        store: FootprintStore,
        places: [FootprintFrequentPlace] = [],
        timeZone: TimeZone = .current
    ) throws {
        // Its small hours are saved in the file of the day before.
        for file in [FootprintCalendar.day(date, offsetBy: -1), date].compactMap({ $0 }) {
            try refreshFile(file, database: database, store: store, places: places, timeZone: timeZone)
        }
    }

    private static func refreshFile(
        _ date: String,
        database: FootprintPointDatabase,
        store: FootprintStore,
        places: [FootprintFrequentPlace],
        timeZone: TimeZone
    ) throws {
        guard let interval = FootprintCalendar.recordInterval(ofDay: date, in: timeZone) else { return }
        let own = try database.points(from: interval.start, to: interval.end)
        if own.contains(where: { $0.source == .recorded }) {
            try rebuildRecordedDay(date, database: database, store: store, places: places, timeZone: timeZone)
        } else if !own.isEmpty {
            let excluded = Set(try store.record(date)?.excludedSeconds ?? [])
            if let day = try rebuiltDay(date, database: database, excluded: excluded, timeZone: timeZone) {
                try store.write(day, origin: .userImport)
            }
        }
    }

    public static func write(
        _ days: [FootprintDay],
        origin: FootprintWriteOrigin,
        store: FootprintStore,
        known: [String: FootprintDay] = [:],
        progress: FootprintProgress? = nil
    ) throws -> FootprintImportSummary {
        guard !days.isEmpty else { throw FootprintImportError.noTimedLocations }
        var summary = FootprintImportSummary()
        for (index, day) in days.enumerated() {
            try Task.checkCancellation()
            // A day that would not change is not worth opening for writing.
            if let old = known[day.date],
               case let (nil, outcome) = FootprintStore.apply(day, over: old, origin: origin) {
                summary.record(day.date, outcome, holding: day)
            } else {
                summary.record(day.date, try? store.write(day, origin: origin), holding: day)
            }
            progress?(index + 1, days.count)
        }
        return summary
    }
}

/// Timed points from GPX tracks and routes, and from KML `gx:Track` or
/// time-stamped placemarks. Untimed geometry cannot be put on a day.
enum FootprintXMLTrack {
    static func points(in data: Data) throws -> [FootprintPoint] {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { throw FootprintImportError.unreadable }
        return delegate.points
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var points: [FootprintPoint] = []
        private var text = ""
        private var gpxCoordinate: (Double, Double)?
        private var gpxTime: Date?
        private var inTrack = false
        private var trackTimes: [Date?] = []
        private var trackCoordinates: [(Double, Double)?] = []
        private var inPlacemark = false
        private var placemarkTime: Date?
        private var placemarkCoordinate: (Double, Double)?
        private var inPoint = false

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            text = ""
            switch name {
            case "trkpt", "rtept", "wpt":
                gpxTime = nil
                if let lat = attributes["lat"].flatMap(Double.init),
                   let lon = attributes["lon"].flatMap(Double.init) {
                    gpxCoordinate = (lat, lon)
                } else {
                    gpxCoordinate = nil
                }
            case "gx:Track":
                inTrack = true
                trackTimes = []
                trackCoordinates = []
            case "Placemark":
                inPlacemark = true
                placemarkTime = nil
                placemarkCoordinate = nil
            case "Point":
                inPoint = true
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(
            _ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?
        ) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = ""
            switch name {
            case "time":
                if gpxCoordinate != nil { gpxTime = FootprintTimestamp.date(value) }
            case "trkpt", "rtept", "wpt":
                if let gpxCoordinate, let gpxTime { add(gpxCoordinate, gpxTime) }
                gpxCoordinate = nil
            case "when":
                if inTrack {
                    trackTimes.append(FootprintTimestamp.date(value))
                } else if inPlacemark {
                    placemarkTime = FootprintTimestamp.date(value)
                }
            case "gx:coord":
                trackCoordinates.append(Self.coordinate(value, separator: " "))
            case "coordinates":
                if inPoint { placemarkCoordinate = Self.coordinate(value, separator: ",") }
            case "Point":
                inPoint = false
            case "gx:Track":
                for (time, coordinate) in zip(trackTimes, trackCoordinates) {
                    if let time, let coordinate { add(coordinate, time) }
                }
                inTrack = false
            case "Placemark":
                if let placemarkTime, let placemarkCoordinate { add(placemarkCoordinate, placemarkTime) }
                inPlacemark = false
            default:
                break
            }
        }

        /// KML writes longitude first.
        private static func coordinate(_ value: String, separator: Character) -> (Double, Double)? {
            let parts = value.split(separator: separator).compactMap {
                Double($0.trimmingCharacters(in: .whitespaces))
            }
            return parts.count >= 2 ? (parts[1], parts[0]) : nil
        }

        private func add(_ coordinate: (Double, Double), _ time: Date) {
            let point = FootprintPoint(time: time, latitude: coordinate.0, longitude: coordinate.1, source: .file)
            if point.coordinate.isValid { points.append(point) }
        }
    }
}

enum FootprintTimestamp {
    static func date(_ value: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }

    /// The zone written into the timestamp; nil for `Z`, which says nothing
    /// about where the event happened.
    static func timeZone(_ value: String) -> TimeZone? {
        let suffix = value.suffix(6)
        guard suffix.count == 6, let sign = suffix.first, sign == "+" || sign == "-" else { return nil }
        let parts = suffix.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (parts[0] * 3600 + parts[1] * 60))
    }
}

/// The Timeline export Google Maps writes on the phone: an object with
/// `semanticSegments` on Android, a bare array on iOS. Elements are decoded
/// one at a time so a multi-year file never becomes one giant object graph.
struct GoogleTimeline {
    var stays: [FootprintStay] = []
    var trips: [FootprintTrip] = []
    var zones: [Date: TimeZone] = [:]
    var fallbackTimeZone: TimeZone

    func days() -> [FootprintDay] {
        FootprintParser.assemble(stays: stays, trips: trips) { zones[$0] ?? fallbackTimeZone }
    }

    static func parse(_ data: Data, fallbackTimeZone: TimeZone) throws -> GoogleTimeline {
        var timeline = GoogleTimeline(fallbackTimeZone: fallbackTimeZone)
        var path: [FootprintPoint] = []
        var recognized = false
        try forEachSegment(in: data) { element in
            guard let segment = try? JSONSerialization.jsonObject(with: element) as? [String: Any],
                  let startText = segment["startTime"] as? String,
                  let endText = segment["endTime"] as? String,
                  let start = FootprintTimestamp.date(startText),
                  let end = FootprintTimestamp.date(endText),
                  end >= start
            else { return }
            let zone = (number(segment["startTimeTimezoneUtcOffsetMinutes"]))
                .flatMap { TimeZone(secondsFromGMT: Int($0) * 60) }
                ?? FootprintTimestamp.timeZone(startText)
            if let visit = segment["visit"] as? [String: Any] {
                recognized = true
                // Nested levels repeat the same time at a finer grain.
                guard (number(visit["hierarchyLevel"]) ?? 0) == 0,
                      let candidate = visit["topCandidate"] as? [String: Any],
                      let center = coordinate(candidate["placeLocation"]) else { return }
                let label: String? = switch (candidate["semanticType"] as? String)?.lowercased() {
                case "home", "inferred_home": "Home"
                case "work", "inferred_work": "Work"
                default: nil
                }
                timeline.stays.append(FootprintStay(
                    arrival: start, departure: end, center: center, radius: 50,
                    sourceName: label, source: .googleTimeline
                ))
                if let zone { timeline.zones[start] = zone }
            } else if let activity = segment["activity"] as? [String: Any] {
                recognized = true
                guard let from = coordinate(activity["start"]), let to = coordinate(activity["end"]) else { return }
                let candidate = activity["topCandidate"] as? [String: Any]
                let mode = transportMode(candidate?["type"] as? String)
                timeline.trips.append(FootprintTrip(
                    start: start, end: end, from: from, to: to,
                    mode: mode,
                    confidence: mode == .unknown ? 0.2 : number(candidate?["probability"]) ?? 0.6,
                    distance: number(activity["distanceMeters"]) ?? from.distance(to: to),
                    source: .googleTimeline
                ))
                if let zone { timeline.zones[start] = zone }
            } else if let samples = segment["timelinePath"] as? [[String: Any]] {
                recognized = true
                for sample in samples {
                    guard let location = coordinate(sample["point"]) else { continue }
                    let time = (sample["time"] as? String).flatMap(FootprintTimestamp.date)
                        ?? number(sample["durationMinutesOffsetFromStartTime"]).map {
                            start.addingTimeInterval($0 * 60)
                        }
                    guard let time else { continue }
                    path.append(FootprintPoint(
                        time: time, latitude: location.latitude, longitude: location.longitude,
                        source: .googleTimeline
                    ))
                }
            }
        }
        guard recognized else { throw FootprintImportError.unrecognized }
        timeline.attach(path.sorted { $0.time < $1.time })
        return timeline
    }

    private mutating func attach(_ path: [FootprintPoint]) {
        guard !path.isEmpty else { return }
        for index in trips.indices {
            let trip = trips[index]
            var low = 0, high = path.count
            while low < high {
                let middle = (low + high) / 2
                if path[middle].time < trip.start { low = middle + 1 } else { high = middle }
            }
            var route = [trip.from]
            while low < path.count, path[low].time <= trip.end {
                route.append(path[low].coordinate)
                low += 1
            }
            guard route.count > 1 else { continue }
            route.append(trip.to)
            trips[index].path = FootprintParser.simplify(route, tolerance: 20).map {
                [$0.latitude, $0.longitude]
            }
        }
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
    }

    /// `"35.0°, 135.7°"`, `"geo:35.0,135.7"`, or either wrapped in `latLng`.
    private static func coordinate(_ value: Any?) -> FootprintCoordinate? {
        let text = (value as? String) ?? (value as? [String: Any])?["latLng"] as? String
        guard var text else { return nil }
        if text.hasPrefix("geo:") { text.removeFirst(4) }
        let parts = text.replacingOccurrences(of: "°", with: "")
            .split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count >= 2 else { return nil }
        let coordinate = FootprintCoordinate(latitude: parts[0], longitude: parts[1])
        return coordinate.isValid ? coordinate : nil
    }

    private static func transportMode(_ value: String?) -> FootprintTransportMode {
        switch value?.uppercased().replacingOccurrences(of: " ", with: "_") {
        case "WALKING", "ON_FOOT", "HIKING": .walk
        case "RUNNING": .run
        case "CYCLING", "ON_BICYCLE": .cycle
        case "IN_PASSENGER_VEHICLE", "IN_VEHICLE", "IN_TAXI", "DRIVING", "MOTORCYCLING": .car
        case "IN_BUS": .bus
        case "IN_TRAIN", "IN_SUBWAY", "IN_TRAM", "IN_RAIL_VEHICLE": .train
        case "FLYING", "IN_FLIGHT": .flight
        default: .unknown
        }
    }

    /// Hands each object of the segment array to `body` as its own bytes.
    static func forEachSegment(in data: Data, _ body: (Data) throws -> Void) throws {
        var position = data.startIndex
        while position < data.endIndex, data[position] != UInt8(ascii: "["), data[position] != UInt8(ascii: "{") {
            position += 1
        }
        guard position < data.endIndex else { throw FootprintImportError.unrecognized }
        if data[position] == UInt8(ascii: "{") {
            guard let key = data.range(of: Data("\"semanticSegments\"".utf8)),
                  let open = data[key.upperBound...].firstIndex(of: UInt8(ascii: "["))
            else { throw FootprintImportError.unrecognized }
            position = open
        }
        var depth = 0
        var objectStart: Data.Index?
        var inString = false
        var escaped = false
        var count = 0
        position += 1
        while position < data.endIndex {
            let byte = data[position]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else {
                switch byte {
                case UInt8(ascii: "\""):
                    inString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    if depth == 0, byte == UInt8(ascii: "{") { objectStart = position }
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 0 { return }
                    depth -= 1
                    if depth == 0, let start = objectStart {
                        count += 1
                        if count % 512 == 0 { try Task.checkCancellation() }
                        try autoreleasepool { try body(data.subdata(in: start..<(position + 1))) }
                        objectStart = nil
                    }
                default:
                    break
                }
            }
            position += 1
        }
        // The array never closed: a truncated file.
        throw FootprintImportError.unreadable
    }
}
