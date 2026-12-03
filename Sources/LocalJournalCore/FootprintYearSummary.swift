import Foundation

// MARK: Nights

extension FootprintDay {
    /// Stays that look like a night's sleep: ones that run across the 04:00
    /// boundary, cover most of the small hours, or end the day late.
    public var nightStays: [FootprintStay] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? .current
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let noon = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)),
              let midnight = calendar.date(byAdding: .hour, value: 12, to: noon)
        else { return [] }
        // The small hours at both ends of this logical day.
        let nights = [midnight.addingTimeInterval(-86_400), midnight].map {
            DateInterval(start: $0, duration: 6 * 3600)
        }
        let last = stays.max { $0.arrival < $1.arrival }?.id
        return stays.filter { stay in
            if stay.continuesFromPreviousDay || stay.continuesToNextDay { return true }
            guard stay.departure >= stay.arrival else { return false }
            let span = DateInterval(start: stay.arrival, end: stay.departure)
            if nights.contains(where: { ($0.intersection(with: span)?.duration ?? 0) >= 2 * 3600 }) { return true }
            let hour = calendar.component(.hour, from: stay.arrival)
            return stay.id == last && (hour >= 21 || hour < FootprintCalendar.boundaryHour)
        }
    }
}

/// Spots grouped within a radius of the first one seen there.
struct FootprintSpotClusters {
    struct Spot {
        var center: FootprintCoordinate
        var stay: FootprintStay
        var days: Set<String>
        var time: TimeInterval
    }

    private(set) var spots: [Spot] = []
    /// Spot indices by a grid a few hundred metres wide.
    private var grid: [Int: [Int]] = [:]
    let radius: Double

    init(radius: Double) { self.radius = radius }

    private static func row(_ latitude: Double) -> Int { Int((latitude * 200).rounded(.down)) }

    mutating func add(_ stay: FootprintStay, day: String) {
        let row = Self.row(stay.center.latitude)
        let near = (row - 1...row + 1).flatMap { grid[$0] ?? [] }
        let found = near.filter { spots[$0].center.distance(to: stay.center) <= radius }
            .min { spots[$0].center.distance(to: stay.center) < spots[$1].center.distance(to: stay.center) }
        if let found {
            spots[found].days.insert(day)
            spots[found].time += stay.duration
            if stay.duration > spots[found].stay.duration { spots[found].stay = stay }
        } else {
            grid[row, default: []].append(spots.count)
            spots.append(Spot(center: stay.center, stay: stay, days: [day], time: stay.duration))
        }
    }

    /// Most days first, then most time.
    var ranked: [Spot] {
        spots.sorted { ($0.days.count, $0.time, $1.center.latitude) > ($1.days.count, $1.time, $0.center.latitude) }
    }
}

public enum FootprintHome {
    /// Nights at one spot before it is read as home.
    public static let nightsNeeded = 3

    /// A place the user called home wins; otherwise the spot slept at on the
    /// most nights. Nil when neither is known.
    public static func find(
        days: [FootprintDay],
        frequentPlaces: [FootprintFrequentPlace],
        names: [JournalLocationName]
    ) -> FootprintCoordinate? {
        if let marked = frequentPlaces.first(where: { isHomeName($0.name) }) { return marked.coordinate }
        let named = names.compactMap { record -> FootprintCoordinate? in
            guard isHomeName(record.name), let parsed = FootprintPlaceNames.parse(record.clusterKey) else { return nil }
            return parsed.coordinate
        }
        if let first = named.first { return first }
        var clusters = FootprintSpotClusters(radius: 200)
        for day in days where day.deletedAt == nil {
            for stay in day.nightStays { clusters.add(stay, day: day.date) }
        }
        guard let top = clusters.ranked.first, top.days.count >= nightsNeeded else { return nil }
        return top.center
    }

    static func isHomeName(_ name: String) -> Bool {
        ["home", "家", "家里"].contains(name.trimmingCharacters(in: .whitespaces).lowercased())
    }
}

// MARK: Year

/// One calendar year of footprint, from saved days only. Distance is the
/// measured routes; gaps and photo-to-photo lines add nothing.
public struct FootprintYearSummary: Equatable, Sendable {
    public struct DayDistance: Equatable, Sendable {
        public var date: String
        public var distance: Double
        public var places: Int
    }

    public struct Month: Equatable, Identifiable, Sendable {
        /// 1…12.
        public var month: Int
        public var days: Int
        public var distance: Double
        public var id: Int { month }
    }

    public struct Farthest: Equatable, Sendable {
        public var date: String
        public var coordinate: FootprintCoordinate
        /// Metres in a straight line from home.
        public var distance: Double
        /// What the place is called, when a stay there has a name.
        public var name: String?
        public var city: String?
    }

    public struct Spot: Equatable, Sendable {
        public var name: String?
        public var city: String?
        public var coordinate: FootprintCoordinate
        public var days: Int
        public var time: TimeInterval
    }

    public struct Trip: Equatable, Sendable {
        public var date: String
        public var start: Date
        public var mode: FootprintTransportMode
        public var distance: Double
        public var timeZone: String
    }

    public var year: String
    public var dayCount = 0
    /// Days of the year that have happened so far.
    public var daysElapsed = 0
    public var isCurrentYear = false
    public var distance = 0.0
    public var movingDuration: TimeInterval = 0
    /// Days known from photos alone, which add no distance.
    public var photoOnlyDays = 0
    public var firstDay: String?
    public var lastDay: String?
    /// The footprint starts inside this year, so the year is partial and
    /// everything in it is new.
    public var isFirstRecordedYear = false
    public var cities: [FootprintOverview.Place] = []
    public var countries: [FootprintOverview.Place] = []
    /// Not seen in any earlier year of the footprint.
    public var newCities: [String] = []
    public var newCountries: [String] = []
    /// Areas of this year or earlier that have no name yet, so the city and
    /// "new" counts may still change.
    public var unnamedAreas = 0
    public var longestDay: DayDistance?
    public var hasHome = false
    public var farthest: Farthest?
    /// The place with the most days, home aside.
    public var mostVisited: Spot?
    /// Always twelve, January first.
    public var months: [Month] = []
    public var busiestMonth: Month?
    public var firstTrip: Trip?
    public var lastTrip: Trip?
    public var tripCount = 0
    /// Measured routes of the year, thinned for drawing.
    public var lines: [[FootprintCoordinate]] = []
    public var places: [FootprintCoordinate] = []

    public var isEmpty: Bool { dayCount == 0 }
    /// A place closer to home than this is not "away".
    static let homeRadius = 300.0

    /// Years that have at least one saved day, oldest first.
    public static func years(in days: [FootprintDay]) -> [String] {
        Set(days.filter { $0.deletedAt == nil && !$0.isEmpty }.map { String($0.date.prefix(4)) }).sorted()
    }

    public init(
        year: String,
        days all: [FootprintDay],
        regions: [String: FootprintRegion],
        frequentPlaces: [FootprintFrequentPlace] = [],
        names: [JournalLocationName] = [],
        today: String = FootprintCalendar.dayString(for: Date(), in: .current)
    ) {
        self.year = year
        let filled = all.filter { $0.deletedAt == nil && !$0.isEmpty }.sorted { $0.date < $1.date }
        let days = filled.filter { $0.date.hasPrefix(year + "-") }
        let earlier = filled.filter { $0.date < year + "-01-01" }
        dayCount = days.count
        firstDay = days.first?.date
        lastDay = days.last?.date
        isFirstRecordedYear = !days.isEmpty && earlier.isEmpty
        isCurrentYear = today.hasPrefix(year + "-")
        daysElapsed = Self.daysElapsed(year: year, today: today)

        let overview = FootprintOverview(days, regions: regions)
        cities = overview.cities
        countries = overview.countries
        let before = FootprintOverview(earlier, regions: regions)
        let knownCities = Set(before.cities.map(\.id))
        let knownCountries = Set(before.countries.map(\.id))
        newCities = cities.filter { !knownCities.contains($0.id) }.map(\.name)
        newCountries = countries.filter { !knownCountries.contains($0.id) }.map(\.name)
        unnamedAreas = Set(overview.unresolved.map(\.cell) + before.unresolved.map(\.cell)).count

        var byMonth = (1...12).map { Month(month: $0, days: 0, distance: 0) }
        for day in days {
            let measured = day.totalDistance
            distance += measured
            movingDuration += day.movingDuration
            if !day.hasMeasuredDistance { photoOnlyDays += 1 }
            if measured > 0, measured > (longestDay?.distance ?? 0) {
                longestDay = DayDistance(date: day.date, distance: measured, places: day.stays.count)
            }
            if let month = Int(day.date.dropFirst(5).prefix(2)), (1...12).contains(month) {
                byMonth[month - 1].days += 1
                byMonth[month - 1].distance += measured
            }
            for trip in day.trips.sorted(by: { $0.start < $1.start }) where trip.source != .photo {
                let item = Trip(date: day.date, start: trip.start, mode: trip.mode, distance: trip.distance, timeZone: day.timeZone)
                tripCount += 1
                if firstTrip.map({ item.start < $0.start }) ?? true { firstTrip = item }
                if lastTrip.map({ item.start > $0.start }) ?? true { lastTrip = item }
                lines.append(FootprintPath.thinned(trip.drawnCoordinates, to: 48))
            }
        }
        months = byMonth
        busiestMonth = byMonth.filter { $0.days > 0 }
            .max { ($0.distance, $0.days) < ($1.distance, $1.days) }
        lines = lines.filter { $0.count >= 2 }

        // Home is judged on this year, falling back to everything saved.
        let home = FootprintHome.find(days: days, frequentPlaces: frequentPlaces, names: names)
            ?? FootprintHome.find(days: filled, frequentPlaces: frequentPlaces, names: names)
        hasHome = home != nil

        var clusters = FootprintSpotClusters(radius: FootprintPlaceNames.reuseRadius * 2)
        var seen = Set<String>()
        for day in days {
            for stay in day.stays {
                if home.map({ $0.distance(to: stay.center) > Self.homeRadius }) ?? true {
                    clusters.add(stay, day: day.date)
                }
                if seen.insert(String(format: "%.3f,%.3f", stay.center.latitude, stay.center.longitude)).inserted {
                    places.append(stay.center)
                }
            }
        }
        if let top = clusters.ranked.first, top.days.count >= 2 {
            mostVisited = Spot(
                name: FootprintPlaceNames.title(for: top.stay, in: names),
                city: regions[FootprintRegion.cell(for: top.center)]?.city,
                coordinate: top.center, days: top.days.count, time: top.time
            )
        }

        if let home {
            var best: (distance: Double, date: String, coordinate: FootprintCoordinate, stay: FootprintStay?)?
            func consider(_ coordinate: FootprintCoordinate, _ date: String, _ stay: FootprintStay?) {
                let away = home.distance(to: coordinate)
                // A stay wins a tie with the route that arrived there.
                if away > (best?.distance ?? Self.homeRadius) || (stay != nil && away >= (best?.distance ?? .infinity) - 1) {
                    best = (away, date, coordinate, stay)
                }
            }
            for day in days {
                for trip in day.trips where trip.source != .photo {
                    for point in trip.drawnCoordinates { consider(point, day.date, nil) }
                }
                for stay in day.stays { consider(stay.center, day.date, stay) }
            }
            farthest = best.map { found in
                Farthest(
                    date: found.date, coordinate: found.coordinate, distance: found.distance,
                    name: found.stay.flatMap { FootprintPlaceNames.title(for: $0, in: names) },
                    city: regions[FootprintRegion.cell(for: found.coordinate)]?.city
                )
            }
        }
    }

    static func daysElapsed(year: String, today: String) -> Int {
        guard let number = Int(year) else { return 0 }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let start = calendar.date(from: DateComponents(year: number, month: 1, day: 1)),
              let end = calendar.date(from: DateComponents(year: number + 1, month: 1, day: 1))
        else { return 0 }
        let parts = today.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let now = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else { return 0 }
        if now < start { return 0 }
        let last = min(now.addingTimeInterval(86_400), end)
        return Int((last.timeIntervalSince(start) / 86_400).rounded())
    }
}
