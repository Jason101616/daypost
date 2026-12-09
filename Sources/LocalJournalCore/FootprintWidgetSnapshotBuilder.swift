import Foundation

/// Turns this device's fixes into a widget snapshot. The app runs it off the
/// main thread; the widget never does.
public enum FootprintWidgetSnapshotBuilder {
    static let trackLimit = 240
    static let placeLimit = 20

    /// `previous` lends today's base map and, on the same day and database,
    /// the six past days so they are read once a day rather than every minute.
    public static func snapshot(
        settings: FootprintRecordingSettings,
        needsAttention: Bool,
        database: FootprintPointDatabase?,
        ongoingStay: FootprintPoint? = nil,
        previous: FootprintWidgetSnapshot? = nil,
        rereadingWeek: Bool = false,
        timeZone: TimeZone = .current,
        now: Date = Date()
    ) -> FootprintWidgetSnapshot {
        let day = FootprintCalendar.dayString(for: now, in: timeZone)
        let interval = FootprintCalendar.interval(ofDay: day, in: timeZone)
            ?? DateInterval(start: now, duration: 86_400)
        var snapshot = FootprintWidgetSnapshot(
            updated: now, day: day, dayEnd: interval.end,
            isOn: settings.isOn, pausedUntil: settings.pausedUntil,
            quietStartMinute: settings.quietStartMinute, quietEndMinute: settings.quietEndMinute,
            needsAttention: needsAttention, source: settings.databaseName
        )
        let points = (try? database?.points(from: interval.start, to: interval.end)) ?? []
        // Parsed without the day files' 04:00 cut: a night is one stay here.
        let parsed = FootprintParser.parse(points + (ongoingStay.map { [$0] } ?? []))
        snapshot.points = points.count
        snapshot.distance = distance(parsed)
        snapshot.stays = parsed.stays.count
        snapshot.track = thin(parsed.trips.map {
            $0.drawnCoordinates.map { [$0.latitude, $0.longitude] }
        }.filter { $0.count >= 2 }, to: trackLimit)
        snapshot.places = parsed.stays.suffix(placeLimit).map {
            [$0.center.latitude, $0.center.longitude]
        }

        let sameSource = previous?.source == settings.databaseName
        let past: [FootprintWidgetSnapshot.Day]
        if !rereadingWeek, sameSource, let previous, previous.day == day, previous.week.count == 7 {
            past = Array(previous.week.dropLast())
        } else {
            past = pastDays(6, before: interval.start, database: database, timeZone: timeZone)
        }
        snapshot.week = past + [.init(date: day, distance: snapshot.distance)]
        if sameSource, previous?.day == day, let map = previous?.map, map.suits(snapshot.coordinates) {
            snapshot.map = map
        }
        return snapshot
    }

    private static func distance(_ result: FootprintParser.Result) -> Double {
        result.trips.filter { $0.source != .photo }.reduce(0) { $0 + $1.distance }
    }

    private static func pastDays(
        _ count: Int, before today: Date, database: FootprintPointDatabase?, timeZone: TimeZone
    ) -> [FootprintWidgetSnapshot.Day] {
        var days: [FootprintWidgetSnapshot.Day] = []
        var start = today
        for _ in 0..<count {
            let day = FootprintCalendar.dayString(for: start.addingTimeInterval(-3600), in: timeZone)
            guard let interval = FootprintCalendar.interval(ofDay: day, in: timeZone) else { break }
            let points = (try? database?.points(from: interval.start, to: interval.end)) ?? []
            days.insert(.init(date: day, distance: distance(FootprintParser.parse(points))), at: 0)
            start = interval.start
        }
        return days
    }

    /// Every n-th point, always keeping both ends of each route.
    static func thin(_ routes: [[[Double]]], to limit: Int) -> [[[Double]]] {
        let total = routes.reduce(0) { $0 + $1.count }
        guard total > limit else { return routes }
        let step = Int((Double(total) / Double(limit)).rounded(.up))
        return routes.suffix(limit / 2).map { route in
            var kept = stride(from: 0, to: route.count, by: step).map { route[$0] }
            if (route.count - 1) % step != 0, let end = route.last { kept.append(end) }
            return kept
        }
    }
}
