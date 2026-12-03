import CoreLocation
import Foundation
import LocalJournalCore
import MapKit
import Network
import Observation

extension FootprintCoordinate {
    fileprivate init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

/// Map lookups for trip planning. Only the text being searched goes to Apple.
enum TripPlaceSearch {
    static func candidates(
        for query: String, near center: FootprintCoordinate?
    ) async throws -> [TripPlaceCandidate] {
        #if UI_TEST_SUPPORT
        if let stubbed = TripTestStubs.candidates(for: query) { return stubbed }
        #endif
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let center { request.region = region(around: center) }
        do {
            let response = try await MKLocalSearch(request: request).start()
            return response.mapItems.prefix(8).map(candidate)
        } catch let error as MKError where error.code == .placemarkNotFound {
            return []
        }
    }

    static func candidate(_ item: MKMapItem) -> TripPlaceCandidate {
        var identifier: String?
        if #available(iOS 18.0, macOS 15.0, *) { identifier = item.identifier?.rawValue }
        return TripPlaceCandidate(
            name: item.name ?? "Unnamed place",
            address: item.placemark.title,
            coordinate: FootprintCoordinate(item.placemark.coordinate),
            mapItemIdentifier: identifier,
            area: item.placemark.subLocality ?? item.placemark.locality,
            category: item.pointOfInterestCategory.flatMap(category)
        )
    }

    private static func category(_ kind: MKPointOfInterestCategory) -> TripPlaceCategory? {
        switch kind {
        case .cafe, .bakery, .brewery, .winery, .nightlife: .drinks
        case .restaurant, .foodMarket: .food
        case .museum, .library, .theater: .sight
        case .park, .nationalPark, .beach, .campground: .nature
        case .store: .shopping
        case .amusementPark, .aquarium, .zoo, .movieTheater, .stadium: .fun
        case .hotel: .stay
        case .airport, .publicTransport: .transport
        default: nil
        }
    }

    static func region(around center: FootprintCoordinate) -> MKCoordinateRegion {
        MKCoordinateRegion(center: center.mapCoordinate, latitudinalMeters: 40_000, longitudinalMeters: 40_000)
    }

    /// Tries the guide's search words, then the shown name. Waits once when
    /// MapKit says it is being asked too quickly.
    static func match(
        _ place: TripExtraction.Place, city: String, near center: FootprintCoordinate?
    ) async throws -> TripPlaceMatch {
        var queries = [place.searchQuery]
        if place.name != place.searchQuery { queries.append(place.name) }
        var found = TripPlaceMatch(candidates: [], doubt: .notFound)
        for query in queries {
            // Without a centre the city's name has to narrow the search.
            let narrowed = center == nil && !city.isEmpty ? "\(query), \(city)" : query
            let results: [TripPlaceCandidate]
            do {
                results = try await candidates(for: narrowed, near: center)
            } catch let error as MKError where error.code == .loadingThrottled {
                try await Task.sleep(for: .seconds(20))
                results = try await candidates(for: narrowed, near: center)
            }
            found = TripPlaceMatch.judge(
                names: queries, confidence: place.confidence, candidates: results, near: center
            )
            if found.doubt == nil { break }
        }
        return found
    }

    /// The centre of a destination typed or read from a guide.
    static func cityCenter(_ city: String) async -> FootprintCoordinate? {
        guard !city.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return try? await candidates(for: city, near: nil).first?.coordinate
    }
}

// MARK: - Footprint

/// Reads the footprint of a trip's dates. Never writes it.
enum TripFootprints {
    struct Reading: Equatable, Sendable {
        var days: [String: FootprintDay] = [:]
        /// Some day is still on its way from iCloud.
        var isWaiting = false
    }

    static func read(_ trip: Trip, rootURL: URL, today: String = TripLibrary.today) async -> Reading {
        let dates = TripActuals.dates(of: trip, through: today)
        return await Task.detached(priority: .userInitiated) {
            let store = FootprintStore(rootURL: rootURL)
            var reading = Reading()
            for date in dates {
                do {
                    if let day = try store.day(date) { reading.days[date] = day }
                } catch JournalRootDocumentError.notYetDownloaded {
                    reading.isWaiting = true
                } catch {
                    continue
                }
            }
            return reading
        }.value
    }
}

// MARK: - Routes

struct TripLeg: Identifiable {
    var plan: TripLegPlan
    var day: Int
    var coordinates: [CLLocationCoordinate2D]
    /// False for the straight line drawn when there are no directions.
    var isRouted: Bool
    var meters: Double
    /// Nil when Apple Maps gives no time for this way of travelling.
    var seconds: Double?
    /// An answer is still being asked for.
    var isPending: Bool

    var id: String { "\(day)-\(plan.id)" }

    /// "4 km · 13 min", or the straight-line distance when there is no route.
    var summary: String {
        if isPending { return "Updating…" }
        guard let seconds else { return "Direct: \(FootprintFormat.distance(meters))" }
        return "\(FootprintFormat.distance(meters)) · \(FootprintFormat.duration(seconds))"
    }
}

/// Directions between consecutive stops. Answers are kept on this device,
/// because MapKit limits how often it may be asked.
@MainActor
@Observable
final class TripRouteStore {
    static let shared = TripRouteStore()

    struct Answer: Codable, Equatable {
        var path: [[Double]]
        var meters: Double
        var seconds: Double?
    }

    private static let maxSaved = 600
    private var saved: [String: Answer]
    /// Asked and unanswerable until the app starts again.
    private var failed = Set<String>()
    @ObservationIgnored private let file: URL

    private init() {
        file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("trip-routes-2.json")
        saved = (try? JSONDecoder().decode([String: Answer].self, from: Data(contentsOf: file))) ?? [:]
    }

    /// Every leg of the trip as it can be drawn now.
    func legs(of trip: Trip, day only: Int? = nil) -> [TripLeg] {
        trip.days.indices.flatMap { index -> [TripLeg] in
            if let only, only != index { return [] }
            return trip.legs(ofDay: index).map { leg($0, day: index) }
        }
    }

    func leg(_ plan: TripLegPlan, day: Int) -> TripLeg {
        let key = Self.key(plan.from, plan.to, plan.mode)
        if let answer = saved[key] {
            let path = answer.path.map { CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) }
            return TripLeg(
                plan: plan, day: day,
                coordinates: path.isEmpty ? [plan.from.mapCoordinate, plan.to.mapCoordinate] : path,
                isRouted: !path.isEmpty, meters: answer.meters, seconds: answer.seconds, isPending: false
            )
        }
        return TripLeg(
            plan: plan, day: day, coordinates: [plan.from.mapCoordinate, plan.to.mapCoordinate],
            isRouted: false, meters: plan.directDistance, seconds: nil,
            isPending: Self.canAsk(plan.mode) && !failed.contains(key) && !isStubbed
                && !TripNetwork.shared.isOffline
        )
    }

    /// Asks for the directions not yet known, one at a time. A leg without an
    /// answer stays a straight dashed line.
    func fetch(_ trip: Trip) async {
        for plan in trip.days.indices.flatMap({ trip.legs(ofDay: $0) }) {
            if Task.isCancelled { break }
            if await !ask(plan.from, plan.to, plan.mode) { break }
        }
        save()
    }

    /// The distance and time of one way between two points, for comparing.
    func compare(_ from: FootprintCoordinate, _ to: FootprintCoordinate, modes: [TripLegMode]) async {
        for mode in modes {
            if Task.isCancelled { break }
            if await !ask(from, to, mode) { break }
        }
        save()
    }

    private var isStubbed: Bool {
        #if UI_TEST_SUPPORT
        TripTestStubs.isActive
        #else
        false
        #endif
    }

    /// Apple Maps answers for walking, driving and transit times only.
    private static func canAsk(_ mode: TripLegMode) -> Bool {
        [.walk, .drive, .ride, .transit].contains(mode)
    }

    private static func key(_ from: FootprintCoordinate, _ to: FootprintCoordinate, _ mode: TripLegMode) -> String {
        let way = mode == .ride ? .drive : mode
        return String(
            format: "%.5f,%.5f>%.5f,%.5f|", from.latitude, from.longitude, to.latitude, to.longitude
        ) + way.rawValue
    }

    /// False when asking should stop for now.
    private func ask(_ from: FootprintCoordinate, _ to: FootprintCoordinate, _ mode: TripLegMode) async -> Bool {
        let key = Self.key(from, to, mode)
        guard Self.canAsk(mode), !isStubbed, saved[key] == nil, !failed.contains(key) else { return true }
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from.mapCoordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to.mapCoordinate))
        request.transportType = switch mode {
        case .walk: .walking
        case .transit: .transit
        default: .automobile
        }
        do {
            if mode == .transit {
                // Transit gives times but no line to draw.
                let eta = try await MKDirections(request: request).calculateETA()
                saved[key] = Answer(path: [], meters: eta.distance, seconds: eta.expectedTravelTime)
            } else if let route = try await MKDirections(request: request).calculate().routes.first {
                var points = [CLLocationCoordinate2D](repeating: .init(), count: route.polyline.pointCount)
                route.polyline.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
                saved[key] = Answer(
                    path: points.map { [$0.latitude, $0.longitude] },
                    meters: route.distance, seconds: route.expectedTravelTime
                )
            } else {
                failed.insert(key)
            }
        } catch let error as MKError where error.code == .loadingThrottled {
            return false
        } catch let error as MKError where error.code == .directionsNotFound || error.code == .placemarkNotFound {
            failed.insert(key)
        } catch {
            // Offline or a passing fault: this one waits for another time.
            failed.insert(key)
            return !TripNetwork.shared.isOffline
        }
        return true
    }

    private func save() {
        if saved.count > Self.maxSaved {
            for key in saved.keys.prefix(saved.count - Self.maxSaved) { saved[key] = nil }
        }
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: file, options: .atomic) }
    }
}

// MARK: - Network

/// Whether the device has a way out. Only asked about while a trip screen
/// needs it.
@MainActor
@Observable
final class TripNetwork {
    static let shared = TripNetwork()
    private(set) var isOffline = false
    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        #if UI_TEST_SUPPORT
        if ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_OFFLINE"] == "1" {
            isOffline = true
            return
        }
        #endif
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor in self?.isOffline = offline }
        }
        monitor.start(queue: DispatchQueue(label: "daypost.trip-network"))
    }
}

#if UI_TEST_SUPPORT
/// Canned answers so UI tests never reach a provider or Apple's servers.
enum TripTestStubs {
    static var reply: String? {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_TRIP_AI_REPLY"]
    }

    /// A trip under way today and the footprint of its first stop and of one
    /// unplanned place, written into the test's own journal.
    nonisolated static func seedActiveTripIfRequested(rootURL: URL) {
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_TRIP_ACTIVE"] == "1" else { return }
        let trips = TripStore(rootURL: rootURL)
        guard (try? trips.trip("ui-test-active")) == nil else { return }
        let today = TripLibrary.today
        guard let interval = FootprintCalendar.interval(ofDay: today, in: .current) else { return }
        func stop(_ name: String, _ latitude: Double) -> TripStop {
            TripStop(id: name, name: name, coordinate: FootprintCoordinate(latitude: latitude, longitude: 135.77), time: "10:00")
        }
        try? trips.create(Trip(
            id: "ui-test-active", title: "Test City", startDate: today,
            days: [TripDay(stops: [stop("First Market", 35.000), stop("Second Temple", 35.010)]), TripDay()]
        ))
        func stay(_ latitude: Double, hour: Double) -> FootprintStay {
            let arrival = interval.start.addingTimeInterval(hour * 3_600)
            return FootprintStay(
                arrival: arrival, departure: arrival.addingTimeInterval(2_700),
                center: FootprintCoordinate(latitude: latitude, longitude: 135.77),
                sourceName: latitude > 35.001 ? "Unplanned Cafe" : "First Market", source: .recorded
            )
        }
        _ = try? FootprintStore(rootURL: rootURL).write(
            FootprintDay(date: today, timeZone: TimeZone.current.identifier, stays: [stay(35.0003, hour: 2), stay(35.030, hour: 4)]),
            origin: .userImport
        )
    }

    static var isActive: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_TRIP_STUBS"] == "1"
    }

    /// One place per query, a little apart; queries containing "Nowhere" find nothing.
    static func candidates(for query: String) -> [TripPlaceCandidate]? {
        guard isActive else { return nil }
        guard !query.contains("Nowhere") else { return [] }
        let seed = query.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 997 }
        return [TripPlaceCandidate(
            name: query,
            address: "Test address",
            coordinate: FootprintCoordinate(
                latitude: 35.0 + Double(seed % 50) / 1_000,
                longitude: 135.75 + Double(seed / 50) / 1_000
            )
        )]
    }
}
#endif
