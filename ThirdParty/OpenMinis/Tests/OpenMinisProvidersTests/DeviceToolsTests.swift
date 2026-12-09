import Foundation
import XCTest
@testable import OpenMinisProviders

private final class FakeWeather: WeatherSource, @unchecked Sendable {
    var asked: [(Double, Double, String, Int?)] = []
    func weather(latitude: Double, longitude: Double, kind: String, count: Int?) async throws -> DeviceDocument {
        asked.append((latitude, longitude, kind, count))
        return DeviceDocument(["kind": kind])
    }
    func locate(_ place: String) async throws -> (latitude: Double, longitude: Double, name: String)? {
        place == "Kyoto" ? (35.0, 135.7, "Kyoto, Japan") : nil
    }
}

private final class FakeHome: HomeController, @unchecked Sendable {
    var allowed = true
    var writes: [(String, String, String)] = []
    func requestAccess() async -> Bool { allowed }
    func accessories() async throws -> [HomeAccessory] {
        [HomeAccessory(name: "Desk Lamp", room: "Study", category: "light", reachable: true),
         HomeAccessory(name: "Front Door", room: "Hall", category: "lock", reachable: true)]
    }
    func details(_ name: String) async throws -> DeviceDocument? { nil }
    func set(_ name: String, characteristic: String, value: String) async throws -> DeviceDocument {
        writes.append((name, characteristic, value))
        return DeviceDocument(["status": "ok"])
    }
    func scenes() async throws -> [(name: String, home: String)] { [("Good Night", "Home")] }
    func trigger(_ scene: String) async throws -> DeviceDocument { DeviceDocument(["scene": scene]) }
}

private final class FakeAlarms: AlarmScheduler, @unchecked Sendable {
    var set: [(Date, String, String)] = []
    var timers: [(Int, String)] = []
    func requestAccess() async -> Bool { true }
    func setAlarm(at date: Date, label: String, repeats: String) async throws -> String {
        set.append((date, label, repeats))
        return "A"
    }
    func startTimer(seconds: Int, label: String) async throws -> String {
        timers.append((seconds, label))
        return "T"
    }
    func alarms() async throws -> [AlarmInfo] { [AlarmInfo(id: "A", label: "Wake", state: "scheduled", time: "07:30", repeatDays: ["Mon"])] }
    func cancel(_ id: String) async throws {}
}

private final class FakeNFC: NFCReader, @unchecked Sendable {
    var written: [NFCRecord] = []
    var isAvailable: Bool { true }
    func scan(prompt: String) async throws -> [NFCRecord] { [NFCRecord(kind: "uri", value: "https://example.com", typeName: "U")] }
    func write(_ records: [NFCRecord], prompt: String) async throws { written = records }
}

private func tool(_ tools: [any AssistantTool], _ name: String) -> any AssistantTool {
    tools.first { $0.spec.name == name }!
}

final class DeviceToolsTests: XCTestCase {
    func test_weatherGeocodesAPlaceAndCreditsAppleWeather() async throws {
        let source = FakeWeather()
        let output = try await tool(WeatherTools.all(source), "weather").run(AssistantArguments(["place": "Kyoto", "kind": "daily", "count": "3"]))
        XCTAssert(source.asked.first?.2 == "daily")
        XCTAssert(source.asked.first?.3 == 3)
        XCTAssert(output.text.hasPrefix("Place: Kyoto, Japan"))
        XCTAssert(output.text.hasSuffix(WeatherTools.attribution))
        let bad = try await tool(WeatherTools.all(source), "weather").run(AssistantArguments(["latitude": "95", "longitude": "0"]))
        XCTAssert(bad.isError)
    }

    func test_homeReadsAreReadsAndChangesAreAskedEveryTime() async throws {
        let home = FakeHome()
        let tools = HomeTools.all(home)
        XCTAssert(tools.allSatisfy { $0.spec.scope == .home })
        XCTAssert(Set(tools.filter { $0.spec.effect == .outside }.map(\.spec.name)) == ["home_set", "home_scene_run"])
        let listed = try await tool(tools, "home_accessories").run(AssistantArguments(["type": "light"]))
        XCTAssert(listed.text.contains("Desk Lamp") && !listed.text.contains("Front Door"))
        let preview = await tool(tools, "home_set").preview(AssistantArguments(["name": "Desk Lamp", "characteristic": "brightness", "value": "40"]))
        XCTAssert(preview?.fields.map(\.value) == ["Desk Lamp", "brightness", "40"])
        let refused = try await tool(tools, "home_set").run(AssistantArguments(["name": "Desk Lamp", "characteristic": "firmware", "value": "1"]))
        XCTAssert(refused.isError && home.writes.isEmpty)
        home.allowed = false
        let denied = try await tool(tools, "home_scenes").run(AssistantArguments([:]))
        XCTAssert(denied.isError)
    }

    func test_alarmTimesAndDurationsFollowUpstream() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC
        let later = AlarmTools.fireDate("09:15", now: now, calendar: calendar)!
        XCTAssert(later.timeIntervalSince(now) == 75 * 60)
        let tomorrow = AlarmTools.fireDate("07:00", now: now, calendar: calendar)!
        XCTAssert(tomorrow.timeIntervalSince(now) == 23 * 3600)
        XCTAssert(AlarmTools.fireDate("25:00", now: now) == nil)
        XCTAssert(AlarmTools.seconds("1h30m") == 5400)
        XCTAssert(AlarmTools.seconds("600") == 600)
        XCTAssert(AlarmTools.seconds("10x") == nil)
        XCTAssert(AlarmTools.describe(seconds: 5430) == "1 h 30 min 30 s")
    }

    func test_alarmsAreConfirmedAndListed() async throws {
        let alarms = FakeAlarms()
        let tools = AlarmTools.all(alarms)
        XCTAssert(tool(tools, "alarms_list").spec.effect == .read)
        XCTAssert(tool(tools, "timer_start").spec.effect == .outside)
        let preview = await tool(tools, "timer_start").preview(AssistantArguments(["duration": "10m", "label": "Tea"]))
        XCTAssert(preview?.fields.map(\.value) == ["Tea", "10 min"])
        _ = try await tool(tools, "timer_start").run(AssistantArguments(["duration": "10m", "label": "Tea"]))
        XCTAssert(alarms.timers.first?.0 == 600)
        let bad = try await tool(tools, "alarm_set").run(AssistantArguments(["time": "07:30", "repeat": "monthly"]))
        XCTAssert(bad.isError && alarms.set.isEmpty)
        let listed = try await tool(tools, "alarms_list").run(AssistantArguments([:]))
        XCTAssert(listed.text.contains("\"repeat_days\"") && listed.text.contains("Wake"))
    }

    func test_nfcWritesOnlyWhatWasConfirmed() async throws {
        let reader = FakeNFC()
        let tools = NFCTools.all(reader)
        let preview = await tool(tools, "nfc_write").preview(AssistantArguments(["url": "https://daypost.app"]))
        XCTAssert(preview?.fields.first?.value == "https://daypost.app")
        _ = try await tool(tools, "nfc_write").run(AssistantArguments(["url": "https://daypost.app"]))
        XCTAssert(reader.written == [NFCRecord(kind: "uri", value: "https://daypost.app")])
        let empty = try await tool(tools, "nfc_write").run(AssistantArguments([:]))
        XCTAssert(empty.isError)
        let read = try await tool(tools, "nfc_scan").run(AssistantArguments([:]))
        XCTAssert(read.text.contains("example.com"))
    }
}
