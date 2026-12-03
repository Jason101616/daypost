import Foundation

/// A planned trip laid against what the footprint saw on its dates. Read-only:
/// nothing here is saved, so it always follows the footprint as it is.
public struct TripActuals: Equatable, Sendable {
    /// A planned place counts as visited when a stay is this close.
    public static let visitRadius = 150.0

    public enum StopState: Equatable, Sendable {
        /// The stay that reached it.
        case visited(FootprintStay)
        /// Its day passed without a visit.
        case skipped
        /// The first place still to visit today.
        case next
        case planned
    }

    public struct Day: Equatable, Sendable {
        /// Index into the trip's days.
        public var index: Int
        public var date: String
        public var timeZone: String
        /// Stays near no planned place, in order of arrival.
        public var unplanned: [FootprintStay]
        /// What was walked and ridden, for the map.
        public var routes: [FootprintTrip]
        public var stays: [FootprintStay]
    }

    public var states: [String: StopState]
    /// Only the trip's days up to today.
    public var days: [Day]

    public init(states: [String: StopState] = [:], days: [Day] = []) {
        self.states = states
        self.days = days
    }

    public func state(of stopID: String) -> StopState { states[stopID] ?? .planned }

    public func isVisited(_ stopID: String) -> Bool {
        if case .visited = states[stopID] { return true }
        return false
    }

    /// How many of these stops were visited.
    public func visitedCount(of stops: [TripStop]) -> Int {
        stops.filter { isVisited($0.id) }.count
    }

    public func day(_ index: Int) -> Day? { days.first { $0.index == index } }

    /// The dates of a trip that can have a footprint by `today`.
    public static func dates(of trip: Trip, through today: String) -> [String] {
        trip.days.indices.compactMap { trip.date(ofDay: $0) }.filter { $0 <= today }
    }

    /// `footprints` holds the days read, keyed by date. A stop planned for one
    /// day and reached on another still counts as visited.
    public static func make(trip: Trip, footprints: [String: FootprintDay], today: String) -> TripActuals {
        let dates = dates(of: trip, through: today)
        let seen = dates.compactMap { date in footprints[date].flatMap { $0.deletedAt == nil ? $0 : nil } }
        var result = TripActuals()
        for (index, day) in trip.days.enumerated() {
            guard let date = trip.date(ofDay: index) else { continue }
            var foundNext = false
            for stop in day.stops {
                if let stay = visit(of: stop, in: seen, preferring: date) {
                    result.states[stop.id] = .visited(stay)
                } else if date < today {
                    result.states[stop.id] = .skipped
                } else if date == today, !foundNext {
                    result.states[stop.id] = .next
                    foundNext = true
                } else {
                    result.states[stop.id] = .planned
                }
            }
        }
        let planned = trip.stops.flatMap { [$0.coordinate, $0.endCoordinate].compactMap { $0 } }
        for (index, date) in dates.enumerated() {
            guard let footprint = footprints[date], footprint.deletedAt == nil else { continue }
            var unplanned: [FootprintStay] = []
            for stay in footprint.stays.sorted(by: { $0.arrival < $1.arrival }) {
                let isNear = { (other: FootprintCoordinate) in other.distance(to: stay.center) <= visitRadius }
                // A second stay at the same spot is not a second extra place.
                if planned.contains(where: isNear) || unplanned.contains(where: { isNear($0.center) }) { continue }
                unplanned.append(stay)
            }
            result.days.append(Day(
                index: index, date: date, timeZone: footprint.timeZone,
                unplanned: unplanned, routes: footprint.trips, stays: footprint.stays
            ))
        }
        return result
    }

    /// The stay that reached a stop: one on its own day if any, else the
    /// first on another trip day; among those, the longest.
    private static func visit(of stop: TripStop, in days: [FootprintDay], preferring date: String) -> FootprintStay? {
        guard let coordinate = stop.coordinate else { return nil }
        let ordered = days.filter { $0.date == date } + days.filter { $0.date != date }
        for day in ordered {
            let near = day.stays.filter { coordinate.distance(to: $0.center) <= visitRadius }
            if let longest = near.max(by: { $0.duration < $1.duration }) { return longest }
        }
        return nil
    }
}

extension Trip {
    /// Adds a place found in the footprint to a day, after the last stop that
    /// was reached before it.
    public mutating func addVisited(_ stop: TripStop, arrival: Date, toDay index: Int, actuals: TripActuals) {
        guard days.indices.contains(index) else { return }
        var stop = stop
        // A place already waiting in To Plan moves in, with its own name.
        if let coordinate = stop.coordinate,
           let waiting = toPlan.first(where: { $0.coordinate.map { $0.distance(to: coordinate) <= TripActuals.visitRadius } ?? false }) {
            toPlan.removeAll { $0.id == waiting.id }
            stop = waiting
        } else if room == 0 {
            return
        }
        let position = days[index].stops.lastIndex { planned in
            if case let .visited(stay) = actuals.state(of: planned.id) { return stay.arrival <= arrival }
            return false
        }.map { $0 + 1 } ?? 0
        days[index].stops.insert(stop, at: position)
    }
}
