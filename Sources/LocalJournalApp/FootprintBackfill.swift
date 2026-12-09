import Foundation
import LocalJournalCore
import Observation
import os

/// Fills days from the times and places of photos on its own: at launch and
/// when the library changes. It never asks for Photos access.
@MainActor
@Observable
final class FootprintPhotoBackfill {
    static let shared = FootprintPhotoBackfill()

    private static let enabledKey = "footprint.photos.autoImport"
    private static let lastRunPrefix = "footprint.photos.lastRun."
    /// Beyond this many touched days one full pass is cheaper.
    private static let fullPassThreshold = 40
    /// Counts and timings only, never places.
    private static let log = Logger(subsystem: "LocalJournal", category: "footprint")

    var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey) }
    }
    private(set) var isRunning = false
    /// Photos looked at so far, while the library is being read.
    private(set) var scanned = 0
    /// Days placed out of `total`, once there are days to place.
    private(set) var completed = 0
    private(set) var total = 0
    /// Changes when day files were written, so an open screen reloads.
    private(set) var revision = 0
    private(set) var lastSummary: String?
    @ObservationIgnored private var current: Task<Void, Never>?

    private init() {
        isEnabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    /// Runs a pass, or waits for the one already under way.
    func run(model: JournalAppModel) async {
        if let current {
            await current.value
            return
        }
        guard isEnabled, model.canMutateJournal, model.isLocationSurfacesEnabled,
              model.mediaLibrary.authorizationState().canRead else { return }
        isRunning = true
        let task = Task { await pass(model: model) }
        current = task
        await task.value
        current = nil
        isRunning = false
        scanned = 0
        completed = 0
        total = 0
    }

    private func pass(model: JournalAppModel) async {
        let root = model.store.rootURL
        let key = Self.lastRunPrefix + FootprintPointDatabase.defaultURL(journalRootURL: root).lastPathComponent
        let retryKey = key + ".retry"
        let started = Date()
        // With limited access, newly selected photos keep their old dates,
        // so only a full pass sees them.
        let lastRun = model.mediaLibrary.authorizationState() == .authorized
            ? UserDefaults.standard.object(forKey: key) as? Date : nil
        let scan: @Sendable (Int) -> Void = { [weak self] count in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.scanned = max(self.scanned, count)
            }
        }

        var points = await model.mediaLibrary.footprintPoints(modifiedSince: lastRun, scanned: scan)
        var dates: Set<String>?
        if lastRun != nil {
            var touched = Set(points.map { FootprintCalendar.recordDayString(for: $0.time, in: .current) })
            touched.formUnion(UserDefaults.standard.stringArray(forKey: retryKey) ?? [])
            if touched.count > Self.fullPassThreshold {
                // One read of everything; still only the touched days are rebuilt.
                points = await model.mediaLibrary.footprintPoints(scanned: scan)
            } else {
                // A changed day is rebuilt from all of its photos.
                points = []
                for date in touched.sorted() {
                    guard let interval = FootprintCalendar.recordInterval(ofDay: date, in: .current) else { continue }
                    points += await model.mediaLibrary.footprintPoints(in: DateInterval(
                        start: interval.start.addingTimeInterval(-12 * 3600),
                        end: interval.end.addingTimeInterval(12 * 3600)
                    ))
                }
            }
            dates = touched
        }
        guard !points.isEmpty, model.store.rootURL == root else {
            UserDefaults.standard.set(started, forKey: key)
            return
        }
        let readSeconds = Date().timeIntervalSince(started)
        let store = FootprintStore(rootURL: root)
        let report: FootprintProgress = { [weak self] done, all in
            guard done == 1 || done == all || done % 10 == 0 else { return }
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.completed = max(self.completed, done)
                self.total = all
            }
        }
        let input = points
        let wanted = dates
        let task = Task.detached(priority: .userInitiated) {
            var days = FootprintParser.days(from: Array(Set(input)).sorted { $0.time < $1.time }, timeZone: .current)
            if let wanted { days = days.filter { wanted.contains($0.date) } }
            guard !days.isEmpty else { return FootprintImportSummary() }
            return try FootprintImporter.write(
                days, origin: .automatic, store: store, known: store.summaryRecords(), progress: report
            )
        }
        guard let summary = try? await task.value else { return }
        // Failed days are tried again by themselves; they must not make every
        // later run start over.
        UserDefaults.standard.set(started, forKey: key)
        UserDefaults.standard.set(summary.failedDates, forKey: retryKey)
        Self.log.info("""
            photo pass: \(input.count) located photos read in \(readSeconds, format: .fixed(precision: 1)) s, \
            \(summary.daysTotal) days (\(summary.daysWritten) written, \(summary.daysFailed) failed) in \
            \(Date().timeIntervalSince(started), format: .fixed(precision: 1)) s
            """)
        if summary.daysWritten > 0 {
            lastSummary = summary.daysWritten == 1
                ? "1 day added from your photos."
                : "\(summary.daysWritten) days added from your photos."
            revision += 1
        }
    }
}
