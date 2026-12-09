import Foundation
import XCTest
@testable import LocalJournalCore

/// A day shown runs midnight to midnight, although its files are cut at 04:00.
final class FootprintTimelineTests: XCTestCase {
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private let home = FootprintCoordinate(latitude: 35.0000, longitude: 135.7600)
    private let office = FootprintCoordinate(latitude: 35.0400, longitude: 135.7600)
    private let hotel = FootprintCoordinate(latitude: 35.0800, longitude: 135.7600)

    private func date(_ text: String) -> Date {
        FootprintTimestamp.date("2026-11-\(text):00+09:00")!
    }

    private var later: Date { date("25T12:00") }

    private func fix(_ place: FootprintCoordinate, _ time: String) -> FootprintPoint {
        FootprintPoint(
            time: date(time), latitude: place.latitude, longitude: place.longitude,
            horizontalAccuracy: 15, source: .recorded
        )
    }

    private func stay(_ place: FootprintCoordinate, _ from: String, _ to: String) -> FootprintStay {
        FootprintStay(arrival: date(from), departure: date(to), center: place, source: .recorded)
    }

    private func trip(_ from: String, _ to: String) -> FootprintTrip {
        FootprintTrip(
            start: date(from), end: date(to), from: office, to: hotel,
            mode: .car, confidence: 0.65, distance: 4_500, source: .recorded
        )
    }

    private func day(_ date: String, _ stays: [FootprintStay], trips: [FootprintTrip] = []) -> FootprintDay {
        FootprintDay(date: "2026-11-\(date)", timeZone: tokyo.identifier, stays: stays, trips: trips)
    }

    private func shown(
        _ date: String, _ previous: FootprintDay?, _ own: FootprintDay?, _ next: FootprintDay? = nil, now: Date? = nil
    ) -> FootprintDay? {
        FootprintDay.shown("2026-11-\(date)", previous: previous, own: own, next: next, now: now ?? later)
    }

    private func makeStore() throws -> FootprintStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return FootprintStore(rootURL: root, cacheDirectory: root.appendingPathComponent("cache"))
    }

    /// Out late, back at the hotel at 00:21, as day files hold it.
    private func lateReturn() -> (FootprintDay, FootprintDay) {
        var back = stay(hotel, "18T00:21", "18T04:00")
        back.continuesToNextDay = true
        var morning = stay(hotel, "18T04:00", "18T09:00")
        morning.continuesFromPreviousDay = true
        return (
            day("17", [stay(office, "17T20:50", "18T00:07"), back], trips: [trip("18T00:07", "18T00:21")]),
            day("18", [morning])
        )
    }

    func testAnArrivalAtTwentyOnePastMidnightOpensTheNextDay() throws {
        let (evening, morning) = lateReturn()
        let next = try XCTUnwrap(shown("18", evening, morning))
        XCTAssertEqual(next.stays.map(\.arrival), [date("18T00:00"), date("18T00:21")])
        XCTAssertEqual(next.stays.map(\.departure), [date("18T00:07"), date("18T09:00")])
        XCTAssertEqual(next.trips.map(\.start), [date("18T00:07")])
        // The evening ends at 24:00 with nothing from after it.
        let before = try XCTUnwrap(shown("17", nil, evening, morning))
        XCTAssertEqual(before.stays.map(\.arrival), [date("17T20:50")])
        XCTAssertEqual(before.stays.map(\.departure), [date("18T00:00")])
        XCTAssertTrue(before.trips.isEmpty)
    }

    func testAQuietNightFirstHeardAtTenPastFourRunsFromAndToMidnight() throws {
        let points = [fix(home, "17T19:00"), fix(home, "17T21:00"), fix(home, "18T04:10"), fix(home, "18T08:00"),
                      fix(office, "18T08:30"), fix(office, "18T12:00")]
        let files = FootprintParser.days(from: points, timeZone: tokyo)
        XCTAssertEqual(files.map(\.date), ["2026-11-17", "2026-11-18"])
        XCTAssertEqual(files[1].stays.first?.arrival, date("18T04:00"))
        XCTAssertEqual(shown("18", files[0], files[1])?.stays.first?.arrival, date("18T00:00"))
        let yesterday = try XCTUnwrap(shown("17", nil, files[0], files[1]))
        XCTAssertEqual(yesterday.stays.last?.departure, date("18T00:00"))
        XCTAssertEqual(yesterday.stays.first?.arrival, date("17T19:00"))
        // Files saved apart, without the 04:00 split, join the same way.
        let evening = day("17", [stay(home, "17T19:00", "17T21:00")])
        let morning = day("18", [stay(home, "18T04:10", "18T08:00")])
        XCTAssertEqual(shown("18", evening, morning)?.stays.map(\.arrival), [date("18T00:00")])
        XCTAssertEqual(shown("17", nil, evening, morning)?.stays.map(\.departure), [date("18T00:00")])
    }

    func testNothingIsInventedWithoutSupport() {
        let morning = day("18", [stay(home, "18T04:10", "18T08:00")])
        XCTAssertEqual(shown("18", nil, morning)?.stays, morning.stays)
        XCTAssertEqual(shown("18", day("17", [stay(office, "17T19:00", "17T21:00")]), morning)?.stays, morning.stays)
        XCTAssertNil(shown("19", morning, nil))
        // A day and more of silence is not one night.
        let longAgo = day("17", [stay(home, "17T05:00", "17T06:00")])
        let late = day("18", [stay(home, "18T09:00", "18T10:00")])
        XCTAssertEqual(shown("18", longAgo, late)?.stays, late.stays)
    }

    func testTheHalvesOfASplitStayShareTheBetterKnownPlace() throws {
        var evening = stay(home, "17T15:00", "18T04:00")
        evening.continuesToNextDay = true
        evening.pointCount = 500
        var morning = stay(FootprintCoordinate(latitude: 35.0013, longitude: 135.76), "18T04:00", "18T10:00")
        morning.continuesFromPreviousDay = true
        morning.pointCount = 2
        let today = try XCTUnwrap(shown("18", day("17", [evening]), day("18", [morning])))
        XCTAssertEqual(today.stays.count, 1)
        XCTAssertEqual(today.stays[0].center, evening.center)
        XCTAssertEqual(today.stays[0].arrival, date("18T00:00"))
        XCTAssertEqual(today.stays[0].departure, date("18T10:00"))
    }

    func testStoreShowsMidnightDaysAndLeavesTheFilesAsWritten() throws {
        let store = try makeStore()
        let (evening, morning) = lateReturn()
        try store.write(evening, origin: .userImport)
        try store.write(morning, origin: .userImport)

        XCTAssertEqual(try store.day("2026-11-18", now: later)?.stays.map(\.arrival), [date("18T00:00"), date("18T00:21")])
        XCTAssertEqual(store.summaryDays(now: later).map(\.date), ["2026-11-17", "2026-11-18"])
        XCTAssertEqual(try store.record("2026-11-17")?.stays, evening.stays)
        XCTAssertEqual(try store.record("2026-11-18")?.stays, morning.stays)
        XCTAssertEqual(FootprintCalendar.day("2026-11-01", offsetBy: -1), "2026-10-31")
        // Small hours with no file of their own still make a day.
        let only = try makeStore()
        try only.write(evening, origin: .userImport)
        XCTAssertEqual(only.dayDates(), ["2026-11-17", "2026-11-18"], "its file, and the date it also fills")
        XCTAssertEqual(try only.day("2026-11-18", now: later)?.stays.count, 2)
    }

    func testImportingSmallHoursReportsTheDateTheyAreShownOn() throws {
        let store = try makeStore()
        let night = day("17", [stay(home, "18T00:10", "18T01:00")])
        let summary = try FootprintImporter.write([night], origin: .userImport, store: store)
        XCTAssertEqual(summary.lastDay, "2026-11-18")
        XCTAssertEqual(summary.firstDay, "2026-11-18")
        XCTAssertEqual(store.summaryDays(now: later).map(\.date), ["2026-11-18"])
    }

    func testEditsReachTheFileThatHoldsTheSmallHours() throws {
        let store = try makeStore()
        let (evening, morning) = lateReturn()
        try store.write(evening, origin: .userImport)
        try store.write(morning, origin: .userImport)
        let tripID = evening.trips[0].id

        try store.setTripMode(.bus, tripID: tripID, day: "2026-11-18", now: later)
        XCTAssertEqual(try store.record("2026-11-17")?.trips.first?.mode, .bus)

        // The whole night at the hotel is in both files.
        let night = try XCTUnwrap(try store.day("2026-11-18", now: later)?.stays.last)
        try store.removeStay(night.id, fromDay: "2026-11-18", now: later)
        XCTAssertEqual(try store.day("2026-11-18", now: later)?.stays.map(\.departure), [date("18T00:07")])
        try store.restoreCuts(day: "2026-11-18", all: false, now: later)
        XCTAssertEqual(try store.day("2026-11-18", now: later)?.stays.last?.departure, date("18T09:00"))
    }

    func testDeletingADayKeepsItsNeighbours() throws {
        let store = try makeStore()
        let (evening, morning) = lateReturn()
        try store.write(evening, origin: .userImport)
        try store.write(morning, origin: .userImport)

        try store.deleteDay("2026-11-17", timeZone: tokyo, now: later)
        XCTAssertTrue(try store.day("2026-11-17", now: later)?.isEmpty != false)
        // The small hours after that midnight are the next day's.
        XCTAssertEqual(try store.day("2026-11-18", now: later)?.stays.map(\.arrival), [date("18T00:00"), date("18T00:21")])
        XCTAssertFalse(try XCTUnwrap(try store.record("2026-11-17")).stays.contains { $0.arrival < date("18T00:00") })

        try store.deleteDay("2026-11-18", timeZone: tokyo, now: later)
        XCTAssertNil(try store.day("2026-11-18", now: later))
        XCTAssertEqual(try store.record("2026-11-17")?.stays.count, 0)
    }
}

/// What earlier versions called flights, in made-up places.
final class FootprintFlightTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let origin = FootprintCoordinate(latitude: 35.0, longitude: 135.0)

    private func samples(metresPerSecond: Double, seconds: Int, every: Int = 10) -> [FootprintPoint] {
        stride(from: 0, through: seconds, by: every).map { time in
            FootprintPoint(
                time: start.addingTimeInterval(Double(time)),
                latitude: origin.latitude + Double(time) * metresPerSecond / 111_195,
                longitude: origin.longitude, horizontalAccuracy: 10, source: .recorded
            )
        }
    }

    private func mode(_ speed: Double, _ seconds: Int, every: Int = 10) -> FootprintTransportMode {
        let points = samples(metresPerSecond: speed, seconds: seconds, every: every)
        return FootprintParser.inferMode(points, distance: speed * Double(seconds)).0
    }

    func testHighSpeedRailAndJumpsAreNotFlights() {
        XCTAssertEqual(mode(83, 1_800), .train)
        XCTAssertEqual(mode(72, 550), .train)
        XCTAssertNotEqual(mode(262, 1, every: 1), .flight)
        XCTAssertEqual(mode(230, 3_600), .flight)
        XCTAssertEqual(FootprintLeg.mode(distance: 262, duration: 1), .drive)
        XCTAssertEqual(FootprintLeg.mode(distance: 800_000, duration: 5_400), .flight)
    }

    private func trip(
        _ distance: Double, _ seconds: Double, confidence: Double = 0.7, source: FootprintSource = .recorded
    ) -> FootprintTrip {
        FootprintTrip(
            start: start, end: start.addingTimeInterval(seconds), from: origin, to: origin,
            mode: .flight, confidence: confidence, distance: distance, source: source
        )
    }

    func testSavedFlightsThatCannotHaveBeenAreShownAsWhatTheyWere() {
        func shown(_ trip: FootprintTrip) -> FootprintTransportMode? {
            FootprintDay(date: "2027-01-15", timeZone: "Asia/Tokyo", trips: [trip]).tidied().trips.first?.mode
        }
        XCTAssertNil(shown(trip(260, 1)))
        XCTAssertEqual(shown(trip(55_000, 800)), .train)
        XCTAssertEqual(shown(trip(800, 300)), .unknown)
        XCTAssertEqual(shown(trip(800_000, 5_400)), .flight)
        XCTAssertEqual(shown(trip(260, 1, confidence: 1)), .flight)
        XCTAssertEqual(shown(trip(120_000, 3_600, source: .googleTimeline)), .flight)
    }

    func testAddingRegionsKeepsWhatOthersSaved() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("regions-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = FootprintRegionCache(url: url)
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            cache.add(["cell\(index)": FootprintRegion(city: "City \(index)")])
        }
        XCTAssertEqual(cache.load().count, 40)
    }
}
