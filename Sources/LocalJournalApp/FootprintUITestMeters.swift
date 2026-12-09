#if UI_TEST_SUPPORT
import Foundation
import LocalJournalCore
import QuartzCore
import SwiftUI

extension FootprintUITestSeed {
    /// Years of days, with names for most of their places, to try the
    /// overview on a long history.
    static func historyIfRequested(root: URL) async {
        guard let count = ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_FOOTPRINT_HISTORY"].flatMap(Int.init)
        else { return }
        await Task.detached(priority: .userInitiated) {
            let store = FootprintStore(rootURL: root)
            var regions: [String: FootprintRegion] = [:]
            let zone = TimeZone.current
            // From two days back: today's seeded walk, if it is in the small
            // hours, is saved in yesterday's file.
            for index in 2...(count + 1) {
                let noon = Date().addingTimeInterval(Double(-index) * 86_400)
                let date = FootprintCalendar.dayString(for: noon, in: zone)
                let city = (index / 40) % 12
                let stays = (0..<4).map { stop in
                    let place = FootprintCoordinate(
                        latitude: 34 + Double(city) * 0.9 + Double(stop) * 0.011,
                        longitude: 132 + Double(city) * 0.7 + Double(index % 5) * 0.012
                    )
                    // One city in twelve is still unnamed.
                    if city != 11 {
                        regions[FootprintRegion.cell(for: place)] = FootprintRegion(
                            city: "City \(city + 1)", country: city < 8 ? "Japan" : "Korea"
                        )
                    }
                    let start = noon.addingTimeInterval(Double(stop) * 3_600)
                    return FootprintStay(arrival: start, departure: start.addingTimeInterval(1_800), center: place, source: .file)
                }
                let trips = zip(stays, stays.dropFirst()).map { a, b in
                    FootprintTrip(
                        start: a.departure, end: b.arrival, from: a.center, to: b.center,
                        mode: .car, confidence: 1, distance: a.center.distance(to: b.center), source: .file
                    )
                }
                try? store.write(
                    FootprintDay(date: date, timeZone: zone.identifier, stays: stays, trips: trips), origin: .userImport
                )
            }
            FootprintRegionCache().save(regions)
            _ = store.summaryDays()
        }.value
    }
}

#if os(iOS)
/// Counts the frames that arrived late, for UI tests to read.
struct FootprintFrameMeter: View {
    var id: String
    private let meter = Meter.shared

    var body: some View {
        Text(meter.report)
            .font(.system(size: 6))
            .opacity(0.02)
            .allowsHitTesting(false)
            .accessibilityIdentifier(id)
    }

    /// Pages through the cards by itself and counts only meanwhile: queries
    /// from the test runner block the main thread and would be counted too.
    static func page(through ids: [String], show: (String) -> Void) async {
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_AUTOPAGE"] == "1", ids.count > 1 else { return }
        try? await Task.sleep(for: .seconds(8))
        Meter.shared.start()
        for id in ids.dropFirst() + ids.reversed().dropFirst() {
            guard !Task.isCancelled else { break }
            show(id)
            try? await Task.sleep(for: .milliseconds(900))
        }
        Meter.shared.stop()
    }

    @MainActor
    @Observable
    final class Meter: NSObject {
        static let shared = Meter()

        private(set) var report = "not measured"
        @ObservationIgnored private var link: CADisplayLink?
        @ObservationIgnored private var last: CFTimeInterval?
        @ObservationIgnored private var steps: [Double] = []

        func start() {
            guard link == nil else { return }
            steps = []
            last = nil
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
            let slow = steps.filter { $0 > 0.025 }.count
            let worst = steps.sorted(by: >).prefix(5).map { "\(Int($0 * 1_000))" }.joined(separator: "/")
            report = "paged: \(steps.count) frames, \(slow) slow, worst \(worst) ms"
        }

        @objc private func tick(_ link: CADisplayLink) {
            if let last { steps.append(link.timestamp - last) }
            last = link.timestamp
        }
    }
}
#endif
#endif
