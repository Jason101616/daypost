import LocalJournalCore
import MapKit
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

enum FootprintPalette {
    static let night = Color(red: 0.106, green: 0.129, blue: 0.314)
    static let ink = Color(red: 0.102, green: 0.114, blue: 0.180)
    static let secondary = Color(red: 0.357, green: 0.376, blue: 0.471)
    /// Captions under big numbers: darker than `secondary` so they stay readable.
    static let caption = Color(red: 0.24, green: 0.26, blue: 0.36)
    static let card = Color(red: 0.957, green: 0.957, blue: 0.973)
    static let gold = Color(red: 1, green: 0.769, blue: 0.180)
    static let noteBackground = Color(red: 1, green: 0.965, blue: 0.863)
    static let noteText = Color(red: 0.420, green: 0.306, blue: 0)

    static func color(for mode: FootprintTransportMode) -> Color {
        switch mode {
        case .walk, .run: Color(red: 0.961, green: 0.604, blue: 0.235)
        case .cycle: Color(red: 0.180, green: 0.650, blue: 0.480)
        case .car, .bus: Color(red: 0.898, green: 0.282, blue: 0.498)
        case .train: Color(red: 0.545, green: 0.361, blue: 0.965)
        case .flight: Color(red: 0.200, green: 0.520, blue: 0.900)
        case .unknown: secondary
        }
    }
}

extension FootprintTransportMode {
    var title: String {
        switch self {
        case .walk: "Walk"
        case .run: "Run"
        case .cycle: "Cycle"
        case .car: "Car"
        case .bus: "Bus"
        case .train: "Train"
        case .flight: "Flight"
        case .unknown: "Travel"
        }
    }

    var symbol: String {
        switch self {
        case .walk: "figure.walk"
        case .run: "figure.run"
        case .cycle: "bicycle"
        case .car: "car"
        case .bus: "bus"
        case .train: "tram"
        case .flight: "airplane"
        case .unknown: "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}

enum FootprintFormat {
    static func time(_ date: Date, zone: TimeZone) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = zone
        return date.formatted(style)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(String(format: "%02d", minutes % 60))m"
    }

    static func distance(_ meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }

    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

/// The one filled button of the footprint screens. It sets its own label
/// colour, so a container's foreground style cannot hide it.
struct FootprintPrimaryButtonStyle: ButtonStyle {
    /// Inside the map panel, where height is the scarce thing.
    var isCompact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font((isCompact ? Font.subheadline : .body).weight(.bold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: isCompact ? 44 : 50)
            .background(FootprintPalette.night, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

/// What this device's recorder knows. Nil where the device cannot record.
struct FootprintRecordingSnapshot {
    var settings: FootprintRecordingSettings
    var isAllowed: Bool
    var hasAlways: Bool
    var isPrecise: Bool
    var lastFix: Date?

    @MainActor static var current: FootprintRecordingSnapshot? {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            let recorder = FootprintRecorder.shared
            return FootprintRecordingSnapshot(
                settings: recorder.settings,
                isAllowed: recorder.authorization != .denied && recorder.authorization != .restricted,
                hasAlways: recorder.authorization == .authorizedAlways,
                isPrecise: recorder.isPrecise,
                lastFix: recorder.lastFix
            )
        }
        #endif
        return nil
    }

    var status: String {
        guard settings.isOn else { return "Recording off" }
        if settings.isPaused(at: Date()) { return "Paused" }
        if !isAllowed { return "Location off" }
        if !hasAlways { return "Needs Always" }
        if settings.isQuiet(at: Date()) { return "Night hours" }
        guard let lastFix else { return "Recording · no point yet" }
        if Date().timeIntervalSince(lastFix) < 60 { return "Recording · last point just now" }
        return "Recording · last point \(lastFix.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))"
    }

    var isHealthy: Bool { settings.isOn && !settings.isPaused(at: Date()) && isAllowed && hasAlways }
}

/// Mounts the footprint screen on the root view, accepts opened files and
/// keeps days filled from recording and photos.
struct FootprintPresentation: ViewModifier {
    @Environment(JournalAppModel.self) private var model
    @State private var router = FootprintRouter.shared

    @Environment(\.scenePhase) private var scenePhase

    private var isReady: Bool { scenePhase == .active && model.canMutateJournal }

    func body(content: Content) -> some View {
        content
            .task(id: model.store.rootURL) {
                let store = FootprintStore(rootURL: model.store.rootURL)
                // Only with the app in front, and seldom: a location wake must
                // not read or download years of days.
                try? await Task.sleep(for: .seconds(3))
                #if os(iOS)
                guard UIApplication.shared.applicationState == .active else { return }
                #endif
                guard FootprintWork.shared.due("readahead", every: 12 * 3600) else { return }
                await FootprintWork.shared.measure("Read-ahead") {
                    await Task.detached(priority: .utility) {
                        store.requestDownloads()
                        _ = store.summaryRecords()
                    }.value
                }
            }
            // At launch the journal may still be opening, so this also
            // fires when it becomes writable.
            // While the app is open, new fixes reach today within seconds.
            .task(id: "live|\(isReady)|\(model.store.rootURL.path)") {
                #if os(iOS)
                guard isReady, #available(iOS 18.0, *) else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { return }
                    await FootprintRecordedDays.refreshIfNewFixes(model: model)
                }
                #endif
            }
            .task(id: "\(isReady)|\(model.store.rootURL.path)") {
                guard isReady else { return }
                #if os(iOS)
                if #available(iOS 18.0, *) {
                    FootprintLiveActivityController.shared.refresh(now: true)
                    await FootprintRecordedDays.refresh(model: model)
                }
                #endif
                #if os(iOS)
                if #available(iOS 18.0, *) { FootprintRecorder.refreshPositionIfPossible() }
                #endif
                if FootprintWork.shared.due("folder", every: 15 * 60) {
                    await FootprintWork.shared.measure("Linked folder") { await FootprintBackupSync.shared.sync(model: model) }
                }
                #if os(iOS)
                if FootprintWork.shared.due("workouts", every: 3600) {
                    await FootprintWork.shared.measure("Health routes") { await FootprintWorkouts.shared.sync(model: model) }
                }
                #endif
                if FootprintWork.shared.due("photos", every: 6 * 3600) {
                    await FootprintWork.shared.measure("Photo backfill") { await FootprintPhotoBackfill.shared.run(model: model) }
                }
                guard model.mediaLibrary.authorizationState().canRead else { return }
                for await _ in model.mediaLibrary.changeEvents() {
                    // Photos reports in bursts; wait for it to settle.
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { return }
                    await FootprintPhotoBackfill.shared.run(model: model)
                }
            }
            .onOpenURL { url in
                guard FootprintRouter.canImport(url) else { return }
                router.pendingImport = url
                router.isPresented = true
            }
            #if os(macOS)
            .sheet(isPresented: $router.isPresented) {
                screen.frame(minWidth: 560, idealWidth: 640, minHeight: 680, idealHeight: 760)
            }
            #endif
    }

    #if os(macOS)
    private var screen: some View {
        FootprintScreen()
            .environment(model)
            .preferredColorScheme(.light)
    }
    #endif
}

extension FootprintRange {
    var title: String { rawValue.capitalized }
}

/// The Footprint tab: a full-bleed map under a panel that never covers the
/// tab bar.
struct FootprintScreen: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    /// False while another tab is showing.
    var isActive = true

    @State private var controller = FootprintController()
    @State private var router = FootprintRouter.shared
    @State private var backfill = FootprintPhotoBackfill.shared
    @State private var scope = FootprintRange.day
    @State private var year: String?
    @State private var detent = FootprintDetent.medium
    @State private var sheetHeight: CGFloat = 340
    @State private var openedDay: DayLink?
    @State private var steps: Int?
    @State private var focusedID: String?
    @State private var inference = FootprintRouteInference.shared
    @State private var sharing: FootprintPosterRequest?
    @State private var choosingRecording = false
    @State private var selectedStay: FootprintStay?
    @State private var showingImporter = false
    @State private var showingDatePicker = false
    @State private var showingSettings = false
    @State private var showingOverview = false
    @State private var showsPhotos = false
    @AppStorage("footprint.layer.fog") private var showsFog = false
    @AppStorage("footprint.layer.heat") private var showsHeat = false
    @State private var recenter = 0
    @State private var mapMode = false
    @State private var showingStyle = false
    @State private var showingSearch = false
    @State private var showingInfo = false
    @State private var jump: (to: FootprintCoordinate, count: Int)?
    @State private var gap: DateInterval?
    @State private var trace: [FootprintTraceEvent] = []
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var dismissedBanners: Set<String> = []
    @State private var pauses = 0
    @State private var now = Date()

    private static let openedKey = "footprint.lastOpened"
    static let importTypes: [UTType] = [
        UTType(filenameExtension: "gpx"), UTType(filenameExtension: "kml"),
        .json, .xml, .commaSeparatedText,
    ].compactMap { $0 }

    struct DayLink: Identifiable {
        var date: String
        var replays = false
        var id: String { date }
    }

    private var today: String { FootprintCalendar.dayString(for: Date(), in: .current) }
    private var isToday: Bool { controller.date == today }

    var body: some View {
        Group {
            if model.isLocationSurfacesEnabled {
                home
            } else {
                privacyNotice
            }
        }
        .task(id: "\(isActive)|\(model.store.rootURL.path)") {
            guard isActive else { return }
            controller.attach(model)
            #if os(iOS)
            if #available(iOS 18.0, *) {
                FootprintRecorder.shared.prepare()
                await FootprintRecordedDays.refresh(model: model)
            }
            #endif
            inference.use(root: model.store.rootURL)
            #if UI_TEST_SUPPORT
            FootprintUITestSeed.photoDayIfRequested(root: model.store.rootURL)
            await FootprintUITestSeed.historyIfRequested(root: model.store.rootURL)
            #endif
            await controller.show(router.requestedDay ?? controller.date)
            router.requestedDay = nil
            await controller.loadLifetime(range: scope, year: year)
            await checkForGap()
            #if UI_TEST_SUPPORT
            if let url = FootprintUITestSeed.fileIfRequested() { router.pendingImport = url }
            #endif
            consumePendingImport()
        }
        .task(id: "\(isActive)|\(scenePhase == .active)") { await keepCurrent() }
        .onChange(of: router.pendingImport) { consumePendingImport() }
        .onChange(of: router.requestedDay) {
            guard let date = router.requestedDay else { return }
            router.requestedDay = nil
            scope = .day
            Task { await controller.show(date) }
        }
        .onChange(of: backfill.revision) { Task { await refreshShown() } }
        .onChange(of: FootprintRegionResolver.shared.revision) { Task { await controller.recountPlaces() } }
        .onChange(of: FootprintLive.shared.revision) {
            guard isActive, !controller.isBusy, openedDay == nil else { return }
            Task { await refreshShown() }
        }
        .onChange(of: scope) {
            year = nil
            Task { await controller.loadLifetime(range: scope) }
        }
        .onChange(of: year) { Task { await controller.loadLifetime(range: scope, year: year) } }
        // Roads are looked up for what is on screen first.
        .task(id: "\(isActive)|\(controller.date)|\(scope.rawValue)|\(controller.gaps.count)") {
            guard isActive, model.isLocationSurfacesEnabled else { return }
            if scope == .day, let day = controller.day {
                await FootprintWork.shared.measure("Estimated routes") { await inference.fill([day]) }
            } else if scope != .day, FootprintWork.isCharging, FootprintWork.shared.due("routes", every: 86_400) {
                // Years of days are only filled a little a day, on power.
                await FootprintWork.shared.measure("Estimated routes") { await inference.fill(controller.gapDays, limit: 30) }
            }
        }
        .task(id: "\(isActive)|\(controller.date)|\(scope.rawValue)|\(now.timeIntervalSince1970)") { await loadSteps() }
        .sheet(item: $sharing) { FootprintPosterSheet(request: $0).environment(model) }
        .sheet(isPresented: $showingStyle) { FootprintStylePanel() }
        .sheet(isPresented: $showingSearch) {
            FootprintSearchSheet { place in jump = (place, (jump?.count ?? 0) + 1) }
        }
        .sheet(isPresented: $showingInfo) {
            NavigationStack {
                List {
                    if let day = controller.day, !day.isEmpty {
                        ForEach(day.stays) { stay in
                            LabeledContent(controller.title(for: stay), value: FootprintFormat.time(stay.arrival, zone: zone))
                        }
                    } else {
                        Text("Nothing recorded for this day.")
                    }
                }
                .navigationTitle(FootprintFormat.day(controller.dateValue))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingInfo = false }.accessibilityIdentifier("footprint-info-done")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: FootprintLive.shared.styleRevision) {
            #if os(iOS)
            guard #available(iOS 18.0, *) else { return }
            Task {
                await FootprintRecordedDays.refresh(model: model, todayOnly: true)
                await refreshShown()
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: pauses)
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: Self.importTypes) { result in
            if case let .success(url) = result { controller.importFile(url) }
        }
        .sheet(item: $selectedStay) { stay in
            FootprintPlaceView(controller: controller, stay: stay, zone: zone)
                .environment(model)
        }
        .sheet(isPresented: $showingSettings, onDismiss: { Task { await refreshShown() } }) {
            FootprintSettingsView(controller: controller)
                .environment(model)
        }
        .modifier(FootprintCover(item: $openedDay, onDismiss: { Task { await refreshShown() } }) { link in
            FootprintDayScreen(date: link.date, replays: link.replays)
                .environment(model)
                .preferredColorScheme(.light)
        })
        .sheet(isPresented: $showingOverview) {
            FootprintOverviewView { date in
                scope = .day
                Task { await controller.show(date) }
            }
            .environment(model)
        }
        .sheet(isPresented: $showingDatePicker) {
            VStack {
                DatePicker(
                    "Day",
                    selection: Binding(
                        get: { controller.dateValue },
                        set: { date in
                            showingDatePicker = false
                            Task { await controller.show(FootprintRouter.dayString(forCalendarDate: date)) }
                        }
                    ),
                    in: ...Date(),
                    displayedComponents: .date
                )
                .datePickerStyle(.graphical)
                .labelsHidden()
                Button("Cancel") { showingDatePicker = false }
            }
            .padding()
            .presentationDetents([.medium])
            .frame(minWidth: 320)
        }
    }

    private var zone: TimeZone {
        controller.day.flatMap { TimeZone(identifier: $0.timeZone) } ?? .current
    }

    // MARK: Updating

    private func refreshShown() async {
        #if os(iOS)
        if #available(iOS 18.0, *) { trace = FootprintRecorder.traceLog.events() }
        #endif
        await controller.reload()
        await controller.loadLifetime(range: scope, year: year)
    }

    /// While the tab is up, today's track and the status stay fresh.
    private func keepCurrent() async {
        guard isActive, scenePhase == .active else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            now = Date()
            #if os(iOS)
            if #available(iOS 18.0, *), isToday, scope == .day, !controller.isBusy, openedDay == nil {
                await FootprintRecordedDays.refresh(model: model)
                await controller.reload()
            }
            #endif
        }
    }

    private func checkForGap() async {
        guard let recording = FootprintRecordingSnapshot.current else { return }
        #if os(iOS)
        if #available(iOS 18.0, *) { trace = FootprintRecorder.traceLog.events() }
        #endif
        let defaults = UserDefaults.standard
        let since = defaults.object(forKey: Self.openedKey) as? Date ?? Date().addingTimeInterval(-86_400)
        if let found = await controller.recordingGap(since: since, settings: recording.settings, trace: trace) {
            gap = found
        }
        defaults.set(Date(), forKey: Self.openedKey)
    }

    private func consumePendingImport() {
        guard let url = router.pendingImport, !controller.isBusy else { return }
        // The journal may still be opening when a file launches the app.
        Task {
            for _ in 0..<60 where !model.canMutateJournal {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard router.pendingImport == url else { return }
            router.pendingImport = nil
            controller.attach(model)
            scope = .day
            controller.importFile(url)
        }
    }

    // MARK: Home

    private var focus: FootprintStay? {
        scope == .day ? controller.day?.stays.first { $0.id == focusedID } : nil
    }

    private func toggle(_ stay: FootprintStay) {
        focusedID = focusedID == stay.id ? nil : stay.id
    }

    private var dayLegs: [(leg: FootprintLeg, route: FootprintInferredRoute)] {
        guard scope == .day, let day = controller.day else { return [] }
        return FootprintLeg.gaps(in: day).map { ($0, inference.route($0)) }
    }

    private var home: some View {
        ZStack(alignment: .top) {
            FootprintHomeMap(
                day: scope == .day ? controller.day : nil,
                lifetime: scope == .day ? nil : controller.lifetime,
                showsUser: FootprintRecordingSnapshot.current?.isAllowed == true && scope == .day && isToday,
                bottomInset: mapMode ? 220 : sheetHeight,
                topInset: 120,
                entries: router.showsEntries ? model.filteredMapPoints : [],
                showsPhotos: showsPhotos,
                recenter: recenter,
                jump: jump,
                openEntry: { router.entryToOpen = $0 },
                focus: focus,
                focusLabel: focus.map { "\(FootprintFormat.time($0.arrival, zone: zone)) \(controller.title(for: $0))" } ?? "",
                openDetails: { selectedStay = $0 },
                inferred: dayLegs,
                inferredLines: scope == .day ? [] : controller.gaps.map { inference.route($0).coordinates },
                showsHeat: showsHeat && scope != .day,
                showsFog: showsFog && scope != .day,
                deselect: { focusedID = nil },
                select: { toggle($0) }
            )
            .ignoresSafeArea(edges: .top)
            if mapMode {
                mapModeOverlay
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if !mapMode, detent != .full {
                GeometryReader { geometry in
                    mapOverlays(height: geometry.size.height)
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                }
            }
            if !mapMode {
                FootprintDrawer(detent: $detent, visibleHeight: $sheetHeight) {
                    panelHeader
                } content: {
                    panelContent
                }
                .padding(.top, 56)
                .transition(.move(edge: .bottom))
            }
            topBar
        }
        .background(FootprintPalette.night.ignoresSafeArea())
    }

    private var mapModeOverlay: some View {
        let day = scope == .day ? controller.day : nil
        return FootprintMapModeOverlay(
            date: controller.date, today: today,
            places: scope == .day ? day?.stays.count ?? 0 : controller.lifetime?.placeCount ?? 0,
            moving: day?.movingDuration,
            distance: scope == .day
                ? day.flatMap { $0.hasMeasuredDistance ? $0.totalDistance : nil }
                : controller.lifetime.flatMap { $0.distance > 0 ? $0.distance : nil },
            speeds: scope == .day ? controller.speeds : nil,
            locate: { recenter += 1 },
            style: { showingStyle = true },
            search: { showingSearch = true },
            info: { showingInfo = true },
            show: { date in
                scope = .day
                focusedID = nil
                Task { await controller.show(date) }
            },
            pickDate: { showingDatePicker = true },
            overview: { showingOverview = true },
            leave: { withAnimation(Motion.page) { mapMode = false } }
        )
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            #if os(macOS)
            Button { dismiss() } label: { circleLabel("xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            #endif
            modePill
            Spacer()
            if FootprintRecordingSnapshot.current?.isAllowed == true {
                Button { recenter += 1 } label: { circleLabel("location.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Center on me")
            }
            Menu {
                Section("Layers") {
                    Toggle("Entries", isOn: Binding(get: { router.showsEntries }, set: { router.showsEntries = $0 }))
                    Toggle("Photos", isOn: $showsPhotos)
                    if scope != .day {
                        Toggle("Explored Fog", isOn: $showsFog)
                        Toggle("Heatmap", isOn: $showsHeat)
                    }
                }
                Button("Import File…", systemImage: "square.and.arrow.down") { showingImporter = true }
                    .disabled(controller.isBusy)
                Button("Footprint Settings…", systemImage: "gearshape") { showingSettings = true }
            } label: {
                circleLabel("ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("Footprint actions")
            .accessibilityIdentifier("footprint-actions")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var cityPill: String {
        let count = controller.overview?.cities.count ?? 0
        return count == 0 ? "Overview" : count == 1 ? "1 city" : "\(count) cities"
    }

    private func circleLabel(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(FootprintPalette.night.opacity(0.9), in: Circle())
    }

    // MARK: Panel

    private var issues: [FootprintHealthIssue] {
        guard let recording = FootprintRecordingSnapshot.current else { return [] }
        return FootprintHealth(
            isOn: recording.settings.isOn, locationAllowed: recording.isAllowed,
            hasAlways: recording.hasAlways, isPrecise: recording.isPrecise,
            isLowPower: lowPower, gap: gap,
            photosDenied: model.mediaLibrary.authorizationState() == .denied,
            folderLost: FootprintBackupSync.shared.status == .lost
        ).issues
    }

    /// One banner at a time, most serious first.
    private var shownIssue: FootprintHealthIssue? {
        issues.first { !dismissedBanners.contains(FootprintBanner.key($0)) }
    }

    // MARK: Over the map

    private var modePill: some View {
        _ = now
        let recording = FootprintRecordingSnapshot.current
        return Button { showingSettings = true } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text("Daypost Footprint").font(.footnote.weight(.bold))
                Text(modeLine(recording))
                    .font(.caption2).monospacedDigit().opacity(0.8)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(FootprintPalette.night.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("footprint-mode")
    }

    private func modeLine(_ recording: FootprintRecordingSnapshot?) -> String {
        #if os(iOS)
        if #available(iOS 18.0, *), let recording {
            guard recording.settings.isOn else { return "Recording off" }
            let mode = recording.settings.detail.title
            guard let live = FootprintRecorder.shared.live, -live.time.timeIntervalSinceNow < 120,
                  let accuracy = live.horizontalAccuracy else { return "\(mode) · waiting for GPS" }
            return "\(mode) · GPS \(FootprintUnits.height(accuracy))"
        }
        #endif
        return "Recorded on iPhone"
    }

    /// Stay rows that fit between the live card and the panel.
    private func stayRows(height: CGFloat) -> Int {
        var room = height - sheetHeight - 100
        if hasLiveReading { room -= 84 }
        return min(3, max(-1, Int(room / 26) - 1))
    }

    private var hasLiveReading: Bool {
        #if os(iOS)
        if #available(iOS 18.0, *), scope == .day, isToday, let live = FootprintRecorder.shared.live {
            return -live.time.timeIntervalSinceNow < 300
        }
        #endif
        return false
    }

    private func mapOverlays(height: CGFloat) -> some View {
        ZStack(alignment: .top) {
            HStack(alignment: .top) {
                #if os(iOS)
                if #available(iOS 18.0, *), scope == .day, isToday { FootprintLiveCard() }
                #endif
                Spacer()
                VStack(alignment: .trailing, spacing: 8) {
                    runningChip
                    Button { showingOverview = true } label: {
                        Label(cityPill, systemImage: "globe")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(FootprintPalette.night.opacity(0.9), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("footprint-overview")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 62)
            let rows = stayRows(height: height)
            if scope == .day, rows >= 0, let day = controller.day, !day.stays.isEmpty {
                HStack {
                    FootprintStayChips(
                        stays: day.stays, shown: rows, zone: zone, title: { controller.title(for: $0) },
                        select: { toggle($0) }
                    ) { openedDay = DayLink(date: controller.date) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                // Above the panel, and above the map's own attribution.
                .padding(.bottom, sheetHeight + 28)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }

    private var runningChip: some View {
        _ = now
        let recording = FootprintRecordingSnapshot.current
        let healthy = recording?.isHealthy == true
        let broken = recording.map { $0.settings.isOn && (!$0.isAllowed || !$0.hasAlways) } ?? false
        let word = recording.map { recording in
            !recording.settings.isOn ? "Stopped"
                : recording.settings.isPaused(at: Date()) ? "Paused"
                : broken ? "Needs access" : "Running"
        } ?? "iPhone"
        return Menu {
            #if os(iOS)
            if #available(iOS 18.0, *), let recording { recordingActions(recording) }
            #endif
            Button("Footprint Settings…", systemImage: "gearshape") { showingSettings = true }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(healthy ? FootprintPalette.gold : broken ? Color.red : Color(white: 0.7))
                    .frame(width: 8, height: 8)
                Text(word).font(.footnote.weight(.bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(FootprintPalette.night.opacity(0.9), in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(recording?.status ?? "Recorded on iPhone")
        .accessibilityIdentifier("footprint-status")
    }

    // MARK: Panel header

    private var panelHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            SlidingSegments(
                items: FootprintRange.allCases.map { ($0, $0.title, "footprint-scope-\($0.rawValue)") },
                selection: scope
            ) { scope = $0 }
            heading
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .foregroundStyle(FootprintPalette.ink)
    }

    #if os(iOS)
    @available(iOS 18.0, *)
    @ViewBuilder
    private func recordingActions(_ recording: FootprintRecordingSnapshot) -> some View {
        let recorder = FootprintRecorder.shared
        if !recording.settings.isOn {
            Button("Turn On Recording", systemImage: "record.circle") {
                recorder.turnOn(journalRootURL: model.store.rootURL)
            }
            .disabled(!model.canMutateJournal)
        } else if recording.settings.isPaused(at: Date()) {
            Button("Resume Recording", systemImage: "play") {
                recorder.resume()
                pauses += 1
            }
        } else {
            Button("Pause for 1 Hour", systemImage: "pause") {
                recorder.pause(until: Date().addingTimeInterval(3600))
                pauses += 1
            }
            Button("Pause Until Tomorrow", systemImage: "moon") {
                recorder.pause(until: FootprintRecordingSettings.untilTomorrow(from: Date()))
                pauses += 1
            }
        }
    }
    #endif

    private var heading: some View {
        HStack(alignment: .center, spacing: 10) {
            if scope == .day {
                Button {
                    showingDatePicker = true
                } label: {
                    HStack(spacing: 6) {
                        Text(isToday ? "Today" : FootprintFormat.day(controller.dateValue))
                            .font(.headline)
                        Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.bold))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Choose a day")
                .accessibilityIdentifier("footprint-date")
                if controller.day?.isReplayable == true {
                    iconButton("play.fill", "Replay day", id: "footprint-replay") {
                        openedDay = DayLink(date: controller.date, replays: true)
                    }
                }
                Spacer(minLength: 0)
                if let city { Text(city).font(.subheadline).foregroundStyle(FootprintPalette.secondary).lineLimit(1) }
            } else {
                Text(rangeTitle).font(.headline)
                Spacer(minLength: 0)
            }
            if shareRequest != nil {
                iconButton("square.and.arrow.up", "Share", id: "footprint-share") { sharing = shareRequest }
            }
            iconButton("map", "Full map", id: "footprint-map-mode") {
                withAnimation(Motion.page) { mapMode = true }
            }
        }
        .frame(minHeight: 34)
    }

    private func iconButton(_ symbol: String, _ label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.bold))
                .frame(width: 34, height: 34)
                .background(FootprintPalette.card, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private var rangeTitle: String {
        switch scope {
        case .week: "Last 7 days"
        case .month: Date().formatted(.dateTime.month(.wide).year())
        case .year: Date().formatted(.dateTime.year())
        default: sinceTitle
        }
    }

    /// What is on the panel, for the poster, which trims home and sleep
    /// from it.
    private var shareRequest: FootprintPosterRequest? {
        if scope == .day {
            guard let day = controller.day, !day.isEmpty else { return nil }
            return FootprintPosterRequest(scope: .day(controller.date))
        }
        guard let lifetime = controller.lifetime, lifetime.days > 0 else { return nil }
        return switch scope {
        case .week, .month: FootprintPosterRequest(scope: .recent(scope, title: rangeTitle))
        case .year: FootprintPosterRequest(scope: .period(Date().formatted(.iso8601.year())))
        default: FootprintPosterRequest(scope: .period(year))
        }
    }

    private func dayStats(_ day: FootprintDay) -> [FootprintStat] {
        var items: [FootprintStat] = []
        if day.hasMeasuredDistance { items.append(.init("distance", FootprintFormat.distance(day.totalDistance))) }
        let estimated = FootprintLeg.gaps(in: day).reduce(0) { $0 + inference.route($1).distance }
        if !day.hasMeasuredDistance, estimated > 0 {
            items.append(.init("estimated", "~" + FootprintFormat.distance(estimated)))
        }
        if !day.hasMeasuredDistance { items.append(.init(day.photoCount == 1 ? "photo" : "photos", "\(day.photoCount)")) }
        if let steps { items.append(.init("steps", steps.formatted())) }
        if items.count < 3 { items.append(.init(day.stays.count == 1 ? "place" : "places", "\(day.stays.count)")) }
        if items.count < 3, day.movingDuration > 0 {
            items.append(.init("on the move", FootprintFormat.duration(day.movingDuration)))
        }
        return items
    }

    private func rangeStats(_ lifetime: FootprintLifetime) -> [FootprintStat] {
        var items: [FootprintStat] = []
        if lifetime.distance > 0 {
            items.append(.init(lifetime.photoOnlyDays > 0 ? "tracked" : "distance", FootprintFormat.distance(lifetime.distance)))
        }
        if let steps { items.append(.init("steps", steps.formatted())) }
        let cities = controller.overview?.cities.count ?? 0
        if scope == .all, year == nil, cities > 0 {
            items.append(.init(cities == 1 ? "city" : "cities", "\(cities)"))
        }
        items.append(.init(lifetime.placeCount == 1 ? "place" : "places", lifetime.placeCount.formatted()))
        // Two of those, and always how many days they cover.
        return Array(items.prefix(2)) + [.init(lifetime.days == 1 ? "day" : "days", lifetime.days.formatted())]
    }

    /// Steps exist only for the last seven days the motion sensor keeps.
    private func loadSteps() async {
        steps = nil
        #if os(iOS)
        guard isActive, scope == .day || scope == .week else { return }
        let today = FootprintCalendar.dayString(for: Date(), in: .current)
        let first = scope == .week ? FootprintRange.week.firstDay(today: today) : controller.date
        let last = scope == .week ? today : controller.date
        guard let first, let start = FootprintCalendar.interval(ofDay: first, in: .current)?.start,
              let end = FootprintCalendar.interval(ofDay: last, in: .current)?.end else { return }
        steps = await FootprintSteps.shared.count(from: start, to: end)
        #endif
    }

    private var city: String? {
        guard let stay = controller.day?.stays.last else { return nil }
        let cell = FootprintRegion.cell(for: stay.center)
        return FootprintRegionCache().load()[cell]?.city
    }

    private var sinceTitle: String {
        if let year { return year }
        guard let first = controller.lifetime?.firstDay,
              let start = FootprintCalendar.interval(ofDay: first, in: .current)?.start else { return "All time" }
        return "Since \(start.formatted(.dateTime.month(.abbreviated).year()))"
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue = shownIssue {
                FootprintBanner(issue: issue, fix: { fix(issue) }) {
                    dismissedBanners.insert(FootprintBanner.key(issue))
                    if case .gap = issue { gap = nil }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let progress = controller.progress {
                FootprintProgressCard(progress: progress) { controller.cancel() }
            } else if backfill.isRunning, backfill.total > 0 {
                Text("Adding days from your photos · \(backfill.completed) of \(backfill.total)")
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(FootprintPalette.secondary)
            }
            if controller.message != nil { FootprintMessageCard(controller: controller) }
            if scope == .day { dayPanel } else { rangePanel }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 20)
        .foregroundStyle(FootprintPalette.ink)
        .animation(Motion.snap, value: shownIssue.map(FootprintBanner.key))
    }

    @ViewBuilder
    private var dayPanel: some View {
        if let day = controller.day, !day.isEmpty {
            // A day without movement has nothing to plot; empty axes only mislead.
            if day.hasMeasuredDistance, controller.hours.contains(where: { $0.distance > 0 }) {
                FootprintHourlyChart(hours: controller.hours, isToday: isToday)
            }
            stats(dayStats(day))
            #if os(iOS)
            stepsOffer
            #endif
            weekScrubber
            openButton("Open day timeline", id: "footprint-open-day") { openedDay = DayLink(date: controller.date) }
        } else {
            weekScrubber
            if controller.progress == nil {
                FootprintEmptyDay(controller: controller, trace: trace)
                if controller.day?.hasRemovals == true {
                    openButton("Open day timeline", id: "footprint-open-day") { openedDay = DayLink(date: controller.date) }
                }
            }
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var stepsOffer: some View {
        if isToday, FootprintSteps.shared.canAsk {
            Button("Show my steps", systemImage: "figure.walk") {
                Task {
                    await FootprintSteps.shared.request()
                    await loadSteps()
                }
            }
            .font(.footnote.weight(.bold))
            .accessibilityIdentifier("footprint-allow-steps")
        }
    }
    #endif

    @ViewBuilder
    private var rangePanel: some View {
        if let lifetime = controller.lifetime {
            if lifetime.days == 0 {
                Text(scope == .all ? "No days saved yet." : "No days saved in this range.")
                    .font(.subheadline).foregroundStyle(FootprintPalette.secondary)
            } else {
                stats(rangeStats(lifetime))
                if scope == .all { yearScrubber(lifetime.years) }
                openButton("Open overview", id: "footprint-open-overview") { showingOverview = true }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }

    private func stats(_ items: [FootprintStat]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(items) { item in
                VStack(spacing: 0) {
                    Text(item.sizedValue).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .contentTransition(.numericText())
                    Text(item.title).font(.footnote).foregroundStyle(FootprintPalette.secondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
            }
        }
        .animation(Motion.snap, value: items.map(\.value))
    }

    private var weekScrubber: some View {
        let tallest = max(controller.week.map(\.distance).max() ?? 0, 1)
        return HStack(alignment: .bottom, spacing: 6) {
            ForEach(controller.week) { item in
                let date = FootprintCalendar.interval(ofDay: item.date, in: .current)?.start ?? Date()
                bar(
                    label: date.formatted(.dateTime.weekday(.abbreviated)),
                    height: item.hasData ? max(8, 34 * item.distance / tallest) : 3,
                    color: item.hasData ? Trail.colors[1] : Color(white: 0.8),
                    isSelected: item.date == controller.date,
                    id: "day-chip-\(item.date)",
                    spoken: "\(FootprintFormat.day(date)), \(item.distance > 0 ? FootprintFormat.distance(item.distance) : item.hasData ? "places saved" : "nothing recorded")"
                ) { Task { await controller.show(item.date) } }
            }
        }
        .sensoryFeedback(.selection, trigger: controller.date)
    }

    private func yearScrubber(_ years: [FootprintLifetime.Year]) -> some View {
        let tallest = Double(max(years.map(\.days).max() ?? 0, 1))
        return HStack(alignment: .bottom, spacing: 6) {
            ForEach(years.suffix(8)) { item in
                bar(
                    label: String(item.year.suffix(2)),
                    height: max(6, 36 * Double(item.days) / tallest),
                    color: Trail.colors[2],
                    isSelected: item.year == year,
                    id: "footprint-year-\(item.year)",
                    spoken: "\(item.year), \(item.days) days"
                ) { year = year == item.year ? nil : item.year }
            }
        }
        .sensoryFeedback(.selection, trigger: year)
    }

    private func bar(
        label: String, height: Double, color: Color, isSelected: Bool,
        id: String, spoken: String, action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(Motion.snap) { action() }
        } label: {
            VStack(spacing: 3) {
                Spacer(minLength: 0)
                RoundedRectangle(cornerRadius: 3)
                    .fill(isSelected ? FootprintPalette.gold : color)
                    .frame(width: 6, height: height * 0.55)
                Text(label).font(.caption2.weight(.bold))
                    .foregroundStyle(isSelected ? .white : FootprintPalette.secondary)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
            .background(isSelected ? FootprintPalette.night : FootprintPalette.card, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func openButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Image(systemName: "chevron.right").foregroundStyle(FootprintPalette.gold)
            }
        }
        .buttonStyle(FootprintPrimaryButtonStyle(isCompact: true))
        .accessibilityIdentifier(id)
    }

    private func fix(_ issue: FootprintHealthIssue) {
        #if os(iOS)
        guard #available(iOS 18.0, *) else { return }
        let recorder = FootprintRecorder.shared
        switch issue {
        case .recordingOff:
            guard model.canMutateJournal else { return }
            recorder.turnOn(journalRootURL: model.store.rootURL)
        case .notAlways:
            if !recorder.requestAuthorization() { openSystemSettings() }
        case .imprecise:
            recorder.requestPreciseLocation()
        case .locationOff, .lowPower, .photosDenied:
            openSystemSettings()
        case .gap:
            gap = nil
            showingSettings = true
        case .folderLost:
            showingSettings = true
        }
        #endif
    }

    #if os(iOS)
    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
    #endif

    private var privacyNotice: some View {
        VStack(spacing: 12) {
            Image(systemName: "location.slash").font(.largeTitle)
            Text("Location surfaces are hidden").font(.headline)
            Text("Turn them back on in Settings › Location Privacy to see your footprint.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
            #if os(macOS)
            Button("Close") { dismiss() }.buttonStyle(.bordered).tint(.white)
            #endif
        }
        .foregroundStyle(.white)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FootprintPalette.night.ignoresSafeArea())
    }
}

/// Full screen on iPhone, a sheet on the Mac.
struct FootprintCover<Item: Identifiable, Screen: View>: ViewModifier {
    @Binding var item: Item?
    var onDismiss: () -> Void
    @ViewBuilder var screen: (Item) -> Screen

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(item: $item, onDismiss: onDismiss, content: screen)
        #else
        content.sheet(item: $item, onDismiss: onDismiss) {
            screen($0).frame(minWidth: 560, minHeight: 680)
        }
        #endif
    }
}

/// The way into the footprint from the Map view.
struct FootprintEntryButton: View {
    var body: some View {
        Button {
            FootprintRouter.shared.open()
        } label: {
            Label("Footprint", systemImage: "shoeprints.fill")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(FootprintPalette.night, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("open-footprint")
    }
}

#if UI_TEST_SUPPORT
/// A synthetic morning today (two places and the walk between), so UI tests
/// exercise import and the timeline without real location data.
enum FootprintUITestSeed {
    private static var isRequested: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK"] == "1"
    }

    /// Each seeded run starts as a first-time user.
    static func resetIfRequested() {
        guard isRequested else { return }
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("footprint.") {
            defaults.removeObject(forKey: key)
        }
        try? FileManager.default.removeItem(
            at: FootprintPointDatabase.directory.appendingPathComponent("trace.jsonl")
        )
    }

    /// Two places known only from photos, with nothing recorded between.
    static func photoDayIfRequested(root: URL) {
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_FOOTPRINT_PHOTOS"] == "1",
              let interval = FootprintCalendar.interval(
                  ofDay: FootprintCalendar.dayString(for: Date(), in: .current), in: .current
              ) else { return }
        let stays = [(0.0, 34.9937), (5_400.0, 35.0300)].map { offset, latitude in
            FootprintStay(
                arrival: interval.start.addingTimeInterval(offset), departure: interval.start.addingTimeInterval(offset),
                center: FootprintCoordinate(latitude: latitude, longitude: 135.767), source: .photo, photoCount: 2
            )
        }
        let date = FootprintCalendar.recordDayString(for: Date(), in: .current)
        try? FootprintStore(rootURL: root).write(
            FootprintDay(date: date, timeZone: TimeZone.current.identifier, stays: stays), origin: .userImport
        )
    }

    static func fileIfRequested() -> URL? {
        guard isRequested,
              let interval = FootprintCalendar.interval(
                  ofDay: FootprintCalendar.dayString(for: Date(), in: .current), in: .current
              ) else { return nil }
        let spike = ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_FOOTPRINT_SPIKE"] == "1"
        let rows = (0..<75).map { minute -> String in
            // One fix 11 km east of the second stay, to be flagged.
            let longitude = spike && minute == 60 ? 135.8870 : 135.7670
            let progress = Double(min(max(minute - 30, 0), 15)) / 15
            let time = interval.start.addingTimeInterval(Double(minute) * 60).ISO8601Format()
            return "<trkpt lat=\"\(34.9937 + 0.0113 * progress)\" lon=\"\(longitude)\"><time>\(time)</time></trkpt>"
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ui-test-track.gpx")
        try? Data("<gpx><trk><trkseg>\(rows.joined())</trkseg></trk></gpx>".utf8).write(to: url)
        return url
    }
}
#endif
