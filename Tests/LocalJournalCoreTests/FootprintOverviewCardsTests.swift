import Foundation
import XCTest
@testable import LocalJournalCore

final class FootprintOverviewCardsTests: XCTestCase {
    private let kyoto = FootprintCoordinate(latitude: 35.0000, longitude: 135.7600)
    private let osaka = FootprintCoordinate(latitude: 34.7000, longitude: 135.5000)
    private let paris = FootprintCoordinate(latitude: 48.8500, longitude: 2.3500)

    private var regions: [String: FootprintRegion] {
        [
            FootprintRegion.cell(for: kyoto): FootprintRegion(city: "Kyoto", country: "Japan"),
            FootprintRegion.cell(for: osaka): FootprintRegion(city: "Osaka", country: "Japan"),
            FootprintRegion.cell(for: paris): FootprintRegion(city: "Paris", country: "France"),
        ]
    }

    private func day(_ date: String, at places: [FootprintCoordinate]) -> FootprintDay {
        let noon = FootprintTimestamp.date(date + "T12:00:00+00:00")!
        return FootprintDay(date: date, timeZone: "UTC", stays: places.enumerated().map { index, place in
            FootprintStay(
                arrival: noon.addingTimeInterval(Double(index) * 3_600),
                departure: noon.addingTimeInterval(Double(index) * 3_600 + 1_800),
                center: place, sourceName: nil, source: .recorded
            )
        })
    }

    private var history: [FootprintDay] {
        [
            day("2023-12-31", at: [paris]),
            day("2024-01-01", at: [kyoto, osaka]),
            day("2024-12-31", at: [kyoto]),
            day("2025-01-01", at: [paris]),
            day("2026-06-01", at: [osaka]),
        ]
    }

    func testCardsRunAllTimeThenYearsNewestFirst() {
        let snapshot = FootprintOverviewSnapshot(history, regions: regions)
        XCTAssertEqual(snapshot.cards.map(\.id), ["all", "2026", "2025", "2024", "2023"])
        XCTAssertEqual(snapshot.cards[0].dayCount, 5)
        XCTAssertEqual(snapshot.cards[0].firstDay, "2023-12-31")
    }

    func testAYearEndsWithItsLastDay() {
        let card = FootprintOverviewSnapshot(history, regions: regions).cards.first { $0.year == "2024" }!
        XCTAssertEqual(card.dayCount, 2)
        XCTAssertEqual(card.firstDay, "2024-01-01")
        for place in card.cities + card.countries {
            XCTAssertTrue(place.days.allSatisfy { $0.hasPrefix("2024-") }, place.name)
        }
    }

    func testCountersAreTheListedPlaces() {
        for card in FootprintOverviewSnapshot(history, regions: regions).cards {
            let days = history.filter { card.year == nil || $0.date.hasPrefix(card.year!) }
            XCTAssertEqual(card.dayCount, days.count, card.id)
            XCTAssertFalse(card.cities.isEmpty, card.id)
            XCTAssertFalse(card.countries.isEmpty, card.id)
            XCTAssertTrue(card.cities.allSatisfy { $0.days.count <= card.dayCount }, card.id)
        }
        let all = FootprintOverviewSnapshot(history, regions: regions).cards[0]
        XCTAssertEqual(Set(all.cities.map(\.name)), ["Kyoto", "Osaka", "Paris"])
        XCTAssertEqual(Set(all.countries.map(\.name)), ["Japan", "France"])
    }

    func testUnnamedCellsAreListedOnceAndNamedOnesShowAtOnce() {
        var known = regions
        known[FootprintRegion.cell(for: paris)] = nil
        let snapshot = FootprintOverviewSnapshot(history, regions: known)
        XCTAssertEqual(snapshot.unresolved.map(\.cell), [FootprintRegion.cell(for: paris)])
        XCTAssertEqual(snapshot.cards[0].countries.map(\.name), ["Japan"])
    }

    func testAnEmptyNameIsNotAPlace() {
        var known = regions
        known[FootprintRegion.cell(for: paris)] = FootprintRegion(city: "", country: "")
        let card = FootprintOverviewSnapshot(history, regions: known).cards[0]
        XCTAssertEqual(card.cities.map(\.name).sorted(), ["Kyoto", "Osaka"])
        XCTAssertEqual(card.countries.map(\.name), ["Japan"])
    }

    func testSnapshotSurvivesTheCache() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = FootprintOverviewSnapshotCache(url: url)
        XCTAssertNil(cache.load())
        let snapshot = FootprintOverviewSnapshot(history, regions: regions)
        cache.save(snapshot)
        XCTAssertEqual(cache.load(), snapshot)
    }

    /// Years of days, several stays each. The times are printed rather than
    /// asserted: they depend on the machine.
    func testALongHistory() throws {
        let start = FootprintTimestamp.date("2019-10-01T12:00:00+00:00")!
        let days = (0..<2_600).map { index in
            let date = FootprintCalendar.dayString(for: start.addingTimeInterval(Double(index) * 86_400), in: TimeZone(identifier: "UTC")!)
            return day(date, at: (0..<5).map { stop in
                FootprintCoordinate(latitude: 30 + Double((index + stop * 7) % 90) * 0.06, longitude: 130 + Double(index % 11) * 0.06)
            })
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = FootprintOverviewSnapshotCache(url: url)
        var begin = Date()
        let snapshot = FootprintOverviewSnapshot(days, regions: [:])
        let built = Date().timeIntervalSince(begin)
        cache.save(snapshot)
        begin = Date()
        XCTAssertNotNil(cache.load())
        print(String(format: "OVERVIEW-TIMING 2600 days: build %.0f ms, cached load %.0f ms", built * 1_000, Date().timeIntervalSince(begin) * 1_000))
        XCTAssertEqual(snapshot.cards[0].dayCount, 2_600)
        XCTAssertTrue(snapshot.cards.dropFirst().allSatisfy { $0.dayCount <= 366 })
        XCTAssertLessThanOrEqual(snapshot.cards[0].dots.count, FootprintPeriodCard.dotLimit)
    }

    func testFramingKeepsToThePlacesAroundTheBusiestOne() {
        let townA = FootprintCoordinate(latitude: 10.37, longitude: 20.04)
        let townB = FootprintCoordinate(latitude: 10.34, longitude: 20.19)
        let farAway = FootprintCoordinate(latitude: -30.59, longitude: 114.30)
        XCTAssertEqual(FootprintPeriodCard.focus(of: [townA, farAway, townB]), [townA, townB])
        XCTAssertEqual(FootprintPeriodCard.focus(of: []), [])
    }
}
