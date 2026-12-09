import Foundation

/// Which city and country a patch of the map is in.
public struct FootprintRegion: Codable, Hashable, Sendable {
    public var city: String?
    public var country: String?

    public init(city: String? = nil, country: String? = nil) {
        self.city = city
        self.country = country
    }

    /// About 5 km cells: one lookup serves every stay nearby.
    public static func cell(for coordinate: FootprintCoordinate) -> String {
        String(
            format: "%.2f,%.2f",
            (coordinate.latitude * 20).rounded() / 20,
            (coordinate.longitude * 20).rounded() / 20
        )
    }
}

/// Looked-up regions, kept on this device. They can always be fetched again,
/// so they stay out of the synced journal.
public struct FootprintRegionCache: Sendable {
    public var url: URL

    public init(url: URL = FootprintPointDatabase.directory.appendingPathComponent("regions.json")) {
        self.url = url
    }

    public func load() -> [String: FootprintRegion] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: FootprintRegion].self, from: data)) ?? [:]
    }

    private static let writing = NSLock()

    /// Adds newly looked-up cells to what is saved. Several screens learn at
    /// once, so reading and writing happen together or names are lost.
    public func add(_ regions: [String: FootprintRegion]) {
        Self.writing.lock()
        defer { Self.writing.unlock() }
        save(load().merging(regions) { _, latest in latest })
    }

    public func save(_ regions: [String: FootprintRegion]) {
        guard let data = try? JSONEncoder().encode(regions) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}

public struct FootprintOverview: Equatable, Sendable {
    public struct Place: Codable, Equatable, Identifiable, Sendable {
        public var name: String
        /// The country, for a city.
        public var detail: String?
        /// Newest first.
        public var days: [String]
        public var time: TimeInterval

        public var id: String { name + "|" + (detail ?? "") }
    }

    public struct Unresolved: Codable, Equatable, Sendable {
        public var cell: String
        public var coordinate: FootprintCoordinate
    }

    public var dayCount = 0
    /// Recorded and imported routes only.
    public var distance = 0.0
    /// Photo-to-photo legs on days with no route, a guess.
    public var estimatedDistance = 0.0
    /// Most days first, then most time.
    public var cities: [Place] = []
    public var countries: [Place] = []
    /// Cells still to look up, most recently visited first.
    public var unresolved: [Unresolved] = []

    public init(_ all: [FootprintDay], regions: [String: FootprintRegion]) {
        let filled = all.filter { $0.deletedAt == nil && !$0.isEmpty }.sorted { $0.date > $1.date }
        dayCount = filled.count
        var cityTotals: [String: (place: Place, days: Set<String>)] = [:]
        var countryTotals: [String: (place: Place, days: Set<String>)] = [:]
        var missing = Set<String>()
        func add(_ totals: inout [String: (place: Place, days: Set<String>)], _ name: String, _ detail: String?, _ day: String, _ time: TimeInterval) {
            let key = name + "|" + (detail ?? "")
            var total = totals[key] ?? (Place(name: name, detail: detail, days: [], time: 0), [])
            total.place.time += time
            total.days.insert(day)
            totals[key] = total
        }
        for day in filled {
            distance += day.totalDistance
            if !day.hasMeasuredDistance { estimatedDistance += day.estimatedDistance }
            for stay in day.stays {
                let cell = FootprintRegion.cell(for: stay.center)
                guard let region = regions[cell] else {
                    if missing.insert(cell).inserted {
                        unresolved.append(Unresolved(cell: cell, coordinate: stay.center))
                    }
                    continue
                }
                // Open water and the like come back with an empty name.
                if let city = region.city, !city.isEmpty { add(&cityTotals, city, region.country, day.date, stay.duration) }
                if let country = region.country, !country.isEmpty { add(&countryTotals, country, nil, day.date, stay.duration) }
            }
        }
        func ranked(_ totals: [String: (place: Place, days: Set<String>)]) -> [Place] {
            totals.values.map { total in
                var place = total.place
                place.days = total.days.sorted(by: >)
                return place
            }
            .sorted { ($1.days.count, $1.time, $0.name) < ($0.days.count, $0.time, $1.name) }
        }
        cities = ranked(cityTotals)
        countries = ranked(countryTotals)
    }
}
