#if os(iOS)
import ActivityKit
import Foundation
import LocalJournalCore
import UIKit

private extension FootprintUnits {
    /// One decimal, as the live tile shows it.
    static func preciseHeight(_ metres: Double) -> String {
        "\(heightValue(metres).formatted(.number.precision(.fractionLength(1)))) \(isMetric ? "m" : "ft")"
    }
}

/// Keeps the lock screen and Dynamic Island showing today while recording.
@available(iOS 18.0, *)
@MainActor
final class FootprintLiveActivityController {
    static let shared = FootprintLiveActivityController()
    static let enabledKey = "footprint.liveActivity.off"
    private static let spacing: TimeInterval = 60
    private static let pointStep = 10
    private var pendingPoints = 0

    private var lastUpdate = Date.distantPast
    private var isUpdating = false
    private var mayStartInBackground = false
    /// Asked for while an update was under way.
    private var needsAnother = false

    var isEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set {
            UserDefaults.standard.set(!newValue, forKey: Self.enabledKey)
            refresh(now: true)
        }
    }

    func install() {
        FootprintActivityActions.setRecording = { on in
            let recorder = FootprintRecorder.shared
            if on {
                let outcome = recorder.start()
                if outcome == .started { FootprintLiveActivityController.shared.startFromIntent() }
            } else {
                recorder.stop()
            }
            await FootprintWidgetPublisher.shared.flush()
        }
        FootprintActivityActions.toggle = {
            let recorder = FootprintRecorder.shared
            if recorder.settings.isPaused(at: Date()) {
                recorder.resume()
            } else {
                recorder.pause(until: Date().addingTimeInterval(3600))
            }
        }
    }

    /// Starts, updates or ends the activity to match the recorder. Updates are
    /// spaced out; a change of state goes at once.
    func refresh(now immediately: Bool = false) {
        if !immediately { pendingPoints += 1 }
        // Once a minute, or sooner after ten new points.
        guard immediately || Date().timeIntervalSince(lastUpdate) >= Self.spacing || pendingPoints >= Self.pointStep
        else { return }
        guard !isUpdating else {
            needsAnother = needsAnother || immediately
            return
        }
        isUpdating = true
        lastUpdate = Date()
        pendingPoints = 0
        Task {
            repeat {
                needsAnother = false
                await update()
            } while needsAnother
            isUpdating = false
        }
    }

    /// A recording intent may start an activity with Daypost in the
    /// background.
    func startFromIntent() {
        mayStartInBackground = true
        refresh(now: true)
    }

    // Activities are not Sendable, so they stay inside these.
    nonisolated private static func endAll() async {
        for activity in Activity<FootprintActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    nonisolated private static func updateRunning(
        _ content: ActivityContent<FootprintActivityAttributes.ContentState>
    ) async -> Bool {
        guard let activity = Activity<FootprintActivityAttributes>.activities.first(where: {
            $0.activityState == .active || $0.activityState == .stale
        }) else { return false }
        await activity.update(content)
        return true
    }

    private func update() async {
        let recorder = FootprintRecorder.shared
        guard isEnabled, recorder.settings.isOn, ActivityAuthorizationInfo().areActivitiesEnabled else {
            await Self.endAll()
            return
        }
        let live = recorder.live.flatMap { -$0.time.timeIntervalSinceNow < 300 ? $0 : nil }
        let today = await recorder.todayTotals()
        let content = ActivityContent(
            state: FootprintActivityAttributes.ContentState(
                updated: Date(), points: today.points, distance: FootprintFormat.distance(today.distance),
                height: live?.altitude.map(FootprintUnits.preciseHeight) ?? "—",
                speed: live?.speed.map(FootprintUnits.speed) ?? "—",
                isPaused: recorder.settings.isPaused(at: Date())
            ),
            // Greyed out by the system if nothing has arrived for a while.
            staleDate: Date().addingTimeInterval(15 * 60)
        )
        if await Self.updateRunning(content) { return }
        // Only the app in front, or a recording intent, may start one.
        guard mayStartInBackground || UIApplication.shared.applicationState != .background else { return }
        mayStartInBackground = false
        await Self.endAll()
        do {
            _ = try Activity.request(attributes: FootprintActivityAttributes(), content: content)
            recorder.note("live-activity-started")
            Analytics.shared.logOncePerSession(.liveActivityStarted)
        } catch {
            recorder.note("live-activity-failed: \(error.localizedDescription)")
        }
    }
}
#endif
