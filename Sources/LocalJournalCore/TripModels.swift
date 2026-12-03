import Foundation

public enum TripStopKind: String, Codable, Sendable, CaseIterable {
    case place
    /// Where a night is spent.
    case stay
    /// A booked journey from this stop to its end point.
    case transport
}

/// What sort of place a stop is, as far as the map knows.
public enum TripPlaceCategory: String, Codable, Sendable, CaseIterable {
    case sight, food, drinks, nature, shopping, fun, stay, transport

    /// Unknown values from a newer version read as no category.
    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = TripPlaceCategory(rawValue: value) ?? .sight
    }
}

/// How one gets from one point to the next.
public enum TripLegMode: String, Codable, Sendable, CaseIterable {
    case walk, bike, drive, ride, transit, flight, train, ship

    /// The ways of covering a long booked journey.
    public static let longHaul: [TripLegMode] = [.flight, .train, .ship, .transit, .drive]
}

/// One place on a planned day. Its day is the `TripDay` that holds it and its
/// place in the day is its position in that day's list.
public struct TripStop: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// Nil for a stop that was typed in without a map match; it is listed but
    /// not drawn.
    public var coordinate: FootprintCoordinate?
    /// MapKit's identifier for the matched place, where the system gives one.
    public var mapItemIdentifier: String?
    public var address: String?
    public var notes: String
    /// Free text as the guide or the user wrote it: "09:00", "lunch".
    public var time: String
    public var durationMinutes: Int?
    /// Nil is an ordinary place.
    public var kind: TripStopKind?
    /// How to get here from the stop before; nil decides by distance.
    public var arriveBy: TripLegMode?
    /// A booked journey: how, to where, until when and under which number.
    public var transportMode: TripLegMode?
    public var endName: String?
    public var endCoordinate: FootprintCoordinate?
    public var endTime: String?
    public var reference: String?
    public var nights: Int?
    /// The page the place was read from.
    public var sourceURL: String?
    /// Where about it is: a neighbourhood or town.
    public var area: String?
    public var category: TripPlaceCategory?

    public var type: TripStopKind { kind ?? .place }

    public init(
        id: String = UUID().uuidString,
        name: String,
        coordinate: FootprintCoordinate? = nil,
        mapItemIdentifier: String? = nil,
        address: String? = nil,
        notes: String = "",
        time: String = "",
        durationMinutes: Int? = nil,
        kind: TripStopKind? = nil,
        transportMode: TripLegMode? = nil,
        endName: String? = nil,
        endCoordinate: FootprintCoordinate? = nil,
        endTime: String? = nil,
        reference: String? = nil,
        nights: Int? = nil,
        sourceURL: String? = nil,
        area: String? = nil,
        category: TripPlaceCategory? = nil
    ) {
        self.id = id
        self.name = name
        self.coordinate = coordinate
        self.mapItemIdentifier = mapItemIdentifier
        self.address = address
        self.notes = notes
        self.time = time
        self.durationMinutes = durationMinutes
        self.kind = kind
        self.transportMode = transportMode
        self.endName = endName
        self.endCoordinate = endCoordinate
        self.endTime = endTime
        self.reference = reference
        self.nights = nights
        self.sourceURL = sourceURL
        self.area = area
        self.category = category
    }

    /// "09:00 · 1.5 h", or whichever half is known.
    public var scheduleLine: String {
        var parts: [String] = []
        if !time.isEmpty { parts.append(endTime?.isEmpty == false ? "\(time) – \(endTime!)" : time) }
        if let reference, !reference.isEmpty { parts.append(reference) }
        if let nights, nights > 0 { parts.append(nights == 1 ? "1 night" : "\(nights) nights") }
        if let durationMinutes, durationMinutes > 0 {
            if durationMinutes < 60 {
                parts.append("\(durationMinutes) min")
            } else if durationMinutes % 60 == 0 {
                parts.append("\(durationMinutes / 60) h")
            } else {
                parts.append(String(format: "%.1f h", Double(durationMinutes) / 60))
            }
        }
        return parts.joined(separator: " · ")
    }
}

public struct TripDay: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    /// Optional label such as "Higashiyama".
    public var title: String
    public var stops: [TripStop]

    public init(id: String = UUID().uuidString, title: String = "", stops: [TripStop] = []) {
        self.id = id
        self.title = title
        self.stops = stops
    }
}

/// Where a trip stands, worked out from its dates so it can never go stale.
public enum TripStatus: Equatable, Sendable {
    /// No dates yet.
    case undated
    case upcoming(daysUntil: Int)
    /// `dayIndex` counts from zero.
    case active(dayIndex: Int)
    case finished
}

/// A planned trip, saved as one readable file
/// (`trips/<id>.trip.json`) beside the journal's entries.
public struct Trip: Codable, Equatable, Identifiable, Sendable {
    public static let currentSchemaVersion = 2
    public static let maxDays = 30
    /// Planned and waiting places together.
    public static let maxPlaces = 100

    public var schemaVersion: Int
    public var id: String
    public var title: String
    public var city: String
    /// Centre of the city, used to look for places nearby.
    public var cityCoordinate: FootprintCoordinate?
    /// `yyyy-MM-dd` of day 1; nil while the dates are open.
    public var startDate: String?
    public var days: [TripDay]
    public var createdAt: Date
    public var updatedAt: Date
    /// Stops the user removed, so merging two devices' copies keeps them gone.
    public var removedStopIDs: [String]
    /// A deleted trip keeps only this marker; its contents are cleared.
    public var deletedAt: Date?
    private var pool: [TripStop]?
    /// How to move between stops unless a leg says otherwise.
    public var defaultMode: TripLegMode?

    /// Places saved for this trip that no day holds yet.
    public var toPlan: [TripStop] {
        get { pool ?? [] }
        set { pool = newValue.isEmpty ? nil : newValue }
    }

    public init(
        id: String = UUID().uuidString,
        title: String,
        city: String = "",
        cityCoordinate: FootprintCoordinate? = nil,
        startDate: String? = nil,
        days: [TripDay] = [TripDay()],
        createdAt: Date = Date()
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.title = title
        self.city = city
        self.cityCoordinate = cityCoordinate
        self.startDate = startDate
        // A trip may start as ideas alone, with no day yet.
        self.days = days
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.removedStopIDs = []
    }

    /// The stops on days, in order.
    public var stops: [TripStop] { days.flatMap(\.stops) }

    public var placeCount: Int { stops.count + toPlan.count }
    public var room: Int { max(0, Self.maxPlaces - placeCount) }
    public func stop(_ id: String) -> TripStop? { (stops + toPlan).first { $0.id == id } }

    // MARK: Dates

    /// `yyyy-MM-dd` of a day, when the trip has a start date.
    public func date(ofDay index: Int) -> String? {
        startDate.flatMap { TripCalendar.day($0, adding: index) }
    }

    public var endDate: String? { date(ofDay: max(0, days.count - 1)) }

    public func status(today: String) -> TripStatus {
        guard let startDate, let offset = TripCalendar.days(from: startDate, to: today) else { return .undated }
        if offset < 0 { return .upcoming(daysUntil: -offset) }
        return offset < days.count ? .active(dayIndex: offset) : .finished
    }

    // MARK: Editing

    public func dayIndex(ofStop stopID: String) -> Int? {
        days.firstIndex { $0.stops.contains { $0.id == stopID } }
    }

    public mutating func addDay() {
        if days.count < Self.maxDays { days.append(TripDay()) }
    }

    /// The day's places wait in Ideas.
    public mutating func removeDay(id: String) {
        guard let index = days.firstIndex(where: { $0.id == id }) else { return }
        toPlan += days[index].stops
        days.remove(at: index)
    }

    /// Moves several stops to a day, or to Ideas when `target` is nil,
    /// keeping their order.
    public mutating func move(_ ids: [String], toDay target: Int?) {
        let wanted = Set(ids)
        let ordered = (stops + toPlan).map(\.id).filter(wanted.contains)
        for id in ordered {
            if let target {
                guard days.indices.contains(target), dayIndex(ofStop: id) != target else { continue }
                moveStop(id: id, toDay: target)
            } else {
                moveToPlan(id: id)
            }
        }
    }

    /// Copies stops to a day or to Ideas; returns how many fitted.
    @discardableResult
    public mutating func copy(_ ids: [String], toDay target: Int?) -> Int {
        let wanted = Set(ids)
        let copies = (stops + toPlan).filter { wanted.contains($0.id) }.prefix(room).map { stop in
            var copy = stop
            copy.id = UUID().uuidString
            copy.arriveBy = nil
            return copy
        }
        if let target {
            guard days.indices.contains(target) else { return 0 }
            days[target].stops += copies
        } else {
            toPlan += copies
        }
        return copies.count
    }

    public mutating func remove(_ ids: [String]) {
        ids.forEach { removeStop(id: $0) }
    }

    /// Puts the places back as they were, for undoing the last change.
    public mutating func restorePlaces(from earlier: Trip) {
        days = earlier.days
        toPlan = earlier.toPlan
        removedStopIDs = earlier.removedStopIDs
    }

    /// "Meguro, Shibuya & Yanaka" from where the places are.
    public static func title(areas: [String], fallback: String) -> String {
        var seen: [String] = []
        for area in areas where !area.isEmpty && !seen.contains(area) { seen.append(area) }
        let named = Array(seen.prefix(3))
        switch named.count {
        case 0: return fallback.isEmpty ? "New trip" : "\(fallback) trip"
        case 1: return "\(named[0]) trip"
        default: return "\(named.dropLast().joined(separator: ", ")) & \(named[named.count - 1])"
        }
    }

    private mutating func grow(to index: Int) {
        while days.count <= min(index, Self.maxDays - 1) { addDay() }
    }

    /// False when the trip is full.
    @discardableResult
    public mutating func add(_ stop: TripStop, toDay index: Int) -> Bool {
        guard room > 0 else { return false }
        grow(to: index)
        days[min(max(0, index), days.count - 1)].stops.append(stop)
        return true
    }

    @discardableResult
    public mutating func addToPlan(_ stops: [TripStop]) -> Int {
        let taken = Array(stops.prefix(room))
        toPlan += taken
        return taken.count
    }

    /// Adds imported days, the first one onto `start`. Days already planned
    /// keep their stops and the new ones follow them.
    public mutating func insert(_ imported: [TripDay], startingAt start: Int) {
        for (offset, day) in imported.enumerated() {
            let index = min(max(0, start) + offset, Self.maxDays - 1)
            grow(to: index)
            if days[index].title.isEmpty { days[index].title = day.title }
            days[index].stops += day.stops.prefix(room)
        }
    }

    public mutating func removeStop(id: String) {
        guard stop(id) != nil else { return }
        take(id)
        removedStopIDs.append(id)
    }

    @discardableResult
    private mutating func take(_ id: String) -> TripStop? {
        if let day = dayIndex(ofStop: id), let index = days[day].stops.firstIndex(where: { $0.id == id }) {
            return days[day].stops.remove(at: index)
        }
        if let index = toPlan.firstIndex(where: { $0.id == id }) { return toPlan.remove(at: index) }
        return nil
    }

    public mutating func replace(_ stop: TripStop) {
        if let day = dayIndex(ofStop: stop.id),
           let index = days[day].stops.firstIndex(where: { $0.id == stop.id }) {
            days[day].stops[index] = stop
        } else if let index = toPlan.firstIndex(where: { $0.id == stop.id }) {
            toPlan[index] = stop
        }
    }

    /// Moves a stop to `position` of a day, from another day or from To Plan.
    /// A position past the end appends.
    public mutating func moveStop(id: String, toDay target: Int, at position: Int = .max) {
        guard days.indices.contains(target), let stop = take(id) else { return }
        days[target].stops.insert(stop, at: min(max(0, position), days[target].stops.count))
    }

    public mutating func moveToPlan(id: String) {
        guard dayIndex(ofStop: id) != nil, let stop = take(id) else { return }
        toPlan.append(stop)
    }

    /// Two copies edited on different devices: the newer one wins, and stops
    /// only the older one has are kept unless either side removed them.
    public static func merged(_ a: Trip, _ b: Trip) -> Trip {
        let (winner, other) = a.updatedAt >= b.updatedAt ? (a, b) : (b, a)
        guard winner.deletedAt == nil else { return winner }
        var result = winner
        let removed = Set(a.removedStopIDs + b.removedStopIDs)
        result.removedStopIDs = removed.sorted()
        for index in result.days.indices {
            result.days[index].stops.removeAll { removed.contains($0.id) }
        }
        result.toPlan.removeAll { removed.contains($0.id) }
        var present = Set((result.stops + result.toPlan).map(\.id))
        for day in other.days {
            for stop in day.stops where !removed.contains(stop.id) && !present.contains(stop.id) {
                // A day only the older copy has is gone; its places wait.
                if let index = result.days.firstIndex(where: { $0.id == day.id }) {
                    result.days[index].stops.append(stop)
                } else {
                    result.toPlan.append(stop)
                }
                present.insert(stop.id)
            }
        }
        result.toPlan += other.toPlan.filter { !removed.contains($0.id) && !present.contains($0.id) }
        return result
    }
}

/// Places kept for some day, belonging to no trip (`trips/saved-places.json`).
public struct TripSavedPlaces: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var places: [TripStop] = []
    public var removedIDs: [String] = []
    public var updatedAt = Date.distantPast

    public init() {}

    public mutating func remove(id: String) {
        guard places.contains(where: { $0.id == id }) else { return }
        places.removeAll { $0.id == id }
        removedIDs.append(id)
    }

    /// Adds places not already saved; returns how many were new.
    @discardableResult
    public mutating func add(_ stops: [TripStop]) -> Int {
        var added = 0
        for stop in stops where !places.contains(where: { $0.isSamePlace(as: stop) }) {
            places.append(stop)
            added += 1
        }
        return added
    }

    public static func merged(_ a: TripSavedPlaces, _ b: TripSavedPlaces) -> TripSavedPlaces {
        let (winner, other) = a.updatedAt >= b.updatedAt ? (a, b) : (b, a)
        var result = winner
        let removed = Set(a.removedIDs + b.removedIDs)
        result.removedIDs = removed.sorted()
        result.places += other.places.filter { stop in !result.places.contains { $0.id == stop.id } }
        result.places.removeAll { removed.contains($0.id) }
        return result
    }
}

extension TripStop {
    /// The same spot under the same name, or practically on top of it.
    public func isSamePlace(as other: TripStop) -> Bool {
        let sameName = TripPlaceMatch.normalized(name) == TripPlaceMatch.normalized(other.name)
        guard let a = coordinate, let b = other.coordinate else { return sameName }
        let distance = a.distance(to: b)
        return distance < 40 || (sameName && distance < 300)
    }
}

/// Plain calendar-date arithmetic on `yyyy-MM-dd` strings.
public enum TripCalendar {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Noon UTC of the day; nil for anything that is not a real date.
    public static func noon(of day: String) -> Date? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count == 3, day.count == 10 else { return nil }
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == parts[2],
              calendar.component(.month, from: date) == parts[1]
        else { return nil }
        return date
    }

    public static func day(_ day: String, adding offset: Int) -> String? {
        guard let date = noon(of: day),
              let moved = calendar.date(byAdding: .day, value: offset, to: date) else { return nil }
        return string(moved, in: calendar)
    }

    public static func days(from: String, to: String) -> Int? {
        guard let start = noon(of: from), let end = noon(of: to) else { return nil }
        return calendar.dateComponents([.day], from: start, to: end).day
    }

    /// The `yyyy-MM-dd` a date falls on in the user's own calendar.
    public static func string(_ date: Date, in timeZone: TimeZone) -> String {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        return string(date, in: local)
    }

    private static func string(_ date: Date, in calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
