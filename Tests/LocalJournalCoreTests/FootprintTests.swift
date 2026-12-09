import Foundation
import XCTest
@testable import LocalJournalCore

final class FootprintTests: XCTestCase {
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

    // MARK: Synthetic tracks

    private func date(_ text: String) -> Date {
        FootprintTimestamp.date(text + "+09:00")!
    }

    private let home = FootprintCoordinate(latitude: 35.0000, longitude: 135.7600)
    private let market = FootprintCoordinate(latitude: 35.0100, longitude: 135.7600)
    private let shrine = FootprintCoordinate(latitude: 35.0100, longitude: 135.8700)

    private func still(
        _ place: FootprintCoordinate, from: String, to: String, every: TimeInterval = 60
    ) -> [FootprintPoint] {
        stride(from: date(from).timeIntervalSince1970, through: date(to).timeIntervalSince1970, by: every)
            .enumerated().map { index, time in
                FootprintPoint(
                    time: Date(timeIntervalSince1970: time),
                    latitude: place.latitude + (index % 2 == 0 ? 0.00005 : -0.00005),
                    longitude: place.longitude,
                    horizontalAccuracy: 15, source: .recorded
                )
            }
    }

    private func move(
        _ a: FootprintCoordinate, _ b: FootprintCoordinate, from: String, to: String, every: TimeInterval = 30
    ) -> [FootprintPoint] {
        let start = date(from).timeIntervalSince1970
        let end = date(to).timeIntervalSince1970
        return stride(from: start + every, to: end, by: every).map { time in
            let f = (time - start) / (end - start)
            return FootprintPoint(
                time: Date(timeIntervalSince1970: time),
                latitude: a.latitude + (b.latitude - a.latitude) * f,
                longitude: a.longitude + (b.longitude - a.longitude) * f,
                horizontalAccuracy: 10, source: .recorded
            )
        }
    }

    func testDayWithWalkAndRideBecomesThreeStaysAndTwoTrips() {
        let points = still(home, from: "2026-11-18T07:00:00", to: "2026-11-18T08:40:00")
            + move(home, market, from: "2026-11-18T08:40:00", to: "2026-11-18T08:55:00")
            + still(market, from: "2026-11-18T08:55:00", to: "2026-11-18T10:20:00")
            + move(market, shrine, from: "2026-11-18T10:20:00", to: "2026-11-18T10:40:00")
            + still(shrine, from: "2026-11-18T10:40:00", to: "2026-11-18T13:40:00")
        let days = FootprintParser.days(from: points, timeZone: tokyo)
        XCTAssertEqual(days.map(\.date), ["2026-11-18"])
        XCTAssertEqual(days[0].stays.count, 3)
        XCTAssertEqual(days[0].trips.map(\.mode), [.walk, .car])
        XCTAssertEqual(days[0].stays[1].center.distance(to: market), 0, accuracy: 60)
    }

    func testTrafficLightStopIsNotAStay() {
        let points = still(home, from: "2026-11-18T07:00:00", to: "2026-11-18T07:30:00")
            + move(home, market, from: "2026-11-18T07:30:00", to: "2026-11-18T07:38:00")
            + still(market, from: "2026-11-18T07:38:00", to: "2026-11-18T07:41:00")
            + move(market, shrine, from: "2026-11-18T07:41:00", to: "2026-11-18T08:00:00")
            + still(shrine, from: "2026-11-18T08:00:00", to: "2026-11-18T09:00:00")
        let day = FootprintParser.days(from: points, timeZone: tokyo)[0]
        XCTAssertEqual(day.stays.count, 2)
    }

    func testAfterMidnightRideStaysWithTheEveningAndOvernightStaySplits() {
        let points = still(shrine, from: "2026-11-18T20:00:00", to: "2026-11-18T23:40:00")
            + move(shrine, home, from: "2026-11-18T23:40:00", to: "2026-11-19T00:48:00")
            + still(home, from: "2026-11-19T00:48:00", to: "2026-11-19T08:00:00", every: 600)
        let days = FootprintParser.days(from: points, timeZone: tokyo)
        XCTAssertEqual(days.map(\.date), ["2026-11-18", "2026-11-19"])
        XCTAssertEqual(days[0].trips.count, 1)
        XCTAssertTrue(days[0].stays.last!.continuesToNextDay)
        XCTAssertEqual(days[0].stays.last!.departure, date("2026-11-19T04:00:00"))
        XCTAssertTrue(days[1].stays[0].continuesFromPreviousDay)
        XCTAssertTrue(days[1].trips.isEmpty)
    }

    func testSleepGapBetweenSparseFixesCountsAsTheStay() {
        let points = still(home, from: "2026-11-18T18:00:00", to: "2026-11-18T18:20:00")
            + still(market, from: "2026-11-18T23:00:00", to: "2026-11-18T23:30:00")
        let day = FootprintParser.days(from: points, timeZone: tokyo)[0]
        XCTAssertEqual(day.stays.count, 2)
        XCTAssertGreaterThan(day.stays[0].duration, 2 * 3600)
    }

    func testWildFixIsDiscarded() {
        var points = still(home, from: "2026-11-18T07:00:00", to: "2026-11-18T08:00:00")
        points.append(FootprintPoint(
            time: date("2026-11-18T07:30:30"), latitude: 48, longitude: 2, source: .recorded
        ))
        let day = FootprintParser.days(from: points, timeZone: tokyo)[0]
        XCTAssertEqual(day.stays.count, 1)
        XCTAssertTrue(day.trips.isEmpty)
    }

    private func photo(_ place: FootprintCoordinate, _ time: String) -> FootprintPoint {
        FootprintPoint(time: date(time), latitude: place.latitude, longitude: place.longitude, source: .photo)
    }

    /// About 330 m up the road from the market.
    private var corner: FootprintCoordinate { FootprintCoordinate(latitude: 35.0130, longitude: 135.7600) }

    func testFixesTooFarApartAreNotJoined() throws {
        // Ten kilometres of silence between two short recorded walks.
        let points = move(home, FootprintCoordinate(latitude: 35.0030, longitude: 135.76),
                          from: "2026-11-18T09:00:00", to: "2026-11-18T09:05:00")
            + move(shrine, FootprintCoordinate(latitude: 35.0130, longitude: 135.87),
                   from: "2026-11-18T09:20:00", to: "2026-11-18T09:25:00")
        let trips = FootprintParser.days(from: points, timeZone: tokyo).flatMap(\.trips)
        XCTAssertEqual(trips.count, 2)
        XCTAssertLessThan(trips.reduce(0) { $0 + $1.distance }, 700)

        // A photo line saved by an earlier build is dropped on reading.
        let root = try makeRoot()
        let store = FootprintStore(rootURL: root)
        var day = sampleDay(.photo)
        day.trips = [FootprintTrip(
            start: date("2026-11-18T10:00:00"), end: date("2026-11-18T10:49:00"),
            from: home, to: shrine, mode: .unknown, confidence: 0.2, distance: 10_000, source: .photo
        )]
        try store.write(day, origin: .userImport)
        XCTAssertEqual(try store.day("2026-11-18")?.trips, [])
    }

    func testPhotosAloneBuildPlacesAndGuessedTrips() {
        let day = FootprintParser.days(from: [
            photo(market, "2026-11-18T09:00:00"),
            photo(market, "2026-11-18T09:20:00"),
            photo(corner, "2026-11-18T11:00:00"),
        ], timeZone: tokyo)[0]
        XCTAssertEqual(day.stays.map(\.photoCount), [2, 1])
        XCTAssertEqual(day.trips.count, 1)
        XCTAssertLessThan(day.trips[0].confidence, 0.5)
    }

    func testEarlierPhotoMovesArrival() {
        let points = still(shrine, from: "2026-11-18T11:12:00", to: "2026-11-18T12:00:00")
            + [photo(shrine, "2026-11-18T11:05:00")]
        let stay = FootprintParser.days(from: points, timeZone: tokyo)[0].stays[0]
        XCTAssertEqual(stay.arrival, date("2026-11-18T11:05:00"))
        XCTAssertEqual(stay.unadjustedArrival, date("2026-11-18T11:12:00"))
    }

    // MARK: Photo days at scale

    func testPhotoLinesCountAsNoDistance() {
        let days = FootprintParser.days(from: [
            photo(market, "2026-11-18T09:00:00"),
            photo(corner, "2026-11-18T11:00:00"),
            // Weeks later and an ocean away: the line between is not travel.
            photo(FootprintCoordinate(latitude: 25.03, longitude: -28.44), "2026-12-09T11:00:00"),
        ], timeZone: tokyo)
        XCTAssertFalse(days.flatMap(\.trips).isEmpty)
        let lifetime = FootprintLifetime(days)
        XCTAssertEqual(lifetime.distance, 0)
        XCTAssertEqual(lifetime.photoOnlyDays, days.count)
        // The same-day leg is offered as a guess; the one across weeks is not.
        let overview = FootprintOverview(days, regions: [:])
        XCTAssertEqual(overview.distance, 0)
        XCTAssertGreaterThan(overview.estimatedDistance, 0)
        XCTAssertLessThan(overview.estimatedDistance, 5_000)
        XCTAssertFalse(days[0].hasMeasuredDistance)
    }

    func testRepeatedPhotoPassWritesNothingAndSummariesFollowChanges() throws {
        let root = try makeRoot()
        let store = FootprintStore(rootURL: root, cacheDirectory: try makeRoot())
        // Photo times carry fractions of a second that the files do not keep.
        let start = date("2026-11-18T09:00:00").addingTimeInterval(0.417)
        let points = [0.0, 600.4, 7_200.9].enumerated().map { index, offset in
            let place = index < 2 ? market : shrine
            return FootprintPoint(
                time: start.addingTimeInterval(offset),
                latitude: place.latitude, longitude: place.longitude, source: .photo
            )
        }
        let days = FootprintParser.days(from: points, timeZone: tokyo)
        XCTAssertEqual(try FootprintImporter.write(days, origin: .automatic, store: store).daysWritten, 1)
        let file = store.url(forDay: "2026-11-18")
        let written = try Data(contentsOf: file)

        for known in [[:], store.summaryRecords()] {
            let again = try FootprintImporter.write(days, origin: .automatic, store: store, known: known)
            XCTAssertEqual(again.daysUnchanged, 1)
            XCTAssertEqual(try Data(contentsOf: file), written)
        }

        XCTAssertEqual(store.summaryDays().map(\.date), ["2026-11-18"])
        try store.deleteDay("2026-11-18", timeZone: tokyo)
        XCTAssertEqual(store.summaryDays(), [])
        XCTAssertNotNil(store.summaryRecords()["2026-11-18"]?.deletedAt)
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(store.summaryRecords().isEmpty)
    }

    // MARK: Storage

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func sampleDay(_ source: FootprintSource) -> FootprintDay {
        FootprintDay(date: "2026-11-18", timeZone: tokyo.identifier, stays: [
            FootprintStay(
                arrival: date("2026-11-18T09:00:00"), departure: date("2026-11-18T10:00:00"),
                center: home, source: source
            ),
        ])
    }

    func testDeletedDayIsNotRevivedAutomaticallyAndStrongerSourceWins() throws {
        let store = FootprintStore(rootURL: try makeRoot())
        XCTAssertEqual(try store.write(sampleDay(.recorded), origin: .recording), .written)
        XCTAssertEqual(try store.write(sampleDay(.photo), origin: .automatic), .keptStronger)
        try store.deleteDay("2026-11-18", timeZone: tokyo)
        XCTAssertNil(try store.day("2026-11-18"))
        XCTAssertEqual(try store.write(sampleDay(.photo), origin: .automatic), .keptDeleted)
        XCTAssertEqual(try store.write(sampleDay(.file), origin: .userImport), .written)
        XCTAssertEqual(store.dayDates(), ["2026-11-18"])
    }

    func testRemovedStayStaysRemovedAfterRebuild() throws {
        let store = FootprintStore(rootURL: try makeRoot())
        let day = sampleDay(.file)
        try store.write(day, origin: .userImport)
        try store.removeStay(day.stays[0].id, fromDay: day.date)
        try store.write(day, origin: .userImport)
        XCTAssertEqual(try store.day(day.date)?.stays.count, 0)
    }

    func testDayFilesDoNotDisturbTheEntryScanner() throws {
        let root = try makeRoot()
        let store = FootprintStore(rootURL: root)
        try store.write(sampleDay(.file), origin: .userImport)
        XCTAssertTrue(store.url(forDay: "2026-11-18").path.hasSuffix(
            "/footprints/2026/11/2026-11-18.footprint.json"
        ))
        XCTAssertEqual(try JournalStore(rootURL: root).loadEntries().count, 0)
    }

    func testUserPlaceNameBeatsLookedUpName() {
        let names = [
            JournalLocationName(clusterKey: FootprintPlaceNames.key(for: home, userNamed: false), name: "Lawson"),
            JournalLocationName(clusterKey: FootprintPlaceNames.key(
                for: FootprintCoordinate(latitude: 35.0003, longitude: 135.76), userNamed: true
            ), name: "Home"),
        ]
        XCTAssertEqual(FootprintPlaceNames.match(home, in: names)?.name.name, "Home")
        XCTAssertNil(FootprintPlaceNames.match(shrine, in: names))
    }

    // MARK: Imports

    private func importText(_ text: String, name: String) throws -> (FootprintImportSummary, FootprintStore) {
        let root = try makeRoot()
        let file = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        let store = FootprintStore(rootURL: root)
        let database = try FootprintPointDatabase(url: root.appendingPathComponent("points.sqlite"))
        let summary = try FootprintImporter.importFile(at: file, store: store, database: database, timeZone: tokyo)
        return (summary, store)
    }

    func testGPXTrackImports() throws {
        let rows = (0..<30).map { minute in
            "<trkpt lat=\"35.0\" lon=\"135.76\"><time>2026-11-18T01:\(String(format: "%02d", minute)):00Z</time></trkpt>"
        }.joined()
        let (summary, store) = try importText("<gpx><trk><trkseg>\(rows)</trkseg></trk></gpx>", name: "a.gpx")
        XCTAssertEqual(summary.daysWritten, 1)
        XCTAssertEqual(try store.day("2026-11-18")?.stays.count, 1)
    }

    func testKMLTrackImportsLongitudeFirst() throws {
        let whens = (0..<20).map { "<when>2026-11-18T01:\(String(format: "%02d", $0)):00Z</when>" }.joined()
        let coords = String(repeating: "<gx:coord>135.76 35.0 0</gx:coord>", count: 20)
        let (_, store) = try importText(
            "<kml><Placemark><gx:Track>\(whens)\(coords)</gx:Track></Placemark></kml>", name: "a.kml"
        )
        XCTAssertEqual(try store.day("2026-11-18")?.stays.first?.center.latitude ?? 0, 35.0, accuracy: 0.001)
    }

    func testUntimedGeometryReportsNothingToImport() {
        XCTAssertThrowsError(try importText("<gpx><wpt lat=\"1\" lon=\"2\"/></gpx>", name: "a.gpx")) {
            XCTAssertEqual($0 as? FootprintImportError, .noTimedLocations)
        }
    }

    func testAndroidTimelineExport() throws {
        let json = """
        {"semanticSegments":[
          {"startTime":"2024-03-01T09:00:00.000+09:00","endTime":"2024-03-01T10:00:00.000+09:00",
           "visit":{"hierarchyLevel":0,"topCandidate":{"semanticType":"HOME","placeLocation":{"latLng":"35.0000°, 135.7600°"}}}},
          {"startTime":"2024-03-01T10:00:00.000+09:00","endTime":"2024-03-01T10:30:00.000+09:00",
           "activity":{"start":{"latLng":"35.0°, 135.76°"},"end":{"latLng":"35.01°, 135.76°"},"distanceMeters":1100,
           "topCandidate":{"type":"IN_PASSENGER_VEHICLE","probability":0.9}}},
          {"startTime":"2024-03-01T10:00:00.000+09:00","endTime":"2024-03-01T12:00:00.000+09:00",
           "timelinePath":[{"point":"35.005°, 135.765°","time":"2024-03-01T10:10:00.000+09:00"}]},
          {"startTime":"2025-07-04T12:00:00.000+09:00","endTime":"2025-07-04T13:00:00.000+09:00",
           "visit":{"topCandidate":{"placeLocation":{"latLng":"35.01°, 135.87°"}}}}
        ],"rawSignals":[]}
        """
        let (summary, store) = try importText(json, name: "Timeline.json")
        XCTAssertEqual(summary.daysWritten, 2)
        XCTAssertEqual(summary.firstDay, "2024-03-01")
        let day = try XCTUnwrap(store.day("2024-03-01"))
        XCTAssertEqual(day.stays.first?.sourceName, "Home")
        XCTAssertEqual(day.trips.first?.mode, .car)
        XCTAssertEqual(day.trips.first?.path.count, 3)
    }

    func testIOSTimelineExport() throws {
        let json = """
        [{"startTime":"2024-03-01T09:00:00.000+09:00","endTime":"2024-03-01T10:00:00.000+09:00",
          "visit":{"hierarchyLevel":"0","topCandidate":{"semanticType":"Unknown","placeLocation":"geo:35.0,135.76"}}},
         {"startTime":"2024-03-01T10:00:00.000+09:00","endTime":"2024-03-01T10:30:00.000+09:00",
          "activity":{"start":"geo:35.0,135.76","end":"geo:35.01,135.76","distanceMeters":"1100.5",
          "topCandidate":{"type":"walking","probability":"0.8"}}},
         {"startTime":"2024-03-01T10:00:00.000+09:00","endTime":"2024-03-01T10:30:00.000+09:00",
          "timelinePath":[{"point":"geo:35.005,135.765","durationMinutesOffsetFromStartTime":"10"}]}]
        """
        let (_, store) = try importText(json, name: "location-history.json")
        let day = try XCTUnwrap(store.day("2024-03-01"))
        XCTAssertEqual(day.stays.count, 1)
        XCTAssertEqual(day.trips.first?.mode, .walk)
        XCTAssertEqual(day.trips.first?.distance, 1100.5)
    }

    func testTruncatedTimelineAndForeignJSONAreRejected() {
        XCTAssertThrowsError(try importText("[{\"startTime\":\"2024-03-01T09:00:00Z\"", name: "a.json"))
        XCTAssertThrowsError(try importText("{\"hello\":1}", name: "b.json")) {
            XCTAssertEqual($0 as? FootprintImportError, .unrecognized)
        }
    }

    // MARK: Recording

    private func fix(_ place: FootprintCoordinate, _ time: String, speed: Double? = nil) -> FootprintPoint {
        FootprintPoint(
            time: date(time), latitude: place.latitude, longitude: place.longitude,
            horizontalAccuracy: 10, speed: speed, source: .recorded
        )
    }

    func testRecorderRestsAfterStandingStillAndWakesOnLeaving() {
        var engine = FootprintRecorderEngine()
        XCTAssertEqual(engine.handle(.exitedRegion, at: date("2026-11-18T08:00:00")), [.clearExit, .startStream])
        for minute in 1...4 {
            let time = "2026-11-18T08:0\(minute):00"
            let actions = engine.handle(.fix(fix(market, time)), at: date(time))
            XCTAssertEqual(actions, minute < 4 ? [] : [.restStream, .watchExit(market, radius: 150)])
        }
        XCTAssertEqual(engine.phase, .sleeping)
        let near = FootprintCoordinate(latitude: market.latitude + 0.0003, longitude: market.longitude)
        XCTAssertEqual(engine.handle(.fix(fix(near, "2026-11-18T09:00:00")), at: date("2026-11-18T09:00:00")), [])
        let wake = engine.handle(.fix(fix(shrine, "2026-11-18T10:00:00")), at: date("2026-11-18T10:00:00"))
        XCTAssertEqual(wake, [.clearExit, .startStream])
    }

    func testAWalkStaysDenseAndKeepsAPointEveryFewDozenMetres() {
        var engine = FootprintRecorderEngine()
        var now = date("2026-11-18T09:30:00")
        _ = engine.handle(.started, at: now)
        var saved: [FootprintPoint] = []
        // Fifteen minutes on foot at 1.4 m/s, one fix a second.
        for second in 0..<900 {
            now = date("2026-11-18T09:30:00").addingTimeInterval(Double(second))
            let point = FootprintPoint(
                time: now, latitude: home.latitude + Double(second) * 1.4 / 111_000,
                longitude: home.longitude, horizontalAccuracy: 10, speed: 1.4, source: .recorded
            )
            XCTAssertFalse(engine.handle(.fix(point), at: now).contains(.restStream))
            XCTAssertEqual(engine.handle(.tick, at: now), [])
            if engine.keeps(point, after: saved.last) { saved.append(point) }
        }
        XCTAssertEqual(engine.phase, .moving)
        let spacing = zip(saved, saved.dropFirst()).map { $0.coordinate.distance(to: $1.coordinate) }
        XCTAssertGreaterThan(saved.count, 30)
        XCTAssertLessThan(spacing.max() ?? .infinity, 50)
        XCTAssertGreaterThanOrEqual(spacing.min() ?? 0, 30)
    }

    func testBalancedSpreadsPointsWithSpeedAndAsksForFewerCallbacks() {
        func saved(speed: Double) -> (count: Int, spacing: Double) {
            var engine = FootprintRecorderEngine()
            var last: FootprintPoint?
            var count = 0
            var longest = 0.0
            let start = date("2026-11-18T09:00:00")
            _ = engine.handle(.started, at: start)
            for second in 0..<300 {
                let point = FootprintPoint(
                    time: start.addingTimeInterval(Double(second)),
                    latitude: home.latitude + Double(second) * speed / 111_000,
                    longitude: home.longitude, horizontalAccuracy: 10, speed: speed, source: .recorded
                )
                _ = engine.handle(.fix(point), at: point.time)
                guard engine.keeps(point, after: last) else { continue }
                if let last { longest = max(longest, last.coordinate.distance(to: point.coordinate)) }
                last = point
                count += 1
            }
            return (count, longest)
        }
        // Walking keeps the dense track; a highway costs a point every 4 s.
        XCTAssertLessThan(saved(speed: 1.4).spacing, 40)
        XCTAssertLessThanOrEqual(saved(speed: 30).count, 76)
        // Well inside the distance at which a route is no longer joined up.
        XCTAssertLessThan(saved(speed: 30).spacing, 180)

        let filter = { FootprintRecorderEngine.distanceFilter($0, speed: $1) }
        XCTAssertEqual(filter(.balanced, nil), 20)
        XCTAssertEqual(filter(.balanced, -1), 20)
        XCTAssertEqual(filter(.balanced, 1.4), 20)
        XCTAssertEqual(filter(.balanced, 12), 40)
        XCTAssertEqual(filter(.balanced, 60), 80)
        XCTAssertEqual(filter(.placesOnly, 30), 100)
        XCTAssertNil(filter(.precise, 30))
    }

    func testFreshStartLooksForAFirstFixAndRelaunchRestoresTheStream() {
        var balanced = FootprintRecorderEngine()
        XCTAssertEqual(balanced.handle(.started, at: Date()), [.clearExit, .startStream])
        XCTAssertEqual(balanced.handle(.started, at: Date()), [.startStream])
        _ = balanced.handle(.fix(fix(home, "2026-11-18T08:00:00")), at: date("2026-11-18T08:00:00"))
        _ = balanced.handle(.tick, at: date("2026-11-18T08:30:00"))
        XCTAssertEqual(balanced.handle(.started, at: Date()), [.restStream, .watchExit(home, radius: 150)])
    }

    func testEachModeSpacesItsPointsAndLowBatteryFallsBackToPowerSaver() {
        func spacing(_ detail: FootprintRecordingDetail) -> Double {
            var engine = FootprintRecorderEngine(detail: detail)
            var last: FootprintPoint?
            var saved: [Double] = []
            let start = date("2026-11-18T09:00:00")
            for second in 0..<600 {
                let now = start.addingTimeInterval(Double(second))
                // Driving at 5 m/s, so distance rather than time decides.
                let point = FootprintPoint(
                    time: now, latitude: home.latitude + Double(second) * 5 / 111_000,
                    longitude: home.longitude, horizontalAccuracy: 10, source: .recorded
                )
                _ = engine.handle(second == 0 ? .started : .fix(point), at: now)
                guard engine.keeps(point, after: last) else { continue }
                if let last { saved.append(last.coordinate.distance(to: point.coordinate)) }
                last = point
            }
            return saved.sorted()[saved.count / 2]
        }
        XCTAssertEqual(spacing(.precise), 15, accuracy: 3)
        XCTAssertEqual(spacing(.balanced), 32, accuracy: 4)
        XCTAssertEqual(spacing(.placesOnly), 152, accuracy: 6)
        var settings = FootprintRecordingSettings()
        XCTAssertEqual(settings.effectiveDetail(batteryLevel: 0.15, isCharging: false), .placesOnly)
        XCTAssertEqual(settings.effectiveDetail(batteryLevel: 0.15, isCharging: true), .balanced)
        settings.pausedUntil = .distantFuture
        XCTAssertTrue(settings.isPaused(at: Date()))
    }

    func testRecordedRebuildSpansAQuietDayAndRespectsDeletion() throws {
        let root = try makeRoot()
        let store = FootprintStore(rootURL: root)
        let database = try FootprintPointDatabase(url: root.appendingPathComponent("p.sqlite"))
        try database.insert([fix(home, "2026-11-17T22:00:00"), fix(home, "2026-11-20T09:00:00")])
        try FootprintImporter.rebuildRecordedDay("2026-11-18", database: database, store: store, timeZone: tokyo)
        XCTAssertEqual(try store.day("2026-11-18")?.stays.count, 1)
        try store.deleteDay("2026-11-18", timeZone: tokyo)
        try FootprintImporter.rebuildRecordedDay("2026-11-18", database: database, store: store, timeZone: tokyo)
        XCTAssertNil(try store.day("2026-11-18"))
    }

    func testDatabaseNameSurvivesAMovedAppContainer() {
        let a = URL(fileURLWithPath: "/var/app/AAAA"), b = URL(fileURLWithPath: "/var/app/BBBB")
        XCTAssertEqual(
            FootprintPointDatabase.defaultURL(journalRootURL: a.appendingPathComponent("Documents/LocalJournal"), homeURL: a),
            FootprintPointDatabase.defaultURL(journalRootURL: b.appendingPathComponent("Documents/LocalJournal"), homeURL: b)
        )
    }

    func testTraceSummaryNeedsAnUnpluggedHour() {
        let log = FootprintTraceLog(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).log"))
        addTeardownBlock { try? FileManager.default.removeItem(at: log.url) }
        let start = date("2026-11-18T08:00:00")
        log.append(FootprintTraceEvent(time: start, event: "fix", phase: "moving", battery: 0.80, charging: false))
        XCTAssertNil(FootprintTraceSummary(log.events()).batteryPercentPerHour)
        log.append(FootprintTraceEvent(time: start.addingTimeInterval(7200), event: "fix", phase: "moving", battery: 0.70, charging: false))
        let summary = FootprintTraceSummary(log.events())
        XCTAssertEqual(summary.batteryPercentPerHour ?? 0, 5, accuracy: 0.01)
        XCTAssertEqual(summary.longestGapWhileMoving, 7200)
    }
}

final class FootprintJourneyTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Tokyo")!
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private let home = FootprintCoordinate(latitude: 35.0, longitude: 135.75)

    private func point(_ minutes: Double, _ latitude: Double, speed: Double? = nil) -> FootprintPoint {
        FootprintPoint(
            time: start.addingTimeInterval(minutes * 60), latitude: latitude, longitude: 135.75,
            speed: speed, source: .recorded
        )
    }

    func testFrequentPlaceSnapsSlowDriftOnly() {
        let place = FootprintFrequentPlace(name: "Home", coordinate: home)
        let snapped = FootprintFrequentPlace.snap(
            [point(0, 35.0008), point(1, 35.0008, speed: 6), point(2, 35.01)], to: [place]
        )
        XCTAssertEqual(snapped.map(\.coordinate.latitude), [35.0, 35.0008, 35.01])
    }

    func testPositionFollowsStaysAndRoute() {
        let far = FootprintCoordinate(latitude: 35.01, longitude: 135.75)
        let day = FootprintDay(
            date: "2026-09-22", timeZone: zone.identifier,
            stays: [FootprintStay(arrival: start, departure: start.addingTimeInterval(600), center: home, source: .recorded)],
            trips: [FootprintTrip(
                start: start.addingTimeInterval(600), end: start.addingTimeInterval(1200),
                from: home, to: far, mode: .walk, confidence: 1, distance: 1100, source: .recorded
            )]
        )
        XCTAssertEqual(day.position(at: start.addingTimeInterval(60)), home)
        XCTAssertEqual(day.position(at: start.addingTimeInterval(900))!.latitude, 35.005, accuracy: 0.0001)
        XCTAssertEqual(day.position(at: start.addingTimeInterval(5000)), far)
        XCTAssertEqual(day.span?.duration, 1200)
        let lifetime = FootprintLifetime([day])
        XCTAssertEqual(lifetime.days, 1)
        XCTAssertEqual(lifetime.distance, 1100)
        XCTAssertEqual(lifetime.placeCount, lifetime.places.count)
        XCTAssertGreaterThan(lifetime.placeCount, 0)
    }

    func testQuietHoursWrapMidnightAndOldSettingsStillDecode() throws {
        var settings = try JSONDecoder().decode(
            FootprintRecordingSettings.self,
            from: JSONEncoder().encode(FootprintRecordingSettings())
        )
        XCTAssertNil(settings.quietStartMinute)
        settings.quietStartMinute = 23 * 60
        settings.quietEndMinute = 7 * 60
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        func at(_ hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: hour))!
        }
        XCTAssertTrue(settings.isQuiet(at: at(23), calendar: calendar))
        XCTAssertTrue(settings.isQuiet(at: at(3), calendar: calendar))
        XCTAssertFalse(settings.isQuiet(at: at(12), calendar: calendar))
    }

    func testHealthIssuesAndGaps() {
        XCTAssertEqual(
            FootprintHealth(isOn: false, locationAllowed: false, hasAlways: false, isPrecise: false, isLowPower: true).issues,
            [.recordingOff]
        )
        XCTAssertEqual(
            FootprintHealth(isOn: true, locationAllowed: true, hasAlways: false, isPrecise: false, isLowPower: true).issues,
            [.notAlways, .imprecise, .lowPower]
        )
        let settings = FootprintRecordingSettings()
        // Resting for hours in one place is not a gap; reappearing far away is.
        let points = [point(0, 35.0), point(300, 35.0001), point(400, 35.1)]
        let gap = FootprintHealth.gap(points: points, trace: [], since: start, settings: settings)
        XCTAssertEqual(gap?.start, start.addingTimeInterval(300 * 60))
        let paused = FootprintTraceEvent(
            time: start.addingTimeInterval(350 * 60), event: "paused", phase: "sleeping", battery: nil, charging: false
        )
        XCTAssertNil(FootprintHealth.gap(points: points, trace: [paused], since: start, settings: settings))
        func event(_ minutes: Double, _ name: String, _ phase: String) -> FootprintTraceEvent {
            FootprintTraceEvent(time: start.addingTimeInterval(minutes * 60), event: name, phase: phase, battery: nil, charging: false)
        }
        XCTAssertNotNil(FootprintHealth.gap(
            points: [], trace: [event(0, "fix", "moving"), event(60, "launch", "moving")], since: start, settings: settings
        ))
        XCTAssertNil(FootprintHealth.gap(
            points: [], trace: [event(0, "fix", "sleeping"), event(60, "launch", "sleeping")], since: start, settings: settings
        ))
    }

    func testReplaySplitBannerOrderAndYears() {
        let path = [35.0, 35.01, 35.02].map { FootprintCoordinate(latitude: $0, longitude: 135.75) }
        let half = FootprintPath.split(path, at: 0.75)
        XCTAssertEqual(half.played.count, 3)
        XCTAssertEqual(half.rest.count, 2)
        XCTAssertEqual(half.played.last, half.rest.first)
        XCTAssertEqual(half.played.last!.latitude, 35.015, accuracy: 0.0001)
        XCTAssertEqual(FootprintPath.split(path, at: 0).played, [])
        XCTAssertEqual(FootprintPath.split(path, at: 1).played, path)
        XCTAssertEqual(
            FootprintHealth(
                isOn: true, locationAllowed: true, hasAlways: true, isPrecise: true,
                isLowPower: true, gap: DateInterval(start: start, duration: 60), photosDenied: true
            ).issues,
            [.gap(DateInterval(start: start, duration: 60)), .photosDenied, .lowPower]
        )
        let days = ["2025-12-31", "2026-01-01", "2026-01-02"].map {
            FootprintDay(
                date: $0, timeZone: zone.identifier,
                stays: [FootprintStay(arrival: start, departure: start.addingTimeInterval(600), center: home, source: .recorded)]
            )
        }
        XCTAssertEqual(FootprintLifetime(days).years.map(\.days), [1, 2])
    }

    func testEmptyDayReason() {
        let day = DateInterval(start: start, duration: 86_400)
        var settings = FootprintRecordingSettings()
        func reason(_ now: Date, always: Bool = true) -> FootprintEmptyReason {
            .explain(day: day, isDeleted: false, canRecord: true, settings: settings, hasAlways: always, trace: [], now: now)
        }
        XCTAssertEqual(reason(start), .recordingNeverOn)
        settings.isOn = true
        settings.since = day.end.addingTimeInterval(60)
        XCTAssertEqual(reason(day.end), .beforeRecording(settings.since!))
        settings.since = start
        XCTAssertEqual(reason(start.addingTimeInterval(60)), .waitingForFirstPoint)
        XCTAssertEqual(reason(day.end.addingTimeInterval(60)), .nothingArrived)
        XCTAssertEqual(reason(start, always: false), .needsAlways)
    }

    func testExportedCSVAndGPXReadBack() throws {
        let points = [point(0, 35.0, speed: 1.5), point(1, 35.001)]
        let back = FootprintExport.parseCSV(FootprintExport.data(points, format: .csv))
        XCTAssertEqual(back.map(\.coordinate), points.map(\.coordinate))
        XCTAssertEqual(back.map(\.time), points.map(\.time))
        XCTAssertEqual(back.first?.speed, 1.5)
        XCTAssertEqual(FootprintImporter.kind(of: Data(), filename: "a.csv"), .csv)
        XCTAssertEqual(try FootprintXMLTrack.points(in: FootprintExport.data(points, format: .gpx)).count, 2)
    }
}

final class FootprintEditingTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Tokyo")!
    // 2026-12-02 10:00 in Tokyo.
    private let start = Date(timeIntervalSince1970: 1_796_173_200)

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func place(_ latitude: Double) -> FootprintCoordinate {
        FootprintCoordinate(latitude: latitude, longitude: 135.75)
    }

    private func sample() -> FootprintDay {
        FootprintDay(
            date: "2026-12-02", timeZone: zone.identifier,
            stays: [FootprintStay(arrival: at(0), departure: at(30), center: place(35.0), source: .file)],
            trips: [FootprintTrip(
                start: at(30), end: at(50), from: place(35.0), to: place(35.02),
                mode: .walk, confidence: 1, distance: 2_000, source: .file
            )]
        )
    }

    func testCuttingATripAndPartOfAStayCanBeUndone() {
        let original = sample()
        var day = original
        day.cut(from: at(30), to: at(50))
        XCTAssertEqual(day.trips, [])
        XCTAssertEqual(day.stays, original.stays)
        day.cut(from: at(10), to: at(20))
        XCTAssertEqual(day.stays.map(\.duration), [600, 600])
        day.restoreCuts(all: false)
        XCTAssertEqual(day.stays, original.stays)
        XCTAssertEqual(day.trips, [])
        day.restoreCuts(all: true)
        XCTAssertEqual(day.trips, original.trips)
        XCTAssertFalse(day.hasRemovals)
    }

    func testCuttingTheMiddleOfATripDividesIt() {
        var day = sample()
        day.cut(from: at(35), to: at(45))
        XCTAssertEqual(day.trips.map(\.distance), [500, 500])
        XCTAssertEqual(day.trips[0].to.latitude, 35.005, accuracy: 0.0001)
    }

    func testRewritingADayKeepsItsCuts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FootprintStore(rootURL: root)
        try store.write(sample(), origin: .userImport)
        try store.cut(from: at(30), to: at(50), day: "2026-12-02")
        try store.write(sample(), origin: .userImport)
        XCTAssertEqual(try store.day("2026-12-02")?.trips, [])
        try store.restoreAll(day: "2026-12-02")
        XCTAssertEqual(try store.day("2026-12-02")?.trips.count, 1)
    }

    func testSpikesAreFlaggedAndRemovedButFlightsAreNot() throws {
        func fix(_ minutes: Double, _ latitude: Double) -> FootprintPoint {
            FootprintPoint(time: at(minutes), latitude: latitude, longitude: 135.75, source: .recorded)
        }
        let spike = [fix(0, 35.0), fix(1, 35.001), fix(2, 35.2), fix(3, 35.002), fix(4, 35.003)]
        XCTAssertEqual(FootprintJump.find(in: spike).map(\.times), [[at(2)]])
        // One way, 600 km in an hour: a flight.
        XCTAssertEqual(FootprintJump.find(in: [fix(0, 35.0), fix(60, 40.4), fix(61, 40.401)]), [])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FootprintStore(rootURL: root)
        let database = try FootprintPointDatabase(url: root.appendingPathComponent("points.sqlite"))
        var track = (0..<20).map { fix(Double($0), 35.0) }
        track[10] = fix(10, 35.2)
        try database.insert(track)
        try FootprintImporter.refreshAfterEdit("2026-12-02", database: database, store: store, timeZone: zone)
        try store.setExcluded([at(10)], excluded: true, day: "2026-12-02")
        try FootprintImporter.refreshAfterEdit("2026-12-02", database: database, store: store, timeZone: zone)
        let day = try XCTUnwrap(store.day("2026-12-02"))
        XCTAssertEqual(day.excludedSeconds?.count, 1)
        XCTAssertEqual(day.totalDistance, 0)
        let exported = try FootprintExport.points(dates: ["2026-12-02"], store: store, database: database)
        XCTAssertEqual(exported.count, 19)
    }

    func testOverviewRanksCitiesAndListsWhatIsUnknown() {
        var other = sample()
        other.date = "2026-12-01"
        other.stays[0].center = place(36.0)
        let regions = [FootprintRegion.cell(for: place(35.0)): FootprintRegion(city: "Kyoto", country: "Japan")]
        var again = sample()
        again.date = "2026-11-30"
        let overview = FootprintOverview([sample(), other, again], regions: regions)
        XCTAssertEqual(overview.dayCount, 3)
        XCTAssertEqual(overview.distance, 6_000)
        XCTAssertEqual(overview.cities.map(\.name), ["Kyoto"])
        XCTAssertEqual(overview.cities.first?.days, ["2026-12-02", "2026-11-30"])
        XCTAssertEqual(overview.countries.first?.time, 3_600)
        XCTAssertEqual(overview.unresolved.map(\.cell), [FootprintRegion.cell(for: place(36.0))])
    }

    func testPlaceNamesPreferSomethingRecognisableOverAnAddress() {
        XCTAssertTrue(FootprintPlaceNames.looksLikeAddress("No. 85–99 Harbour St Sec 2"))
        XCTAssertEqual(
            FootprintPlaceNames.preferred(name: "No. 85–99 Harbour St Sec 2"), "Harbour St Sec 2"
        )
        XCTAssertFalse(FootprintPlaceNames.looksLikeAddress("Bistro Kyoto"))
        XCTAssertTrue(FootprintPlaceNames.looksLikeAddress("350, Samplecho"))
        XCTAssertTrue(FootprintPlaceNames.looksLikeAddress("537-6, Examplecho"))
        XCTAssertFalse(FootprintPlaceNames.looksLikeAddress("7-Eleven"))
        let pois = [(name: "Far Cafe", distance: 90.0), (name: "Corner Bath", distance: 30.0)]
        XCTAssertEqual(FootprintPlaceNames.preferred(pointsOfInterest: pois, name: "350, Samplecho"), "Corner Bath")
        XCTAssertEqual(FootprintPlaceNames.preferred(areas: ["Gion"], pointsOfInterest: pois, name: nil), "Gion")
        XCTAssertEqual(FootprintPlaceNames.preferred(name: "350, Samplecho"), "Samplecho")
        XCTAssertEqual(FootprintPlaceNames.preferred(name: "1 Main", neighbourhood: "Maple Court"), "Maple Court")
    }
}

final class FootprintRebuildTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Taipei")!
    private let desk = FootprintCoordinate(latitude: 23.0100, longitude: -29.7950)

    private func at(_ time: String) -> Date { FootprintTimestamp.date("2026-12-03T\(time)+08:00")! }

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A phone left on a desk: one fix a minute, scattered by a fixed
    /// pattern up to `metres` away.
    private func drift(_ metres: Double, accuracy: Double) -> [FootprintPoint] {
        (0..<137).map { minute in
            let angle = Double(minute) * 2.39996
            let reach = metres * Double((minute * 37) % 100) / 100
            return FootprintPoint(
                time: at("15:01:00").addingTimeInterval(Double(minute) * 60),
                latitude: desk.latitude + reach * cos(angle) / 111_000,
                longitude: desk.longitude + reach * sin(angle) / 102_000,
                horizontalAccuracy: accuracy, source: .recorded
            )
        }
    }

    func testRecorderFixesReplaceAPhotoDayAndItsStaleLine() throws {
        let folder = try root()
        let store = FootprintStore(rootURL: folder)
        let photo = FootprintPoint(time: at("09:44:00"), latitude: 23, longitude: -29.8, source: .photo)
        // As an earlier build left it: a photo stay and a line to a cached fix.
        var old = FootprintDay(date: "2026-12-03", timeZone: zone.identifier, stays: [
            FootprintStay(arrival: at("09:44:00"), departure: at("09:44:00"), center: photo.coordinate, source: .photo, photoCount: 1),
        ])
        old.parser = "fp-1.0"
        old.trips = [FootprintTrip(
            start: at("09:44:00"), end: at("10:33:00"), from: photo.coordinate,
            to: FootprintCoordinate(latitude: 23.007, longitude: -29.8),
            mode: .walk, confidence: 0.3, distance: 778, source: .recorded
        )]
        try store.write(old, origin: .recording)
        XCTAssertEqual(try store.day("2026-12-03")?.trips, [], "the old long line is not shown")

        for (metres, accuracy) in [(25.0, 30.0), (140, 65), (220, 140), (400, 250)] {
            let database = try FootprintPointDatabase(url: folder.appendingPathComponent("\(Int(accuracy)).sqlite"))
            try database.insert(drift(metres, accuracy: accuracy))
            try store.write(old, origin: .userImport)
            try FootprintImporter.rebuildRecordedDay("2026-12-03", database: database, store: store, photos: [photo], timeZone: zone)
            let day = try XCTUnwrap(store.day("2026-12-03"))
            XCTAssertEqual(day.totalDistance, 0, accuracy: 1, "drift at \(accuracy) m is not travel")
            XCTAssertTrue(day.trips.isEmpty)
            // Fixes too poor to place anything still clear the stale line.
            guard accuracy <= 150 else { continue }
            let recorded = day.stays.filter { $0.source == .recorded }
            XCTAssertEqual(recorded.count, 1, "one stay at the desk for \(accuracy) m")
            XCTAssertLessThan(recorded.first?.center.distance(to: desk) ?? .infinity, 60)
        }
    }
}

final class FootprintPanelTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Tokyo")!

    private func date(_ text: String) -> Date { FootprintTimestamp.date(text + "+09:00")! }

    func testHoursShareDistanceByTimeAndAverageHeights() {
        let place = FootprintCoordinate(latitude: 35, longitude: 135.76)
        var day = FootprintDay(date: "2026-11-18", timeZone: zone.identifier)
        day.trips = [FootprintTrip(
            start: date("2026-11-18T09:45:00"), end: date("2026-11-18T10:15:00"),
            from: place, to: place, mode: .walk, confidence: 1, distance: 3_000, source: .recorded
        )]
        let points = [10.0, 20].map {
            FootprintPoint(time: date("2026-11-18T09:50:00"), latitude: 35, longitude: 135.76, altitude: $0, source: .recorded)
        }
        let hours = FootprintHour.buckets(day: day, points: points, timeZone: zone)
        XCTAssertEqual(hours[9].distance, 1_500, accuracy: 0.001)
        XCTAssertEqual(hours[10].distance, 1_500, accuracy: 0.001)
        XCTAssertEqual(hours[9].altitude, 15)
        XCTAssertNil(hours[10].altitude)
    }

    func testRangesStartWhereTheyShould() {
        XCTAssertEqual(FootprintRange.week.firstDay(today: "2026-12-03"), "2026-11-27")
        XCTAssertEqual(FootprintRange.month.firstDay(today: "2026-12-03"), "2026-12-01")
        XCTAssertEqual(FootprintRange.year.firstDay(today: "2026-12-03"), "2026-01-01")
        XCTAssertTrue(FootprintRange.all.includes("2015-10-01", today: "2026-12-03"))
        XCTAssertFalse(FootprintRange.week.includes("2026-11-26", today: "2026-12-03"))
    }

    func testAnOlderPointDatabaseGainsHeights() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let first = try FootprintPointDatabase(url: url)
        let point = FootprintPoint(time: date("2026-11-18T09:00:00"), latitude: 35, longitude: 135.76, altitude: 42, source: .recorded)
        try first.insert([point])
        let again = try FootprintPointDatabase(url: url)
        XCTAssertEqual(try again.points(from: .distantPast, to: .distantFuture).map(\.altitude), [42])
    }
}

final class FootprintSourceTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Taipei")!
    private func at(_ time: String) -> Date { FootprintTimestamp.date("2026-11-30T\(time)+08:00")! }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func walk(_ source: FootprintSource, from: String, latitude: Double) -> [FootprintPoint] {
        (0..<10).map {
            FootprintPoint(time: at(from).addingTimeInterval(Double($0) * 60),
                           latitude: latitude + Double($0) * 0.001, longitude: -29.8, horizontalAccuracy: 10, source: source)
        }
    }

    func testBackupCSVColumnsAreRead() {
        let csv = """
        dataTime,locType,longitude,latitude,heading,accuracy,speed,distance,isBackForeground,stepType
        1795996800,1,-29.7999,22.9951,0,12,-1,0,1,0
        1795996860,1,-29.7989,22.9961,0,12,1.4,150,1,0
        """
        let points = FootprintExport.parseCSV(Data(csv.utf8))
        XCTAssertEqual(points.map(\.horizontalAccuracy), [12, 12])
        XCTAssertEqual(points.map(\.speed), [nil, 1.4])
        XCTAssertEqual(points.first?.coordinate.longitude, -29.7999)
        XCTAssertEqual(points.first?.time.timeIntervalSince1970, 1_795_996_800)
    }

    func testRecorderBeatsWorkoutBeatsPhotosAndHealthStaysOffTheSyncedFile() throws {
        let root = try folder()
        let store = FootprintStore(rootURL: root, cacheDirectory: try folder())
        var saved = FootprintDay(date: "2026-11-30", timeZone: zone.identifier)
        func trip(_ source: FootprintSource, _ from: String, _ to: String) -> FootprintTrip {
            let a = FootprintCoordinate(latitude: 22.99, longitude: -29.8)
            let b = FootprintCoordinate(latitude: 22.993, longitude: -29.8)
            return FootprintTrip(start: at(from), end: at(to), from: a, to: b, mode: .walk, confidence: 1, distance: 330, source: source)
        }
        saved.trips = [trip(.photo, "09:00:00", "09:09:00"), trip(.recorded, "12:00:00", "12:09:00")]
        try store.write(saved, origin: .userImport)
        try store.workouts.apply([
            FootprintWorkoutRoute(id: "a", mode: .run, points: walk(.workout, from: "09:00:00", latitude: 22.99)),
            FootprintWorkoutRoute(id: "b", mode: .run, points: walk(.workout, from: "12:00:00", latitude: 22.99)),
        ], timeZone: zone)
        XCTAssertEqual(try store.day("2026-11-30")?.trips.map(\.source), [.workout, .recorded])
        XCTAssertEqual(store.summaryDays().first?.trips.count, 2)
        let file = try String(contentsOf: store.url(forDay: "2026-11-30"), encoding: .utf8)
        XCTAssertFalse(file.contains("workout"))
        let context = DiaryDraftContext.footprintTripCount(try store.day("2026-11-30"))
        XCTAssertEqual(context, 1)
        try store.deleteDay("2026-11-30", timeZone: zone)
        XCTAssertNil(try store.day("2026-11-30"))
        try store.workouts.apply([], removing: ["a", "b"], timeZone: zone)
        XCTAssertTrue(store.workouts.days().isEmpty)
    }

    func testLinkedFolderImportsOnlyWhatChangedAndNoticesALostFolder() throws {
        let linked = try folder(), root = try folder()
        let bookmark = try FootprintLinkedFolder.bookmark(for: linked)
        guard case .ready = FootprintLinkedFolder.resolve(bookmark) else { return XCTFail("not resolved") }
        let rows = walk(.file, from: "09:00:00", latitude: 22.99).map {
            "\($0.time.timeIntervalSince1970),1,\($0.coordinate.longitude),\($0.coordinate.latitude),0,10,-1,0,1,0"
        }
        let header = "dataTime,locType,longitude,latitude,heading,accuracy,speed,distance,isBackForeground,stepType"
        try ([header] + rows).joined(separator: "\n").write(to: linked.appendingPathComponent("all.csv"), atomically: true, encoding: .utf8)
        try Data(repeating: 0, count: 16 + 0).appending("T-DB").write(to: linked.appendingPathComponent("default.backup"))
        let store = FootprintStore(rootURL: root, cacheDirectory: try folder())
        let database = try FootprintPointDatabase(url: root.appendingPathComponent("p.sqlite"))
        var ledger = FootprintLinkedFolder.Ledger()
        let first = try FootprintLinkedFolder.sync(folder: linked, ledger: &ledger, store: store, database: database, timeZone: zone)
        XCTAssertEqual(first.filesRead, 1)
        XCTAssertEqual(first.daysWritten, 1)
        XCTAssertTrue(first.foundRealm)
        let again = try FootprintLinkedFolder.sync(folder: linked, ledger: &ledger, store: store, database: database, timeZone: zone)
        XCTAssertEqual(again.filesRead, 0)
        try store.deleteDay("2026-11-30", timeZone: zone)
        ledger = [:]
        _ = try FootprintLinkedFolder.sync(folder: linked, ledger: &ledger, store: store, database: database, timeZone: zone)
        XCTAssertNil(try store.day("2026-11-30"), "a deleted day stays deleted")
        try FileManager.default.removeItem(at: linked)
        XCTAssertEqual(FootprintLinkedFolder.resolve(bookmark), .lost)
    }
}

private extension Data {
    func appending(_ text: String) -> Data { self + Data((text + "....").utf8) }
}

private extension DiaryDraftContext {
    static func footprintTripCount(_ day: FootprintDay?) -> Int {
        DiaryDraftContext.make(
            date: "2026-11-30", timeZone: TimeZone(identifier: "Asia/Taipei")!,
            footprint: day, placeNames: [], media: [], title: "", existingText: "", includeLocations: true
        ).trips.count
    }
}

final class FootprintInferredTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Taipei")!
    private func at(_ time: String) -> Date { FootprintTimestamp.date("2026-12-02T\(time)+08:00")! }

    func testModeFollowsImpliedSpeed() {
        XCTAssertEqual(FootprintLeg.mode(distance: 1_000, duration: 900), .walk)
        XCTAssertEqual(FootprintLeg.mode(distance: 60_000, duration: 4_300), .drive)
        // A long way with a long wait in between is not a walk.
        XCTAssertEqual(FootprintLeg.mode(distance: 40_000, duration: 36_000), .drive)
        XCTAssertEqual(FootprintLeg.mode(distance: 2_000_000, duration: 10_800), .flight)
    }

    func testCacheKeyIsStableAndCarriesTheMode() {
        let a = FootprintCoordinate(latitude: 23.511201, longitude: -29.194396)
        let b = FootprintCoordinate(latitude: 23.4791, longitude: -29.5589)
        let near = FootprintCoordinate(latitude: 23.511204, longitude: -29.194399)
        XCTAssertEqual(
            FootprintLeg.cacheKey(a, b, mode: .drive), FootprintLeg.cacheKey(near, b, mode: .drive)
        )
        XCTAssertNotEqual(FootprintLeg.cacheKey(a, b, mode: .drive), FootprintLeg.cacheKey(a, b, mode: .walk))
        XCTAssertNotEqual(FootprintLeg.cacheKey(a, b, mode: .drive), FootprintLeg.cacheKey(b, a, mode: .drive))
    }

    func testPhotoPlacesFarApartLeaveAGapThatIsNeverCounted() throws {
        let points = [("09:00:00", 23.5112, -29.1944), ("10:30:00", 23.4791, -29.5589), ("10:31:00", 23.4793, -29.5588)].map {
            FootprintPoint(time: at($0.0), latitude: $0.1, longitude: $0.2, source: .photo)
        }
        let day = try XCTUnwrap(FootprintParser.days(from: points, timeZone: zone).first)
        let legs = FootprintLeg.gaps(in: day)
        XCTAssertEqual(legs.count, 1)
        XCTAssertEqual(day.totalDistance, 0)
        let arc = FootprintInferredRoute.arc(from: legs[0].from.center, to: legs[0].to.center)
        XCTAssertEqual(arc.coordinates.first!.distance(to: legs[0].from.center), 0, accuracy: 1)
        XCTAssertEqual(arc.coordinates.last!.distance(to: legs[0].to.center), 0, accuracy: 1)
    }
}

final class FootprintHeatTests: XCTestCase {
    func testHeatCountsEachPlaceOnceADayAndEndsWithTheBusiest() {
        let home = FootprintCoordinate(latitude: 23.0001, longitude: -29.7999)
        let away = FootprintCoordinate(latitude: 24.1, longitude: -28.5)
        let when = Date(timeIntervalSince1970: 1_795_000_000)
        func day(_ date: String, _ places: [FootprintCoordinate]) -> FootprintDay {
            FootprintDay(date: date, timeZone: "UTC", stays: places.map {
                FootprintStay(arrival: when, departure: when, center: $0, source: .recorded)
            })
        }
        let heat = FootprintLifetime([
            day("2026-11-01", [home, home, away]), day("2026-11-02", [home]),
        ]).heat
        XCTAssertEqual(heat.map(\.days), [1, 2])
        XCTAssertEqual(heat.last?.center, home)
    }
}

final class FootprintReplayTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_795_000_000)

    func testPlaybackGlidesThroughADayInTwentyToThirtySeconds() throws {
        let a = FootprintCoordinate(latitude: 23.0000, longitude: -29.8000)
        let b = FootprintCoordinate(latitude: 23.0090, longitude: -29.8000)
        // A walk with a metre or two of jitter on every fix.
        let path: [[Double]] = (0...100).map { (step: Int) -> [Double] in
            let latitude: Double = 23.0 + Double(step) * 0.00009
            let jitter: Double = step % 2 == 0 ? 0.00001 : -0.00001
            return [latitude, -29.8 + jitter]
        }
        var day = FootprintDay(date: "2026-11-18", timeZone: "UTC", stays: [
            FootprintStay(arrival: start, departure: start.addingTimeInterval(3_600), center: a, source: .recorded),
            FootprintStay(arrival: start.addingTimeInterval(4_500), departure: start.addingTimeInterval(9_000), center: b, source: .recorded),
        ])
        day.trips = [FootprintTrip(
            start: start.addingTimeInterval(3_600), end: start.addingTimeInterval(4_500),
            from: a, to: b, mode: .walk, confidence: 1, distance: 1_000, path: path, source: .recorded
        )]
        let track = FootprintReplayTrack(day: day)
        XCTAssertTrue((FootprintReplayTrack.shortest...FootprintReplayTrack.longest).contains(track.duration))
        XCTAssertEqual(track.segments.map(\.isMove), [false, true, false])
        XCTAssertLessThan(track.segments[1].distance, 1_030, "jitter is smoothed away")
        // One sample per 60 Hz frame: the marker never hops.
        let frames = Int(track.duration * 60)
        var last = try XCTUnwrap(track.sample(0))
        var largest = 0.0, previous = last.time
        for frame in 1...frames {
            let now = try XCTUnwrap(track.sample(Double(frame) / Double(frames)))
            largest = max(largest, now.coordinate.distance(to: last.coordinate))
            XCTAssertGreaterThanOrEqual(now.time, previous)
            previous = now.time
            last = now
        }
        XCTAssertLessThan(largest, 12)
        XCTAssertEqual(last.coordinate.distance(to: b), 0, accuracy: 1)
    }

    /// Two stops with a route that starts late and ends early, then a third
    /// place nothing leads to.
    private var brokenDay: FootprintDay {
        let start = FootprintTimestamp.date("2026-11-18T08:00:00+00:00")!
        func at(_ latitude: Double) -> FootprintCoordinate { FootprintCoordinate(latitude: latitude, longitude: 120.2) }
        func stay(_ latitude: Double, _ from: Double, _ to: Double) -> FootprintStay {
            FootprintStay(
                arrival: start.addingTimeInterval(from), departure: start.addingTimeInterval(to),
                center: at(latitude), source: .recorded
            )
        }
        func trip(_ a: Double, _ b: Double, _ from: Double, _ to: Double) -> FootprintTrip {
            FootprintTrip(
                start: start.addingTimeInterval(from), end: start.addingTimeInterval(to), from: at(a), to: at(b),
                mode: .walk, confidence: 1, distance: at(a).distance(to: at(b)), source: .recorded
            )
        }
        return FootprintDay(date: "2026-11-18", timeZone: "UTC", stays: [
            stay(23.000, 0, 600), stay(23.020, 1_800, 2_400), stay(23.100, 6_000, 6_600),
        ], trips: [
            // Begins 300 m out and gives way to a second piece half way.
            trip(23.003, 23.010, 700, 1_200), trip(23.010, 23.018, 1_200, 1_700),
        ])
    }

    func testReplayIsOneUnbrokenLine() throws {
        let track = FootprintReplayTrack(day: brokenDay)
        for (before, after) in zip(track.segments, track.segments.dropFirst()) {
            let end = try XCTUnwrap(before.path.last), begin = try XCTUnwrap(after.path.first)
            XCTAssertLessThan(end.distance(to: begin), 1, "\(before.id) to \(after.id)")
            XCTAssertEqual(after.begins, before.begins + before.lasts, accuracy: 1e-6)
        }
        XCTAssertEqual(track.segments.filter { $0.isMove && $0.isEstimated }.count, 1, "only the far gap")
        let frames = Int(track.duration * 60)
        var last = try XCTUnwrap(track.sample(0))
        for frame in 1...frames {
            let now = try XCTUnwrap(track.sample(Double(frame) / Double(frames)))
            // 9 km of gap is the longest stretch, at well under 60 m a frame.
            XCTAssertLessThan(now.coordinate.distance(to: last.coordinate), 60)
            last = now
        }
    }

    func testTravelBetweenStopsKeepsOneSpeed() throws {
        let track = FootprintReplayTrack(day: brokenDay)
        let first = try XCTUnwrap(track.segments.firstIndex { $0.isMove })
        let pieces = track.segments[first...].prefix { $0.isMove }
        XCTAssertEqual(pieces.count, 2)
        let begins = pieces.first!.begins, ends = pieces.last!.begins + pieces.last!.lasts
        func position(_ share: Double) -> FootprintCoordinate {
            track.sample((begins + (ends - begins) * share) / track.duration)!.coordinate
        }
        // Equal times in the middle cover equal ground, across the join of the
        // two pieces, and pulling away is slower.
        let steps = stride(from: 0.2, to: 0.75, by: 0.05).map { position($0).distance(to: position($0 + 0.05)) }
        XCTAssertEqual(steps.min()!, steps.max()!, accuracy: steps.max()! * 0.02)
        XCTAssertLessThan(position(0).distance(to: position(0.05)), steps.min()! * 0.6)
    }

    func testAStillMapGetsTheSameJoins() {
        XCTAssertEqual(FootprintReplayTrack.joins(day: brokenDay).count, 3)
    }
}
