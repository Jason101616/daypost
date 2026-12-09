import Foundation

/// One page of the overview: everything, or one calendar year. Every number on
/// it comes from the same days as the places listed under it.
public struct FootprintPeriodCard: Codable, Equatable, Identifiable, Sendable {
    /// Nil for all time.
    public var year: String?
    public var dayCount: Int
    /// From recorded and imported routes only.
    public var distance: Double
    /// Photo-to-photo legs on days with no route; shown apart, as a guess.
    public var estimatedDistance: Double
    public var firstDay: String?
    /// Most days first.
    public var cities: [FootprintOverview.Place]
    public var countries: [FootprintOverview.Place]
    /// A few places to draw behind the card, busiest first.
    public var dots: [FootprintCoordinate]

    public var id: String { year ?? "all" }

    public static let dotLimit = 40

    /// The dots to frame: those around the busiest one. Fitting places on both
    /// sides of an ocean shows mostly ocean, with every pin at an edge.
    public static func focus(of dots: [FootprintCoordinate]) -> [FootprintCoordinate] {
        guard let first = dots.first else { return [] }
        return dots.filter { dot in
            let east = abs((dot.longitude - first.longitude).remainder(dividingBy: 360))
            return east <= 40 && abs(dot.latitude - first.latitude) <= 25
        }
    }

    /// - Parameter days: only the days of this period.
    init(year: String?, days: [FootprintDay], overview: FootprintOverview) {
        self.year = year
        dayCount = overview.dayCount
        distance = overview.distance
        estimatedDistance = overview.estimatedDistance
        cities = overview.cities
        countries = overview.countries
        var first: String?
        // About 10 km cells, so one town does not take every dot, each counted
        // once a day.
        var cells: [Int: (center: FootprintCoordinate, days: Int, last: String)] = [:]
        for day in days where day.deletedAt == nil && !day.isEmpty {
            if first.map({ day.date < $0 }) ?? true { first = day.date }
            for stay in day.stays where stay.center.isValid {
                let key = Int((stay.center.latitude * 10).rounded()) &* 100_000
                    &+ Int((stay.center.longitude * 10).rounded())
                if let cell = cells[key] {
                    if cell.last != day.date { cells[key] = (cell.center, cell.days + 1, day.date) }
                } else {
                    cells[key] = (stay.center, 1, day.date)
                }
            }
        }
        firstDay = first
        dots = cells.sorted { ($1.value.days, $0.key) < ($0.value.days, $1.key) }
            .prefix(Self.dotLimit).map(\.value.center)
    }
}

/// The whole overview, worked out once and kept, so it can be shown the moment
/// it is opened.
public struct FootprintOverviewSnapshot: Codable, Equatable, Sendable {
    /// All time first, then each year with anything saved, newest first.
    public var cards: [FootprintPeriodCard]
    /// Map cells without a name yet, most recently visited first.
    public var unresolved: [FootprintOverview.Unresolved]

    public init(_ all: [FootprintDay], regions: [String: FootprintRegion]) {
        let filled = all.filter { $0.deletedAt == nil && !$0.isEmpty }
        let years = Dictionary(grouping: filled) { String($0.date.prefix(4)) }
        let everything = FootprintOverview(filled, regions: regions)
        cards = [FootprintPeriodCard(year: nil, days: filled, overview: everything)]
        cards += years.keys.sorted(by: >).map { year in
            let days = years[year] ?? []
            return FootprintPeriodCard(year: year, days: days, overview: FootprintOverview(days, regions: regions))
        }
        unresolved = everything.unresolved
    }
}

/// The last snapshot, on this device only. It can always be rebuilt.
public struct FootprintOverviewSnapshotCache: Sendable {
    public var url: URL

    public init(journalRootURL: URL) {
        let name = FootprintPointDatabase.defaultURL(journalRootURL: journalRootURL)
            .deletingPathExtension().lastPathComponent
        url = FootprintPointDatabase.directory.appendingPathComponent(name + ".overview.json")
    }

    public init(url: URL) { self.url = url }

    public func load() -> FootprintOverviewSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FootprintOverviewSnapshot.self, from: data)
    }

    public func save(_ snapshot: FootprintOverviewSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
