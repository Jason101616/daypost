import Foundation
import XCTest
@testable import LocalJournalCore

/// Trip model, trip files, guide extraction, place matching and link reading.
/// Every request is answered by a stub; nothing here reaches a real service.
final class TripTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        // Drafts and extractions leave through the OpenMinis bridge.
        DiaryDraftService.bridgeProtocolClasses = [TripStubProtocol.self]
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trips-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        TripStubProtocol.handler = nil
    }

    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    private func stop(_ name: String, _ latitude: Double = 35, _ longitude: Double = 135.76) -> TripStop {
        TripStop(id: name, name: name, coordinate: FootprintCoordinate(latitude: latitude, longitude: longitude))
    }

    private func trip(start: String? = "2026-12-01") -> Trip {
        Trip(
            id: "kyoto", title: "Kyoto", city: "Kyoto", startDate: start,
            days: [
                TripDay(id: "d1", stops: [stop("a"), stop("b")]),
                TripDay(id: "d2", stops: [stop("c")]),
            ],
            createdAt: date(1_000)
        )
    }

    // MARK: Model

    func testTripStatusFollowsDates() {
        let planned = trip()
        XCTAssertEqual(planned.status(today: "2026-11-28"), .upcoming(daysUntil: 3))
        XCTAssertEqual(planned.status(today: "2026-12-01"), .active(dayIndex: 0))
        XCTAssertEqual(planned.status(today: "2026-12-02"), .active(dayIndex: 1))
        XCTAssertEqual(planned.status(today: "2026-12-03"), .finished)
        XCTAssertEqual(trip(start: nil).status(today: "2026-12-01"), .undated)
        XCTAssertEqual(trip(start: "2026-12-31").date(ofDay: 1), "2027-01-01")
        XCTAssertNil(TripCalendar.noon(of: "2026-02-30"))
    }

    func testTripStopsMoveReorderAndDelete() {
        var planned = trip()
        planned.moveStop(id: "b", toDay: 0, at: 0)
        XCTAssertEqual(planned.days[0].stops.map(\.id), ["b", "a"])
        planned.moveStop(id: "b", toDay: 1)
        XCTAssertEqual(planned.days[1].stops.map(\.id), ["c", "b"])
        planned.removeStop(id: "c")
        XCTAssertEqual(planned.stops.map(\.id), ["a", "b"])
        planned.removeDay(id: "d2")
        XCTAssertEqual(planned.days.count, 1)
        XCTAssertEqual(planned.toPlan.map(\.id), ["b"])
        XCTAssertEqual(planned.removedStopIDs, ["c"])
        planned.removeDay(id: "d1")
        XCTAssertTrue(planned.days.isEmpty)
        XCTAssertEqual(planned.toPlan.map(\.id), ["b", "a"])
        planned.addDay()
        planned.moveStop(id: "a", toDay: 0)
        planned.moveToPlan(id: "a")
        planned.removeStop(id: "b")
        XCTAssertEqual(planned.toPlan.map(\.id), ["a"])
    }

    func testTripMovesCopiesAndRestoresSeveralPlaces() {
        var planned = trip()
        let before = planned
        planned.move(["c", "a"], toDay: nil)
        XCTAssertEqual(planned.toPlan.map(\.id), ["a", "c"])
        planned.move(["c", "a"], toDay: 1)
        XCTAssertEqual(planned.days[1].stops.map(\.id), ["a", "c"])
        XCTAssertEqual(planned.copy(["a"], toDay: nil), 1)
        XCTAssertEqual(planned.toPlan.map(\.name), ["a"])
        XCTAssertNotEqual(planned.toPlan[0].id, "a")
        planned.remove(["a", "b"])
        XCTAssertEqual(planned.stops.map(\.id), ["c"])
        planned.restorePlaces(from: before)
        XCTAssertEqual(planned, before)
    }

    func testTripNamesItselfFromItsAreas() {
        XCTAssertEqual(Trip.title(areas: ["Meguro", "Shibuya", "Meguro", "Yanaka", "Ueno"], fallback: "Tokyo"), "Meguro, Shibuya & Yanaka")
        XCTAssertEqual(Trip.title(areas: ["Gion"], fallback: ""), "Gion trip")
        XCTAssertEqual(Trip.title(areas: [], fallback: "Kyoto"), "Kyoto trip")
        XCTAssertEqual(Trip.title(areas: [""], fallback: ""), "New trip")
    }

    func testTripWithoutDaysMergesSafely() {
        var ideas = Trip(id: "i", title: "Ideas", days: [], createdAt: date(1_000))
        ideas.updatedAt = date(5_000)
        var older = ideas
        older.updatedAt = date(2_000)
        older.addDay()
        older.add(stop("z"), toDay: 0)
        XCTAssertEqual(Trip.merged(ideas, older).toPlan.map(\.id), ["z"])
        XCTAssertEqual(ideas.status(today: "2026-12-01"), .undated)
    }

    func testTripLimitsDaysAndPlaces() {
        var planned = trip()
        for _ in 0..<40 { planned.addDay() }
        XCTAssertEqual(planned.days.count, Trip.maxDays)
        XCTAssertEqual(planned.addToPlan((0..<200).map { stop("p\($0)") }), 97)
        XCTAssertFalse(planned.add(stop("one-too-many"), toDay: 0))
        XCTAssertEqual(planned.placeCount, Trip.maxPlaces)
    }

    func testTripMergeKeepsWaitingPlaces() {
        var phone = trip()
        var mac = trip()
        phone.moveToPlan(id: "a")
        phone.updatedAt = date(3_000)
        mac.addToPlan([stop("idea")])
        mac.updatedAt = date(2_000)
        let merged = Trip.merged(phone, mac)
        XCTAssertEqual(merged.toPlan.map(\.id), ["a", "idea"])
        XCTAssertEqual(merged.stops.map(\.id), ["b", "c"])
    }

    func testTripStoreOpensVersionOneFilesAndKeepsSavedPlaces() throws {
        let store = TripStore(rootURL: root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("trips"), withIntermediateDirectories: true)
        let old = #"{"city":"","createdAt":"2026-12-01T00:00:00Z","days":[{"id":"d","stops":[{"id":"s","name":"Gion","notes":"","time":""}],"title":""}],"id":"old","removedStopIDs":[],"schemaVersion":1,"title":"Old","updatedAt":"2026-12-01T00:00:00Z"}"#
        try Data(old.utf8).write(to: store.url(for: "old"))
        XCTAssertEqual(try store.trip("old")?.stops.map(\.type), [.place])
        try store.update("old") { $0.moveToPlan(id: "s") }
        XCTAssertEqual(try store.trip("old")?.schemaVersion, Trip.currentSchemaVersion)
        XCTAssertEqual(try store.trip("old")?.toPlan.map(\.name), ["Gion"])

        XCTAssertEqual(try store.savedPlaces().places, [])
        try store.updateSavedPlaces { XCTAssertEqual($0.add([self.stop("a"), self.stop("a")]), 1) }
        try store.updateSavedPlaces { $0.remove(id: "a") }
        XCTAssertEqual(try store.savedPlaces().places, [])
        XCTAssertEqual(try store.savedPlaces().removedIDs, ["a"])
        // The saved list is not a trip.
        XCTAssertEqual(store.list().trips.map(\.id), ["old"])
        XCTAssertEqual(store.list().unreadableCount, 0)
    }

    // MARK: Legs and optimising

    func testTripLegsChooseWalkingByDistanceAndBookedJourneys() {
        var flight = stop("airport", 35.10)
        flight.kind = .transport
        flight.transportMode = .flight
        flight.endCoordinate = FootprintCoordinate(latitude: 43.0, longitude: 141.6)
        var planned = Trip(title: "T", days: [TripDay(stops: [
            stop("a", 35.000), stop("b", 35.001), stop("c", 35.010), stop("d", 35.090), flight, stop("e", 43.001, 141.6),
        ])])
        XCTAssertEqual(planned.legs(ofDay: 0).map(\.mode), [.walk, .walk, .drive, .walk, .flight, .walk])
        planned.defaultMode = .transit
        // Under 200 m it is still walked.
        XCTAssertEqual(planned.legs(ofDay: 0).map(\.mode), [.walk, .transit, .transit, .transit, .flight, .walk])
        var chosen = planned.days[0].stops[1]
        chosen.arriveBy = .bike
        planned.replace(chosen)
        XCTAssertEqual(planned.legs(ofDay: 0)[0].mode, .bike)
        XCTAssertTrue(planned.legs(ofDay: 0)[4].isBooked)
    }

    func testTripOptimiserShortensADayAndSaysWhenItCannot() throws {
        XCTAssertNil(TripRouteOptimizer.optimise([stop("a"), stop("b")]))
        var hotel = stop("hotel", 35.040)
        hotel.kind = .stay
        let zigzag = [stop("start", 35.000), stop("far", 35.030), stop("near", 35.010), stop("mid", 35.020), hotel]
        let result = try XCTUnwrap(TripRouteOptimizer.optimise(zigzag))
        XCTAssertEqual(result.stops.map(\.id), ["start", "near", "mid", "far", "hotel"])
        XCTAssertTrue(result.isShorter)
        XCTAssertLessThan(result.after, result.before)
        XCTAssertFalse(try XCTUnwrap(TripRouteOptimizer.optimise(result.stops)).isShorter)
        // Long days are still improved without trying every order.
        let many = [stop("s", 35.0)] + [9, 2, 7, 4, 1, 8, 3, 6, 5, 10].map { stop("\($0)", 35.0 + Double($0) / 100) }
        XCTAssertEqual(try XCTUnwrap(TripRouteOptimizer.optimise(many)).stops.map(\.id), ["s"] + (1...10).map(String.init))
    }

    // MARK: Bookings and planning

    func testTripExtractionReadsBookingsOntoTheirDates() throws {
        let reply = """
        {"title":"","city":"Sapporo","days":[{"title":"","places":[
        {"name":"Hotel North","kind":"stay","date":"2026-12-03","nights":2},
        {"name":"Haneda","kind":"transport","transport_mode":"flight","destination":"New Chitose","reference":"NH 55","time":"09:00","end_time":"10:30","date":"2026-12-02"},
        {"name":"Odori Park","kind":"place","date":"someday"}]}]}
        """
        let extraction = try TripExtraction.parse(reply)
        XCTAssertEqual(extraction.earliestDate, "2026-12-02")
        let arranged = extraction.arranged(startingOn: "2026-12-02")
        XCTAssertEqual(arranged.days.map { $0.places.map(\.name) }, [["Haneda", "Odori Park"], ["Hotel North"]])
        let flight = arranged.days[0].places[0]
        XCTAssertEqual(flight.transportMode, .flight)
        XCTAssertEqual(flight.destination, "New Chitose")
        XCTAssertEqual(arranged.days[1].places[0].nights, 2)
    }

    func testTripQuestionsSendNamesAndNothingMorePrecise() throws {
        var asked = actualsTrip()
        var secret = stop("booked", 35.123456)
        secret.notes = "door code 4411"
        secret.reference = "NH 55"
        secret.address = "1-2-3 Private Street"
        asked.addToPlan([secret])
        let request = try TripExtractionRequest.ask("Too full?", about: asked, language: "en")
        XCTAssertTrue(request.user.contains("Day 1 (2026-12-01): market; temple; moved"))
        XCTAssertTrue(request.user.contains("Not on a day yet: booked"))
        for hidden in ["35.1", "135.7", "4411", "NH 55", "Private Street"] {
            XCTAssertFalse(request.user.contains(hidden), hidden)
        }
        XCTAssertThrowsError(try TripExtractionRequest.ask("  ", about: asked, language: "en"))
        let answer = try TripExtraction.parse(#"{"reply":"Day 1 is fine.","days":[]}"#)
        XCTAssertEqual(answer.reply, "Day 1 is fine.")
        XCTAssertEqual(answer.placeCount, 0)
    }

    func testTripPlanRequestCarriesOnlyTheBrief() throws {
        let request = try TripExtractionRequest.plan(city: " Kyoto ", days: 45, preferences: ["Quiet cafés", " "], language: "en")
        XCTAssertEqual(request.user, "Destination: Kyoto\nDays: 30\nWishes:\n- Quiet cafés")
        XCTAssertTrue(request.system.contains("exactly 30 day(s)"))
        XCTAssertThrowsError(try TripExtractionRequest.plan(city: " ", days: 2, preferences: [], language: "en"))
    }

    func testTripMergeKeepsAdditionsAndHonoursRemovals() {
        var phone = trip()
        var mac = trip()
        phone.removeStop(id: "a")
        phone.updatedAt = date(3_000)
        mac.add(stop("added-on-mac"), toDay: 1)
        mac.updatedAt = date(2_000)
        let merged = Trip.merged(mac, phone)
        XCTAssertEqual(merged.days[0].stops.map(\.id), ["b"])
        XCTAssertEqual(merged.days[1].stops.map(\.id), ["c", "added-on-mac"])
        var deleted = trip()
        deleted.deletedAt = date(4_000)
        deleted.updatedAt = date(4_000)
        XCTAssertNotNil(Trip.merged(deleted, mac).deletedAt)
    }

    func testTripImportedDaysFollowWhatIsPlanned() {
        var planned = trip()
        planned.insert([TripDay(title: "South", stops: [stop("x")]), TripDay(stops: [stop("y")])], startingAt: 1)
        XCTAssertEqual(planned.days.map { $0.stops.map(\.id) }, [["a", "b"], ["c", "x"], ["y"]])
        XCTAssertEqual(planned.days[1].title, "South")
    }

    // MARK: Files

    func testTripStoreRoundTripsBesideTheEntries() throws {
        let store = TripStore(rootURL: root)
        XCTAssertEqual(store.list().trips, [])
        try store.create(trip())
        XCTAssertEqual(store.url(for: "kyoto").path, root.appendingPathComponent("trips/kyoto.trip.json").path)
        XCTAssertEqual(try store.trip("kyoto"), trip())
        try store.update("kyoto", now: date(5_000)) { $0.title = "Kyoto in December" }
        XCTAssertEqual(store.list().trips.map(\.title), ["Kyoto in December"])
        XCTAssertEqual(try store.trip("kyoto")?.updatedAt, date(5_000))
    }

    func testTripStoreDeletionLeavesAnEmptyMarker() throws {
        let store = TripStore(rootURL: root)
        try store.create(trip())
        try store.delete("kyoto", now: date(9_000))
        XCTAssertNil(try store.trip("kyoto"))
        XCTAssertEqual(store.list(), TripStore.Listing(trips: [], unreadableCount: 0))
        let marker = try String(contentsOf: store.url(for: "kyoto"), encoding: .utf8)
        XCTAssertTrue(marker.contains("deletedAt"))
        XCTAssertFalse(marker.contains("Kyoto"))
        XCTAssertThrowsError(try store.update("kyoto") { $0.title = "Back" })
    }

    func testTripStoreLeavesNewerAndDamagedFilesAlone() throws {
        let store = TripStore(rootURL: root)
        try store.create(trip())
        let newer = #"{"schemaVersion":99,"id":"future"}"#
        try Data(newer.utf8).write(to: store.url(for: "future"))
        try Data("not json".utf8).write(to: store.url(for: "broken"))
        XCTAssertEqual(store.list().trips.map(\.id), ["kyoto"])
        XCTAssertEqual(store.list().unreadableCount, 2)
        XCTAssertThrowsError(try store.update("future") { $0.title = "x" })
        XCTAssertEqual(try String(contentsOf: store.url(for: "future"), encoding: .utf8), newer)
    }

    func testTripStoreRefusesPathsAndMissingRoots() {
        XCTAssertThrowsError(try TripStore(rootURL: root).trip("../escape"))
        let missing = TripStore(rootURL: root.appendingPathComponent("gone"))
        XCTAssertThrowsError(try missing.create(trip()))
    }

    // MARK: Extraction

    private let reply = """
    Here you go:
    ```json
    {"title":"Kyoto","city":"Kyoto","days":[
      {"title":"Higashiyama","places":[
        {"name":"Kiyomizu-dera","search_query":"清水寺","time":"09:00","duration_minutes":90,"note":"Go early","confidence":0.95},
        {"name":"  ","search_query":"","time":"","duration_minutes":0,"note":"","confidence":1},
        {"name":"A soba shop by the river","duration_minutes":"long","confidence":0.3}]},
      {"title":"Empty","places":[]}]}
    ```
    """

    func testTripExtractionParsesAWrappedReply() throws {
        let extraction = try TripExtraction.parse(reply)
        XCTAssertEqual(extraction.city, "Kyoto")
        XCTAssertEqual(extraction.days.count, 1)
        XCTAssertEqual(extraction.placeCount, 2)
        let first = extraction.days[0].places[0]
        XCTAssertEqual(first.searchQuery, "清水寺")
        XCTAssertEqual(first.durationMinutes, 90)
        let second = extraction.days[0].places[1]
        XCTAssertEqual(second.searchQuery, "A soba shop by the river")
        XCTAssertNil(second.durationMinutes)
        XCTAssertEqual(second.confidence, 0.3)
    }

    func testTripExtractionRejectsRepliesWithoutPlaces() {
        XCTAssertThrowsError(try TripExtraction.parse("I cannot help with that.")) {
            XCTAssertEqual($0 as? TripExtractionError, .unreadableReply)
        }
        XCTAssertThrowsError(try TripExtraction.parse(#"{"days":[{"places":[]}]}"#)) {
            XCTAssertEqual($0 as? TripExtractionError, .noPlaces)
        }
    }

    func testTripExtractionReadsATypedList() throws {
        let list = try TripExtraction.fromList("""
        Day 1: Higashiyama
        - Kiyomizu-dera
        2. Gion

        第二天 南部
        伏見稲荷大社
        Dazaifu Tenmangu
        """)
        XCTAssertEqual(list.days.map(\.title), ["Higashiyama", "南部"])
        XCTAssertEqual(list.days[0].places.map(\.name), ["Kiyomizu-dera", "Gion"])
        XCTAssertEqual(list.days[1].places.map(\.name), ["伏見稲荷大社", "Dazaifu Tenmangu"])
        XCTAssertThrowsError(try TripExtraction.fromList("Day 1\n\n"))
    }

    func testTripExtractionRequestCarriesOnlyTheGuideAndCity() throws {
        let request = try TripExtractionRequest.build(guide: "  清水寺, then Gion.  ", city: "Kyoto", language: "en-US")
        XCTAssertEqual(request.user, "Destination city: Kyoto\n\nGuide:\n清水寺, then Gion.")
        XCTAssertFalse(request.isShortened)
        XCTAssertGreaterThan(request.estimatedTokens, 3)
        let long = try TripExtractionRequest.build(
            guide: String(repeating: "a", count: TripExtractionRequest.maxCharacters + 5), city: "", language: "en"
        )
        XCTAssertTrue(long.isShortened)
        XCTAssertThrowsError(try TripExtractionRequest.build(guide: " \n", city: "", language: "en"))
    }

    private func service(
        status: Int = 200, body: String, capture: @escaping (URLRequest, [String: Any]) -> Void = { _, _ in }
    ) -> DiaryDraftService {
        TripStubProtocol.handler = { request in
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                stream.close()
            }
            capture(request, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
            return (status, "application/json", Data(body.utf8))
        }
        return DiaryDraftService(session: TripStubProtocol.session)
    }

    private func encodedString(_ text: String) -> String {
        String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
    }

    func testTripExtractionAsksAnthropicForStructuredJSON() async throws {
        let body = #"{"content":[{"type":"text","text":\#(encodedString(reply))}],"stop_reason":"end_turn"}"#
        var sent: [String: Any] = [:]
        let service = service(body: body) { _, json in sent = json }
        let request = try TripExtractionRequest.build(guide: "Kyoto guide", city: "", language: "en")
        let extraction = try await service.extractPlaces(
            request, provider: .anthropic, model: "claude-sonnet-5-5", apiKey: "sk-test"
        )
        XCTAssertEqual(extraction.placeCount, 2)
        let output = try XCTUnwrap(sent["output_config"] as? [String: Any])
        XCTAssertEqual((output["format"] as? [String: Any])?["type"] as? String, "json_schema")
        XCTAssertEqual(output["effort"] as? String, "low")
    }

    func testTripExtractionAsksOpenAIForAStrictSchemaWithoutStoring() async throws {
        let body = #"{"output":[{"type":"message","content":[{"type":"output_text","text":\#(encodedString(reply))}]}],"status":"completed"}"#
        var sent: [String: Any] = [:]
        let service = service(body: body) { _, json in sent = json }
        let request = try TripExtractionRequest.build(guide: "Kyoto guide", city: "", language: "en")
        _ = try await service.extractPlaces(request, provider: .openAI, model: "gpt-6.2-sol", apiKey: "sk-test")
        XCTAssertEqual(sent["store"] as? Bool, false)
        let format = (sent["text"] as? [String: Any])?["format"] as? [String: Any]
        XCTAssertEqual(format?["strict"] as? Bool, true)
        var custom: [String: Any] = [:]
        let other = self.service(body: body) { _, json in custom = json }
        _ = try await other.extractPlaces(request, provider: .openAI, model: "my-own-model", apiKey: "sk-test")
        XCTAssertNil(custom["text"])
    }

    func testTripExtractionReportsACutOffReply() async throws {
        let body = #"{"content":[{"type":"text","text":"{\"days\":[{\"places\":["}],"stop_reason":"max_tokens"}"#
        let request = try TripExtractionRequest.build(guide: "Kyoto guide", city: "", language: "en")
        do {
            _ = try await service(body: body).extractPlaces(
                request, provider: .anthropic, model: "claude-sonnet-5-5", apiKey: "sk-test"
            )
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? TripExtractionError, .truncated)
        }
    }

    // MARK: Matching

    private func candidate(_ name: String, _ latitude: Double, _ longitude: Double = 135.76) -> TripPlaceCandidate {
        TripPlaceCandidate(name: name, coordinate: FootprintCoordinate(latitude: latitude, longitude: longitude))
    }

    func testTripPlaceMatchBadgesDoubtfulResults() {
        let kyoto = FootprintCoordinate(latitude: 35.0, longitude: 135.76)
        let judge = { (name: String, confidence: Double, found: [TripPlaceCandidate]) in
            TripPlaceMatch.judge(names: [name], confidence: confidence, candidates: found, near: kyoto)
        }
        let clear = judge("Kinkaku-ji", 1, [candidate("Cafe", 35.01), candidate("Kinkakuji", 35.04)])
        XCTAssertNil(clear.doubt)
        XCTAssertEqual(clear.best?.name, "Kinkakuji")
        XCTAssertEqual(judge("Soba Matsubara", 1, [candidate("Soba Matsubara", 35.0), candidate("Soba Matsubara", 35.05)]).doubt, .several(2))
        XCTAssertNil(judge("Soba Matsubara", 1, [candidate("Soba Matsubara", 35.0), candidate("Soba Matsubara", 35.0005)]).doubt)
        XCTAssertEqual(judge("Kinkaku-ji", 0.4, [candidate("Kinkaku-ji", 35.04)]).doubt, .unsure)
        XCTAssertEqual(judge("Kinkaku-ji", 1, [candidate("Parking", 35.04)]).doubt, .unsure)
        // Tokyo is not near Kyoto.
        XCTAssertEqual(judge("Kinkaku-ji", 1, [candidate("Kinkaku-ji", 35.68, 139.76)]).doubt, .notFound)
    }

    // MARK: Plan against actual

    private func stay(_ latitude: Double, at time: TimeInterval, minutes: Double = 30) -> FootprintStay {
        FootprintStay(
            arrival: date(time), departure: date(time + minutes * 60),
            center: FootprintCoordinate(latitude: latitude, longitude: 135.76), source: .recorded
        )
    }

    private func actualsTrip() -> Trip {
        Trip(id: "kyoto", title: "Kyoto", startDate: "2026-12-01", days: [
            TripDay(stops: [stop("market", 35.000), stop("temple", 35.010), stop("moved", 35.040)]),
            TripDay(stops: [stop("shrine", 35.020), stop("river", 35.030)]),
            TripDay(stops: [stop("later", 35.050)]),
        ], createdAt: date(1_000))
    }

    func testTripActualsMatchStaysWithin150Metres() {
        let footprints = [
            "2026-12-01": FootprintDay(date: "2026-12-01", timeZone: "Asia/Tokyo", stays: [
                stay(35.0012, at: 1_000), // 133 m from the market
                stay(35.0116, at: 5_000), // 178 m from the temple
            ]),
            "2026-12-02": FootprintDay(date: "2026-12-02", timeZone: "Asia/Tokyo", stays: [
                stay(35.0400, at: 90_000), // day 1's "moved", reached a day late
                stay(35.0801, at: 95_000, minutes: 5), stay(35.0802, at: 99_000),
            ]),
            // The day after today is never read into the comparison.
            "2026-12-03": FootprintDay(date: "2026-12-03", timeZone: "Asia/Tokyo", stays: [stay(35.050, at: 180_000)]),
        ]
        let actuals = TripActuals.make(trip: actualsTrip(), footprints: footprints, today: "2026-12-02")
        XCTAssertTrue(actuals.isVisited("market"))
        XCTAssertEqual(actuals.state(of: "temple"), .skipped)
        XCTAssertTrue(actuals.isVisited("moved"))
        XCTAssertEqual(actuals.state(of: "shrine"), .next)
        XCTAssertEqual(actuals.state(of: "river"), .planned)
        XCTAssertEqual(actuals.state(of: "later"), .planned)
        XCTAssertEqual(actuals.days.map(\.index), [0, 1])
        XCTAssertEqual(actuals.day(0)?.unplanned.map(\.center.latitude), [35.0116])
        XCTAssertEqual(actuals.day(1)?.unplanned.map(\.center.latitude), [35.0801])
        XCTAssertEqual(actuals.visitedCount(of: actualsTrip().days[0].stops), 2)
    }

    func testTripActualsIgnoreDeletedDaysAndUndatedTrips() {
        var gone = FootprintDay(date: "2026-12-01", timeZone: "Asia/Tokyo", stays: [stay(35.0, at: 1_000)])
        gone.deletedAt = date(2_000)
        let actuals = TripActuals.make(trip: actualsTrip(), footprints: ["2026-12-01": gone], today: "2026-12-09")
        XCTAssertEqual(actuals.state(of: "market"), .skipped)
        XCTAssertTrue(actuals.days.isEmpty)
        var undated = actualsTrip()
        undated.startDate = nil
        XCTAssertEqual(TripActuals.make(trip: undated, footprints: [:], today: "2026-12-09"), TripActuals())
    }

    func testTripAddsAnExtraPlaceWhereItHappened() {
        var planned = actualsTrip()
        let footprints = ["2026-12-01": FootprintDay(
            date: "2026-12-01", timeZone: "Asia/Tokyo", stays: [stay(35.000, at: 1_000), stay(35.090, at: 5_000)]
        )]
        let actuals = TripActuals.make(trip: planned, footprints: footprints, today: "2026-12-01")
        var waiting = planned
        waiting.addToPlan([stop("idea", 35.0901)])
        waiting.addVisited(stop("cafe", 35.090), arrival: date(5_000), toDay: 0, actuals: actuals)
        XCTAssertEqual(waiting.days[0].stops.map(\.id), ["market", "idea", "temple", "moved"])
        XCTAssertTrue(waiting.toPlan.isEmpty)
        planned.addVisited(stop("cafe", 35.090), arrival: date(5_000), toDay: 0, actuals: actuals)
        XCTAssertEqual(planned.days[0].stops.map(\.id), ["market", "cafe", "temple", "moved"])
        let after = TripActuals.make(trip: planned, footprints: footprints, today: "2026-12-01")
        XCTAssertTrue(after.isVisited("cafe"))
        XCTAssertEqual(after.day(0)?.unplanned, [])
    }

    // MARK: Links

    func testTripLinkFindsTheLinkInShareText() {
        XCTAssertEqual(
            TripLinkReader.link(in: "京都 5 天 http://xhslink.com/a/k9Q2 复制本条信息")?.absoluteString,
            "https://xhslink.com/a/k9Q2"
        )
        XCTAssertNil(TripLinkReader.link(in: "Just a guide: go to Gion."))
        XCTAssertNil(TripLinkReader.link(in: String(repeating: "long guide ", count: 40) + "https://example.com"))
    }

    private func linkReader(status: Int = 200, html: String) -> TripLinkReader {
        TripStubProtocol.handler = { _ in (status, "text/html", Data(html.utf8)) }
        return TripLinkReader(session: TripStubProtocol.session)
    }

    func testTripLinkReadsAPageAsText() async throws {
        let paragraph = String(repeating: "Walk up to Kiyomizu-dera before nine. ", count: 8)
        let html = """
        <html><head><title>Kyoto &amp; Nara</title><script>var secret = 1;</script></head>
        <body><nav>Home</nav><p>\(paragraph)</p><p>Then Gion&#33;</p></body></html>
        """
        let page = try await linkReader(html: html).read(URL(string: "https://example.com/guide")!)
        XCTAssertEqual(page.title, "Kyoto & Nara")
        XCTAssertTrue(page.text.contains("Then Gion!"))
        XCTAssertFalse(page.text.contains("secret"))
        XCTAssertFalse(page.text.contains("Home"))
    }

    func testTripLinkReportsBlockedAndEmptyPages() async {
        let url = URL(string: "https://example.com/post")!
        func failure(_ reader: TripLinkReader) async -> TripLinkError? {
            do { _ = try await reader.read(url); return nil } catch { return error as? TripLinkError }
        }
        let refused = await failure(linkReader(status: 403, html: ""))
        XCTAssertEqual(refused, .blocked)
        let wall = await failure(linkReader(html: "<body><p>请登录后查看</p></body>"))
        XCTAssertEqual(wall, .blocked)
        let script = await failure(linkReader(html: "<body><div id=app></div><script>x()</script></body>"))
        XCTAssertEqual(script, .noText)
        XCTAssertTrue(TripLinkReader.isSignInAddress(URL(string: "https://www.xiaohongshu.com/website-login/error")!))
    }
}

private final class TripStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, String, Data))?

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TripStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else { return }
        let (status, type, data) = handler(request)
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: ["content-type": type]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
