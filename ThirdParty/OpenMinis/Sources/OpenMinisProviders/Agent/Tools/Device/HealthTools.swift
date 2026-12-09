// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/NativeOffloads/HealthKitOffload.m
//
// Upstream's `apple-healthkit` read commands as one Assistant tool: the
// metric names, daily buckets for cumulative metrics, latest samples for the
// rest, `batch` for several at once, `--days` / `--start` / `--end` /
// `--limit`, and the JSON fields (`days`, `total`, `samples`, `range`,
// `_warning`, `total_available`). [Daypost] Read only: no `log`,
// `log-blood-pressure` or `delete`; each call asks HealthKit only for the
// types it reads; ECG, audiogram, vision prescriptions, mental-health
// assessments, state of mind and characteristics are not offered.
import Foundation

public enum HealthMetricKind: Sendable, Equatable {
    /// Summed per day (steps, energy, distance, nutrition).
    case cumulative
    /// Latest samples (heart rate, weight).
    case discrete
    case sleep, workouts, bloodPressure, summary
}

public struct HealthMetric: Sendable, Equatable {
    public var name: String
    public var kind: HealthMetricKind
    /// The unit in the output, upstream's labels.
    public var unit: String
    public var description: String
}

public enum HealthMetrics {
    public static let all: [HealthMetric] = [
        .init(name: "steps", kind: .cumulative, unit: "count", description: "Step count"),
        .init(name: "distance", kind: .cumulative, unit: "km", description: "Walking and running distance"),
        .init(name: "active-energy", kind: .cumulative, unit: "kcal", description: "Active energy burned"),
        .init(name: "basal-energy", kind: .cumulative, unit: "kcal", description: "Resting energy burned"),
        .init(name: "flights-climbed", kind: .cumulative, unit: "count", description: "Flights of stairs climbed"),
        .init(name: "exercise-time", kind: .cumulative, unit: "min", description: "Apple exercise minutes"),
        .init(name: "calories", kind: .cumulative, unit: "kcal", description: "Dietary energy eaten"),
        .init(name: "protein", kind: .cumulative, unit: "g", description: "Protein eaten"),
        .init(name: "carbs", kind: .cumulative, unit: "g", description: "Carbohydrates eaten"),
        .init(name: "fat", kind: .cumulative, unit: "g", description: "Fat eaten"),
        .init(name: "water", kind: .cumulative, unit: "mL", description: "Water drunk"),
        .init(name: "caffeine", kind: .cumulative, unit: "mg", description: "Caffeine"),
        .init(name: "heart-rate", kind: .discrete, unit: "bpm", description: "Heart rate"),
        .init(name: "resting-heart-rate", kind: .discrete, unit: "bpm", description: "Resting heart rate"),
        .init(name: "walking-heart-rate", kind: .discrete, unit: "bpm", description: "Walking heart rate average"),
        .init(name: "hrv", kind: .discrete, unit: "ms", description: "Heart rate variability (SDNN)"),
        .init(name: "vo2-max", kind: .discrete, unit: "mL/(kg·min)", description: "VO2 max"),
        .init(name: "blood-oxygen", kind: .discrete, unit: "%", description: "Blood oxygen (SpO2)"),
        .init(name: "respiratory-rate", kind: .discrete, unit: "breaths/min", description: "Respiratory rate"),
        .init(name: "body-temperature", kind: .discrete, unit: "°C", description: "Body temperature"),
        .init(name: "blood-glucose", kind: .discrete, unit: "mg/dL", description: "Blood glucose"),
        .init(name: "weight", kind: .discrete, unit: "kg", description: "Body mass"),
        .init(name: "body-fat", kind: .discrete, unit: "%", description: "Body fat percentage"),
        .init(name: "bmi", kind: .discrete, unit: "count", description: "Body mass index"),
        .init(name: "walking-speed", kind: .discrete, unit: "km/h", description: "Walking speed"),
        .init(name: "blood-pressure", kind: .bloodPressure, unit: "mmHg", description: "Blood pressure (systolic / diastolic)"),
        .init(name: "sleep", kind: .sleep, unit: "h", description: "Sleep analysis (in bed, asleep, core, deep, REM, awake)"),
        .init(name: "workouts", kind: .workouts, unit: "", description: "Workouts with duration, energy and distance"),
        .init(name: "summary", kind: .summary, unit: "", description: "Activity rings per day"),
    ]

    /// Upstream's batch aliases.
    static let aliases = ["hrv-sdnn": "hrv", "oxygen-saturation": "blood-oxygen", "elevation": "flights-climbed",
                          "body-mass": "weight", "heart_rate": "heart-rate"]

    public static func named(_ name: String) -> HealthMetric? {
        let key = name.lowercased().trimmingCharacters(in: .whitespaces)
        let resolved = aliases[key] ?? key
        return all.first { $0.name == resolved }
    }
}

/// One metric's JSON fields, handed across the reader boundary.
public struct HealthResult: @unchecked Sendable {
    public var fields: [String: Any]
    public init(_ fields: [String: Any]) { self.fields = fields }
}

public protocol HealthReader: Sendable {
    var isAvailable: Bool { get }
    /// Asks iOS for read access to just these metrics (the sheet shows only those).
    func requestRead(_ metrics: [HealthMetric]) async -> Bool
    /// One metric over the range, upstream's fields. `limit` caps samples.
    func read(_ metric: HealthMetric, start: Date, end: Date, limit: Int) async throws -> HealthResult
}

public enum HealthTools {
    static let unavailable = "Health data is not available on this device."
    static let denied = "Daypost could not get Health access. The user can allow it in Settings › Health › Data Access & Devices › Daypost."

    public static func all(_ reader: any HealthReader) -> [any AssistantTool] { [HealthReadTool(reader: reader)] }

    /// Upstream's date options: --days N (default 7), --today, or --start / --end
    /// as ISO 8601, yyyy-MM-dd, or relative (-7d, -2h).
    public static func range(_ arguments: AssistantArguments, now: Date = Date(), calendar: Calendar = .current) -> (start: Date, end: Date)? {
        func point(_ text: String?) -> Date? {
            guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
            if text.hasPrefix("-"), let unit = text.last, let amount = Int(text.dropFirst().dropLast()) {
                switch unit {
                case "d": return calendar.date(byAdding: .day, value: -amount, to: now)
                case "h": return calendar.date(byAdding: .hour, value: -amount, to: now)
                case "m": return calendar.date(byAdding: .minute, value: -amount, to: now)
                default: return nil
                }
            }
            return CalendarTools.date(text)?.date
        }
        let end = point(arguments.string("end")) ?? now
        if let start = point(arguments.string("start")) { return start < end ? (start, end) : nil }
        if arguments.bool("today") == true { return (calendar.startOfDay(for: now), end) }
        let days = max(1, min(arguments.int("days") ?? 7, 366))
        guard let start = calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: end)) else { return nil }
        return (start, end)
    }
}

struct HealthReadTool: AssistantTool {
    let reader: any HealthReader

    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "health_read",
            description: "Read the user's Apple Health data (read only). Cumulative metrics come as daily totals; others as the latest samples. Metrics: "
                + HealthMetrics.all.map { "\($0.name) (\($0.description))" }.joined(separator: ", ") + ". Ask for several at once with metrics.",
            parameters: [
                AssistantParameter("metrics", .stringArray, "One or more metric names.", required: true),
                AssistantParameter("days", .integer, "Last N days, today included. Default 7."),
                AssistantParameter("today", .boolean, "Only today."),
                AssistantParameter("start", .string, "Start: yyyy-MM-dd, ISO 8601, or relative like -7d, -2h."),
                AssistantParameter("end", .string, "End. Default now."),
                AssistantParameter("limit", .integer, "Samples per metric. Default 100, or 20 per metric for several."),
            ],
            scope: .health, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard reader.isAvailable else { return .failure(HealthTools.unavailable) }
        let names = arguments.strings("metrics").flatMap { $0.split(separator: ",").map(String.init) }
        guard !names.isEmpty else { return .failure("Give one or more metrics.") }
        var metrics: [(asked: String, metric: HealthMetric)] = []
        for name in names {
            guard let metric = HealthMetrics.named(name) else {
                return .failure("Unknown metric \"\(name)\". Use: \(HealthMetrics.all.map(\.name).joined(separator: ", ")).")
            }
            if !metrics.contains(where: { $0.metric == metric }) { metrics.append((name, metric)) }
        }
        guard let range = HealthTools.range(arguments) else { return .failure("Give a start before the end.") }
        guard await reader.requestRead(metrics.map(\.metric)) else { return .failure(HealthTools.denied) }
        let limit = max(1, min(arguments.int("limit") ?? (metrics.count > 1 ? 20 : 100), 1000))
        let formatter = ISO8601DateFormatter()
        var results: [String: Any] = [:]
        for (asked, metric) in metrics {
            do {
                var data = try await reader.read(metric, start: range.start, end: range.end, limit: limit).fields
                data["unit"] = data["unit"] ?? (metric.unit.isEmpty ? nil : metric.unit)
                results[asked] = data
            } catch {
                results[asked] = ["error": error.localizedDescription]
            }
        }
        let rangeJSON = ["start": formatter.string(from: range.start), "end": formatter.string(from: range.end)]
        if metrics.count == 1, var only = results[metrics[0].asked] as? [String: Any] {
            only["range"] = rangeJSON
            return AssistantToolOutput(DeviceJSON.encode(only))
        }
        return AssistantToolOutput(DeviceJSON.encode(["metrics": results, "range": rangeJSON]))
    }
}
