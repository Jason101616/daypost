import Foundation
import XCTest
@testable import LocalJournalCore

final class FootprintSharePrivacyTests: XCTestCase {
    private let home = FootprintCoordinate(latitude: 35.0000, longitude: 135.7600)
    private let hotel = FootprintCoordinate(latitude: 35.1000, longitude: 135.7600)
    private let park = FootprintCoordinate(latitude: 35.0500, longitude: 135.7600)

    private func date(_ day: String, _ time: String) -> Date {
        FootprintTimestamp.date(day + "T" + time + "+09:00")!
    }

    private func stay(_ day: String, _ place: FootprintCoordinate, _ from: String, _ to: String, name: String, night: Bool = false) -> FootprintStay {
        FootprintStay(
            arrival: date(day, from), departure: date(day, to), center: place, sourceName: name,
            source: .recorded, continuesToNextDay: night
        )
    }

    private var day: FootprintDay {
        let date = "2026-05-02"
        return FootprintDay(date: date, timeZone: "Asia/Tokyo", stays: [
            stay(date, home, "06:00:00", "09:00:00", name: "Maple Street"),
            stay(date, park, "11:00:00", "12:00:00", name: "Park"),
            stay(date, hotel, "22:00:00", "23:00:00", name: "Grand Hotel", night: true),
        ], trips: [
            FootprintTrip(
                start: self.date(date, "09:00:00"), end: self.date(date, "11:00:00"), from: home, to: park,
                mode: .walk, confidence: 1, distance: 5_560, source: .recorded
            ),
            FootprintTrip(
                start: self.date(date, "12:00:00"), end: self.date(date, "13:00:00"), from: park, to: hotel,
                mode: .car, confidence: 1, distance: 5_560, source: .recorded
            ),
        ])
    }

    func testNightPlacesAreCutFromRoutesDotsAndNames() {
        let privacy = FootprintSharePrivacy(shared: [day.date], history: [day], frequentPlaces: [], names: [])
        XCTAssertTrue(privacy.hides(home))
        XCTAssertTrue(privacy.hides(hotel))
        XCTAssertFalse(privacy.hides(park))
        let track = FootprintShareTrack(days: [day], privacy: privacy, names: [])
        XCTAssertEqual(track.placeNames, ["Park"])
        XCTAssertEqual(track.dots, [park])
        XCTAssertEqual(track.lines.count, 2)
        for point in track.lines.flatMap({ $0 }) {
            XCTAssertGreaterThanOrEqual(point.distance(to: home), 500)
            XCTAssertGreaterThanOrEqual(point.distance(to: hotel), 500)
        }
        // The cut ends sit just outside the circle, and the park is untouched.
        XCTAssertEqual(track.lines[0].first!.distance(to: home), 501, accuracy: 2)
        XCTAssertEqual(track.lines[0].last, park)
        XCTAssertEqual(track.lines[1].last!.distance(to: hotel), 501, accuracy: 2)
    }

    func testWithoutPrivacyEverythingShows() {
        let track = FootprintShareTrack(days: [day], privacy: .none, names: [])
        XCTAssertEqual(track.placeNames.count, 3)
        XCTAssertEqual(track.lines.first?.first, home)
    }

    func testAStraightStretchThroughACircleIsSplit() {
        let west = FootprintCoordinate(latitude: 35.0000, longitude: 135.7400)
        let east = FootprintCoordinate(latitude: 35.0000, longitude: 135.7800)
        let privacy = FootprintSharePrivacy(centers: [home])
        // No point of the line is inside; the segment itself passes over home.
        let pieces = privacy.trimmed([[west, east]])
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(pieces[0].first, west)
        XCTAssertEqual(pieces[1].last, east)
        XCTAssertEqual(pieces[0].last!.distance(to: home), 501, accuracy: 2)
        XCTAssertEqual(pieces[1].first!.distance(to: home), 501, accuracy: 2)
    }

    func testRoutesWhollyInsideAreDropped() {
        let near = FootprintCoordinate(latitude: 35.0020, longitude: 135.7600)
        let privacy = FootprintSharePrivacy(centers: [home])
        XCTAssertEqual(privacy.trimmed([[home, near, home], [home, home]]), [])
        XCTAssertEqual(privacy.trimmed([[park, hotel]]), [[park, hotel]])
    }

    func testCrossingTheDateLine() {
        let center = FootprintCoordinate(latitude: 0, longitude: 179.9999)
        let west = FootprintCoordinate(latitude: 0, longitude: 179.98)
        let east = FootprintCoordinate(latitude: 0, longitude: -179.98)
        XCTAssertEqual(FootprintSharePrivacy(centers: [center]).trimmed([[west, east]]).count, 2)
        let bounds = FootprintBounds([west, east])!
        XCTAssertLessThan(bounds.longitudeSpan, 0.1)
        XCTAssertEqual(abs(bounds.center.longitude), 180, accuracy: 0.001)
    }

    func testRecurringNightsAndMarkedPlacesAreHiddenOnOtherDays() {
        let nights = (10...12).map { number -> FootprintDay in
            let date = "2026-04-\(number)"
            return FootprintDay(date: date, timeZone: "Asia/Tokyo", stays: [stay(date, home, "22:00:00", "23:00:00", name: "Somewhere", night: true)])
        }
        let shared = FootprintDay(date: "2026-06-01", timeZone: "Asia/Tokyo", stays: [stay("2026-06-01", park, "12:00:00", "13:00:00", name: "Park")])
        let privacy = FootprintSharePrivacy(
            shared: [shared.date], history: nights + [shared],
            frequentPlaces: [FootprintFrequentPlace(name: "Gym", coordinate: hotel)], names: []
        )
        XCTAssertTrue(privacy.hides(home))
        XCTAssertTrue(privacy.hides(hotel))
        XCTAssertFalse(privacy.hides(park))
        let work = FootprintSharePrivacy(
            shared: [shared.date], history: [shared], frequentPlaces: [],
            names: [JournalLocationName(clusterKey: FootprintPlaceNames.key(for: park, userNamed: true), name: "Work")]
        )
        XCTAssertTrue(work.hides(park))
    }

    func testPhotosWithoutAPositionFollowTheDay() {
        let privacy = FootprintSharePrivacy(centers: [home, hotel])
        XCTAssertFalse(privacy.allowsPhoto(coordinate: home, taken: nil, days: [day]))
        XCTAssertTrue(privacy.allowsPhoto(coordinate: park, taken: nil, days: [day]))
        XCTAssertFalse(privacy.allowsPhoto(coordinate: nil, taken: date(day.date, "07:00:00"), days: [day]))
        XCTAssertTrue(privacy.allowsPhoto(coordinate: nil, taken: date(day.date, "11:30:00"), days: [day]))
        XCTAssertFalse(privacy.allowsPhoto(coordinate: nil, taken: nil, days: [day]))
        XCTAssertTrue(FootprintSharePrivacy.none.allowsPhoto(coordinate: nil, taken: nil, days: []))
    }
}
