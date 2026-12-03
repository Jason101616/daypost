import Foundation

/// One stretch of a day: either between two stops, or a booked journey from a
/// transport stop to its end.
public struct TripLegPlan: Equatable, Identifiable, Sendable {
    /// Walking is assumed under this distance whatever the trip prefers.
    public static let alwaysWalk = 200.0
    /// Without a preference, longer legs are driven.
    public static let walkingLimit = 2_500.0

    public var fromStopID: String
    /// Equal to `fromStopID` for a booked journey.
    public var toStopID: String
    public var from: FootprintCoordinate
    public var to: FootprintCoordinate
    public var mode: TripLegMode
    /// The user picked the mode for this leg.
    public var isChosen: Bool

    public var id: String { "\(fromStopID)>\(toStopID)" }
    public var isBooked: Bool { fromStopID == toStopID }
    /// As the crow flies.
    public var directDistance: Double { from.distance(to: to) }

    public static func automaticMode(distance: Double, preferred: TripLegMode?) -> TripLegMode {
        if distance < alwaysWalk { return .walk }
        return preferred ?? (distance <= walkingLimit ? .walk : .drive)
    }
}

extension Trip {
    /// The legs of a day in order. Stops without a map location are skipped.
    public func legs(ofDay index: Int) -> [TripLegPlan] {
        guard days.indices.contains(index) else { return [] }
        var legs: [TripLegPlan] = []
        var previous: (id: String, end: FootprintCoordinate)?
        for stop in days[index].stops {
            guard let start = stop.coordinate else { continue }
            if let previous {
                let distance = previous.end.distance(to: start)
                legs.append(TripLegPlan(
                    fromStopID: previous.id, toStopID: stop.id, from: previous.end, to: start,
                    mode: stop.arriveBy ?? TripLegPlan.automaticMode(distance: distance, preferred: defaultMode),
                    isChosen: stop.arriveBy != nil
                ))
            }
            var end = start
            if stop.type == .transport, let arrival = stop.endCoordinate {
                legs.append(TripLegPlan(
                    fromStopID: stop.id, toStopID: stop.id, from: start, to: arrival,
                    mode: stop.transportMode ?? .flight, isChosen: true
                ))
                end = arrival
            }
            previous = (stop.id, end)
        }
        return legs
    }
}

/// Reorders one day to shorten it. The first stop stays first, booked
/// journeys and stops without a location keep their places, and a night's
/// stay stays last. Distances are straight lines.
public enum TripRouteOptimizer {
    public static let minimumPlaces = 3
    private static let exhaustiveLimit = 8

    public struct Result: Equatable, Sendable {
        public var stops: [TripStop]
        public var before: Double
        public var after: Double
        /// Worth offering: shorter by more than a rounding error.
        public var isShorter: Bool { after < before - max(50, before * 0.01) }
    }

    /// Nil with fewer than three mapped stops.
    public static func optimise(_ stops: [TripStop]) -> Result? {
        guard stops.filter({ $0.coordinate != nil }).count >= minimumPlaces else { return nil }
        var result = stops
        let movable = stops.indices.filter { index in
            let stop = stops[index]
            let isLastStay = stop.type == .stay && index == stops.count - 1
            return stop.coordinate != nil && stop.type != .transport && !isLastStay && index != 0
        }
        // Runs of neighbouring movable stops, each optimised between what holds still.
        var runs: [[Int]] = []
        for index in movable {
            if let last = runs.last?.last, last == index - 1 {
                runs[runs.count - 1].append(index)
            } else {
                runs.append([index])
            }
        }
        for run in runs where run.count > 1 {
            let start = result[..<run[0]].reversed().compactMap { $0.endCoordinate ?? $0.coordinate }.first
            let end = result[(run[run.count - 1] + 1)...].compactMap(\.coordinate).first
            let ordered = order(run.map { result[$0] }, from: start, to: end)
            for (slot, stop) in zip(run, ordered) { result[slot] = stop }
        }
        return Result(stops: result, before: length(stops), after: length(result))
    }

    static func length(_ stops: [TripStop]) -> Double {
        var total = 0.0
        var previous: FootprintCoordinate?
        for stop in stops {
            guard let start = stop.coordinate else { continue }
            if let previous { total += previous.distance(to: start) }
            previous = stop.type == .transport ? stop.endCoordinate ?? start : start
        }
        return total
    }

    private static func order(
        _ stops: [TripStop], from start: FootprintCoordinate?, to end: FootprintCoordinate?
    ) -> [TripStop] {
        func cost(_ candidate: [TripStop]) -> Double {
            var points = candidate.compactMap(\.coordinate)
            if let start { points.insert(start, at: 0) }
            if let end { points.append(end) }
            return zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        }
        var best = stops
        var bestCost = cost(stops)
        if stops.count <= exhaustiveLimit {
            var current = stops
            func permute(_ k: Int) {
                if k == current.count - 1 {
                    let value = cost(current)
                    if value < bestCost - 0.5 { (best, bestCost) = (current, value) }
                    return
                }
                for i in k..<current.count {
                    current.swapAt(k, i)
                    permute(k + 1)
                    current.swapAt(k, i)
                }
            }
            permute(0)
            return best
        }
        // Too many to try them all: keep reversing stretches while it helps.
        var improved = true
        while improved {
            improved = false
            for i in 0..<best.count - 1 {
                for j in (i + 1)..<best.count {
                    var candidate = best
                    candidate[i...j].reverse()
                    let value = cost(candidate)
                    if value < bestCost - 0.5 {
                        (best, bestCost) = (candidate, value)
                        improved = true
                    }
                }
            }
        }
        return best
    }
}
