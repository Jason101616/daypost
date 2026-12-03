import Foundation
import XCTest
@testable import LocalJournalCore

final class FootprintYearSummaryTests: XCTestCase {
    private let zone = "Asia/Tokyo"
    private let home = FootprintCoordinate(latitude: 35.0000, longitude: 135.7600)
    private let cafe = FootprintCoordinate(latitude: 35.0200, longitude: 135.7600)
    private let osaka = FootprintCoordinate(latitude: 34.7000, longitude: 135.5000)

    private func date(_ day: String, _ time: String) -> Date {
        FootprintTimestamp.date(day + "T" + time + "+09:00")!
    }

    private func stay(
        _ day: String, _ place: FootprintCoordinate, _ from: String, _ to: String,
        night: Bool = false, name: String? = nil
    ) -> FootprintStay {
        FootprintStay(
            arrival: date(day, from), departure: date(day, to), center: place, sourceName: name,
            source: .recorded, continuesToNextDay: night
        )
    }

    private func trip(
        _ day: String, _ a: FootprintCoordinate, _ b: FootprintCoordinate, _ from: String,
        distance: Double, source: FootprintSource = .recorded
    ) -> FootprintTrip {
        FootprintTrip(
            start: date(day, from), end: date(day, from).addingTimeInterval(1800), from: a, to: b,
            mode: .car, confidence: 1, distance: distance, source: source
        )
    }

    private func day(_ date: String, stays: [FootprintStay], trips: [FootprintTrip] = []) -> FootprintDay {
        FootprintDay(date: date, timeZone: zone, stays: stays, trips: trips)
    }

    private var regions: [String: FootprintRegion] {
        // Home and the cafe share one 5 km cell.
        [
            FootprintRegion.cell(for: home): FootprintRegion(city: "Kyoto", country: "Japan"),
            FootprintRegion.cell(for: osaka): FootprintRegion(city: "Osaka", country: "Japan"),
        ]
    }

    private var history: [FootprintDay] {
        [
            day("2025-11-02", stays: [stay("2025-11-02", home, "20:00:00", "23:00:00", night: true)]),
            day("2026-01-05", stays: [
                stay("2026-01-05", home, "07:00:00", "08:00:00", night: true),
                stay("2026-01-05", cafe, "09:00:00", "10:00:00", name: "Corner Cafe"),
                stay("2026-01-05", home, "21:00:00", "23:00:00", night: true),
            ], trips: [trip("2026-01-05", home, cafe, "08:00:00", distance: 2_500)]),
            day("2026-03-10", stays: [
                stay("2026-03-10", home, "07:00:00", "08:00:00", night: true),
                stay("2026-03-10", osaka, "10:00:00", "12:00:00", name: "Castle"),
                stay("2026-03-10", cafe, "14:00:00", "15:00:00", name: "Corner Cafe"),
                stay("2026-03-10", home, "21:00:00", "23:00:00", night: true),
            ], trips: [
                trip("2026-03-10", home, osaka, "08:00:00", distance: 45_000),
                trip("2026-03-10", osaka, cafe, "13:00:00", distance: 44_000),
            ]),
            // Photos only: a line between two pictures is not distance.
            day("2026-03-11", stays: [stay("2026-03-11", home, "07:00:00", "08:00:00", night: true)], trips: [
                trip("2026-03-11", home, osaka, "09:00:00", distance: 900_000, source: .photo),
            ]),
        ]
    }

    private func summary(_ year: String, today: String = "2026-12-31") -> FootprintYearSummary {
        FootprintYearSummary(year: year, days: history, regions: regions, today: today)
    }

    func testDistanceCountsOnlyMeasuredRoutes() {
        let summary = summary("2026")
        XCTAssertEqual(summary.distance, 91_500)
        XCTAssertEqual(summary.tripCount, 3)
        XCTAssertEqual(summary.photoOnlyDays, 0)
        XCTAssertEqual(summary.months[2].distance, 89_000)
        XCTAssertEqual(summary.months[2].days, 2)
        XCTAssertEqual(summary.busiestMonth?.month, 3)
        XCTAssertEqual(summary.longestDay?.date, "2026-03-10")
        XCTAssertEqual(summary.longestDay?.distance, 89_000)
        // The gap between the Corner Cafe and home on 5 January adds nothing.
        XCTAssertFalse(FootprintLeg.gaps(in: history[1]).isEmpty)
    }

    func testCitiesNewThisYearExcludeEarlierOnes() {
        let summary = summary("2026")
        XCTAssertEqual(summary.cities.map(\.name), ["Kyoto", "Osaka"])
        XCTAssertEqual(summary.newCities, ["Osaka"])
        XCTAssertEqual(summary.newCountries, [])
        XCTAssertFalse(summary.isFirstRecordedYear)
        XCTAssertEqual(summary.unnamedAreas, 0)

        let first = self.summary("2025")
        XCTAssertTrue(first.isFirstRecordedYear)
        XCTAssertEqual(first.newCities, ["Kyoto"])
    }

    func testUnnamedAreasAreReported() {
        let summary = FootprintYearSummary(year: "2026", days: history, regions: [:], today: "2026-12-31")
        XCTAssertTrue(summary.cities.isEmpty)
        XCTAssertEqual(summary.unnamedAreas, 2)
    }

    func testHomeFarthestAndMostVisited() {
        let summary = summary("2026")
        XCTAssertTrue(summary.hasHome)
        XCTAssertEqual(summary.farthest?.date, "2026-03-10")
        XCTAssertEqual(summary.farthest?.name, "Castle")
        XCTAssertEqual(summary.farthest?.city, "Osaka")
        XCTAssertEqual(summary.farthest?.distance ?? 0, home.distance(to: osaka), accuracy: 1)
        // Home is where the nights are, so it is not the most visited place.
        XCTAssertEqual(summary.mostVisited?.name, "Corner Cafe")
        XCTAssertEqual(summary.mostVisited?.days, 2)
    }

    func testPartialAndEmptyYears() {
        let current = summary("2026", today: "2026-02-01")
        XCTAssertTrue(current.isCurrentYear)
        XCTAssertEqual(current.daysElapsed, 32)
        let empty = summary("2024")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.daysElapsed, 366)
        XCTAssertNil(empty.longestDay)
        XCTAssertNil(empty.farthest)
        XCTAssertNil(empty.busiestMonth)
        XCTAssertNil(empty.firstTrip)
        XCTAssertEqual(FootprintYearSummary.years(in: history), ["2025", "2026"])
    }

    func testFirstAndLastTrip() {
        let summary = summary("2026")
        XCTAssertEqual(summary.firstTrip?.date, "2026-01-05")
        XCTAssertEqual(summary.lastTrip?.date, "2026-03-10")
        XCTAssertEqual(summary.lastTrip?.distance, 44_000)
        XCTAssertEqual(summary.lines.count, 3)
    }

    func testNoHomeWithoutEnoughNights() {
        let one = [history[1]]
        XCTAssertNil(FootprintHome.find(days: one, frequentPlaces: [], names: []))
        XCTAssertEqual(
            FootprintHome.find(days: one, frequentPlaces: [FootprintFrequentPlace(name: "Home", coordinate: cafe)], names: []),
            cafe
        )
    }
}
