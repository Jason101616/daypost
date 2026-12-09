// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/NativeOffloads/{Location,Maps,Clipboard,Media,
// Notification,Speak,NLP}Offload.m
//
// Upstream's `apple-location`, `apple-maps`, `apple-clipboard`,
// `apple-media`, `apple-notification`, `apple-speak` and `apple-nlp`
// commands as Assistant tools, with their subcommands, arguments and JSON
// field names. [Daypost] Each kit has its own switch (off at first) and is
// asked for once per chat; writing the clipboard, controlling playback and
// scheduling or cancelling a notification are asked every time.
// Notifications are limited to the ones the Assistant scheduled, so it
// cannot list or cancel Daypost's own reminders. System volume is read only
// (upstream sets it through MPVolumeView's private slider).
import Foundation

// MARK: - Location (apple-location)

public struct LocationFix: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var accuracy: Double
    public var altitude: Double?
    public var speed: Double?
    public var course: Double?
    public var floor: Int?
    public var timestamp: Date

    public init(latitude: Double, longitude: Double, accuracy: Double, altitude: Double? = nil, speed: Double? = nil,
                course: Double? = nil, floor: Int? = nil, timestamp: Date = Date()) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.altitude = altitude
        self.speed = speed
        self.course = course
        self.floor = floor
        self.timestamp = timestamp
    }
}

/// Upstream's `placemark_to_dict` fields.
public struct PlaceAddress: Sendable, Equatable {
    public var fields: [String: String]
    public var latitude: Double?
    public var longitude: Double?
    public init(fields: [String: String], latitude: Double? = nil, longitude: Double? = nil) {
        self.fields = fields
        self.latitude = latitude
        self.longitude = longitude
    }
}

public protocol LocationProvider: Sendable {
    /// Asks for When In Use the first time; throws when refused or no fix in 15 s.
    func current(accuracy: String) async throws -> LocationFix
    func reverse(latitude: Double, longitude: Double) async throws -> [PlaceAddress]
    func forward(_ address: String) async throws -> [PlaceAddress]
}

public enum LocationTools {
    public static let actions = ["current", "geocode", "forward"]
    public static func all(_ provider: any LocationProvider) -> [any AssistantTool] { [LocationTool(provider: provider)] }
}

struct LocationTool: AssistantTool {
    let provider: any LocationProvider
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "location",
            description: "The iPhone's current location (current), the address at coordinates (geocode), or the coordinates of an address (forward). Coordinates are WGS-84.",
            parameters: [
                AssistantParameter("action", .string, "Default current.", enumValues: LocationTools.actions),
                AssistantParameter("accuracy", .string, "For current: best, near (10 m) or km. Default best.", enumValues: ["best", "near", "km"]),
                AssistantParameter("latitude", .string, "For geocode."),
                AssistantParameter("longitude", .string, "For geocode."),
                AssistantParameter("address", .string, "For forward."),
            ],
            scope: .location, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        switch arguments.string("action")?.lowercased() ?? "current" {
        case "current":
            let fix = try await provider.current(accuracy: arguments.string("accuracy") ?? "best")
            var data: [String: Any] = [
                "latitude": fix.latitude, "longitude": fix.longitude, "accuracy_m": fix.accuracy,
                "timestamp": ISO8601DateFormatter().string(from: fix.timestamp), "coordinate_system": "WGS-84",
            ]
            if let value = fix.altitude { data["altitude_m"] = value }
            if let value = fix.speed, value >= 0 { data["speed_mps"] = value }
            if let value = fix.course, value >= 0 { data["course_deg"] = value }
            if let value = fix.floor { data["floor"] = value }
            if let address = try? await provider.reverse(latitude: fix.latitude, longitude: fix.longitude).first {
                data["address"] = address.fields
            }
            return AssistantToolOutput(DeviceJSON.encode(data))
        case "geocode":
            guard let latitude = arguments.string("latitude").flatMap(Double.init),
                  let longitude = arguments.string("longitude").flatMap(Double.init) else {
                return .failure("Give latitude and longitude.")
            }
            let found = try await provider.reverse(latitude: latitude, longitude: longitude)
            return AssistantToolOutput(DeviceJSON.encode(["count": found.count, "addresses": found.map(\.fields)]))
        case "forward":
            guard let address = arguments.string("address") else { return .failure("Give an address.") }
            let found = try await provider.forward(address)
            let rows: [[String: Any]] = found.map { place in
                var row: [String: Any] = place.fields
                if let latitude = place.latitude, let longitude = place.longitude {
                    row["latitude"] = latitude
                    row["longitude"] = longitude
                }
                return row
            }
            return AssistantToolOutput(DeviceJSON.encode(["query": address, "count": rows.count, "locations": rows]))
        case let other:
            return .failure("Unknown action \"\(other)\". Use current, geocode or forward.")
        }
    }
}

// MARK: - Maps (apple-maps)

public struct MapPlace: Sendable, Equatable {
    public var name: String
    public var address: String
    public var latitude: Double
    public var longitude: Double
    public var phone: String?
    public var url: String?
    public var category: String?
    public var distance: Int?
    public init(name: String, address: String, latitude: Double, longitude: Double, phone: String? = nil,
                url: String? = nil, category: String? = nil, distance: Int? = nil) {
        self.name = name
        self.address = address
        self.latitude = latitude
        self.longitude = longitude
        self.phone = phone
        self.url = url
        self.category = category
        self.distance = distance
    }
}

public struct MapRoute: Sendable, Equatable {
    public var distanceMeters: Double
    public var minutes: Double
    public var arrival: Date?
    public var steps: [(instruction: String, meters: Double)]
    public var points: Int
    public init(distanceMeters: Double, minutes: Double, arrival: Date? = nil, steps: [(instruction: String, meters: Double)] = [], points: Int = 0) {
        self.distanceMeters = distanceMeters
        self.minutes = minutes
        self.arrival = arrival
        self.steps = steps
        self.points = points
    }

    public static func == (a: MapRoute, b: MapRoute) -> Bool {
        a.distanceMeters == b.distanceMeters && a.minutes == b.minutes && a.arrival == b.arrival && a.points == b.points
            && a.steps.map(\.instruction) == b.steps.map(\.instruction)
    }
}

public protocol MapsService: Sendable {
    func search(_ query: String, latitude: Double?, longitude: Double?, radius: Double, limit: Int) async throws -> [MapPlace]
    /// `from` and `to` are addresses or "lat,lon"; `steps` false for upstream's lightweight `eta`.
    func route(from: String, to: String, mode: String, steps: Bool) async throws -> MapRoute
}

public enum MapsTools {
    public static let modes = ["driving", "walking", "transit"]
    public static func all(_ maps: any MapsService) -> [any AssistantTool] { [MapsSearchTool(maps: maps), MapsRouteTool(maps: maps)] }

    /// Upstream's "lat,lon" form.
    public static func coordinate(_ text: String) -> (Double, Double)? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return (lat, lon)
    }
}

struct MapsSearchTool: AssistantTool {
    let maps: any MapsService
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "maps_search",
            description: "Search Apple Maps for places and points of interest, near coordinates when given (use the location tool for here).",
            parameters: [
                AssistantParameter("query", .string, "What to look for, e.g. \"coffee\".", required: true),
                AssistantParameter("latitude", .string, "Centre latitude."),
                AssistantParameter("longitude", .string, "Centre longitude."),
                AssistantParameter("radius", .integer, "Metres. Default 1000."),
                AssistantParameter("limit", .integer, "Default 10."),
            ],
            scope: .maps, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let query = arguments.string("query") else { return .failure("Give a query.") }
        let latitude = arguments.string("latitude").flatMap(Double.init)
        let longitude = arguments.string("longitude").flatMap(Double.init)
        let places = try await maps.search(query, latitude: latitude, longitude: longitude,
                                           radius: Double(max(arguments.int("radius") ?? 1000, 50)),
                                           limit: min(max(arguments.int("limit") ?? 10, 1), 25))
        let rows: [[String: Any]] = places.map { place in
            var row: [String: Any] = ["name": place.name, "address": place.address, "lat": place.latitude, "lon": place.longitude,
                                      "phone": place.phone ?? NSNull(), "url": place.url ?? NSNull(), "category": place.category ?? NSNull()]
            if let distance = place.distance { row["distance_m"] = distance }
            return row
        }
        return AssistantToolOutput(DeviceJSON.encode(["query": query, "count": rows.count, "results": rows]))
    }
}

struct MapsRouteTool: AssistantTool {
    let maps: any MapsService
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "maps_route",
            description: "Directions or travel time between two places from Apple Maps. Places are addresses or \"lat,lon\".",
            parameters: [
                AssistantParameter("from", .string, "Origin.", required: true),
                AssistantParameter("to", .string, "Destination.", required: true),
                AssistantParameter("mode", .string, "Default driving.", enumValues: MapsTools.modes),
                AssistantParameter("steps", .boolean, "Include turn-by-turn steps. Default false (travel time only)."),
            ],
            scope: .maps, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let from = arguments.string("from"), let to = arguments.string("to") else { return .failure("Give from and to.") }
        let mode = arguments.string("mode")?.lowercased() ?? "driving"
        guard MapsTools.modes.contains(mode) else { return .failure("mode must be driving, walking or transit.") }
        let steps = arguments.bool("steps") ?? false
        let route = try await maps.route(from: from, to: to, mode: mode, steps: steps)
        var data: [String: Any] = [
            "distance_km": (route.distanceMeters / 100).rounded() / 10,
            "duration_minutes": route.minutes.rounded(),
        ]
        if let arrival = route.arrival { data["expected_arrival"] = ISO8601DateFormatter().string(from: arrival) }
        if steps {
            data["steps"] = route.steps.filter { !$0.instruction.isEmpty }.map { ["instruction": $0.instruction, "distance_m": Int($0.meters.rounded())] }
            data["polyline_point_count"] = route.points
        }
        return AssistantToolOutput(DeviceJSON.encode(data))
    }
}

// MARK: - Clipboard (apple-clipboard)

public struct ClipboardContents: Sendable, Equatable {
    public var text: String?
    public var url: String?
    public var image: Data?
    public var types: [String]
    public var itemCount: Int
    public var changeCount: Int
    public init(text: String? = nil, url: String? = nil, image: Data? = nil, types: [String] = [], itemCount: Int = 0, changeCount: Int = 0) {
        self.text = text
        self.url = url
        self.image = image
        self.types = types
        self.itemCount = itemCount
        self.changeCount = changeCount
    }
}

public protocol ClipboardAccess: Sendable {
    /// Reading may show iOS's "Allow Paste" prompt.
    func read() async -> ClipboardContents
    /// Without reading: what kinds are there (never prompts).
    func status() async -> ClipboardContents
    func write(_ text: String) async
    func clear() async
}

public enum ClipboardTools {
    public static func all(_ clipboard: any ClipboardAccess) -> [any AssistantTool] {
        [ClipboardReadTool(clipboard: clipboard), ClipboardWriteTool(clipboard: clipboard)]
    }
}

struct ClipboardReadTool: AssistantTool {
    let clipboard: any ClipboardAccess
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "clipboard_read",
            description: "Read the clipboard (get: its text, link or image; status: only which kinds it holds, without reading).",
            parameters: [AssistantParameter("action", .string, "Default get.", enumValues: ["get", "status"])],
            scope: .clipboard, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        if arguments.string("action")?.lowercased() == "status" {
            let status = await clipboard.status()
            return AssistantToolOutput(DeviceJSON.encode([
                "has_content": status.itemCount > 0, "item_count": status.itemCount, "change_count": status.changeCount,
                "types": status.types, "has_strings": status.text != nil, "has_urls": status.url != nil, "has_images": status.image != nil,
            ]))
        }
        let contents = await clipboard.read()
        var data: [String: Any] = ["has_content": contents.itemCount > 0, "change_count": contents.changeCount, "types": contents.types]
        if let text = contents.text {
            data["text"] = String(text.prefix(20_000))
            data["length"] = text.count
        }
        if let url = contents.url { data["url"] = url }
        var images: [AssistantImage] = []
        if let image = contents.image {
            data["image"] = ["bytes": image.count, "attached": true]
            images.append(AssistantImage(data: image, mimeType: "image/jpeg"))
        }
        return AssistantToolOutput(DeviceJSON.encode(data), images: images)
    }
}

struct ClipboardWriteTool: AssistantTool {
    let clipboard: any ClipboardAccess
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "clipboard_write",
            description: "Copy text to the clipboard, or clear it. The user confirms first.",
            parameters: [
                AssistantParameter("action", .string, "Default set.", enumValues: ["set", "clear"]),
                AssistantParameter("text", .string, "For set."),
            ],
            scope: .clipboard, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        if arguments.string("action")?.lowercased() == "clear" { return AssistantActionPreview(verb: "Clear clipboard") }
        guard let text = arguments.string("text") else { return nil }
        return AssistantActionPreview(verb: "Copy to clipboard", body: text)
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        if arguments.string("action")?.lowercased() == "clear" {
            await clipboard.clear()
            return AssistantToolOutput(DeviceJSON.encode(["cleared": true]))
        }
        guard let text = arguments.string("text") else { return .failure("Give text to copy.") }
        await clipboard.write(text)
        return AssistantToolOutput(DeviceJSON.encode(["length": text.count, "status": "copied"]))
    }
}

// MARK: - Media (apple-media)

public struct MediaItem: Sendable, Equatable {
    public var title: String
    public var artist: String
    public var album: String
    public var genre: String?
    public var duration: Double?
    public var trackNumber: Int?
    public var playCount: Int?
    public init(title: String, artist: String = "", album: String = "", genre: String? = nil, duration: Double? = nil,
                trackNumber: Int? = nil, playCount: Int? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.genre = genre
        self.duration = duration
        self.trackNumber = trackNumber
        self.playCount = playCount
    }

    var json: [String: Any] {
        var entry: [String: Any] = ["title": title, "artist": artist, "album": album]
        if let genre { entry["genre"] = genre }
        if let duration { entry["duration_seconds"] = Int(duration) }
        if let trackNumber { entry["track_number"] = trackNumber }
        if let playCount { entry["play_count"] = playCount }
        return entry
    }
}

public protocol MediaPlayer: Sendable {
    /// The Music app's current item and state (playing, paused, stopped, ...), and the time.
    func nowPlaying() async -> (item: MediaItem?, state: String, time: Double)
    func volume() async -> Double
    /// play, pause, toggle, next, prev.
    func control(_ command: String) async
    /// Asks for media library access the first time.
    func requestLibraryAccess() async -> Bool
    func search(_ query: String, type: String, limit: Int) async -> (items: [MediaItem], total: Int)
    /// Plays the first match; returns it.
    func playSearch(_ query: String, type: String) async -> MediaItem?
}

public enum MediaTools {
    public static let controls = ["play", "pause", "toggle", "next", "prev"]
    public static let types = ["song", "album", "artist", "playlist"]
    static let noLibrary = "Daypost has no access to the media library. The user can allow it in Settings › Privacy & Security › Media & Apple Music."

    public static func all(_ player: any MediaPlayer) -> [any AssistantTool] {
        [MediaNowPlayingTool(player: player), MediaSearchTool(player: player), MediaControlTool(player: player)]
    }

    /// Upstream's `now_playing_dict`; NSNull when nothing is loaded.
    static func nowPlaying(_ player: any MediaPlayer) async -> Any {
        let (item, state, time) = await player.nowPlaying()
        guard var entry = item?.json else { return NSNull() }
        entry["playback_state"] = state
        entry["playback_time"] = Int(time)
        return entry
    }
}

struct MediaNowPlayingTool: AssistantTool {
    let player: any MediaPlayer
    var spec: AssistantToolSpec {
        AssistantToolSpec(name: "media_now_playing",
                          description: "What the Music app is playing (title, artist, album, state, time) and the system volume.",
                          parameters: [], scope: .media, effect: .read)
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let playing = await MediaTools.nowPlaying(player)
        return AssistantToolOutput(DeviceJSON.encode(["now_playing": playing, "volume": await player.volume()]))
    }
}

struct MediaSearchTool: AssistantTool {
    let player: any MediaPlayer
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "media_search",
            description: "Search the music library on this iPhone.",
            parameters: [
                AssistantParameter("query", .string, "Title, artist or album.", required: true),
                AssistantParameter("type", .string, "Default song.", enumValues: MediaTools.types),
                AssistantParameter("limit", .integer, "Default 100."),
            ],
            scope: .media, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let query = arguments.string("query") else { return .failure("Give a query.") }
        let type = arguments.string("type")?.lowercased() ?? "song"
        guard MediaTools.types.contains(type) else { return .failure("type must be song, album, artist or playlist.") }
        guard await player.requestLibraryAccess() else { return .failure(MediaTools.noLibrary) }
        let (items, total) = await player.search(query, type: type, limit: min(max(arguments.int("limit") ?? 100, 1), 200))
        return AssistantToolOutput(DeviceJSON.encode(["query": query, "type": type, "count": items.count,
                                                      "total_available": total, "results": items.map(\.json)]))
    }
}

struct MediaControlTool: AssistantTool {
    let player: any MediaPlayer
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "media_control",
            description: "Control the Music app: play, pause, toggle, next, prev, or play the first library match for a query (play_search). The user confirms first.",
            parameters: [
                AssistantParameter("command", .string, "What to do.", required: true, enumValues: MediaTools.controls + ["play_search"]),
                AssistantParameter("query", .string, "For play_search."),
                AssistantParameter("type", .string, "For play_search. Default song.", enumValues: ["song", "album", "artist"]),
            ],
            scope: .media, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let command = arguments.string("command")?.lowercased() else { return nil }
        if command == "play_search" {
            return arguments.string("query").map { AssistantActionPreview(verb: "Play in Music", fields: [.init("Search", $0)]) }
        }
        guard MediaTools.controls.contains(command) else { return nil }
        let names = ["play": "Play", "pause": "Pause", "toggle": "Play or pause", "next": "Next track", "prev": "Previous track"]
        return AssistantActionPreview(verb: "Music: \(names[command] ?? command)")
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let command = arguments.string("command")?.lowercased() ?? ""
        if command == "play_search" {
            guard let query = arguments.string("query") else { return .failure("Give a query.") }
            guard await player.requestLibraryAccess() else { return .failure(MediaTools.noLibrary) }
            guard let item = await player.playSearch(query, type: arguments.string("type")?.lowercased() ?? "song") else {
                return .failure("Nothing in the library matches \"\(query)\".")
            }
            return AssistantToolOutput(DeviceJSON.encode(["status": "playing", "now_playing": item.json]))
        }
        guard MediaTools.controls.contains(command) else { return .failure("Unknown command \"\(command)\".") }
        await player.control(command)
        try? await Task.sleep(for: .milliseconds(300))
        let playing = await MediaTools.nowPlaying(player)
        return AssistantToolOutput(DeviceJSON.encode(["status": "ok", "now_playing": playing]))
    }
}

// MARK: - Notifications (apple-notification)

public struct LocalNote: Sendable, Equatable {
    public var id: String
    public var title: String
    public var body: String
    public var nextDate: Date?
    public var repeats: Bool
    public var interval: Double?
    public init(id: String, title: String, body: String, nextDate: Date? = nil, repeats: Bool = false, interval: Double? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.nextDate = nextDate
        self.repeats = repeats
        self.interval = interval
    }

    var json: [String: Any] {
        var entry: [String: Any] = ["id": id, "title": title, "body": body, "repeats": repeats]
        if let nextDate { entry["next_trigger_date"] = ISO8601DateFormatter().string(from: nextDate) }
        if let interval { entry["trigger_interval_sec"] = Int(interval) }
        entry["trigger_type"] = interval != nil ? "interval" : (nextDate != nil ? "calendar" : "delivered")
        return entry
    }
}

public protocol LocalNotifier: Sendable {
    /// Asks for permission the first time.
    func requestAccess() async -> Bool
    func settings() async -> [String: String]
    /// Only the Assistant's: identifiers start with `LocalNoteTools.prefix`.
    func pending() async -> [LocalNote]
    func delivered() async -> [LocalNote]
    /// `at` fires once (or daily when repeating); `after` seconds fires once (or every `after` when repeating).
    func schedule(id: String, title: String, body: String, at: Date?, after: Double?, repeats: Bool) async throws
    func cancel(_ ids: [String]) async
}

public enum LocalNoteTools {
    /// [Daypost] The Assistant only sees and cancels notifications it scheduled.
    public static let prefix = "assistant.note."

    public static func all(_ notifier: any LocalNotifier) -> [any AssistantTool] {
        [NotesListTool(notifier: notifier), NoteScheduleTool(notifier: notifier), NoteCancelTool(notifier: notifier)]
    }

    /// `--after` seconds, or `--at` as ISO / yyyy-MM-dd HH:mm.
    static func when(_ arguments: AssistantArguments, now: Date = Date()) -> (at: Date?, after: Double?)? {
        if let after = arguments.int("after_seconds") {
            return after >= 1 ? (nil, Double(after)) : nil
        }
        guard let parsed = CalendarTools.date(arguments.string("at")), parsed.date > now else { return nil }
        return (parsed.date, nil)
    }
}

struct NotesListTool: AssistantTool {
    let notifier: any LocalNotifier
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "notifications_list",
            description: "The notifications the Assistant has scheduled (pending) or that were shown (delivered), or Daypost's notification settings.",
            parameters: [AssistantParameter("which", .string, "Default pending.", enumValues: ["pending", "delivered", "settings"])],
            scope: .notifications, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        switch arguments.string("which")?.lowercased() ?? "pending" {
        case "settings": return AssistantToolOutput(DeviceJSON.encode(await notifier.settings()))
        case "delivered":
            let notes = await notifier.delivered()
            return AssistantToolOutput(DeviceJSON.encode(["count": notes.count, "notifications": notes.map(\.json)]))
        default:
            let notes = await notifier.pending()
            return AssistantToolOutput(DeviceJSON.encode(["count": notes.count, "notifications": notes.map(\.json)]))
        }
    }
}

struct NoteScheduleTool: AssistantTool {
    let notifier: any LocalNotifier
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "notification_schedule",
            description: "Schedule a local notification on this iPhone, after a number of seconds or at a date and time; repeat makes it daily (with at) or every N seconds, at least 60 (with after_seconds). The user confirms first.",
            parameters: [
                AssistantParameter("title", .string, "Title.", required: true),
                AssistantParameter("body", .string, "Text."),
                AssistantParameter("after_seconds", .integer, "Fire after this many seconds."),
                AssistantParameter("at", .string, "Or fire at yyyy-MM-dd HH:mm."),
                AssistantParameter("repeat", .boolean, "Repeat. Default false."),
            ],
            scope: .notifications, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let title = arguments.string("title"), let when = LocalNoteTools.when(arguments) else { return nil }
        let repeats = arguments.bool("repeat") ?? false
        var fields: [AssistantActionPreview.Field] = [.init("Title", title)]
        if let at = when.at {
            fields.append(.init("When", repeats ? "Daily at \(CalendarTools.describe(at, allDay: false).suffix(5))" : CalendarTools.describe(at, allDay: false)))
        } else if let after = when.after {
            fields.append(.init("When", (repeats ? "Every " : "In ") + AlarmTools.describe(seconds: Int(after))))
        }
        return AssistantActionPreview(verb: "Schedule notification", fields: fields, body: arguments.string("body"))
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let title = arguments.string("title") else { return .failure("Give a title.") }
        guard let when = LocalNoteTools.when(arguments) else { return .failure("Give after_seconds (1 or more) or a future at time.") }
        let repeats = arguments.bool("repeat") ?? false
        if repeats, let after = when.after, after < 60 { return .failure("A repeating notification needs after_seconds of 60 or more.") }
        guard await notifier.requestAccess() else {
            return .failure("Notifications are off for Daypost. The user can allow them in Settings › Notifications.")
        }
        let id = LocalNoteTools.prefix + UUID().uuidString
        try await notifier.schedule(id: id, title: title, body: arguments.string("body") ?? "", at: when.at, after: when.after, repeats: repeats)
        return AssistantToolOutput(DeviceJSON.encode(["scheduled": true, "id": id, "repeats": repeats]))
    }
}

struct NoteCancelTool: AssistantTool {
    let notifier: any LocalNotifier
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "notification_cancel",
            description: "Cancel a pending notification the Assistant scheduled (by id), or all of them. The user confirms first.",
            parameters: [
                AssistantParameter("id", .string, "From notifications_list."),
                AssistantParameter("all", .boolean, "Cancel all of the Assistant's pending notifications."),
            ],
            scope: .notifications, effect: .outside
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        if arguments.bool("all") == true { return AssistantActionPreview(verb: "Cancel all Assistant notifications") }
        guard let id = arguments.string("id") else { return nil }
        let title = await notifier.pending().first { $0.id == id }?.title
        return AssistantActionPreview(verb: "Cancel notification", fields: [.init("Notification", title ?? id)])
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let pending = await notifier.pending().map(\.id)
        let ids: [String]
        if arguments.bool("all") == true {
            ids = pending
        } else {
            guard let id = arguments.string("id") else { return .failure("Give an id or all.") }
            guard pending.contains(id) else { return .failure("No pending Assistant notification has id \(id).") }
            ids = [id]
        }
        await notifier.cancel(ids)
        return AssistantToolOutput(DeviceJSON.encode(["cancelled": ids.count]))
    }
}
