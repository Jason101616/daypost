#if os(iOS)
import CoreLocation
import LocalJournalCore
import SwiftUI
import UIKit

/// Turns this device's recorded fixes into day files while the journal is open.
@available(iOS 18.0, *)
@MainActor
enum FootprintRecordedDays {
    private static let builtKey = "footprint.recording.builtThrough"
    private static var buildingSince: Date?
    private static var builtFix: Date?
    private static var lastLiveBuild = Date.distantPast
    /// What the last build did, for Diagnostics.
    private(set) static var lastBuild = "Not built since launch"

    /// Rebuilds today whenever the recorder has saved something new.
    static func refreshIfNewFixes(model: JournalAppModel) async {
        guard UIApplication.shared.applicationState == .active,
              Date().timeIntervalSince(lastLiveBuild) >= 15,
              let fix = FootprintRecorder.shared.lastFix, fix != builtFix else { return }
        lastLiveBuild = Date()
        await FootprintWork.shared.measure("Day rebuild") { await refresh(model: model, todayOnly: true) }
    }

    static func refresh(model: JournalAppModel, todayOnly: Bool = false) async {
        let recorder = FootprintRecorder.shared
        // A build stuck on iCloud must not block every later one.
        guard buildingSince.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        guard recorder.settings.databaseName != nil else { return }
        guard model.canMutateJournal else {
            lastBuild = "Waiting: the journal is not writable yet"
            return
        }
        let now = Date()
        buildingSince = now
        defer { buildingSince = nil }
        recorder.follow(journalRootURL: model.store.rootURL)
        let fix = recorder.lastFix

        let defaults = UserDefaults.standard
        // Visits arrive late, so the day before the last build is redone too.
        let last = (defaults.object(forKey: builtKey) as? Date) ?? recorder.settings.since ?? now
        let start = todayOnly ? now : max(last.addingTimeInterval(-86_400), now.addingTimeInterval(-14 * 86_400))
        var dates: [String] = []
        var cursor = start
        while cursor <= now {
            dates.append(FootprintCalendar.recordDayString(for: cursor, in: .current))
            cursor = cursor.addingTimeInterval(86_400)
        }
        let today = FootprintCalendar.recordDayString(for: now, in: .current)
        dates.append(today)

        var photos: [FootprintPoint] = []
        if recorder.settings.usesPhotos, model.mediaLibrary.authorizationState().canRead {
            photos = await model.mediaLibrary.footprintPoints(
                in: DateInterval(start: start.addingTimeInterval(-86_400), end: now)
            )
        }
        let store = FootprintStore(rootURL: model.store.rootURL)
        let databaseURL = FootprintPointDatabase.defaultURL(journalRootURL: model.store.rootURL)
        let ongoing = recorder.ongoingStayPoint
        let places = recorder.settings.frequentPlaces ?? []
        let connect = UserDefaults.standard.object(forKey: FootprintStyle.connectKey) as? Double
        // Today first: it is the one being looked at.
        let days = Set(dates).sorted(by: >)
        let result = await Task.detached(priority: .userInitiated) { [photos] () -> (Bool, String) in
            guard let database = try? FootprintPointDatabase(url: databaseURL) else {
                return (false, "The point database did not open")
            }
            var succeeded = true
            var note = "no recorded fixes for today"
            for date in days {
                do {
                    let outcome = try FootprintImporter.rebuildRecordedDay(
                        date, database: database, store: store, photos: photos, ongoing: ongoing, places: places,
                        connectDistance: connect
                    )
                    if date == today, let outcome { note = "today \(outcome)" }
                } catch {
                    succeeded = false
                    if date == today { note = "today failed: \(error)" }
                }
            }
            return (succeeded, note)
        }.value
        lastBuild = "\(now.formatted(date: .omitted, time: .standard)) · \(result.1)"
        builtFix = fix
        if result.0, !todayOnly { defaults.set(now, forKey: builtKey) }
        FootprintLive.shared.revision += 1
    }
}

/// Raw evidence for battery and gap measurement on a real device.
@available(iOS 18.0, *)
struct FootprintDiagnosticsView: View {
    @Environment(JournalAppModel.self) private var model
    @State private var trace: [FootprintTraceEvent] = []
    @State private var now: FootprintRecorder.Diagnosis?

    var body: some View {
        let summary = FootprintTraceSummary(trace)
        List {
            if let now {
                Section("Now") {
                    LabeledContent("Recording", value: now.recording)
                    LabeledContent("Location access", value: now.authorization)
                    LabeledContent("Location updates", value: now.updates)
                    LabeledContent("Points today", value: now.pointsToday.map(String.init) ?? "Unavailable")
                        .accessibilityIdentifier("footprint-points-today")
                    LabeledContent("Day build", value: FootprintRecordedDays.lastBuild)
                    LabeledContent(
                        "Last point",
                        value: now.lastPoint?.formatted(date: .abbreviated, time: .standard) ?? "None"
                    )
                }
            }
            Section("Time in each state today") {
                let work = FootprintWork.shared
                LabeledContent("Moving (GPS on)", value: FootprintFormat.duration(work.seconds("moving")))
                LabeledContent("Resting (visits and region only)", value: FootprintFormat.duration(work.seconds("resting")))
                LabeledContent("Off, paused or night", value: FootprintFormat.duration(work.seconds("off")))
                LabeledContent("App CPU since launch", value: String(format: "%.1f s", FootprintWork.processCPU))
            }
            Section("Background work today") {
                let jobs = FootprintWork.shared.jobs
                if jobs.isEmpty { Text("None") }
                ForEach(jobs, id: \.name) { job in
                    LabeledContent(job.name, value: String(format: "%d× · %.1f s · %d in background", job.runs, job.seconds, job.background))
                }
            }
            Section("History sources") {
                let workouts = FootprintWorkouts.shared
                let counts = FootprintWorkoutStore(rootURL: model.store.rootURL).counts
                LabeledContent("Workouts", value: workouts.isOn ? "\(counts.workouts) on \(counts.days) days" : "Off")
                LabeledContent("Workout points", value: "\(workouts.points)")
                LabeledContent("Last Health read", value: workouts.lastRun?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                LabeledContent("Linked folder", value: FootprintBackupSync.shared.message ?? (FootprintBackupSync.shared.status == .unlinked ? "None" : "Linked"))
            }
            Section("Trace") {
                LabeledContent("Events", value: "\(summary.events)")
                LabeledContent("Longest gap while moving", value: FootprintFormat.duration(summary.longestGapWhileMoving))
                LabeledContent(
                    "Battery drain, unplugged",
                    value: summary.batteryPercentPerHour.map { String(format: "%.1f%% per hour", $0) }
                        ?? "Needs 1 h of data"
                )
                Text("Battery figures are for the whole device, not Daypost alone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ShareLink("Share trace", item: FootprintRecorder.traceLog.url)
                    .disabled(trace.isEmpty)
            }
            Section("Latest") {
                ForEach(Array(trace.suffix(200).reversed().enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading) {
                        Text("\(item.event) · \(item.phase)")
                        Text("\(item.time.formatted(date: .abbreviated, time: .standard))\(battery(item))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Diagnostics")
        .task {
            // Kept current while open, for checking on a walk.
            while !Task.isCancelled {
                now = FootprintRecorder.shared.diagnosis()
                trace = FootprintRecorder.traceLog.events()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func battery(_ item: FootprintTraceEvent) -> String {
        guard let level = item.battery else { return "" }
        return " · \(Int((level * 100).rounded()))%\(item.charging ? " charging" : "")"
    }
}
#endif
