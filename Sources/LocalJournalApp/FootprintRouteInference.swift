import LocalJournalCore
import MapKit
import Observation

/// Fills the unrecorded stretches of a day with roads from Apple Maps, one
/// request at a time, and with arcs where there is no road to ask for.
@MainActor
@Observable
final class FootprintRouteInference {
    static let shared = FootprintRouteInference()

    /// Apple allows about 50 requests a minute.
    private static let spacing: Duration = .milliseconds(1_500)

    private(set) var routes: [String: FootprintInferredRoute] = [:]
    @ObservationIgnored private var cache: FootprintInferredCache?
    @ObservationIgnored private var lastRequest = ContinuousClock.now - .seconds(60)
    @ObservationIgnored private var pausedUntil = Date.distantPast
    @ObservationIgnored private var isBusy = false

    func use(root: URL) {
        let next = FootprintInferredCache(rootURL: root)
        guard cache?.url != next.url else { return }
        cache = next
        routes = next.load()
    }

    /// The route to show for a leg now: a looked-up road, or the arc until
    /// there is one.
    func route(_ leg: FootprintLeg) -> FootprintInferredRoute {
        routes[leg.cacheKey] ?? .arc(from: leg.from.center, to: leg.to.center)
    }

    /// Looks up whatever the days still lack, in order.
    func fill(_ days: [FootprintDay], limit: Int = 60) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        var asked = 0
        for leg in days.flatMap(FootprintLeg.gaps) where routes[leg.cacheKey] == nil {
            guard !Task.isCancelled, asked < limit, Date() >= pausedUntil else { break }
            if leg.mode == .flight || leg.straightDistance > FootprintLeg.longestRoad {
                routes[leg.cacheKey] = .arc(from: leg.from.center, to: leg.to.center)
                continue
            }
            #if UI_TEST_SUPPORT
            routes[leg.cacheKey] = .arc(from: leg.from.center, to: leg.to.center)
            #else
            asked += 1
            try? await Task.sleep(until: lastRequest + Self.spacing)
            lastRequest = .now
            let request = MKDirections.Request()
            request.source = Self.item(leg.from.center)
            request.destination = Self.item(leg.to.center)
            request.transportType = leg.mode == .walk ? .walking : .automobile
            do {
                let response = try await MKDirections(request: request).calculate()
                guard let found = response.routes.first else { continue }
                var points = [CLLocationCoordinate2D](repeating: .init(), count: found.polyline.pointCount)
                found.polyline.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
                routes[leg.cacheKey] = FootprintInferredRoute(
                    path: points.map { [$0.latitude, $0.longitude] }, distance: found.distance, isArc: false
                )
            } catch let error as MKError where error.code == .directionsNotFound {
                routes[leg.cacheKey] = .arc(from: leg.from.center, to: leg.to.center)
            } catch {
                // Throttled or offline: nothing is remembered, and it waits.
                pausedUntil = Date().addingTimeInterval(60)
            }
            if asked % 5 == 0 { cache?.save(routes) }
            #endif
        }
        cache?.save(routes)
    }

    private static func item(_ coordinate: FootprintCoordinate) -> MKMapItem {
        MKMapItem(placemark: MKPlacemark(coordinate: coordinate.mapCoordinate))
    }
}

extension FootprintLeg {
    /// A long drive may as well be a train; only the air is certain.
    var title: String {
        switch mode {
        case .walk: "Walk"
        case .drive: "Drive"
        case .flight: "Flight"
        }
    }

    var symbol: String {
        switch mode {
        case .walk: "figure.walk"
        case .drive: "car.fill"
        case .flight: "airplane"
        }
    }
}
