#if os(iOS)
import LocalJournalCore
import MapKit
import SwiftUI
import UIKit
import WidgetKit

/// Writes today's snapshot to the App Group and asks the widgets to redraw:
/// at most once a minute in front and once a quarter hour in background while
/// fixes arrive, at once when the user changes something.
@available(iOS 18.0, *)
@MainActor
final class FootprintWidgetPublisher {
    static let shared = FootprintWidgetPublisher()

    private let store = FootprintWidgetStore.shared
    private var throttle = FootprintSnapshotThrottle()
    private var writing: Task<Void, Never>?
    private var again = false
    private var rereadWeek = false
    private var reloadControls = false

    func refresh(now immediately: Bool = false, rereadingWeek: Bool = false) {
        let spacing = UIApplication.shared.applicationState == .background
            ? FootprintSnapshotThrottle.backgroundWidgetSpacing : FootprintSnapshotThrottle.spacing
        guard let store, throttle.admit(at: Date(), spacing: spacing, immediately: immediately) else { return }
        rereadWeek = rereadWeek || rereadingWeek
        // The control shows only on or off, which new fixes never change.
        reloadControls = reloadControls || immediately
        guard writing == nil else {
            // What changed during a write goes out straight after it.
            again = true
            return
        }
        // Resting stops location updates; the write must still finish.
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "footprint-widgets") {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        writing = Task {
            repeat {
                again = false
                await write(to: store)
            } while again
            writing = nil
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
    }

    /// Returns once nothing is waiting to be written.
    func flush() async {
        await writing?.value
    }

    private func write(to store: FootprintWidgetStore) async {
        let recorder = FootprintRecorder.shared
        let settings = recorder.settings
        // Unread access is not a problem to report.
        let needsAttention = recorder.authorization != .notDetermined
            && (recorder.authorization != .authorizedAlways || !recorder.isPrecise)
        let database = recorder.openedDatabase
        let ongoing = recorder.ongoingStayPoint
        let reread = rereadWeek
        rereadWeek = false
        // Maps are fetched only while Daypost is in front.
        let mayDrawMap = UIApplication.shared.applicationState == .active

        var snapshot = await Task.detached(priority: .utility) {
            FootprintWidgetSnapshotBuilder.snapshot(
                settings: settings, needsAttention: needsAttention, database: database,
                ongoingStay: ongoing, previous: store.read(), rereadingWeek: reread
            )
        }.value
        if snapshot.map == nil, mayDrawMap,
           let frame = FootprintWidgetSnapshot.MapFrame.fitting(snapshot.coordinates),
           let png = await Self.baseMap(frame), (try? store.writeMap(png)) != nil {
            snapshot.map = frame
        }
        do {
            try store.write(snapshot)
        } catch {
            recorder.note("widget-write-failed")
            return
        }
        WidgetCenter.shared.reloadAllTimelines()
        if reloadControls {
            reloadControls = false
            ControlCenter.shared.reloadAllControls()
        }
    }

    /// The streets under today's track. The widget draws the track itself.
    private nonisolated static func baseMap(_ frame: FootprintWidgetSnapshot.MapFrame) async -> Data? {
        let options = MKMapSnapshotter.Options()
        let world = MKMapSize.world
        let aspect = FootprintWidgetSnapshot.MapFrame.imageAspect
        options.mapRect = MKMapRect(
            x: (frame.x - frame.side * (aspect - 1) / 2) * world.width, y: frame.y * world.height,
            width: frame.side * aspect * world.width, height: frame.side * world.height
        )
        options.size = CGSize(width: 180 * aspect, height: 180)
        options.pointOfInterestFilter = .excludingAll
        options.traitCollection = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: .light), UITraitCollection(displayScale: 3)
        ])
        return try? await MKMapSnapshotter(options: options).start().image.pngData()
    }
}

/// Where a widget tap or a shortcut asks the app to go.
@MainActor
@Observable
final class FootprintDeepLink {
    static let shared = FootprintDeepLink()
    static let todayURL = "daypost://footprint/today"

    private(set) var request = 0

    func showToday() {
        FootprintRouter.shared.requestedDay = FootprintCalendar.dayString(for: Date(), in: .current)
        request += 1
    }
}

/// The root view's hook: follows those requests, and writes the widgets as
/// Daypost comes forward or leaves.
struct FootprintSurfaces: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    var openFootprint: () -> Void
    @State private var link = FootprintDeepLink.shared
    @State private var handled = 0

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                if url.absoluteString == FootprintDeepLink.todayURL { link.showToday() }
            }
            // A shortcut can ask before this view exists.
            .onChange(of: link.request, initial: true) { _, request in
                guard request != handled else { return }
                handled = request
                openFootprint()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase != .inactive, #available(iOS 18.0, *) else { return }
                FootprintWidgetPublisher.shared.refresh(now: true, rereadingWeek: true)
            }
    }
}
#endif
