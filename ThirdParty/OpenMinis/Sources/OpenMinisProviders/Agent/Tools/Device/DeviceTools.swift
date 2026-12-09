// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/NativeOffloads/{Weather,HomeKit,NFC,Alarm}Offload.m
//
// Upstream's `apple-weather`, `apple-homekit`, `apple-nfc` and `apple-alarm`
// shell commands, as Assistant tools: the same subcommands, arguments and
// JSON field names. [Daypost] Each kit has its own switch (off at first) and
// is asked for once per chat; anything that changes the home, writes a tag or
// sets an alarm is asked every time. The frameworks sit behind protocols so
// tests use fakes.
import Foundation

// MARK: - Output

enum DeviceJSON {
    /// Upstream's `noff_emit_json`, sorted so outputs are stable.
    static func encode(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "\(object)" }
        return text
    }
}

/// A finished JSON document, Sendable across the backend boundary.
public struct DeviceDocument: Sendable, Equatable {
    public var json: String
    public init(json: String) { self.json = json }
    public init(_ object: Any) { json = DeviceJSON.encode(object) }
}

// MARK: - Weather (apple-weather)

public protocol WeatherSource: Sendable {
    /// Upstream's `current`, `hourly`, `daily`, `minute` or `alerts`, limited to `count` entries.
    func weather(latitude: Double, longitude: Double, kind: String, count: Int?) async throws -> DeviceDocument
    /// Place name to coordinates (Apple's geocoder).
    func locate(_ place: String) async throws -> (latitude: Double, longitude: Double, name: String)?
}

public enum WeatherTools {
    public static let kinds = ["current", "hourly", "daily", "minute", "alerts"]
    /// WeatherKit's attribution, required wherever its data is shown.
    public static let attribution = "Weather data: Apple Weather — https://weatherkit.apple.com/legal-attribution.html"

    public static func all(_ source: any WeatherSource) -> [any AssistantTool] { [WeatherTool(source: source)] }
}

struct WeatherTool: AssistantTool {
    let source: any WeatherSource

    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "weather",
            description: "Weather from Apple Weather for a place or coordinates: current conditions, hourly (48 h), daily (10 days), minute-by-minute precipitation for the next hour (only some regions), or severe weather alerts.",
            parameters: [
                AssistantParameter("kind", .string, "What to get. Default current.", enumValues: WeatherTools.kinds),
                AssistantParameter("place", .string, "A place name, e.g. \"Kyoto\". Use this or latitude/longitude."),
                AssistantParameter("latitude", .string, "Decimal degrees."),
                AssistantParameter("longitude", .string, "Decimal degrees."),
                AssistantParameter("count", .integer, "Hours for hourly (max 48) or days for daily (max 10)."),
            ],
            scope: .weather, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let kind = arguments.string("kind")?.lowercased() ?? "current"
        guard WeatherTools.kinds.contains(kind) else {
            return .failure("Unknown kind \"\(kind)\". Use one of: \(WeatherTools.kinds.joined(separator: ", ")).")
        }
        var latitude = arguments.string("latitude").flatMap(Double.init)
        var longitude = arguments.string("longitude").flatMap(Double.init)
        var label: String?
        if latitude == nil || longitude == nil {
            guard let place = arguments.string("place") else {
                return .failure("Give a place or latitude and longitude.")
            }
            guard let found = try await source.locate(place) else { return .failure("No place called \"\(place)\" was found.") }
            (latitude, longitude, label) = (found.latitude, found.longitude, found.name)
        }
        guard let latitude, let longitude, (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            return .failure("Latitude must be -90…90 and longitude -180…180.")
        }
        let document = try await source.weather(latitude: latitude, longitude: longitude, kind: kind, count: arguments.int("count"))
        var text = document.json
        if let label { text = "Place: \(label)\n" + text }
        return AssistantToolOutput(text + "\n" + WeatherTools.attribution)
    }
}

// MARK: - HomeKit (apple-homekit)

public struct HomeAccessory: Sendable, Equatable {
    public var name: String
    public var room: String
    public var category: String
    public var reachable: Bool
    public init(name: String, room: String, category: String, reachable: Bool) {
        self.name = name
        self.room = room
        self.category = category
        self.reachable = reachable
    }

    var compact: [String: Any] { ["name": name, "room": room, "category": category, "reachable": reachable] }
}

public protocol HomeController: Sendable {
    /// False when the user refused Home access (asked the first time).
    func requestAccess() async -> Bool
    func accessories() async throws -> [HomeAccessory]
    /// Upstream's `get`: every characteristic, freshly read. Nil when no accessory matches.
    func details(_ name: String) async throws -> DeviceDocument?
    /// Upstream's `set`; returns the JSON result.
    func set(_ name: String, characteristic: String, value: String) async throws -> DeviceDocument
    func scenes() async throws -> [(name: String, home: String)]
    func trigger(_ scene: String) async throws -> DeviceDocument
}

public enum HomeTools {
    public static let categories = ["light", "fan", "thermostat", "lock", "door", "sensor", "switch", "outlet", "camera", "speaker", "blind", "sprinkler", "other"]
    /// Upstream's readable names for `set`.
    public static let writable = ["power", "brightness", "hue", "saturation", "target_temperature", "lock_target", "door_target"]
    static let denied = "Daypost has no access to Home. The user can allow it in Settings › Privacy & Security › HomeKit."

    public static func all(_ home: any HomeController) -> [any AssistantTool] {
        [HomeListTool(home: home), HomeGetTool(home: home), HomeScenesTool(home: home), HomeSetTool(home: home), HomeTriggerTool(home: home)]
    }

    /// Upstream's fuzzy match: case-insensitive substring.
    static func matches(_ text: String, _ query: String?) -> Bool {
        guard let query, !query.isEmpty else { return true }
        return text.localizedCaseInsensitiveContains(query)
    }
}

struct HomeListTool: AssistantTool {
    let home: any HomeController
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "home_accessories",
            description: "List the user's HomeKit accessories (name, room, category, reachable), optionally filtered by name, type or room. Use home_accessory for an accessory's current values.",
            parameters: [
                AssistantParameter("query", .string, "Part of the accessory's name."),
                AssistantParameter("type", .string, "Category.", enumValues: HomeTools.categories),
                AssistantParameter("room", .string, "Part of the room's name."),
            ],
            scope: .home, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard await home.requestAccess() else { return .failure(HomeTools.denied) }
        let type = arguments.string("type")?.lowercased()
        let found = try await home.accessories().filter {
            HomeTools.matches($0.name, arguments.string("query")) && HomeTools.matches($0.room, arguments.string("room"))
                && (type == nil || $0.category == type)
        }
        if found.isEmpty { return AssistantToolOutput("No accessories match.") }
        return AssistantToolOutput(DeviceJSON.encode(["count": found.count, "accessories": found.map(\.compact)]))
    }
}

struct HomeGetTool: AssistantTool {
    let home: any HomeController
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "home_accessory",
            description: "One HomeKit accessory in full: its services and every characteristic with its current value, whether it is writable, and its range.",
            parameters: [AssistantParameter("name", .string, "The accessory's name.", required: true)],
            scope: .home, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let name = arguments.string("name") else { return .failure("Give the accessory's name.") }
        guard await home.requestAccess() else { return .failure(HomeTools.denied) }
        guard let document = try await home.details(name) else { return .failure("No accessory called \"\(name)\".") }
        return AssistantToolOutput(document.json)
    }
}

struct HomeScenesTool: AssistantTool {
    let home: any HomeController
    var spec: AssistantToolSpec {
        AssistantToolSpec(name: "home_scenes", description: "List the user's HomeKit scenes.", parameters: [], scope: .home, effect: .read)
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard await home.requestAccess() else { return .failure(HomeTools.denied) }
        let scenes = try await home.scenes()
        if scenes.isEmpty { return AssistantToolOutput("No scenes.") }
        return AssistantToolOutput(DeviceJSON.encode(["count": scenes.count, "scenes": scenes.map { ["name": $0.name, "home": $0.home] }]))
    }
}

struct HomeSetTool: AssistantTool {
    let home: any HomeController
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "home_set",
            description: "Change a HomeKit accessory: power (0/1), brightness (0-100), hue (0-360), saturation (0-100), target_temperature (°C), lock_target (0 unlock, 1 lock) or door_target (0 open, 1 close). The user confirms first.",
            parameters: [
                AssistantParameter("name", .string, "The accessory's name.", required: true),
                AssistantParameter("characteristic", .string, "What to change.", required: true, enumValues: HomeTools.writable),
                AssistantParameter("value", .string, "The new value.", required: true),
            ],
            scope: .home, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let name = arguments.string("name"), let characteristic = arguments.string("characteristic"),
              let value = arguments.string("value") else { return nil }
        return AssistantActionPreview(verb: "Change in Home", fields: [
            .init("Accessory", name), .init("Setting", characteristic.replacingOccurrences(of: "_", with: " ")), .init("Value", value),
        ])
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let name = arguments.string("name"), let characteristic = arguments.string("characteristic")?.lowercased(),
              let value = arguments.string("value") else { return .failure("Give name, characteristic and value.") }
        guard HomeTools.writable.contains(characteristic) else {
            return .failure("Use one of: \(HomeTools.writable.joined(separator: ", ")).")
        }
        guard await home.requestAccess() else { return .failure(HomeTools.denied) }
        return AssistantToolOutput(try await home.set(name, characteristic: characteristic, value: value).json)
    }
}

struct HomeTriggerTool: AssistantTool {
    let home: any HomeController
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "home_scene_run",
            description: "Run one of the user's HomeKit scenes. The user confirms first.",
            parameters: [AssistantParameter("name", .string, "The scene's name.", required: true)],
            scope: .home, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        arguments.string("name").map { AssistantActionPreview(verb: "Run Home scene", fields: [.init("Scene", $0)]) }
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let name = arguments.string("name") else { return .failure("Give the scene's name.") }
        guard await home.requestAccess() else { return .failure(HomeTools.denied) }
        return AssistantToolOutput(try await home.trigger(name).json)
    }
}

// MARK: - NFC (apple-nfc)

public struct NFCRecord: Sendable, Equatable {
    /// "text", "uri" or "other".
    public var kind: String
    public var value: String
    public var typeName: String
    public init(kind: String, value: String, typeName: String = "") {
        self.kind = kind
        self.value = value
        self.typeName = typeName
    }

    var json: [String: Any] { ["kind": kind, "value": value, "type": typeName] }
}

public protocol NFCReader: Sendable {
    var isAvailable: Bool { get }
    /// Shows iOS's scan sheet; the user holds a tag near the iPhone.
    func scan(prompt: String) async throws -> [NFCRecord]
    func write(_ records: [NFCRecord], prompt: String) async throws
}

public enum NFCTools {
    static let unavailable = "This device cannot read NFC tags."

    public static func all(_ reader: any NFCReader) -> [any AssistantTool] { [NFCScanTool(reader: reader), NFCWriteTool(reader: reader)] }
}

struct NFCScanTool: AssistantTool {
    let reader: any NFCReader
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "nfc_scan",
            description: "Read an NFC tag (NDEF): iOS shows a scan sheet and the user holds a tag near the top of the iPhone. Returns its text, links and other records.",
            parameters: [AssistantParameter("prompt", .string, "What the scan sheet says, e.g. \"Hold your iPhone near the tag.\"")],
            scope: .nfc, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard reader.isAvailable else { return .failure(NFCTools.unavailable) }
        let records = try await reader.scan(prompt: arguments.string("prompt") ?? "Hold your iPhone near the tag.")
        if records.isEmpty { return AssistantToolOutput("The tag is empty.") }
        return AssistantToolOutput(DeviceJSON.encode(["count": records.count, "records": records.map(\.json)]))
    }
}

struct NFCWriteTool: AssistantTool {
    let reader: any NFCReader
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "nfc_write",
            description: "Write text or a link to an NFC tag (NDEF), replacing what it holds. The user confirms first, then holds the tag near the iPhone.",
            parameters: [
                AssistantParameter("text", .string, "Text to write."),
                AssistantParameter("url", .string, "A link to write."),
            ],
            scope: .nfc, effect: .outside
        )
    }

    private func records(_ arguments: AssistantArguments) -> [NFCRecord] {
        var records: [NFCRecord] = []
        if let url = arguments.string("url") { records.append(NFCRecord(kind: "uri", value: url)) }
        if let text = arguments.string("text") { records.append(NFCRecord(kind: "text", value: text)) }
        return records
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        let records = records(arguments)
        guard !records.isEmpty else { return nil }
        return AssistantActionPreview(verb: "Write NFC tag", fields: records.map { .init($0.kind == "uri" ? "Link" : "Text", $0.value) })
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let records = records(arguments)
        guard !records.isEmpty else { return .failure("Give text or a url.") }
        if let url = arguments.string("url"), URL(string: url)?.scheme == nil { return .failure("\"\(url)\" is not a link.") }
        guard reader.isAvailable else { return .failure(NFCTools.unavailable) }
        try await reader.write(records, prompt: "Hold your iPhone near the tag to write it.")
        return AssistantToolOutput("Written: \(records.count) record\(records.count == 1 ? "" : "s").")
    }
}

// MARK: - Alarms (apple-alarm, AlarmKit)

public struct AlarmInfo: Sendable, Equatable {
    public var id: String
    public var label: String
    /// scheduled, countdown, alerting, paused.
    public var state: String
    /// "HH:mm" for repeating alarms.
    public var time: String?
    public var repeatDays: [String]
    public var fireDate: Date?
    public var countdownSeconds: Int?

    public init(id: String, label: String, state: String, time: String? = nil, repeatDays: [String] = [], fireDate: Date? = nil, countdownSeconds: Int? = nil) {
        self.id = id
        self.label = label
        self.state = state
        self.time = time
        self.repeatDays = repeatDays
        self.fireDate = fireDate
        self.countdownSeconds = countdownSeconds
    }

    var json: [String: Any] {
        var entry: [String: Any] = ["id": id, "state": state]
        if !label.isEmpty { entry["label"] = label }
        if let time { entry["time"] = time }
        if !repeatDays.isEmpty { entry["repeat_days"] = repeatDays }
        if let fireDate { entry["fire_date"] = ISO8601DateFormatter().string(from: fireDate) }
        if let countdownSeconds { entry["countdown_seconds"] = countdownSeconds }
        entry["schedule_type"] = countdownSeconds != nil && time == nil && fireDate == nil ? "timer" : (time != nil ? "relative" : "fixed")
        return entry
    }
}

public protocol AlarmScheduler: Sendable {
    /// False before iOS 26, or when the user refused alarms.
    func requestAccess() async -> Bool
    /// `repeats` is upstream's none, daily or weekdays; returns the id.
    func setAlarm(at date: Date, label: String, repeats: String) async throws -> String
    func startTimer(seconds: Int, label: String) async throws -> String
    func alarms() async throws -> [AlarmInfo]
    func cancel(_ id: String) async throws
}

public enum AlarmTools {
    public static let repeats = ["none", "daily", "weekdays"]
    static let denied = "Daypost cannot set alarms: it needs iOS 26, and the user can allow alarms in Settings › Daypost."

    public static func all(_ scheduler: any AlarmScheduler) -> [any AssistantTool] {
        [AlarmSetTool(scheduler: scheduler), TimerStartTool(scheduler: scheduler), AlarmListTool(scheduler: scheduler), AlarmCancelTool(scheduler: scheduler)]
    }

    /// Upstream's `--time`: "HH:mm" (the next one) or a full date and time.
    public static func fireDate(_ text: String?, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let parts = text.split(separator: ":")
        if parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]), (0..<24).contains(hour), (0..<60).contains(minute) {
            var next = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) ?? now
            if next <= now { next = calendar.date(byAdding: .day, value: 1, to: next) ?? next }
            return next
        }
        guard let parsed = CalendarTools.date(text), parsed.hasTime, parsed.date > now else { return nil }
        return parsed.date
    }

    /// Upstream's `--duration`: seconds, or "1h30m", "10m", "45s".
    public static func seconds(_ text: String?) -> Int? {
        guard let text = text?.lowercased().replacingOccurrences(of: " ", with: ""), !text.isEmpty else { return nil }
        if let plain = Int(text) { return plain > 0 ? plain : nil }
        var total = 0
        var number = ""
        for character in text {
            if character.isNumber { number.append(character); continue }
            guard let value = Int(number) else { return nil }
            switch character {
            case "h": total += value * 3600
            case "m": total += value * 60
            case "s": total += value
            default: return nil
            }
            number = ""
        }
        guard number.isEmpty, total > 0 else { return nil }
        return total
    }

    static func describe(_ date: Date) -> String { CalendarTools.describe(date, allDay: false) }

    static func describe(seconds: Int) -> String {
        let hours = seconds / 3600, minutes = seconds % 3600 / 60, rest = seconds % 60
        return [hours > 0 ? "\(hours) h" : nil, minutes > 0 ? "\(minutes) min" : nil, rest > 0 ? "\(rest) s" : nil]
            .compactMap { $0 }.joined(separator: " ")
    }
}

struct AlarmSetTool: AssistantTool {
    let scheduler: any AlarmScheduler
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "alarm_set",
            description: "Set an alarm on this iPhone (iOS 26 or later): at the next HH:mm, or a date and time (yyyy-MM-dd HH:mm), once, daily or on weekdays. The user confirms first.",
            parameters: [
                AssistantParameter("time", .string, "\"07:30\" or \"2026-12-24 07:30\".", required: true),
                AssistantParameter("label", .string, "What the alarm says. Default \"Alarm\"."),
                AssistantParameter("repeat", .string, "Default none.", enumValues: AlarmTools.repeats),
            ],
            scope: .alarms, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let date = AlarmTools.fireDate(arguments.string("time")) else { return nil }
        let repeats = arguments.string("repeat") ?? "none"
        var fields: [AssistantActionPreview.Field] = [.init("Label", arguments.string("label") ?? "Alarm")]
        fields.append(repeats == "none" ? .init("When", AlarmTools.describe(date))
                                        : .init("When", "\(CalendarTools.describe(date, allDay: false).suffix(5)), \(repeats)"))
        return AssistantActionPreview(verb: "Set alarm", fields: fields)
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let date = AlarmTools.fireDate(arguments.string("time")) else {
            return .failure("Give a time as HH:mm or a future yyyy-MM-dd HH:mm.")
        }
        let repeats = arguments.string("repeat")?.lowercased() ?? "none"
        guard AlarmTools.repeats.contains(repeats) else { return .failure("repeat must be none, daily or weekdays.") }
        guard await scheduler.requestAccess() else { return .failure(AlarmTools.denied) }
        let label = arguments.string("label") ?? "Alarm"
        let id = try await scheduler.setAlarm(at: date, label: label, repeats: repeats)
        return AssistantToolOutput(DeviceJSON.encode(["id": id, "label": label, "repeat": repeats, "type": "schedule",
                                                      "fire_date": ISO8601DateFormatter().string(from: date)]))
    }
}

struct TimerStartTool: AssistantTool {
    let scheduler: any AlarmScheduler
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "timer_start",
            description: "Start a countdown timer on this iPhone (iOS 26 or later) that alerts when it ends. The user confirms first.",
            parameters: [
                AssistantParameter("duration", .string, "Seconds, or e.g. \"10m\", \"1h30m\".", required: true),
                AssistantParameter("label", .string, "What the timer says. Default \"Timer\"."),
            ],
            scope: .alarms, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let seconds = AlarmTools.seconds(arguments.string("duration")) else { return nil }
        return AssistantActionPreview(verb: "Start timer", fields: [
            .init("Label", arguments.string("label") ?? "Timer"), .init("Length", AlarmTools.describe(seconds: seconds)),
        ])
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let seconds = AlarmTools.seconds(arguments.string("duration")) else { return .failure("Give a duration like 600 or \"10m\".") }
        guard await scheduler.requestAccess() else { return .failure(AlarmTools.denied) }
        let label = arguments.string("label") ?? "Timer"
        let id = try await scheduler.startTimer(seconds: seconds, label: label)
        return AssistantToolOutput(DeviceJSON.encode(["id": id, "duration_seconds": seconds, "label": label, "type": "timer"]))
    }
}

struct AlarmListTool: AssistantTool {
    let scheduler: any AlarmScheduler
    var spec: AssistantToolSpec {
        AssistantToolSpec(name: "alarms_list", description: "The alarms and timers Daypost has set (not those in the Clock app).",
                          parameters: [], scope: .alarms, effect: .read)
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard await scheduler.requestAccess() else { return .failure(AlarmTools.denied) }
        let alarms = try await scheduler.alarms()
        if alarms.isEmpty { return AssistantToolOutput("No alarms or timers.") }
        return AssistantToolOutput(DeviceJSON.encode(["count": alarms.count, "alarms": alarms.map(\.json)]))
    }
}

struct AlarmCancelTool: AssistantTool {
    let scheduler: any AlarmScheduler
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "alarm_cancel",
            description: "Cancel one of Daypost's alarms or timers by its id from alarms_list. The user confirms first.",
            parameters: [AssistantParameter("id", .string, "The alarm's id.", required: true)],
            scope: .alarms, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let id = arguments.string("id") else { return nil }
        let label = (try? await scheduler.alarms())?.first { $0.id == id }?.label
        return AssistantActionPreview(verb: "Cancel alarm", fields: [.init("Alarm", label.map { $0.isEmpty ? id : $0 } ?? id)])
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let id = arguments.string("id"), UUID(uuidString: id) != nil else { return .failure("Give an id from alarms_list.") }
        guard await scheduler.requestAccess() else { return .failure(AlarmTools.denied) }
        try await scheduler.cancel(id)
        return AssistantToolOutput("Cancelled.")
    }
}
