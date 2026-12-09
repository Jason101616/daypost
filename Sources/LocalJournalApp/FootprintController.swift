import CoreLocation
import Foundation
import LocalJournalCore
import MapKit
import Observation

/// Opens the footprint screen from anywhere, including "Open in Daypost".
@MainActor
@Observable
final class FootprintRouter {
    static let shared = FootprintRouter()
    var isPresented = false
    var requestedDay: String?
    /// The Entries layer on the footprint map; Journal's Map view turns it on.
    var showsEntries = false
    var entryToOpen: JournalEntry?
    /// Asked for from the Me tab.
    var showsWelcome = false
    var pendingImport: URL?
    /// Set by "Write entry"; the entry list opens that day.
    var writeEntryDate: Date?
    /// Set with it when an AI draft should be offered once the entry is open.
    private(set) var draftRequest: (date: Date, made: Date)?

    func write(date: Date, withDraft: Bool) {
        draftRequest = withDraft ? (date, Date()) : nil
        writeEntryDate = date
        #if os(macOS)
        isPresented = false
        #endif
    }

    /// Text the Assistant wrote, for the editor to add to that day's entry once
    /// it is open. The user confirmed it in the chat.
    private(set) var insertRequest: (date: Date, text: String, made: Date)?

    func write(date: Date, inserting text: String) {
        draftRequest = nil
        insertRequest = (date, text, Date())
        writeEntryDate = date
        #if os(macOS)
        isPresented = false
        #endif
    }

    /// The text once, for the editor showing that day soon after it was asked.
    func takeInsertRequest(for date: Date) -> String? {
        guard let request = insertRequest, Calendar.current.isDate(date, inSameDayAs: request.date) else { return nil }
        insertRequest = nil
        return Date().timeIntervalSince(request.made) < 30 ? request.text : nil
    }

    /// True once, for the editor showing that day soon after it was asked.
    func takeDraftRequest(for date: Date) -> Bool {
        guard let request = draftRequest, Calendar.current.isDate(date, inSameDayAs: request.date) else { return false }
        draftRequest = nil
        return Date().timeIntervalSince(request.made) < 30
    }

    func open(date: Date? = nil) {
        requestedDay = date.map { FootprintRouter.dayString(forCalendarDate: $0) }
        isPresented = true
    }

    static func canImport(_ url: URL) -> Bool {
        url.isFileURL && ["gpx", "kml", "json", "csv"].contains(url.pathExtension.lowercased())
    }

    /// A journal date names the logical day of the same calendar date.
    static func dayString(forCalendarDate date: Date) -> String {
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
        return FootprintCalendar.dayString(for: noon, in: .current)
    }
}

struct FootprintPlaceCandidate: Identifiable, Sendable {
    var id: String
    var name: String
    var distance: Double
}

/// Changes when today was rebuilt from new fixes, so open screens reload.
@MainActor
@Observable
final class FootprintLive {
    static let shared = FootprintLive()
    var revision = 0
    /// Changes when the style panel asks for today to be rebuilt.
    var styleRevision = 0
}

@MainActor
@Observable
final class FootprintController {
    struct Progress: Equatable {
        var title: String
        var completed: Int
        var total: Int
    }

    private(set) var date = FootprintCalendar.dayString(for: Date(), in: .current)
    private(set) var day: FootprintDay?
    private(set) var isDeletedDay = false
    /// The date `day` was last read for. No day means "still loading" until it matches.
    private(set) var loadedDate: String?
    private(set) var progress: Progress?
    var message: String? {
        didSet { if message != oldValue { undoable = nil } }
    }
    /// The removal the current message offers to take back.
    private(set) var undoable: Removal?
    /// Leaps in this day's fixes that are worth a look.
    private(set) var jumps: [FootprintJump] = []
    /// Average and top speed over the day's moving fixes, metres per second.
    private(set) var speeds: (average: Double, top: Double)?
    /// The shown day by clock hour.
    private(set) var hours: [FootprintHour] = []
    /// Unrecorded stretches of the range shown, newest days first.
    private(set) var gaps: [FootprintLeg] = []
    private(set) var gapDays: [FootprintDay] = []
    private(set) var lifetime: FootprintLifetime?
    /// Cities and countries already looked up; reading them costs no request.
    private(set) var overview: FootprintOverview?
    /// Seven days ending today, or at the shown day when it is older.
    private(set) var week: [WeekDay] = []

    struct WeekDay: Identifiable, Equatable, Sendable {
        var date: String
        var distance: Double
        var hasData: Bool
        var id: String { date }
    }

    private var model: JournalAppModel?
    private var store: FootprintStore?
    private var database: FootprintPointDatabase?
    private var work: Task<Void, Never>?
    private var naming: Task<Void, Never>?

    var isBusy: Bool { progress != nil }

    func attach(_ model: JournalAppModel) {
        self.model = model
        let root = model.store.rootURL
        if store?.rootURL != root {
            store = FootprintStore(rootURL: root)
            database = nil
        }
    }

    private func pointDatabase() throws -> FootprintPointDatabase {
        if let database { return database }
        guard let store else { throw FootprintStoreError.rootUnavailable }
        let opened = try FootprintPointDatabase(url: FootprintPointDatabase.defaultURL(journalRootURL: store.rootURL))
        database = opened
        return opened
    }

    // MARK: Loading

    func show(_ date: String) async {
        self.date = date
        day = nil
        loadedDate = nil
        await reload()
    }

    func reload() async {
        guard let store else { return }
        let date = date
        let loaded: (FootprintDay?, String?) = await Task.detached(priority: .userInitiated) {
            do {
                return (try store.shownRecord(date), nil)
            } catch JournalRootDocumentError.notYetDownloaded {
                return (nil, "This day is still downloading from iCloud.")
            } catch {
                return (nil, "This day's footprint could not be read.")
            }
        }.value
        guard date == self.date else { return }
        let shown = loaded.0
        let fixes = await dayFixes(date).filter { shown?.keeps($0) ?? true }
        guard date == self.date else { return }
        let moving = fixes.compactMap(\.speed).filter { $0 > 0.3 }
        speeds = moving.isEmpty ? nil : (moving.reduce(0, +) / Double(moving.count), moving.max() ?? 0)
        hours = FootprintHour.buckets(
            day: loaded.0?.deletedAt == nil ? loaded.0 : nil, points: fixes,
            timeZone: loaded.0.flatMap { TimeZone(identifier: $0.timeZone) } ?? .current
        )
        jumps = shown?.deletedAt == nil && shown != nil ? FootprintJump.find(in: fixes) : []
        isDeletedDay = loaded.0?.deletedAt != nil
        day = isDeletedDay ? nil : loaded.0
        loadedDate = date
        if let failure = loaded.1 { message = failure }
        resolveNames()
        await loadWeek()
    }

    private func loadWeek() async {
        guard let store else { return }
        let date = date
        let today = FootprintCalendar.dayString(for: Date(), in: .current)
        let loaded = await Task.detached(priority: .utility) { () -> [WeekDay] in
            func shift(_ day: String, _ offset: Int) -> String? {
                guard let start = FootprintCalendar.interval(ofDay: day, in: .current)?.start,
                      let moved = Calendar.current.date(byAdding: .day, value: offset, to: start) else { return nil }
                return FootprintCalendar.dayString(for: moved.addingTimeInterval(3600), in: .current)
            }
            let recent = shift(today, -6).map { date >= $0 } ?? true
            let end = recent ? today : date
            return (-6...0).compactMap { offset in
                guard let day = shift(end, offset) else { return nil }
                let record = (try? store.day(day)) ?? nil
                return WeekDay(date: day, distance: record?.totalDistance ?? 0, hasData: record?.isEmpty == false)
            }
        }.value
        if date == self.date { week = loaded }
    }

    private func dayFixes(_ date: String) async -> [FootprintPoint] {
        guard let database = try? pointDatabase(),
              let interval = FootprintCalendar.interval(ofDay: date, in: .current) else { return [] }
        return await Task.detached(priority: .userInitiated) {
            (try? database.points(from: interval.start, to: interval.end)) ?? []
        }.value
    }

    // MARK: Editing

    enum Removal: Equatable {
        case cut(day: String)
        case fixes(day: String, times: [Date])
    }

    /// Removes a stretch of the shown day; it can be put back.
    func cut(from: Date, to: Date, saying text: String) async {
        let date = date
        guard await edit({ store, _, _ in _ = try store.cut(from: from, to: to, day: date) }) else { return }
        announce(text, undo: .cut(day: date))
    }

    func remove(_ jumps: [FootprintJump]) async {
        let date = date
        let times = jumps.flatMap(\.times)
        guard await edit({ store, database, places in
            _ = try store.setExcluded(times, excluded: true, day: date)
            try FootprintImporter.refreshAfterEdit(date, database: database, store: store, places: places)
        }) else { return }
        announce(
            times.count == 1 ? "1 point removed." : "\(times.count) points removed.",
            undo: .fixes(day: date, times: times)
        )
    }

    func undo() async {
        guard let removal = undoable else { return }
        let done = await edit { store, database, places in
            switch removal {
            case let .cut(day):
                _ = try store.restoreCuts(day: day, all: false)
                try FootprintImporter.refreshAfterEdit(day, database: database, store: store, places: places)
            case let .fixes(day, times):
                _ = try store.setExcluded(times, excluded: false, day: day)
                try FootprintImporter.refreshAfterEdit(day, database: database, store: store, places: places)
            }
        }
        if done { announce("Put back.") }
    }

    func restoreRemoved() async {
        let date = date
        let done = await edit { store, database, places in
            _ = try store.restoreAll(day: date)
            try FootprintImporter.refreshAfterEdit(date, database: database, store: store, places: places)
        }
        if done { announce("Removed parts are back.") }
    }

    private func edit(
        _ body: @escaping @Sendable (FootprintStore, FootprintPointDatabase, [FootprintFrequentPlace]) throws -> Void
    ) async -> Bool {
        guard let store = writableStore() else { return false }
        var places: [FootprintFrequentPlace] = []
        #if os(iOS)
        if #available(iOS 18.0, *) { places = FootprintRecorder.shared.settings.frequentPlaces ?? [] }
        #endif
        var done = true
        do {
            let database = try pointDatabase()
            try await Task.detached(priority: .userInitiated) { [places] in try body(store, database, places) }.value
        } catch {
            message = "The change could not be saved."
            done = false
        }
        await reload()
        return done
    }

    /// A passing notice: it leaves by itself, later when it offers an undo.
    private func announce(_ text: String, undo: Removal? = nil) {
        message = text
        undoable = undo
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(undo == nil ? 4 : 10))
            if self?.message == text, self?.undoable == undo { self?.message = nil }
        }
    }

    /// `range`, or a chosen `year`, narrows what is drawn and totalled; the
    /// year list stays whole.
    func loadLifetime(range: FootprintRange = .all, year: String? = nil) async {
        guard let store else { return }
        let today = FootprintCalendar.dayString(for: Date(), in: .current)
        let loaded = await Task.detached(priority: .userInitiated) {
            let days = store.summaryDays()
            var lifetime = FootprintLifetime(days)
            if year != nil || (range != .all && range != .day) {
                let narrowed = FootprintLifetime(days.filter { day in
                    year.map { day.date.hasPrefix($0) } ?? range.includes(day.date, today: today)
                })
                lifetime.lines = narrowed.lines
                lifetime.places = narrowed.places
                lifetime.placeCount = narrowed.placeCount
                lifetime.heat = narrowed.heat
                lifetime.days = narrowed.days
                lifetime.distance = narrowed.distance
                lifetime.photoOnlyDays = narrowed.photoOnlyDays
                lifetime.firstDay = narrowed.firstDay
            }
            let shown = days.filter { day in
                year.map { day.date.hasPrefix($0) } ?? range.includes(day.date, today: today)
            }
            let missing = shown.reversed().filter { !FootprintLeg.gaps(in: $0).isEmpty }
            // The newest stretches only, so the map stays responsive.
            let legs = Array(missing.flatMap(FootprintLeg.gaps).prefix(FootprintLifetime.lineLimit / 3))
            return (lifetime, FootprintOverview(days, regions: FootprintRegionCache().load()), legs, Array(missing.prefix(120)))
        }.value
        gaps = range == .day ? [] : loaded.2
        gapDays = loaded.3
        lifetime = loaded.0
        overview = loaded.1
    }

    /// Counts places again once more of them have names, so the city count
    /// here matches the one the overview shows.
    func recountPlaces() async {
        guard let store, overview != nil else { return }
        overview = await Task.detached(priority: .utility) {
            FootprintOverview(store.summaryDays(), regions: FootprintRegionCache().load())
        }.value
    }

    /// The longest unexplained stretch without locations since `since`.
    func recordingGap(since: Date, settings: FootprintRecordingSettings, trace: [FootprintTraceEvent]) async -> DateInterval? {
        guard settings.isOn, let database = try? pointDatabase() else { return nil }
        let from = max(since, settings.since ?? since)
        return await Task.detached(priority: .utility) {
            let points = (try? database.points(from: from.addingTimeInterval(-86_400), to: Date())) ?? []
            return FootprintHealth.gap(points: points, trace: trace, since: from, settings: settings)
        }.value
    }

    /// A file for sharing: one day, or everything when `date` is nil.
    func export(_ format: FootprintExport.Format, date: String?) async -> URL? {
        guard !isBusy, let store else { return nil }
        let database = try? pointDatabase()
        progress = Progress(title: "Preparing export", completed: 0, total: 0)
        defer { progress = nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Daypost-footprint-\(date ?? "all").\(format.rawValue)")
        let written = await Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                let points = try FootprintExport.points(
                    dates: date.map { [$0] } ?? store.dayDates(), store: store, database: database
                )
                guard !points.isEmpty else { return false }
                try FootprintExport.data(points, format: format).write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        }.value
        if !written { message = "There was nothing to export, or a day could not be read." }
        return written ? url : nil
    }

    func step(by days: Int) async {
        guard let interval = FootprintCalendar.interval(ofDay: date, in: .current),
              let next = Calendar.current.date(byAdding: .day, value: days, to: interval.start) else { return }
        await show(FootprintCalendar.dayString(for: next.addingTimeInterval(3600), in: .current))
    }

    var dateValue: Date {
        FootprintCalendar.interval(ofDay: date, in: .current)?.start.addingTimeInterval(8 * 3600) ?? Date()
    }

    var canGoForward: Bool {
        date < FootprintCalendar.dayString(for: Date(), in: .current)
    }

    // MARK: Changes

    private func writableStore() -> FootprintStore? {
        guard let model, let store else { return nil }
        guard model.canMutateJournal else {
            message = "The journal is read-only right now, so the footprint was not changed."
            return nil
        }
        return store
    }

    private func change(_ body: @escaping @Sendable (FootprintStore) throws -> Void) async {
        guard let store = writableStore() else { return }
        do {
            try await Task.detached(priority: .userInitiated) { try body(store) }.value
        } catch {
            message = "The change could not be saved."
        }
        await reload()
    }

    func removeStay(_ id: String) async {
        let date = date
        await change { _ = try $0.removeStay(id, fromDay: date) }
    }

    func undoArrivalAdjustment(_ id: String) async {
        let date = date
        await change { _ = try $0.undoArrivalAdjustment(stayID: id, day: date) }
    }

    func setMode(_ mode: FootprintTransportMode, tripID: String) async {
        let date = date
        await change { _ = try $0.setTripMode(mode, tripID: tripID, day: date) }
    }

    func deleteDay() async {
        let date = date
        let zone = day.flatMap { TimeZone(identifier: $0.timeZone) } ?? .current
        let database = try? pointDatabase()
        await change { store in
            if let interval = FootprintCalendar.interval(ofDay: date, in: zone) {
                try database?.delete(from: interval.start, to: interval.end)
            }
            try store.deleteDay(date, timeZone: zone)
        }
    }

    // MARK: Imports

    func importFile(_ url: URL) {
        guard !isBusy, let store = writableStore() else { return }
        let database: FootprintPointDatabase
        do {
            database = try pointDatabase()
        } catch {
            message = "The footprint database could not be opened."
            return
        }
        progress = Progress(title: "Reading \(url.lastPathComponent)", completed: 0, total: 0)
        let report = progressReporter(title: "Importing days")
        work = Task {
            let task = Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try FootprintImporter.importFile(
                    at: url, store: store, database: database, progress: report
                )
            }
            do {
                let summary = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                await finish(summary)
            } catch is CancellationError {
                await finishWith("Import stopped. Days already imported are kept.")
            } catch {
                await finishWith(
                    (error as? FootprintImportError)?.errorDescription ?? "The import did not finish."
                )
            }
            // iOS copies opened files into Inbox; the copy is ours to remove.
            if url.deletingLastPathComponent().lastPathComponent == "Inbox" {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func cancel() {
        work?.cancel()
    }

    private func progressReporter(title: String) -> FootprintProgress {
        { [weak self] completed, total in
            guard completed == total || completed % 10 == 0 else { return }
            Task { @MainActor in
                guard let self, self.progress != nil else { return }
                self.progress = Progress(title: title, completed: completed, total: total)
            }
        }
    }

    private func finish(_ summary: FootprintImportSummary) async {
        var parts = [summary.daysWritten == 1 ? "1 day added or updated" : "\(summary.daysWritten) days added or updated"]
        if summary.daysUnchanged > 0 { parts.append("\(summary.daysUnchanged) already up to date") }
        if summary.daysKept > 0 { parts.append("\(summary.daysKept) kept as they were") }
        if summary.daysFailed > 0 { parts.append("\(summary.daysFailed) could not be saved") }
        progress = nil
        let text = parts.joined(separator: ", ") + "."
        // Failures stay until read.
        if summary.daysFailed > 0 { message = text } else { announce(text) }
        if day == nil, let last = summary.lastDay {
            await show(last)
        } else {
            await reload()
        }
    }

    private func finishWith(_ text: String) async {
        progress = nil
        message = text
        await reload()
    }

    // MARK: Places

    func title(for stay: FootprintStay) -> String {
        FootprintPlaceNames.title(for: stay, in: model?.locationNames ?? []) ?? "Unnamed place"
    }

    func isLookedUpName(_ stay: FootprintStay) -> Bool {
        guard stay.sourceName == nil else { return false }
        return FootprintPlaceNames.match(stay.center, in: model?.locationNames ?? [])?.userNamed == false
    }

    func rename(_ stay: FootprintStay, to name: String) async {
        guard let model else { return }
        let existing = FootprintPlaceNames.match(stay.center, in: model.locationNames)
        let key = existing?.userNamed == true
            ? existing!.name.clusterKey
            : FootprintPlaceNames.key(for: stay.center, userNamed: true)
        _ = await model.saveLocationName(clusterKey: key, name: name)
        Analytics.shared.log(.footprintPlaceRenamed)
    }

    /// Looks up names one at a time while the screen is open. Apple throttles
    /// geocoding, and a cached name within 80 m costs no request.
    private func resolveNames() {
        naming?.cancel()
        guard let model, let store, model.isLocationSurfacesEnabled, let stays = day?.stays else { return }
        naming = Task {
            for stay in stays where stay.sourceName == nil {
                guard !Task.isCancelled, model.canMutateJournal else { return }
                let existing = FootprintPlaceNames.match(stay.center, in: model.locationNames)
                // Looked-up street addresses from earlier versions get one
                // more try for something recognisable.
                if let existing {
                    guard !existing.userNamed,
                          FootprintPlaceNames.looksLikeAddress(existing.name.name),
                          Self.retriedNames.insert(existing.name.clusterKey).inserted else { continue }
                }
                guard let name = await FootprintGeocoder.name(for: stay.center) else {
                    // Throttled or offline: stop and try again next time.
                    return
                }
                let record = JournalLocationName(
                    clusterKey: existing?.name.clusterKey
                        ?? FootprintPlaceNames.key(for: stay.center, userNamed: false),
                    name: name
                )
                if let names = try? await Task.detached(operation: { try store.rootStore.upsertLocationName(record) }).value {
                    model.locationNames = names
                }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private static var retriedNames = Set<String>()

    /// How often this spot appears across every saved day.
    func visits(to center: FootprintCoordinate) async -> (count: Int, since: String?) {
        guard let store else { return (0, nil) }
        return await Task.detached(priority: .utility) {
            let days = store.allDays().filter { day in
                day.stays.contains { $0.center.distance(to: center) <= FootprintPlaceNames.reuseRadius }
            }
            return (days.count, days.first?.date)
        }.value
    }

    func photos(during stay: FootprintStay) async -> [MediaRef] {
        guard let model, model.mediaLibrary.authorizationState().canRead else { return [] }
        let calendar = Calendar.current
        var refs = await model.mediaLibrary.mediaRefs(on: stay.arrival, calendar: calendar)
        if !calendar.isDate(stay.arrival, inSameDayAs: stay.departure) {
            refs += await model.mediaLibrary.mediaRefs(on: stay.departure, calendar: calendar)
        }
        return refs.filter { ref in
            guard let time = ref.creationDate else { return false }
            return time >= stay.arrival.addingTimeInterval(-60) && time <= stay.departure.addingTimeInterval(60)
        }
    }
}

extension FootprintStore {
    var rootStore: JournalStore { JournalStore(rootURL: rootURL) }
}

@MainActor
enum FootprintGeocoder {
    static func name(for coordinate: FootprintCoordinate) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let nearby = await nearbyPlaces(coordinate, radius: FootprintPlaceNames.pointOfInterestRadius)
            .map { (name: $0.name, distance: $0.distance) }
        if #available(iOS 26.0, macOS 26.0, *) {
            guard let request = MKReverseGeocodingRequest(location: location),
                  let item = try? await request.mapItems.first else { return nil }
            return FootprintPlaceNames.preferred(
                pointsOfInterest: nearby, name: item.name, address: item.address?.shortAddress
            )
        }
        guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first else { return nil }
        return FootprintPlaceNames.preferred(
            areas: placemark.areasOfInterest ?? [], pointsOfInterest: nearby, name: placemark.name,
            neighbourhood: placemark.subLocality, address: placemark.thoroughfare ?? placemark.locality
        )
    }

    /// Nil when the lookup failed, so it is worth asking again later.
    static func region(for coordinate: FootprintCoordinate) async -> FootprintRegion? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        if #available(iOS 26.0, macOS 26.0, *) {
            guard let request = MKReverseGeocodingRequest(location: location),
                  let item = try? await request.mapItems.first else { return nil }
            let address = item.addressRepresentations
            return FootprintRegion(city: address?.cityName, country: address?.regionName)
        }
        guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first else { return nil }
        return FootprintRegion(city: placemark.locality ?? placemark.administrativeArea, country: placemark.country)
    }

    static func nearbyPlaces(_ coordinate: FootprintCoordinate, radius: Double = 150) async -> [FootprintPlaceCandidate] {
        let center = CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let request = MKLocalPointsOfInterestRequest(center: center, radius: radius)
        guard let response = try? await MKLocalSearch(request: request).start() else { return [] }
        let candidates = response.mapItems.compactMap { item -> FootprintPlaceCandidate? in
            guard let name = item.name else { return nil }
            let found: CLLocationCoordinate2D = if #available(iOS 26.0, macOS 26.0, *) {
                item.location.coordinate
            } else {
                item.placemark.coordinate
            }
            let place = FootprintCoordinate(latitude: found.latitude, longitude: found.longitude)
            return FootprintPlaceCandidate(id: "\(name)@\(place.latitude),\(place.longitude)", name: name, distance: coordinate.distance(to: place))
        }
        return Array(candidates.sorted { $0.distance < $1.distance }.prefix(15))
    }
}
