import LocalJournalCore
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import CoreLocation
import HealthKit
import UIKit
#endif

/// Takes in new files from a folder the user linked once.
@MainActor
@Observable
final class FootprintBackupSync {
    static let shared = FootprintBackupSync()

    enum Status: Equatable {
        case unlinked, lost
        case linked(String)
    }

    private static let bookmarkKey = "footprint.folder.bookmark"
    private static let ledgerKey = "footprint.folder.ledger"
    static let realmAdvice = "That backup is a database Daypost doesn't read. In the app that made it, export all footprint data as CSV and save the file into this folder."

    private(set) var status = Status.unlinked
    private(set) var isRunning = false
    private(set) var message: String?

    private init() {
        if UserDefaults.standard.data(forKey: Self.bookmarkKey) != nil { status = .linked("") }
    }

    func link(_ url: URL, model: JournalAppModel) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let bookmark = try? FootprintLinkedFolder.bookmark(for: url) else {
            message = "That folder could not be linked."
            return
        }
        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.ledgerKey)
        status = .linked(url.lastPathComponent)
        await sync(model: model)
    }

    func unlink() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.ledgerKey)
        status = .unlinked
        message = nil
    }

    func sync(model: JournalAppModel) async {
        guard !isRunning, model.canMutateJournal, model.isLocationSurfacesEnabled,
              let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        guard case let .ready(folder, refreshed) = FootprintLinkedFolder.resolve(bookmark) else {
            status = .lost
            return
        }
        if let refreshed { UserDefaults.standard.set(refreshed, forKey: Self.bookmarkKey) }
        status = .linked(folder.lastPathComponent)
        isRunning = true
        defer { isRunning = false }
        let root = model.store.rootURL
        var ledger = UserDefaults.standard.data(forKey: Self.ledgerKey)
            .flatMap { try? JSONDecoder().decode(FootprintLinkedFolder.Ledger.self, from: $0) } ?? [:]
        let known = ledger
        let result = await Task.detached(priority: .utility) {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var next = known
            let report = Result {
                try FootprintLinkedFolder.sync(
                    folder: folder, ledger: &next, store: FootprintStore(rootURL: root),
                    database: FootprintPointDatabase(url: FootprintPointDatabase.defaultURL(journalRootURL: root))
                )
            }
            return (report, next)
        }.value
        ledger = result.1
        UserDefaults.standard.set(try? JSONEncoder().encode(ledger), forKey: Self.ledgerKey)
        switch result.0 {
        case let .success(report):
            if report.foundRealm, ledger.isEmpty {
                message = Self.realmAdvice
            } else if report.failed > 0 {
                message = "Some files could not be read yet. They are tried again next time."
            } else if report.filesRead > 0 {
                message = "Read \(report.filesRead) new file\(report.filesRead == 1 ? "" : "s"), \(report.daysWritten) day\(report.daysWritten == 1 ? "" : "s") updated."
                FootprintLive.shared.revision += 1
            } else {
                message = ledger.isEmpty ? "No CSV, GPX or KML files in this folder yet." : "Up to date."
            }
        case .failure:
            message = "The folder could not be read."
        }
    }
}

#if os(iOS)
/// Reads workout routes from Apple Health on its own once allowed.
@MainActor
@Observable
final class FootprintWorkouts {
    static let shared = FootprintWorkouts()

    private static let onKey = "footprint.workouts.on"
    private static let anchorKey = "footprint.workouts.anchor."
    private static let pendingKey = "footprint.workouts.pending."
    private static let rootKey = "footprint.workouts.root"
    private static let lastRunKey = "footprint.workouts.lastRun"

    @ObservationIgnored private let health = HKHealthStore()
    @ObservationIgnored private var observer: HKObserverQuery?
    @ObservationIgnored private var current: Task<Void, Never>?
    private(set) var isOn = UserDefaults.standard.bool(forKey: onKey)
    private(set) var isRunning = false
    private(set) var message: String?
    private(set) var points = UserDefaults.standard.integer(forKey: "footprint.workouts.points")
    private(set) var lastRun = UserDefaults.standard.object(forKey: lastRunKey) as? Date

    var isAvailable: Bool {
        #if UI_TEST_SUPPORT
        false
        #else
        HKHealthStore.isHealthDataAvailable()
        #endif
    }

    private var types: Set<HKObjectType> { [HKObjectType.workoutType(), HKSeriesType.workoutRoute()] }

    /// Shows Apple's permission sheet; iOS never says whether reading was allowed.
    func turnOn(model: JournalAppModel) async {
        guard isAvailable else { return }
        do {
            try await health.requestAuthorization(toShare: [], read: types)
        } catch {
            message = "Health access could not be requested."
            return
        }
        if !isOn { Analytics.shared.log(.permissionResult(kind: .health, result: .requested)) }
        isOn = true
        UserDefaults.standard.set(true, forKey: Self.onKey)
        observeIfOn()
        await sync(model: model)
    }

    /// Called at launch, so a new workout can wake the app.
    func observeIfOn() {
        guard isAvailable, isOn, observer == nil else { return }
        let query = HKObserverQuery(sampleType: .workoutType(), predicate: nil) { _, done, _ in
            let finished = UncheckedDone(done)
            Task { @MainActor in
                if let path = UserDefaults.standard.string(forKey: Self.rootKey) {
                    await FootprintWorkouts.shared.run(root: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(path))
                }
                finished.call()
            }
        }
        observer = query
        health.execute(query)
        health.enableBackgroundDelivery(for: .workoutType(), frequency: .immediate) { _, _ in }
    }

    func sync(model: JournalAppModel) async {
        guard model.canMutateJournal, model.isLocationSurfacesEnabled else { return }
        // Kept relative to the app container, which moves on update.
        let home = NSHomeDirectory() + "/"
        let path = model.store.rootURL.path
        if path.hasPrefix(home) { UserDefaults.standard.set(String(path.dropFirst(home.count)), forKey: Self.rootKey) }
        observeIfOn()
        await run(root: model.store.rootURL)
    }

    private func run(root: URL) async {
        if let current {
            await current.value
            return
        }
        guard isAvailable, isOn else { return }
        isRunning = true
        let task = Task { await pass(root: root) }
        current = task
        await task.value
        current = nil
        isRunning = false
    }

    private func pass(root: URL) async {
        let store = FootprintWorkoutStore(rootURL: root)
        let name = store.url.lastPathComponent
        let defaults = UserDefaults.standard
        var anchor = defaults.data(forKey: Self.anchorKey + name)
            .flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0) }
        var pending = Set(defaults.stringArray(forKey: Self.pendingKey + name) ?? [])
        // Years of history are read only in front; a background wake takes
        // just what is new since a finished read.
        if anchor == nil, UIApplication.shared.applicationState == .background { return }
        var changed = false
        do {
            while true {
                let query = HKAnchoredObjectQueryDescriptor(predicates: [.workout()], anchor: anchor, limit: 25)
                let batch = try await query.result(for: health)
                var workouts = batch.addedSamples
                if anchor == nil || batch.addedSamples.isEmpty, !pending.isEmpty {
                    let ids = Set(pending.compactMap(UUID.init(uuidString:)))
                    workouts += try await HKSampleQueryDescriptor(
                        predicates: [.workout(HKQuery.predicateForObjects(with: ids))], sortDescriptors: []
                    ).result(for: health)
                }
                var routes: [FootprintWorkoutRoute] = []
                for workout in workouts {
                    let id = workout.uuid.uuidString
                    let found = try await route(of: workout)
                    if found.isEmpty {
                        // A route can arrive a while after its workout.
                        if -workout.endDate.timeIntervalSinceNow < 86_400 { pending.insert(id) } else { pending.remove(id) }
                        continue
                    }
                    pending.remove(id)
                    routes.append(FootprintWorkoutRoute(id: id, mode: Self.mode(workout.workoutActivityType), points: found))
                }
                let removed = batch.deletedObjects.map(\.uuid.uuidString)
                if !routes.isEmpty || !removed.isEmpty {
                    let ready = routes
                    try await Task.detached(priority: .utility) { try store.apply(ready, removing: removed) }.value
                    points += routes.reduce(0) { $0 + $1.points.count }
                    changed = true
                }
                anchor = batch.newAnchor
                defaults.set(try? NSKeyedArchiver.archivedData(withRootObject: batch.newAnchor, requiringSecureCoding: true), forKey: Self.anchorKey + name)
                defaults.set(Array(pending), forKey: Self.pendingKey + name)
                if batch.addedSamples.isEmpty, batch.deletedObjects.isEmpty { break }
                // Spread a long backfill out, and leave off if sent away.
                try await Task.sleep(for: .milliseconds(300))
                if UIApplication.shared.applicationState == .background, batch.addedSamples.count >= 25 { break }
            }
            message = nil
        } catch {
            message = "Health could not be read just now. It is tried again next time."
        }
        lastRun = Date()
        defaults.set(lastRun, forKey: Self.lastRunKey)
        defaults.set(points, forKey: "footprint.workouts.points")
        if changed { FootprintLive.shared.revision += 1 }
    }

    private func route(of workout: HKWorkout) async throws -> [FootprintPoint] {
        let samples = try await HKSampleQueryDescriptor(
            predicates: [.sample(type: HKSeriesType.workoutRoute(), predicate: HKQuery.predicateForObjects(from: workout))],
            sortDescriptors: []
        ).result(for: health)
        var points: [FootprintPoint] = []
        for case let series as HKWorkoutRoute in samples {
            for try await location in HKWorkoutRouteQueryDescriptor(series).results(for: health) {
                points.append(FootprintPoint(
                    time: location.timestamp, latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    horizontalAccuracy: location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil,
                    source: .workout
                ))
            }
        }
        return points
    }

    private static func mode(_ type: HKWorkoutActivityType) -> FootprintTransportMode {
        switch type {
        case .walking, .hiking: .walk
        case .running: .run
        case .cycling: .cycle
        default: .unknown
        }
    }
}

private struct UncheckedDone: @unchecked Sendable {
    let call: HKObserverQueryCompletionHandler
    init(_ call: @escaping HKObserverQueryCompletionHandler) { self.call = call }
}
#endif

/// Settings › Footprint: where history comes from by itself.
struct FootprintSourceSections: View {
    @Environment(JournalAppModel.self) private var model
    @State private var backup = FootprintBackupSync.shared
    @State private var picking = false

    var body: some View {
        #if os(iOS)
        let workouts = FootprintWorkouts.shared
        if workouts.isAvailable {
            Section("Apple Health workouts") {
                if workouts.isOn {
                    Button("Check for New Workouts") { Task { await workouts.sync(model: model) } }
                        .disabled(workouts.isRunning)
                    if workouts.isRunning { ProgressView("Reading routes") }
                } else {
                    Button("Add Workout Routes from Health") { Task { await workouts.turnOn(model: model) } }
                        .accessibilityIdentifier("footprint-workouts-on")
                }
                if let message = workouts.message { Text(message).font(.footnote) }
                Text("Routes stay on this iPhone. They are not saved to iCloud and are never sent to an AI provider.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        #endif
        Section("Linked backup folder") {
            switch backup.status {
            case .unlinked:
                Button("Link Backup Folder…") { picking = true }
                    .accessibilityIdentifier("footprint-link-folder")
            case .lost:
                Label("The folder can no longer be opened.", systemImage: "exclamationmark.triangle")
                Button("Link It Again…") { picking = true }
                Button("Unlink", role: .destructive) { backup.unlink() }
            case let .linked(name):
                LabeledContent("Folder", value: name.isEmpty ? "Linked" : name)
                Button("Sync Now") { Task { await backup.sync(model: model) } }
                    .disabled(backup.isRunning)
                Button("Unlink", role: .destructive) { backup.unlink() }
            }
            if backup.isRunning { ProgressView("Reading files") }
            if let message = backup.message { Text(message).font(.footnote) }
            Text("Choose the folder once, for example Files › On My iPhone › 足迹. New CSV, GPX and KML files in it are added each time Daypost opens.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result { Task { await backup.link(url, model: model) } }
        }
    }
}
