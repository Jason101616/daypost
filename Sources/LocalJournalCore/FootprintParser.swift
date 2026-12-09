import Foundation

/// Deterministic, on-device conversion of location fixes into stays and
/// trips. No network, no model: the same points always give the same days.
public enum FootprintParser {
    public struct Configuration: Sendable {
        public var maximumAccuracy: Double = 150
        /// Faster than any airliner; anything above is a bad fix.
        public var maximumSpeed: Double = 330
        public var stayRadius: Double = 120
        /// Poor fixes scatter widely around a still device: a fix counts as
        /// "here" within this many times its own accuracy, up to the limit.
        public var jitterReach: Double = 2.5
        public var jitterLimit: Double = 300
        /// Fixes worse than this are not used to measure a route.
        public var routeAccuracy: Double = 100
        public var minimumStay: TimeInterval = 6 * 60
        /// A shorter stop is kept when a photo was taken during it.
        public var minimumPhotoStay: TimeInterval = 3 * 60
        public var mergeDistance: Double = 150
        public var mergeGap: TimeInterval = 10 * 60
        public var photoCalibrationLimit: TimeInterval = 30 * 60
        public var photoClusterRadius: Double = 200
        public var photoClusterGap: TimeInterval = 6 * 3600
        public var minimumTripDistance: Double = 150
        /// Fixes farther apart than this are not joined: nothing is known
        /// about the way between them, so it is neither drawn nor counted.
        public var connectDistance: Double = 500
        public var simplificationTolerance: Double = 10

        public init() {}
    }

    public struct Result: Equatable, Sendable {
        public var stays: [FootprintStay]
        public var trips: [FootprintTrip]
    }

    // MARK: Entry points

    /// Parses fixes into logical days. `knownStays` are source-reported
    /// visits (Core Location visits); they win over detected stays that
    /// overlap them.
    public static func days(
        from points: [FootprintPoint],
        knownStays: [FootprintStay] = [],
        timeZone: TimeZone,
        configuration: Configuration = .init(),
        now: Date = Date()
    ) -> [FootprintDay] {
        let result = parse(points, knownStays: knownStays, configuration: configuration)
        return assemble(
            stays: result.stays,
            trips: result.trips,
            timeZone: { _ in timeZone },
            now: now
        )
    }

    public static func parse(
        _ points: [FootprintPoint],
        knownStays: [FootprintStay] = [],
        configuration: Configuration = .init()
    ) -> Result {
        let cleaned = clean(points, configuration: configuration)
        let photos = cleaned.filter { $0.source == .photo }
        let track = cleaned.filter { $0.source != .photo }

        var stays: [FootprintStay]
        if track.isEmpty {
            stays = photoStays(photos, configuration: configuration)
        } else {
            stays = trackStays(track, photos: photos, configuration: configuration)
            stays = merge(stays, track: track, configuration: configuration)
        }
        for known in knownStays where known.duration >= configuration.minimumStay {
            if !stays.contains(where: { overlaps($0, known) }) {
                stays.append(known)
            }
        }
        stays.sort { $0.arrival < $1.arrival }

        if !track.isEmpty {
            stays = calibrate(stays, with: photos, configuration: configuration)
            // Photos taken while nothing else was recording fill the gap.
            let uncovered = photos.filter { photo in
                !stays.contains { $0.arrival <= photo.time && photo.time <= $0.departure }
                    && !hasFix(near: photo.time, in: track, within: 30 * 60)
            }
            stays += photoStays(uncovered, configuration: configuration)
            stays.sort { $0.arrival < $1.arrival }
        }

        let trips = trips(between: stays, points: track.isEmpty ? photos : track, configuration: configuration)
        return Result(stays: stays, trips: trips)
    }

    /// Splits stays at the 04:00 boundary and files each trip under the day
    /// it started in.
    public static func assemble(
        stays: [FootprintStay],
        trips: [FootprintTrip],
        timeZone: (Date) -> TimeZone,
        now: Date = Date()
    ) -> [FootprintDay] {
        var days: [String: FootprintDay] = [:]
        func append(_ date: Date, _ zone: TimeZone, _ change: (inout FootprintDay) -> Void) {
            let key = FootprintCalendar.recordDayString(for: date, in: zone)
            var day = days[key] ?? FootprintDay(date: key, timeZone: zone.identifier, updatedAt: now)
            change(&day)
            days[key] = day
        }

        for stay in stays where stay.departure >= stay.arrival {
            let zone = timeZone(stay.arrival)
            var piece = stay
            var guardCount = 0
            while let interval = FootprintCalendar.recordInterval(
                ofDay: FootprintCalendar.recordDayString(for: piece.arrival, in: zone), in: zone
            ), piece.departure > interval.end, guardCount < 62 {
                guardCount += 1
                var head = piece
                head.departure = interval.end
                head.continuesToNextDay = true
                append(head.arrival, zone) { $0.stays.append(head) }
                piece.arrival = interval.end
                piece.continuesFromPreviousDay = true
                piece.unadjustedArrival = nil
                piece.photoCount = 0
                piece.id = FootprintStay.makeID(arrival: piece.arrival, center: piece.center)
            }
            // A sliver left just after the boundary is not worth a day.
            if piece.continuesFromPreviousDay, piece.duration < 60 { continue }
            append(piece.arrival, zone) { $0.stays.append(piece) }
        }
        for trip in trips {
            append(trip.start, timeZone(trip.start)) { $0.trips.append(trip) }
        }
        return days.values
            .map { day in
                var day = day
                day.stays.sort { $0.arrival < $1.arrival }
                day.trips.sort { $0.start < $1.start }
                return day
            }
            .sorted { $0.date < $1.date }
    }

    // MARK: Cleaning

    static func clean(_ points: [FootprintPoint], configuration: Configuration) -> [FootprintPoint] {
        let sorted = points
            .filter { point in
                point.coordinate.isValid
                    && (point.horizontalAccuracy.map { $0 >= 0 && $0 <= configuration.maximumAccuracy } ?? true)
            }
            .sorted { $0.time < $1.time }
        var result: [FootprintPoint] = []
        var lastTrackFix: FootprintPoint?
        for point in sorted {
            if point.source == .photo {
                result.append(point)
                continue
            }
            if let last = lastTrackFix {
                let seconds = point.time.timeIntervalSince(last.time)
                if seconds < 1 { continue }
                if last.coordinate.distance(to: point.coordinate) / seconds > configuration.maximumSpeed {
                    continue
                }
            }
            lastTrackFix = point
            result.append(point)
        }
        return result
    }

    // MARK: Stays

    private static func trackStays(
        _ track: [FootprintPoint],
        photos: [FootprintPoint],
        configuration: Configuration
    ) -> [FootprintStay] {
        var stays: [FootprintStay] = []
        var start = 0
        while start < track.count {
            var latitudeSum = 0.0, longitudeSum = 0.0, weightSum = 0.0
            var center = track[start].coordinate
            var end = start
            func isHere(_ point: FootprintPoint) -> Bool {
                center.distance(to: point.coordinate) <= max(
                    configuration.stayRadius,
                    min((point.horizontalAccuracy ?? 0) * configuration.jitterReach, configuration.jitterLimit)
                )
            }
            while end < track.count {
                if !isHere(track[end]) {
                    // A stray fix or three that comes straight back is drift.
                    guard end > start, let back = (end + 1..<min(end + 4, track.count)).first(where: { isHere(track[$0]) }),
                          track[back].time.timeIntervalSince(track[end - 1].time) <= 5 * 60 else { break }
                    end = back
                }
                let weight = 1 / pow(max(5, track[end].horizontalAccuracy ?? 30), 2)
                latitudeSum += track[end].coordinate.latitude * weight
                longitudeSum += track[end].coordinate.longitude * weight
                weightSum += weight
                center = FootprintCoordinate(latitude: latitudeSum / weightSum, longitude: longitudeSum / weightSum)
                end += 1
            }
            let last = track[end - 1]
            var departure = last.time
            if end < track.count {
                // A long silence followed by a nearby fix means the device was
                // asleep here, not travelling the whole time.
                let gap = track[end].time.timeIntervalSince(last.time)
                let distance = center.distance(to: track[end].coordinate)
                if gap >= 30 * 60, distance / gap < 0.5 {
                    departure = track[end].time.addingTimeInterval(-distance / 1.4)
                }
            }
            let arrival = track[start].time
            let duration = departure.timeIntervalSince(arrival)
            let hasPhoto = photos.contains {
                $0.time >= arrival && $0.time <= departure
                    && center.distance(to: $0.coordinate) <= configuration.stayRadius
            }
            if duration >= configuration.minimumStay
                || (hasPhoto && duration >= configuration.minimumPhotoStay) {
                let members = track[start..<end]
                let spread = members.map { center.distance(to: $0.coordinate) }.sorted()
                stays.append(FootprintStay(
                    arrival: arrival,
                    departure: departure,
                    center: center,
                    radius: max(30, spread.isEmpty ? 30 : spread[spread.count * 9 / 10]),
                    source: members.map(\.source).max() ?? .file,
                    pointCount: members.count
                ))
                start = end
            } else {
                start += 1
            }
        }
        return stays
    }

    private static func merge(
        _ stays: [FootprintStay],
        track: [FootprintPoint],
        configuration: Configuration
    ) -> [FootprintStay] {
        var result: [FootprintStay] = []
        for stay in stays {
            guard var last = result.last,
                  stay.arrival.timeIntervalSince(last.departure) < configuration.mergeGap,
                  last.center.distance(to: stay.center) < configuration.mergeDistance,
                  !track.contains(where: {
                      $0.time > last.departure && $0.time < stay.arrival
                          && last.center.distance(to: $0.coordinate) > configuration.mergeDistance * 2
                  })
            else {
                result.append(stay)
                continue
            }
            last.departure = stay.departure
            last.pointCount += stay.pointCount
            last.radius = max(last.radius, stay.radius)
            result[result.count - 1] = last
        }
        return result
    }

    /// Photos alone: each run of pictures taken in one spot is a place seen.
    private static func photoStays(
        _ photos: [FootprintPoint],
        configuration: Configuration
    ) -> [FootprintStay] {
        var clusters: [[FootprintPoint]] = []
        for photo in photos {
            if let cluster = clusters.last, let last = cluster.last,
               photo.time.timeIntervalSince(last.time) <= configuration.photoClusterGap,
               centroid(cluster).distance(to: photo.coordinate) <= configuration.photoClusterRadius {
                clusters[clusters.count - 1].append(photo)
            } else {
                clusters.append([photo])
            }
        }
        return clusters.compactMap { cluster in
            guard let first = cluster.first, let last = cluster.last else { return nil }
            let center = centroid(cluster)
            return FootprintStay(
                arrival: first.time,
                departure: last.time,
                center: center,
                radius: max(30, cluster.map { center.distance(to: $0.coordinate) }.max() ?? 30),
                source: .photo,
                photoCount: cluster.count,
                pointCount: cluster.count
            )
        }
    }

    private static func calibrate(
        _ stays: [FootprintStay],
        with photos: [FootprintPoint],
        configuration: Configuration
    ) -> [FootprintStay] {
        var result = stays
        for index in result.indices {
            var stay = result[index]
            let reach = max(stay.radius, configuration.stayRadius) + 50
            let nearby = photos.filter { stay.center.distance(to: $0.coordinate) <= reach }
            let previousDeparture = index > 0 ? result[index - 1].departure : .distantPast
            let earliest = max(
                previousDeparture,
                stay.arrival.addingTimeInterval(-configuration.photoCalibrationLimit)
            )
            if let first = nearby.first(where: { $0.time >= earliest && $0.time < stay.arrival }) {
                stay.unadjustedArrival = stay.arrival
                stay.arrival = first.time
                stay.id = FootprintStay.makeID(arrival: stay.unadjustedArrival ?? stay.arrival, center: stay.center)
            }
            stay.photoCount = nearby.filter { $0.time >= stay.arrival && $0.time <= stay.departure }.count
            result[index] = stay
        }
        return result
    }

    private static func overlaps(_ lhs: FootprintStay, _ rhs: FootprintStay) -> Bool {
        lhs.arrival < rhs.departure && rhs.arrival < lhs.departure
    }

    private static func hasFix(near time: Date, in track: [FootprintPoint], within window: TimeInterval) -> Bool {
        var low = 0, high = track.count
        while low < high {
            let middle = (low + high) / 2
            if track[middle].time < time.addingTimeInterval(-window) { low = middle + 1 } else { high = middle }
        }
        return low < track.count && track[low].time <= time.addingTimeInterval(window)
    }

    private static func centroid(_ points: [FootprintPoint]) -> FootprintCoordinate {
        let count = Double(max(1, points.count))
        return FootprintCoordinate(
            latitude: points.reduce(0) { $0 + $1.coordinate.latitude } / count,
            longitude: points.reduce(0) { $0 + $1.coordinate.longitude } / count
        )
    }

    // MARK: Trips

    private static func trips(
        between stays: [FootprintStay],
        points: [FootprintPoint],
        configuration: Configuration
    ) -> [FootprintTrip] {
        var result: [FootprintTrip] = []
        var index = 0
        /// Fixes strictly inside `(after, before)`; both bounds only advance.
        func fixes(after: Date, before: Date) -> [FootprintPoint] {
            while index < points.count, points[index].time <= after { index += 1 }
            var inside: [FootprintPoint] = []
            var cursor = index
            while cursor < points.count, points[cursor].time < before {
                inside.append(points[cursor])
                cursor += 1
            }
            return inside
        }
        func add(_ samples: [FootprintPoint]) {
            var run: [FootprintPoint] = []
            for sample in samples {
                if let last = run.last,
                   last.coordinate.distance(to: sample.coordinate) > configuration.connectDistance {
                    result += segments(run, configuration: configuration)
                    run = []
                }
                run.append(sample)
            }
            result += segments(run, configuration: configuration)
        }
        func anchor(_ stay: FootprintStay, at time: Date) -> FootprintPoint {
            FootprintPoint(
                time: time,
                latitude: stay.center.latitude,
                longitude: stay.center.longitude,
                source: stay.source
            )
        }

        guard let first = stays.first, let last = stays.last else {
            add(points)
            return result
        }
        add(fixes(after: .distantPast, before: first.arrival) + [anchor(first, at: first.arrival)])
        for (from, to) in zip(stays, stays.dropFirst()) where to.arrival > from.departure {
            add([anchor(from, at: from.departure)]
                + fixes(after: from.departure, before: to.arrival)
                + [anchor(to, at: to.arrival)])
        }
        add([anchor(last, at: last.departure)] + fixes(after: last.departure, before: .distantFuture))
        return result
    }

    /// One journey between two stays, split where walking turns into riding
    /// (or back) for more than two minutes.
    private static func segments(
        _ samples: [FootprintPoint],
        configuration: Configuration
    ) -> [FootprintTrip] {
        guard samples.count >= 2, pathLength(samples) >= configuration.minimumTripDistance else { return [] }
        var runs: [(fast: Bool, start: Int, end: Int)] = []
        for index in 1..<samples.count {
            let seconds = max(1, samples[index].time.timeIntervalSince(samples[index - 1].time))
            let fast = samples[index - 1].coordinate.distance(to: samples[index].coordinate) / seconds > 3
            if let run = runs.last, run.fast == fast {
                runs[runs.count - 1].end = index
            } else {
                runs.append((fast, index - 1, index))
            }
        }
        // Absorb brief changes (traffic lights, a sprint) into their neighbour.
        var merged: [(fast: Bool, start: Int, end: Int)] = []
        for run in runs {
            let length = samples[run.end].time.timeIntervalSince(samples[run.start].time)
            if let previous = merged.last, previous.fast == run.fast || length < 120 {
                merged[merged.count - 1].end = run.end
            } else if let previous = merged.last,
                      samples[previous.end].time.timeIntervalSince(samples[previous.start].time) < 120 {
                merged[merged.count - 1] = (run.fast, previous.start, run.end)
            } else {
                merged.append(run)
            }
        }
        return merged.compactMap { run in
            let slice = Array(samples[run.start...run.end])
            return trip(slice, configuration: configuration)
        }
    }

    private static func trip(_ all: [FootprintPoint], configuration: Configuration) -> FootprintTrip? {
        let samples = all.filter { ($0.horizontalAccuracy ?? 0) <= configuration.routeAccuracy }
        guard let first = samples.first, let last = samples.last, samples.count >= 2 else { return nil }
        // Drift adds up to any length without ever getting anywhere.
        let accuracies = samples.compactMap(\.horizontalAccuracy).sorted()
        let typical = accuracies.isEmpty ? 0 : accuracies[accuracies.count / 2]
        let reach = samples.map { first.coordinate.distance(to: $0.coordinate) }.max() ?? 0
        guard reach >= max(configuration.minimumTripDistance, typical * 4) else { return nil }
        let distance = pathLength(samples)
        guard distance >= configuration.minimumTripDistance else { return nil }
        let (mode, confidence) = inferMode(samples, distance: distance)
        let path = simplify(samples.map(\.coordinate), tolerance: configuration.simplificationTolerance)
        return FootprintTrip(
            start: first.time,
            end: last.time,
            from: first.coordinate,
            to: last.coordinate,
            mode: mode,
            confidence: confidence,
            distance: distance,
            path: path.map { [rounded($0.latitude), rounded($0.longitude)] },
            source: samples.map(\.source).max() ?? .file
        )
    }

    static func inferMode(
        _ samples: [FootprintPoint],
        distance: Double
    ) -> (FootprintTransportMode, Double) {
        guard let first = samples.first, let last = samples.last else { return (.unknown, 0) }
        let seconds = max(1, last.time.timeIntervalSince(first.time))
        let mean = distance / seconds
        // High-speed rail runs at up to 97 m/s, so only a long way covered
        // faster than that is by air.
        let airborne = distance >= FootprintTrip.shortestFlight
        if airborne, mean > FootprintTrip.fastestOnLand { return (.flight, 0.8) }
        var speeds: [Double] = []
        for (a, b) in zip(samples, samples.dropFirst()) {
            let dt = b.time.timeIntervalSince(a.time)
            if dt >= 1, dt <= 180 { speeds.append(a.coordinate.distance(to: b.coordinate) / dt) }
        }
        // Too sparse to judge: only the average is known, and it undersells
        // anything that stopped on the way.
        guard speeds.count >= 4 else {
            if airborne, mean > FootprintTrip.fastestOnLand { return (.flight, 0.6) }
            if mean > 4 { return (.car, 0.3) }
            if mean >= 0.5, distance < 3_000 { return (.walk, 0.35) }
            return (.unknown, 0.2)
        }
        speeds.sort()
        let median = speeds[speeds.count / 2]
        let p90 = speeds[min(speeds.count - 1, speeds.count * 9 / 10)]
        let stopped = Double(speeds.filter { $0 < 0.5 }.count) / Double(speeds.count)
        if median < 2.2, p90 < 3.2 { return (.walk, 0.85) }
        if median < 4.5, p90 < 6 { return (.run, 0.45) }
        if median < 8, p90 < 10 { return (.cycle, 0.45) }
        if airborne, median > FootprintTrip.fastestOnLand { return (.flight, 0.7) }
        if median > 55 { return (.train, 0.6) }
        if median > 20, stopped < 0.05, p90 / median < 1.4 { return (.train, 0.45) }
        return (.car, 0.65)
    }

    private static func pathLength(_ samples: [FootprintPoint]) -> Double {
        zip(samples, samples.dropFirst()).reduce(0) { $0 + $1.0.coordinate.distance(to: $1.1.coordinate) }
    }

    private static func rounded(_ value: Double) -> Double { (value * 100_000).rounded() / 100_000 }

    /// Douglas–Peucker on a local flat projection.
    static func simplify(_ points: [FootprintCoordinate], tolerance: Double) -> [FootprintCoordinate] {
        guard points.count > 2 else { return points }
        let scale = cos(points[0].latitude * .pi / 180)
        let flat = points.map { (x: $0.longitude * 111_320 * scale, y: $0.latitude * 110_540) }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (low, high) = stack.popLast() {
            guard high - low > 1 else { continue }
            let a = flat[low], b = flat[high]
            let dx = b.x - a.x, dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            var worst = 0.0, worstIndex = low
            for index in (low + 1)..<high {
                let p = flat[index]
                let t = lengthSquared > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared)) : 0
                let distance = hypot(p.x - a.x - t * dx, p.y - a.y - t * dy)
                if distance > worst { worst = distance; worstIndex = index }
            }
            if worst > tolerance {
                keep[worstIndex] = true
                stack.append((low, worstIndex))
                stack.append((worstIndex, high))
            }
        }
        return zip(points, keep).compactMap { $1 ? $0 : nil }
    }
}
