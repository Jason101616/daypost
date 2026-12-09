#if os(iOS)
import CoreLocation
import Foundation
import LocalJournalCore
import Observation
import UIKit

/// Drives Core Location from `FootprintRecorderEngine`. It only writes fixes
/// to the on-device database; day files are built when the journal is open.
@available(iOS 18.0, *)
@MainActor
@Observable
final class FootprintRecorder: NSObject {
    static let shared = FootprintRecorder()

    private static let settingsKey = "footprint.recording.settings.v1"
    private static let engineKey = "footprint.recording.engine.v1"
    private static let regionID = "stay"
    private static let askedAlwaysKey = "footprint.recording.askedAlways"

    private(set) var settings: FootprintRecordingSettings
    private(set) var engine: FootprintRecorderEngine
    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    private(set) var isPrecise = true
    private(set) var lastFix: Date?
    private(set) var updates = Updates.off
    /// The newest reading, whether or not it was worth saving.
    private(set) var live: FootprintPoint?
    @ObservationIgnored private var lastSaved: FootprintPoint?
    @ObservationIgnored private var savedEngine: FootprintRecorderEngine?
    @ObservationIgnored private var isHeldForNight = false
    @ObservationIgnored private var lastCoordinate: FootprintCoordinate?

    @ObservationIgnored private var manager: CLLocationManager?
    @ObservationIgnored private var database: FootprintPointDatabase?
    @ObservationIgnored private var serviceSession: CLServiceSession?
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var monitorTask: Task<CLMonitor, Never>?
    @ObservationIgnored private var regionWork: Task<Void, Never>?
    @ObservationIgnored private var lastTrace: (time: Date, phase: String)?

    static var traceLog: FootprintTraceLog {
        FootprintTraceLog(url: FootprintPointDatabase.directory.appendingPathComponent("trace.jsonl"))
    }

    /// What Core Location is being asked for right now.
    enum Updates: String {
        case off, resting, moving
    }

    private static var isAllowedInThisProcess: Bool {
        #if UI_TEST_SUPPORT
        false
        #else
        true
        #endif
    }

    override private init() {
        #if UI_TEST_SUPPORT
        FootprintUITestSeed.resetIfRequested()
        #endif
        let defaults = UserDefaults.standard
        settings = defaults.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode(FootprintRecordingSettings.self, from: $0) }
            ?? FootprintRecordingSettings()
        engine = defaults.data(forKey: Self.engineKey)
            .flatMap { try? JSONDecoder().decode(FootprintRecorderEngine.self, from: $0) }
            ?? FootprintRecorderEngine()
        super.init()
    }

    /// Call during launch: after a relaunch for a location event the sessions
    /// and monitors must be recreated at once.
    func resumeAfterLaunch() {
        FootprintLiveActivityController.shared.install()
        guard settings.isOn else { return }
        trace("launch")
        activate()
    }

    // MARK: Controls

    func turnOn(journalRootURL: URL, requestingAccess: Bool = true) {
        settings.databaseName = FootprintPointDatabase.defaultURL(journalRootURL: journalRootURL).lastPathComponent
        beginRecording()
        if requestingAccess { requestAuthorization() }
    }

    private func beginRecording() {
        database = nil
        settings.isOn = true
        settings.since = Date()
        settings.pausedUntil = nil
        isHeldForNight = false
        engine = FootprintRecorderEngine(detail: settings.detail)
        persist()
        trace("on")
        activate()
        publish(now: true)
    }

    /// Asks for precise locations when only approximate ones are allowed.
    func requestPreciseLocation() {
        prepare()
        manager?.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "Footprint")
    }

    /// Keeps recording into the journal that is open now.
    func follow(journalRootURL: URL) {
        let name = FootprintPointDatabase.defaultURL(journalRootURL: journalRootURL).lastPathComponent
        guard settings.isOn, settings.databaseName != name else { return }
        settings.databaseName = name
        database = nil
        lastSaved = nil
        persist()
        openDatabase()
        publish(now: true)
    }

    func stop() {
        trace("off")
        settings.isOn = false
        settings.pausedUntil = nil
        persist()
        stopMonitoring()
        serviceSession?.invalidate()
        serviceSession = nil
        heartbeat?.cancel()
        heartbeat = nil
        publish(now: true)
    }

    func pause(until date: Date) {
        settings.pausedUntil = date
        persist()
        trace("paused")
        request(.off)
        clearExit()
        // A timed pause still needs something to wake the app when it ends.
        if date == .distantFuture { stopMonitoring() }
        publish(now: true)
    }

    func resume() {
        settings.pausedUntil = nil
        engine = FootprintRecorderEngine(detail: settings.detail)
        persist()
        trace("resumed")
        activate()
        publish(now: true)
    }

    func setDetail(_ detail: FootprintRecordingDetail) {
        settings.detail = detail
        persist()
        applyDetail()
        publish(now: true)
    }

    enum StartOutcome {
        case started, alreadyOn
        /// Only the app can finish setting recording up.
        case needsApp
    }

    /// Starts without the app on screen: from a shortcut or Control Center.
    /// Recording must have been set up in the app once.
    func start() -> StartOutcome {
        prepare()
        guard authorization == .authorizedAlways || authorization == .authorizedWhenInUse,
              settings.databaseName != nil else { return .needsApp }
        if !settings.isOn {
            beginRecording()
        } else if settings.isPaused(at: Date()) {
            resume()
        } else {
            return .alreadyOn
        }
        return .started
    }

    /// The lock screen, Dynamic Island, widgets and Control Center.
    private func publish(now immediately: Bool = false) {
        FootprintLiveActivityController.shared.refresh(now: immediately)
        FootprintWidgetPublisher.shared.refresh(now: immediately)
    }

    func setUsesPhotos(_ on: Bool) {
        settings.usesPhotos = on
        persist()
    }

    /// False when iOS will not show another prompt, so only Settings helps.
    @discardableResult
    func requestAuthorization() -> Bool {
        prepare()
        guard let manager else { return false }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            guard !UserDefaults.standard.bool(forKey: Self.askedAlwaysKey) else { return false }
            askAlways()
        default:
            return false
        }
        return true
    }

    /// Reads the current access without starting to record.
    func prepare() {
        guard Self.isAllowedInThisProcess else { return }
        makeManager()
        readAuthorization()
    }

    /// Where the device was last known to be.
    var currentCoordinate: FootprintCoordinate? {
        lastCoordinate ?? engine.anchor
            ?? manager?.location.map {
                FootprintCoordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
            }
    }

    func setQuietHours(start: Int?, end: Int?) {
        settings.quietStartMinute = start
        settings.quietEndMinute = end
        persist()
        guard settings.isOn else { return }
        trace("night-hours")
        if !settings.isPaused(at: Date()), !settings.isQuiet(at: Date()) {
            isHeldForNight = false
            perform(engine.handle(.started, at: Date()))
        } else if settings.isQuiet(at: Date()) {
            holdForNight()
        }
    }

    func setFrequentPlaces(_ places: [FootprintFrequentPlace]) {
        settings.frequentPlaces = places.isEmpty ? nil : places
        persist()
    }

    private func askAlways() {
        UserDefaults.standard.set(true, forKey: Self.askedAlwaysKey)
        manager?.requestAlwaysAuthorization()
    }

    private func holdForNight() {
        guard !isHeldForNight else { return }
        isHeldForNight = true
        trace("night")
        request(.off)
        // The exit region stays armed, so leaving in the morning wakes us.
        if let anchor = engine.anchor { watchExit(anchor, radius: FootprintRecorderEngine.exitRadius) }
    }

    private func makeManager() {
        guard manager == nil else { return }
        let manager = CLLocationManager()
        manager.delegate = self
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .other
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        self.manager = manager
    }

    /// Where the device is resting now, so today's unfinished stay shows.
    var ongoingStayPoint: FootprintPoint? {
        guard settings.isOn, !settings.isPaused(at: Date()), engine.phase != .moving,
              authorization == .authorizedAlways, let anchor = engine.anchor else { return nil }
        return FootprintPoint(
            time: Date(), latitude: anchor.latitude, longitude: anchor.longitude,
            horizontalAccuracy: 30, source: .recorded
        )
    }

    // MARK: Core Location

    private func activate() {
        guard Self.isAllowedInThisProcess, settings.isOn else { return }
        openDatabase()
        makeManager()
        readAuthorization()
        if serviceSession == nil { serviceSession = CLServiceSession(authorization: .always) }
        if let until = settings.pausedUntil, until == .distantFuture { return }
        manager?.startMonitoringVisits()
        manager?.startMonitoringSignificantLocationChanges()
        startRegionMonitor()
        startHeartbeat()
        guard !settings.isPaused(at: Date()) else { return }
        guard !settings.isQuiet(at: Date()) else {
            holdForNight()
            return
        }
        engine.detail = effectiveDetail
        perform(engine.handle(.started, at: Date()))
    }

    private func stopMonitoring() {
        manager?.stopMonitoringVisits()
        manager?.stopMonitoringSignificantLocationChanges()
        request(.off)
        clearExit()
    }

    private func startRegionMonitor() {
        guard monitorTask == nil else { return }
        let creation = Task { await CLMonitor("DaypostFootprint") }
        monitorTask = creation
        Task { [weak self] in
            let monitor = await creation.value
            do {
                for try await event in await monitor.events {
                    if event.identifier == Self.regionID, event.state == .unsatisfied {
                        self?.receive(.exitedRegion, label: "exit")
                    }
                }
            } catch {
                self?.trace("monitor-failed")
            }
        }
    }

    /// Runs while the process happens to be awake; never relied on alone.
    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.receive(.tick, label: nil)
            }
        }
    }

    /// Standard location updates run only while moving. At rest they stop, so
    /// the radios and the app can sleep until the exit region, a visit or a
    /// significant change says the device has left.
    private func request(_ wanted: Updates) {
        guard let manager else { return }
        if wanted == .moving {
            let detail = engine.detail
            manager.desiredAccuracy = switch detail {
            case .placesOnly: kCLLocationAccuracyHundredMeters
            case .balanced: kCLLocationAccuracyNearestTenMeters
            case .precise: kCLLocationAccuracyBest
            }
            // The next fix brings the speed; start dense.
            applyDistanceFilter(speed: nil)
            // With the indicator shown, a filtered stream is not suspended.
            manager.showsBackgroundLocationIndicator = true
            manager.startUpdatingLocation()
        } else {
            manager.showsBackgroundLocationIndicator = false
            manager.stopUpdatingLocation()
        }
        guard updates != wanted else { return }
        FootprintWork.shared.enter(wanted.rawValue)
        let wasMoving = updates == .moving
        updates = wanted
        trace("updates-\(wanted.rawValue)")
        // No more fixes will arrive to carry the end of this stretch out.
        if wasMoving { publish(now: true) }
    }

    /// Faster travel asks for fewer callbacks.
    private func applyDistanceFilter(speed: Double?) {
        let wanted = FootprintRecorderEngine.distanceFilter(engine.detail, speed: speed) ?? kCLDistanceFilterNone
        guard let manager, manager.distanceFilter != wanted else { return }
        manager.distanceFilter = wanted
    }

    static func refreshPositionIfPossible() { shared.refreshPosition() }

    /// One fix for the screen while resting, once Daypost is in front.
    func refreshPosition() {
        guard settings.isOn, updates != .moving, !settings.isPaused(at: Date()) else { return }
        manager?.requestLocation()
    }

    private func watchExit(_ center: FootprintCoordinate, radius: Double) {
        // Classic region monitoring as well: it relaunches and wakes a
        // suspended app, and has proved the quicker of the two.
        let region = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
            radius: radius, identifier: Self.regionID
        )
        region.notifyOnEntry = false
        manager?.startMonitoring(for: region)
        changeRegion { monitor in
            await monitor.add(
                CLMonitor.CircularGeographicCondition(
                    center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
                    radius: radius
                ),
                identifier: FootprintRecorder.regionID,
                assuming: .satisfied
            )
        }
    }

    private func clearExit() {
        for region in manager?.monitoredRegions ?? [] where region.identifier == Self.regionID {
            manager?.stopMonitoring(for: region)
        }
        changeRegion { await $0.remove(FootprintRecorder.regionID) }
    }

    /// Region edits are applied in the order they were asked for.
    private func changeRegion(_ change: @escaping @Sendable (CLMonitor) async -> Void) {
        guard let monitorTask else { return }
        let previous = regionWork
        regionWork = Task {
            await previous?.value
            await change(await monitorTask.value)
        }
    }

    // MARK: Events

    private var batteryState: (level: Double?, charging: Bool) {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = Double(device.batteryLevel)
        return (level < 0 ? nil : level, device.batteryState == .charging || device.batteryState == .full)
    }

    private var effectiveDetail: FootprintRecordingDetail {
        let battery = batteryState
        return settings.effectiveDetail(batteryLevel: battery.level, isCharging: battery.charging)
    }

    private func applyDetail() {
        let detail = effectiveDetail
        guard settings.isOn, !settings.isPaused(at: Date()), engine.detail != detail else { return }
        engine.detail = detail
        trace("detail-\(detail.rawValue)")
        perform(engine.handle(.started, at: Date()))
    }

    /// False while paused; ends a timed pause that has run out.
    private func isRecordingNow() -> Bool {
        guard settings.isOn else { return false }
        if let until = settings.pausedUntil {
            guard until <= Date() else { return false }
            resume()
        }
        if settings.isQuiet(at: Date()) {
            holdForNight()
            return false
        }
        if isHeldForNight {
            isHeldForNight = false
            engine.detail = effectiveDetail
            perform(engine.handle(.started, at: Date()))
        }
        return true
    }

    private func receive(_ event: FootprintRecorderEngine.Event, label: String?) {
        guard isRecordingNow() else { return }
        if let label { trace(label) }
        applyDetail()
        perform(engine.handle(event, at: Date()))
    }

    private func record(_ location: CLLocation) {
        // Starting updates can replay an old cached fix.
        guard isRecordingNow(), location.horizontalAccuracy >= 0,
              location.timestamp.timeIntervalSinceNow > -10 * 60 else { return }
        let point = FootprintPoint(
            time: location.timestamp,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            horizontalAccuracy: location.horizontalAccuracy,
            speed: location.speed >= 0 ? location.speed : nil,
            altitude: location.verticalAccuracy > 0 ? location.altitude : nil,
            source: .recorded
        )
        live = point
        lastCoordinate = point.coordinate
        applyDetail()
        let phase = engine.phase
        perform(engine.handle(.fix(point), at: Date()))
        if updates == .moving { applyDistanceFilter(speed: point.speed) }
        // The fix that shows the device leaving is kept too.
        guard engine.phase != phase || engine.keeps(point, after: lastSaved) else { return }
        store([point])
        lastSaved = point
        lastFix = max(lastFix ?? point.time, point.time)
        publish()
        // One trace line a minute is enough to see gaps and battery drain.
        if lastTrace.map({ Date().timeIntervalSince($0.time) >= 60 || $0.phase != engine.phase.rawValue }) ?? true {
            trace("fix")
        }
    }

    private func recordVisit(_ coordinate: CLLocationCoordinate2D, accuracy: Double, arrival: Date, departure: Date) {
        guard isRecordingNow() else { return }
        let times = [arrival, departure].filter { $0 != .distantPast && $0 != .distantFuture }
        store(times.map {
            FootprintPoint(
                time: $0, latitude: coordinate.latitude, longitude: coordinate.longitude,
                horizontalAccuracy: min(max(accuracy, 0), 100), speed: 0, source: .recorded
            )
        })
        publish()
        let center = FootprintCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
        receive(departure == .distantFuture ? .visitArrived(center) : .visitDeparted,
                label: departure == .distantFuture ? "visit-arrive" : "visit-depart")
    }

    private func perform(_ actions: [FootprintRecorderEngine.Action]) {
        defer { persistIfChanged() }
        for action in actions {
            switch action {
            case .startStream: request(.moving)
            case .restStream: request(.resting)
            case .stopStream: request(.off)
            case let .watchExit(center, radius): watchExit(center, radius: radius)
            case .clearExit: clearExit()
            }
        }
    }

    /// Fixes arrive about once a second; most change nothing worth saving.
    private func persistIfChanged() {
        guard engine != savedEngine else { return }
        persist()
    }

    // MARK: Persistence

    private func openDatabase() {
        guard database == nil, let name = settings.databaseName else { return }
        database = try? FootprintPointDatabase(url: FootprintPointDatabase.directory.appendingPathComponent(name))
        if database == nil { trace("database-failed") }
        lastSaved = try? database?.lastPoint(source: .recorded)
        lastFix = lastSaved?.time
    }

    /// For readers of today's fixes outside this class.
    var openedDatabase: FootprintPointDatabase? {
        openDatabase()
        return database
    }

    private func store(_ points: [FootprintPoint]) {
        openDatabase()
        do {
            try database?.insert(points)
        } catch {
            trace("insert-failed")
        }
    }

    private func persist() {
        let defaults = UserDefaults.standard
        defaults.set(try? JSONEncoder().encode(settings), forKey: Self.settingsKey)
        defaults.set(try? JSONEncoder().encode(engine), forKey: Self.engineKey)
        savedEngine = engine
    }

    /// Adds a line to the trace Diagnostics shows.
    func note(_ event: String) { trace(event) }

    private func trace(_ event: String) {
        let battery = batteryState
        let now = Date()
        lastTrace = (now, engine.phase.rawValue)
        Self.traceLog.append(FootprintTraceEvent(
            time: now, event: event, phase: engine.phase.rawValue,
            battery: battery.level, charging: battery.charging
        ))
    }

    /// Today so far, from this device's fixes alone, as the day view reads them.
    func todayTotals() async -> (places: Int, distance: Double) {
        openDatabase()
        guard let database,
              let interval = FootprintCalendar.interval(
                  ofDay: FootprintCalendar.dayString(for: Date(), in: .current), in: .current
              ) else { return (0, 0) }
        // Where the phone has been resting counts as a place too.
        let ongoing = ongoingStayPoint
        return await Task.detached(priority: .utility) {
            let points = (try? database.points(from: interval.start, to: interval.end)) ?? []
            let result = FootprintParser.parse(points + (ongoing.map { [$0] } ?? []))
            let distance = result.trips.filter { $0.source != .photo }.reduce(0) { $0 + $1.distance }
            return (result.stays.count, distance)
        }.value
    }

    /// What a real-device check needs to see.
    struct Diagnosis {
        var pointsToday: Int?
        var lastPoint: Date?
        var authorization: String
        var recording: String
        var updates: String
    }

    func diagnosis(now: Date = Date()) -> Diagnosis {
        prepare()
        openDatabase()
        let start = FootprintCalendar.interval(
            ofDay: FootprintCalendar.dayString(for: now, in: .current), in: .current
        )?.start
        let today = start.flatMap { try? database?.points(from: $0, to: now.addingTimeInterval(60)) }
        let access: String = switch authorization {
        case .authorizedAlways: "Always"
        case .authorizedWhenInUse: "While Using only"
        case .denied: "Denied"
        case .restricted: "Restricted"
        default: "Not asked yet"
        }
        let state: String = if !settings.isOn {
            "Off"
        } else if settings.isPaused(at: now) {
            "Paused"
        } else if settings.isQuiet(at: now) {
            "Night hours"
        } else {
            "On · \(effectiveDetail.title)\(effectiveDetail == settings.detail ? "" : " (low battery)")"
        }
        return Diagnosis(
            pointsToday: today?.filter { $0.source == .recorded }.count,
            lastPoint: lastFix,
            authorization: access + (isPrecise ? " · precise" : " · approximate"),
            recording: state,
            updates: updates.rawValue
        )
    }

    private func readAuthorization() {
        guard let manager else { return }
        authorization = manager.authorizationStatus
        isPrecise = manager.accuracyAuthorization == .fullAccuracy
    }
}

@available(iOS 18.0, *)
extension FootprintRecorder: CLLocationManagerDelegate {
    // The manager is created on the main actor, so it calls back there.
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            readAuthorization()
            trace("authorization-\(authorization.rawValue)")
            Analytics.shared.locationPermission(authorization, isPrecise: isPrecise)
            if settings.isOn { publish(now: true) }
            if settings.isOn, authorization == .authorizedWhenInUse {
                askAlways()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            for location in locations { record(location) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        MainActor.assumeIsolated { receive(.exitedRegion, label: "region-exit") }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let coordinate = visit.coordinate
        let accuracy = visit.horizontalAccuracy
        let arrival = visit.arrivalDate
        let departure = visit.departureDate
        MainActor.assumeIsolated {
            recordVisit(coordinate, accuracy: accuracy, arrival: arrival, departure: departure)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        MainActor.assumeIsolated { trace("location-error") }
    }
}
#endif
