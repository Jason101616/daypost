import Foundation
import XCTest
@testable import LocalJournalCore

final class FootprintWidgetTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar
    }
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private var settings: FootprintRecordingSettings {
        var settings = FootprintRecordingSettings()
        settings.isOn = true
        settings.databaseName = "points-test.sqlite"
        return settings
    }

    /// A made-up straight walk, a fix every 30 seconds and about 40 m apart.
    private func walk(from start: Date, count: Int) -> [FootprintPoint] {
        (0..<count).map {
            FootprintPoint(
                time: start.addingTimeInterval(Double($0) * 30),
                latitude: 10 + Double($0) * 0.00036, longitude: 20,
                horizontalAccuracy: 5, source: .recorded
            )
        }
    }

    private func database(_ points: [FootprintPoint]) throws -> FootprintPointDatabase {
        let database = try FootprintPointDatabase(url: directory.appendingPathComponent("points.sqlite"))
        try database.insert(points)
        return database
    }

    private func build(
        _ database: FootprintPointDatabase?, previous: FootprintWidgetSnapshot? = nil,
        rereading: Bool = false, now: Date
    ) -> FootprintWidgetSnapshot {
        FootprintWidgetSnapshotBuilder.snapshot(
            settings: settings, needsAttention: false, database: database,
            previous: previous, rereadingWeek: rereading, timeZone: utc, now: now
        )
    }

    func testThrottleAllowsOneRoutineWriteAMinute() {
        var throttle = FootprintSnapshotThrottle()
        let start = date("2026-03-10T10:00:00Z")
        XCTAssertTrue(throttle.admit(at: start))
        XCTAssertFalse(throttle.admit(at: start.addingTimeInterval(30)))
        XCTAssertFalse(throttle.admit(at: start.addingTimeInterval(59)))
        XCTAssertTrue(throttle.admit(at: start.addingTimeInterval(60)))
        XCTAssertTrue(throttle.admit(at: start.addingTimeInterval(61), immediately: true))
        XCTAssertFalse(throttle.admit(at: start.addingTimeInterval(90)), "A change restarts the minute")
        XCTAssertTrue(throttle.admit(at: start.addingTimeInterval(-3600)), "A clock set back does not stall")
    }

    func testBackgroundWritesAreSpacedFurtherButChangesStillGoAtOnce() {
        var throttle = FootprintSnapshotThrottle()
        let start = date("2026-03-10T10:00:00Z")
        let spacing = FootprintSnapshotThrottle.backgroundWidgetSpacing
        XCTAssertTrue(throttle.admit(at: start, spacing: spacing))
        XCTAssertFalse(throttle.admit(at: start.addingTimeInterval(14 * 60), spacing: spacing))
        XCTAssertTrue(throttle.admit(at: start.addingTimeInterval(15 * 60), spacing: spacing))
        XCTAssertTrue(throttle.admit(at: start.addingTimeInterval(15 * 60 + 5), spacing: spacing, immediately: true))
    }

    func testStoreReadsBackWhatItWroteAndRejectsOtherVersions() throws {
        let store = FootprintWidgetStore(directory: directory.appendingPathComponent("group", isDirectory: true))
        XCTAssertNil(store.read())
        var snapshot = build(nil, now: date("2026-03-10T10:00:00Z"))
        snapshot.map = .init(x: 0.5, y: 0.4, side: 0.001)
        try store.write(snapshot)
        XCTAssertEqual(store.read(), snapshot)
        snapshot.version += 1
        try store.write(snapshot)
        XCTAssertNil(store.read())
        try Data("not json".utf8).write(to: store.snapshotURL)
        XCTAssertNil(store.read())
    }

    func testBuilderCountsTodayAndTheSixDaysBefore() throws {
        let today = walk(from: date("2026-03-10T09:00:00Z"), count: 40)
        // Before midnight is the day before.
        let earlier = walk(from: date("2026-03-09T23:00:00Z"), count: 20)
        let snapshot = build(try database(today + earlier), now: date("2026-03-10T10:00:00Z"))
        XCTAssertEqual(snapshot.day, "2026-03-10")
        XCTAssertEqual(snapshot.dayEnd, date("2026-03-11T00:00:00Z"))
        XCTAssertEqual(snapshot.points, 40)
        XCTAssertEqual(snapshot.distance, 39 * 40, accuracy: 120)
        XCTAssertEqual(snapshot.week.map(\.date), (4...10).map { String(format: "2026-03-%02d", $0) })
        XCTAssertEqual(snapshot.week.last?.distance, snapshot.distance)
        XCTAssertEqual(snapshot.week[5].distance, 19 * 40, accuracy: 100)
        XCTAssertFalse(snapshot.track.isEmpty)
        XCTAssertEqual(snapshot.source, "points-test.sqlite")
    }

    func testPastDaysAreReadOnceADayUnlessAskedFor() throws {
        let database = try database(walk(from: date("2026-03-09T09:00:00Z"), count: 20))
        let now = date("2026-03-10T10:00:00Z")
        var previous = build(database, now: now)
        previous.week[5].distance = 12_345
        XCTAssertEqual(build(database, previous: previous, now: now).week[5].distance, 12_345)
        XCTAssertNotEqual(build(database, previous: previous, rereading: true, now: now).week[5].distance, 12_345)
        previous.source = "points-other.sqlite"
        XCTAssertNotEqual(build(database, previous: previous, now: now).week[5].distance, 12_345)
    }

    func testBaseMapIsKeptOnlyWhileTheTrackFitsIt() throws {
        let database = try database(walk(from: date("2026-03-10T09:00:00Z"), count: 40))
        let now = date("2026-03-10T10:00:00Z")
        var previous = build(database, now: now)
        previous.map = FootprintWidgetSnapshot.MapFrame.fitting(previous.coordinates)
        XCTAssertNotNil(previous.map)
        XCTAssertEqual(build(database, previous: previous, now: now).map, previous.map)
        // The walk goes on for kilometres more.
        try database.insert(walk(from: date("2026-03-10T09:20:00Z"), count: 200))
        XCTAssertNil(build(database, previous: previous, now: now).map)
    }

    func testMapFrameCentresTheTrack() throws {
        XCTAssertNil(FootprintWidgetSnapshot.MapFrame.fitting([]))
        let frame = try XCTUnwrap(FootprintWidgetSnapshot.MapFrame.fitting([[10, 20], [10.1, 20.2]]))
        let a = frame.unit(latitude: 10, longitude: 20)
        let b = frame.unit(latitude: 10.1, longitude: 20.2)
        XCTAssertEqual((a.x + b.x) / 2, 0.5, accuracy: 0.001)
        XCTAssertEqual((a.y + b.y) / 2, 0.5, accuracy: 0.001)
        XCTAssertTrue(a.x > 0 && b.x < 1 && b.y < a.y, "North is up and everything is inside")
        XCTAssertFalse(frame.suits([[11, 20]]))
    }

    func testANewDayStartsEmptyAndMovesTheWeekAlong() throws {
        let database = try database(walk(from: date("2026-03-10T09:00:00Z"), count: 40))
        let snapshot = build(database, now: date("2026-03-10T10:00:00Z"))
        XCTAssertEqual(snapshot.current(at: date("2026-03-10T23:59:00Z"), calendar: calendar), snapshot)
        let next = snapshot.current(at: date("2026-03-11T00:05:00Z"), calendar: calendar)
        XCTAssertEqual(next.day, "2026-03-11")
        XCTAssertEqual(next.points, 0)
        XCTAssertEqual(next.distance, 0)
        XCTAssertTrue(next.track.isEmpty)
        XCTAssertNil(next.map)
        XCTAssertTrue(next.isOn)
        XCTAssertEqual(next.week.count, 7)
        XCTAssertEqual(next.week[5].distance, snapshot.distance)
        XCTAssertEqual(next.week[6].distance, 0)
        let later = snapshot.current(at: date("2026-04-20T12:00:00Z"), calendar: calendar)
        XCTAssertEqual(later.week.map(\.date).last, "2026-04-20")
        XCTAssertEqual(later.week.map(\.distance), Array(repeating: 0, count: 7))
    }

    func testRecordingStateFollowsPauseAndNightHours() {
        let now = date("2026-03-10T10:00:00Z")
        var snapshot = build(nil, now: now)
        XCTAssertEqual(snapshot.recording(at: now, calendar: calendar), .recording)
        snapshot.pausedUntil = now.addingTimeInterval(60)
        XCTAssertEqual(snapshot.recording(at: now, calendar: calendar), .paused)
        XCTAssertEqual(snapshot.recording(at: now.addingTimeInterval(61), calendar: calendar), .recording)
        snapshot.quietStartMinute = 23 * 60
        snapshot.quietEndMinute = 7 * 60
        XCTAssertEqual(snapshot.recording(at: date("2026-03-10T23:30:00Z"), calendar: calendar), .paused)
        snapshot.needsAttention = true
        XCTAssertEqual(snapshot.recording(at: now, calendar: calendar), .needsAttention)
        snapshot.isOn = false
        XCTAssertEqual(snapshot.recording(at: now, calendar: calendar), .off)
    }

    func testThinningKeepsBothEndsOfEveryRoute() {
        let routes = (0..<3).map { route in (0..<500).map { [Double(route), Double($0)] } }
        let thinned = FootprintWidgetSnapshotBuilder.thin(routes, to: 240)
        XCTAssertLessThanOrEqual(thinned.reduce(0) { $0 + $1.count }, 250)
        XCTAssertEqual(thinned.map(\.first), routes.map(\.first))
        XCTAssertEqual(thinned.map(\.last), routes.map(\.last))
    }
}
