import Foundation

/// Writes footprints out as GPX or CSV, and reads the same CSV back.
public enum FootprintExport {
    public enum Format: String, Sendable, CaseIterable {
        case gpx, csv
    }

    /// This device's fixes where it has them; otherwise the saved day's
    /// places and routes, with route times spread evenly by distance.
    public static func points(
        dates: [String],
        store: FootprintStore,
        database: FootprintPointDatabase?
    ) throws -> [FootprintPoint] {
        var result: [FootprintPoint] = []
        for date in dates.sorted() {
            try Task.checkCancellation()
            guard let day = try store.day(date) else { continue }
            let zone = TimeZone(identifier: day.timeZone) ?? .current
            if let interval = FootprintCalendar.interval(ofDay: date, in: zone),
               let own = try database?.points(from: interval.start, to: interval.end).filter(day.keeps), !own.isEmpty {
                result += own
            } else {
                result += points(from: day)
            }
        }
        return result
    }

    static func points(from day: FootprintDay) -> [FootprintPoint] {
        func point(_ time: Date, _ c: FootprintCoordinate, _ source: FootprintSource) -> FootprintPoint {
            FootprintPoint(time: time, latitude: c.latitude, longitude: c.longitude, source: source)
        }
        var result = day.stays.flatMap {
            [point($0.arrival, $0.center, $0.source), point($0.departure, $0.center, $0.source)]
        }
        for trip in day.trips {
            let path = trip.coordinates
            let lengths = zip(path, path.dropFirst()).map { $0.distance(to: $1) }
            let total = max(lengths.reduce(0, +), 1)
            var travelled = 0.0
            for (index, coordinate) in path.enumerated() {
                if index > 0 { travelled += lengths[index - 1] }
                result.append(point(
                    trip.start.addingTimeInterval(trip.duration * travelled / total), coordinate, trip.source
                ))
            }
        }
        return result.sorted { $0.time < $1.time }
    }

    public static func data(_ points: [FootprintPoint], format: Format) -> Data {
        let stamp = Date.ISO8601FormatStyle()
        var lines: [String]
        switch format {
        case .csv:
            lines = ["time,latitude,longitude,accuracy,speed,source"]
            lines += points.map { p in
                [
                    p.time.formatted(stamp),
                    String(p.coordinate.latitude), String(p.coordinate.longitude),
                    p.horizontalAccuracy.map { String($0) } ?? "",
                    p.speed.map { String($0) } ?? "",
                    p.source.rawValue,
                ].joined(separator: ",")
            }
        case .gpx:
            lines = [
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                "<gpx version=\"1.1\" creator=\"Daypost\" xmlns=\"http://www.topografix.com/GPX/1/1\">",
                "<trk><trkseg>",
            ]
            lines += points.map {
                "<trkpt lat=\"\($0.coordinate.latitude)\" lon=\"\($0.coordinate.longitude)\"><time>\($0.time.formatted(stamp))</time></trkpt>"
            }
            lines += ["</trkseg></trk>", "</gpx>"]
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Reads a CSV with a header naming at least time, latitude and longitude.
    /// Times are ISO 8601 or Unix seconds. Rows that do not parse are skipped.
    public static func parseCSV(_ data: Data) -> [FootprintPoint] {
        var rows = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard !rows.isEmpty else { return [] }
        func cells(_ row: Substring) -> [String] {
            row.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"\u{FEFF}"))
            }
        }
        let header = cells(rows.removeFirst()).map { $0.lowercased() }
        func column(_ names: [String]) -> Int? {
            names.lazy.compactMap { header.firstIndex(of: $0) }.first
        }
        guard let time = column(["time", "timestamp", "datatime", "datetime"]),
              let latitude = column(["latitude", "lat"]),
              let longitude = column(["longitude", "lon", "lng"]) else { return [] }
        let accuracy = column(["accuracy", "horizontalaccuracy"])
        let speed = column(["speed"])
        return rows.compactMap { row in
            let values = cells(row)
            func value(_ index: Int?) -> String? {
                index.flatMap { $0 < values.count ? values[$0] : nil }
            }
            guard let text = value(time),
                  let date = Double(text).map({ Date(timeIntervalSince1970: $0 > 10_000_000_000 ? $0 / 1000 : $0) })
                    ?? FootprintTimestamp.date(text),
                  let lat = value(latitude).flatMap(Double.init),
                  let lon = value(longitude).flatMap(Double.init),
                  FootprintCoordinate(latitude: lat, longitude: lon).isValid else { return nil }
            return FootprintPoint(
                time: date, latitude: lat, longitude: lon,
                horizontalAccuracy: value(accuracy).flatMap(Double.init),
                // Some exporters write -1 where they have no speed.
                speed: value(speed).flatMap(Double.init).flatMap { $0 >= 0 ? $0 : nil },
                source: .file
            )
        }
    }
}
