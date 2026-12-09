import LocalJournalCore
import SwiftUI

// MARK: Shared cards

struct FootprintBanner: View {
    var issue: FootprintHealthIssue
    var fix: () -> Void
    var dismiss: () -> Void

    static func key(_ issue: FootprintHealthIssue) -> String {
        switch issue {
        case .recordingOff: "off"
        case .locationOff: "location"
        case .notAlways: "always"
        case .imprecise: "precise"
        case .gap: "gap"
        case .photosDenied: "photos"
        case .folderLost: "folder"
        case .lowPower: "power"
        }
    }

    private var text: (title: String, detail: String, fix: String) {
        switch issue {
        case .recordingOff:
            ("Recording is off", "New places and routes are not being added.", "Turn On")
        case .locationOff:
            ("Location access is off", "Daypost can't record until it is back on.", "Open Settings")
        case .notAlways:
            ("Needs Always access", "Your day stops when you leave Daypost, so the trip home is missed.", "Allow Always")
        case .imprecise:
            ("Precise Location is off", "Places can be kilometers out and stays get merged.", "Turn On Precise")
        case let .gap(interval):
            ("Gap in recording", "Nothing from \(Self.moment(interval.start)) to \(Self.moment(interval.end)). iOS may have closed Daypost.", "Check Settings")
        case .photosDenied:
            ("Your past isn't on the map", "Photos access is off. Daypost reads only the time and place of each photo.", "Allow Photos")
        case .folderLost:
            ("Backup folder unlinked", "Daypost can no longer open the folder you linked.", "Link Again")
        case .lowPower:
            ("Low Power Mode is on", "iOS may record less often.", "Open Settings")
        }
    }

    private static func moment(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    private var isError: Bool { issue == .locationOff }
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let text = text
        let ink = isError ? Color(red: 0.61, green: 0.10, blue: 0.24) : FootprintPalette.noteText
        // One row, so the day stays on screen; large type stacks it.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return layout {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(ink)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(text.title).font(.footnote.weight(.bold))
                    Text(text.detail).font(.caption2).foregroundStyle(FootprintPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 0) {
                Button(action: fix) {
                    Text(text.fix)
                        .font(.caption.weight(.bold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(minHeight: 30)
                        .background(isError ? ink : FootprintPalette.night, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("footprint-banner-fix")
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(FootprintPalette.secondary)
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Not Now")
                .accessibilityIdentifier("footprint-banner-dismiss")
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .background(
            isError ? Color(red: 0.99, green: 0.93, blue: 0.94) : FootprintPalette.noteBackground,
            in: RoundedRectangle(cornerRadius: 14)
        )
    }
}

struct FootprintProgressCard: View {
    var progress: FootprintController.Progress
    var stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.title).font(.subheadline.weight(.bold))
                Spacer()
                Button("Stop", action: stop)
            }
            if progress.total > 0 {
                ProgressView(value: Double(progress.completed), total: Double(progress.total))
                Text("\(progress.completed) of \(progress.total) days").font(.caption).monospacedDigit()
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .padding(10)
        .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("footprint-progress")
    }
}

struct FootprintMessageCard: View {
    var controller: FootprintController

    var body: some View {
        if let message = controller.message {
            HStack(alignment: .top) {
                Text(message).font(.footnote).accessibilityIdentifier("footprint-message")
                Spacer()
                if controller.undoable != nil {
                    Button("Undo") { Task { await controller.undo() } }
                        .font(.footnote.weight(.bold))
                        .accessibilityIdentifier("footprint-undo")
                }
                Button("Dismiss", systemImage: "xmark") { controller.message = nil }
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.plain)
            .padding(10)
            .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Says why a day has nothing, once the day has been read. It never offers to
/// build one.
struct FootprintEmptyDay: View {
    var controller: FootprintController
    var trace: [FootprintTraceEvent]

    var body: some View {
        if controller.loadedDate == controller.date {
            explanation
        } else {
            ProgressView("Loading…")
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .accessibilityIdentifier("footprint-day-loading")
        }
    }

    private var explanation: some View {
        VStack(spacing: 8) {
            Text("Nothing recorded on \(FootprintFormat.day(controller.dateValue))")
                .font(.headline.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("footprint-empty-title")
            Text(reason)
                .font(.subheadline)
                .foregroundStyle(FootprintPalette.secondary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("footprint-empty-reason")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .transition(.opacity)
    }

    private var reason: String {
        if controller.day?.hasRemovals == true {
            return "You removed everything on this day. Restore it from the day's ••• menu."
        }
        guard let interval = FootprintCalendar.interval(ofDay: controller.date, in: .current) else { return "" }
        let recording = FootprintRecordingSnapshot.current
        let reason = FootprintEmptyReason.explain(
            day: interval, isDeleted: controller.isDeletedDay, canRecord: recording != nil,
            settings: recording?.settings ?? FootprintRecordingSettings(),
            hasAlways: recording?.hasAlways ?? false, trace: trace
        )
        return switch reason {
        case .deleted: "You deleted this day's footprint."
        case .notRecordingHere: "This device doesn't record. Days from your iPhone, your photos or imported files appear here."
        case .recordingNeverOn: "Recording was off, and no photo locations were found for this day."
        case let .beforeRecording(since): "Recording started on \(since.formatted(.dateTime.month(.abbreviated).day())), after this day."
        case .paused: "Recording was paused or turned off."
        case .needsAlways: "Daypost doesn't have Always access, so it can't record while closed."
        case .waitingForFirstPoint: "Recording is on. Places appear once you stay somewhere or move."
        case .nothingArrived: "Recording was on, but no locations arrived. iOS may have stopped Daypost, or you didn't move far enough to wake it."
        }
    }
}

// MARK: Day detail

/// One day: the map with its replay, and the timeline under it.
struct FootprintDayScreen: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var date: String
    /// Start playing as soon as the day is on screen.
    var replays = false

    @State private var controller = FootprintController()
    @State private var driver = FootprintReplayDriver()
    @State private var startedReplay = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var renaming: FootprintStay?
    @State private var selectedStay: FootprintStay?
    @State private var focusedID: String?
    @State private var inference = FootprintRouteInference.shared
    @State private var flashed: String?
    @State private var tripToDelete: FootprintTrip?
    @State private var shownJump: FootprintCoordinate?
    @State private var showingRangeCut = false
    @State private var poster: FootprintPosterRequest?
    @State private var confirmingDelete = false
    @State private var trace: [FootprintTraceEvent] = []

    private var day: FootprintDay? { controller.day }
    private var zone: TimeZone { day.flatMap { TimeZone(identifier: $0.timeZone) } ?? .current }
    private var focus: FootprintStay? { day?.stays.first { $0.id == focusedID } }

    /// Plays once when the screen was opened to replay and the day is there.
    private func startRequestedReplay() {
        guard replays, !startedReplay, day?.isReplayable == true else { return }
        startedReplay = true
        loadTrack()
        driver.toggle()
    }

    private func toggle(_ stay: FootprintStay) {
        driver.stop()
        shownJump = nil
        focusedID = focusedID == stay.id ? nil : stay.id
    }

    private var legs: [(leg: FootprintLeg, route: FootprintInferredRoute)] {
        day.map { FootprintLeg.gaps(in: $0).map { ($0, inference.route($0)) } } ?? []
    }

    /// Changes when there is a different track to play.
    private var trackID: String {
        guard let day else { return "" }
        let roads = legs.filter { !$0.route.isArc }.count
        return "\(day.date)-\(day.updatedAt.timeIntervalSince1970)-\(day.stays.count)-\(day.trips.count)-\(roads)"
    }

    private var activeID: String? { driver.activeID }

    private var activeStayID: String? {
        activeID.flatMap { id in day?.stays.contains { $0.id == id } == true ? id : nil }
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    FootprintHomeMap(
                        day: day, lifetime: nil,
                        marker: shownJump,
                        showsUser: false, bottomInset: 96, topInset: 120,
                        focus: focus,
                        focusLabel: focus.map { "\(FootprintFormat.time($0.arrival, zone: zone)) \(controller.title(for: $0))" } ?? "",
                        openDetails: { selectedStay = $0 },
                        inferred: legs,
                        deselect: { focusedID = nil },
                        select: { toggle($0) }
                    )
                    .ignoresSafeArea(edges: .top)
                    #if os(iOS)
                    if driver.isActive {
                        FootprintReplayMap(driver: driver, trackID: trackID, reduceMotion: reduceMotion)
                            .ignoresSafeArea(edges: .top)
                            .transition(.opacity)
                    }
                    #endif
                    if let span = day?.span, span.duration > 60 {
                        FootprintReplayBar(driver: driver, end: span.end, zone: zone) {
                            shownJump = nil
                            focusedID = nil
                        }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 36)
                    }
                }
                .frame(height: geometry.size.height * 0.46)
                timeline
                    .background(.white, in: UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28))
                    .padding(.top, -24)
            }
            .overlay(alignment: .top) { topBar }
        }
        .background(FootprintPalette.night.ignoresSafeArea(edges: .top))
        .background(Color.white.ignoresSafeArea(edges: .bottom))
        .foregroundStyle(FootprintPalette.ink)
        .task {
            Analytics.shared.log(.footprintDayOpened)
            controller.attach(model)
            #if os(iOS)
            if #available(iOS 18.0, *) { trace = FootprintRecorder.traceLog.events() }
            #endif
            inference.use(root: model.store.rootURL)
            await controller.show(date)
            if let shown = controller.day, model.isLocationSurfacesEnabled {
                Task { await inference.fill([shown]) }
            }
            startRequestedReplay()
        }
        .onChange(of: trackID, initial: true) {
            loadTrack()
            // The day may arrive after the first look, from a reload.
            startRequestedReplay()
        }
        .onChange(of: driver.isPlaying) {
            if driver.isPlaying, driver.progress == 0 { Analytics.shared.log(.footprintReplayPlayed) }
        }
        .animation(.easeInOut(duration: 0.35), value: driver.isActive)
        .onChange(of: FootprintLive.shared.revision) {
            guard !driver.isActive, !controller.isBusy else { return }
            Task { await controller.reload() }
        }
        .onDisappear {
            driver.stop()
            controller.cancel()
        }
        .sensoryFeedback(.selection, trigger: activeStayID) { _, new in new != nil }
        .sheet(item: $renaming) { stay in
            FootprintRenameSheet(controller: controller, stay: stay, zone: zone) { flash(stay.id) }
                .environment(model)
        }
        .sheet(item: $selectedStay) { stay in
            FootprintPlaceView(controller: controller, stay: stay, zone: zone)
                .environment(model)
        }
        .sheet(item: $poster) { FootprintPosterSheet(request: $0).environment(model) }
        .sheet(isPresented: $showingRangeCut) {
            if let day, let span = day.span {
                FootprintRangeCutView(day: day, span: span, zone: zone) { from, to in
                    Task {
                        await controller.cut(
                            from: from, to: to,
                            saying: "Removed \(FootprintFormat.time(from, zone: zone)) to \(FootprintFormat.time(to, zone: zone))."
                        )
                    }
                }
            }
        }
        .confirmationDialog(
            "Delete this trip?",
            isPresented: Binding(get: { tripToDelete != nil }, set: { if !$0 { tripToDelete = nil } }),
            titleVisibility: .visible, presenting: tripToDelete
        ) { trip in
            Button("Delete Trip", role: .destructive) {
                Task { await controller.cut(from: trip.start, to: trip.end, saying: "Trip deleted.") }
            }
        } message: { trip in
            Text("\(trip.mode.title), \(FootprintFormat.time(trip.start, zone: zone)) to \(FootprintFormat.time(trip.end, zone: zone)). You can restore it from this day.")
        }
        .confirmationDialog(
            "Delete footprint for \(FootprintFormat.day(controller.dateValue))?",
            isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete footprint", role: .destructive) { Task { await controller.deleteDay() } }
        } message: {
            Text("Removes this day's points, places and trips from this device and iCloud. Your entry and photos stay.")
        }
    }

    // MARK: Top and replay

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: { circle("chevron.left") }
                .accessibilityLabel("Back")
                .accessibilityIdentifier("day-back")
            Spacer()
            Text(FootprintFormat.day(controller.dateValue))
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(FootprintPalette.night.opacity(0.9), in: Capsule())
            Spacer()
            Menu {
                if let day {
                    if !day.isEmpty {
                        Button("Share Poster…", systemImage: "square.and.arrow.up") {
                            poster = FootprintPosterRequest(scope: .day(day.date))
                        }
                    }
                    if day.span != nil {
                        Button("Remove a Time Range…", systemImage: "scissors") { showingRangeCut = true }
                    }
                    if day.hasRemovals {
                        Button("Restore Removed Parts", systemImage: "arrow.uturn.backward") {
                            Task { await controller.restoreRemoved() }
                        }
                    }
                    Button("Delete This Day's Footprint…", systemImage: "trash", role: .destructive) {
                        confirmingDelete = true
                    }
                }
            } label: {
                circle("ellipsis")
            }
            .menuStyle(.button)
            .disabled(day == nil || controller.isBusy)
            .accessibilityLabel("Day actions")
            .accessibilityIdentifier("footprint-day-actions")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func circle(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(FootprintPalette.night.opacity(0.9), in: Circle())
    }

    private func loadTrack() {
        guard let day else { return driver.stop() }
        driver.load(FootprintReplayTrack(day: day, estimated: legs))
    }

    private func flash(_ id: String) {
        flashed = id
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            withAnimation(.easeOut(duration: 1.2)) { flashed = nil }
        }
    }

    // MARK: Timeline

    private enum Row: Identifiable {
        case stay(FootprintStay, Int)
        case trip(FootprintTrip)
        case leg(FootprintLeg, FootprintInferredRoute)

        var id: String {
            switch self {
            case let .stay(stay, _): stay.id
            case let .trip(trip): trip.id
            case let .leg(leg, _): leg.id
            }
        }

        var time: Date {
            switch self {
            case let .stay(stay, _): stay.arrival
            case let .trip(trip): trip.start
            // After the place it leaves, even when that was one instant.
            case let .leg(leg, _): leg.start.addingTimeInterval(0.5)
            }
        }
    }

    private func rows(_ day: FootprintDay) -> [Row] {
        let stays = day.stays.enumerated().map { Row.stay($1, $0 + 1) }
        return (stays + day.trips.map(Row.trip) + legs.map { Row.leg($0.leg, $0.route) })
            .sorted { $0.time < $1.time }
    }

    private var timeline: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let day, !day.isEmpty { summary(day) }
                        if let progress = controller.progress {
                            FootprintProgressCard(progress: progress) { controller.cancel() }
                        }
                        FootprintMessageCard(controller: controller)
                        if !controller.jumps.isEmpty { jumpCard }
                        if let day, !day.isEmpty {
                            ForEach(rows(day)) { row in
                                Group {
                                    switch row {
                                    case let .stay(stay, number): stayRow(stay, number: number)
                                    case let .trip(trip): tripRow(trip)
                                    case let .leg(leg, route): legRow(leg, route)
                                    }
                                }
                                .id(row.id)
                            }
                        } else if controller.progress == nil {
                            FootprintEmptyDay(controller: controller, trace: trace)
                                .padding(.top, 20)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 16)
                }
                // Once per change of place, and only as far as needed to
                // bring the row on screen.
                .onChange(of: activeID) {
                    guard let activeID else { return }
                    withAnimation(.smooth(duration: 0.45)) { proxy.scrollTo(activeID) }
                }
                .onChange(of: focusedID) {
                    guard let focusedID else { return }
                    withAnimation(.smooth) { proxy.scrollTo(focusedID, anchor: .center) }
                }
            }
        }
    }

    private func summary(_ day: FootprintDay) -> some View {
        let photos = day.stays.reduce(0) { $0 + $1.photoCount }
        var parts = [day.stays.count == 1 ? "1 place" : "\(day.stays.count) places"]
        if day.hasMeasuredDistance { parts.append(FootprintFormat.distance(day.totalDistance)) }
        let estimated = legs.reduce(0) { $0 + $1.route.distance }
        if photos > 0 { parts.append(photos == 1 ? "1 photo" : "\(photos) photos") }
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(parts.joined(separator: " · "))
                    .font(.footnote).lineLimit(1).minimumScaleFactor(0.8)
                if estimated > 0 {
                    Text("+ ~\(FootprintFormat.distance(estimated)) estimated\(day.hasMeasuredDistance ? "" : " from photos")")
                        .font(.caption2).lineLimit(1)
                        .accessibilityIdentifier("footprint-estimated-total")
                }
            }
            .foregroundStyle(FootprintPalette.secondary)
            Spacer()
            if !day.stays.isEmpty {
                Text("Tap a place to find it").font(.footnote).foregroundStyle(Color(white: 0.55))
            }
        }
    }

    private func stayRow(_ stay: FootprintStay, number: Int) -> some View {
        let isActive = activeID == stay.id || focusedID == stay.id
        let color = Trail.colors[(number - 1) % Trail.colors.count]
        return HStack(spacing: 0) {
            Button { toggle(stay) } label: {
                HStack(spacing: 10) {
                    Text(FootprintFormat.time(stay.arrival, zone: zone))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(FootprintPalette.secondary)
                        .frame(width: 62, alignment: .leading)
                    Circle()
                        .fill(isActive ? color : .white)
                        .overlay(Circle().stroke(color, lineWidth: 3))
                        .frame(width: 9, height: 9)
                        .padding(2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(controller.title(for: stay)).font(.subheadline.weight(.semibold)).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(subtitle(stay)).font(.caption2).foregroundStyle(FootprintPalette.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.leading, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(focusedID == stay.id ? .isSelected : [])
            .accessibilityIdentifier("footprint-stay-\(number)")
            Button { rename(stay) } label: {
                Image(systemName: "pencil")
                    .font(.footnote)
                    .foregroundStyle(FootprintPalette.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Rename place \(number)")
            .accessibilityIdentifier("footprint-rename-\(number)")
        }
        .background(
            flashed == stay.id ? FootprintPalette.noteBackground : isActive ? Color(red: 0.93, green: 0.93, blue: 1) : .clear,
            in: RoundedRectangle(cornerRadius: 10)
        )
        .animation(.easeOut(duration: 0.22), value: isActive)
        .contextMenu {
            Button("Rename…", systemImage: "pencil") { rename(stay) }
            Button("Place Details", systemImage: "info.circle") { selectedStay = stay }
        }
    }

    private func rename(_ stay: FootprintStay) {
        driver.stop()
        renaming = stay
    }

    private func subtitle(_ stay: FootprintStay) -> String {
        var parts: [String] = []
        if stay.duration >= 60 { parts.append(FootprintFormat.duration(stay.duration)) }
        if stay.photoCount > 0 { parts.append(stay.photoCount == 1 ? "1 photo" : "\(stay.photoCount) photos") }
        return parts.joined(separator: " · ")
    }

    private func legRow(_ leg: FootprintLeg, _ route: FootprintInferredRoute) -> some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 62 + 8, height: 1)
            Path { $0.move(to: CGPoint(x: 1.5, y: 0)); $0.addLine(to: CGPoint(x: 1.5, y: 22)) }
                .stroke(FootprintPalette.secondary, style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
                .frame(width: 3, height: 22)
                .frame(width: 14)
            Label(
                [leg.title, leg.duration >= 60 ? FootprintFormat.duration(leg.duration) : nil,
                 "~" + FootprintFormat.distance(route.distance)].compactMap { $0 }.joined(separator: " · "),
                systemImage: leg.symbol
            )
            .font(.footnote)
            .foregroundStyle(FootprintPalette.secondary)
            .frame(minHeight: 32)
            Spacer(minLength: 0)
        }
        .background(activeID == leg.id ? FootprintPalette.noteBackground : .clear, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Estimated: \(leg.title), about \(FootprintFormat.distance(route.distance))")
        .accessibilityIdentifier("footprint-estimated")
    }

    private func tripRow(_ trip: FootprintTrip) -> some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 62 + 8, height: 1)
            RoundedRectangle(cornerRadius: 2)
                .fill(LinearGradient(colors: [Trail.colors[0], Trail.colors[2]], startPoint: .top, endPoint: .bottom))
                .frame(width: 3, height: 22)
                .frame(width: 14)
            Menu {
                ForEach(FootprintTransportMode.allCases, id: \.self) { mode in
                    Button(mode.title, systemImage: mode.symbol) {
                        Task { await controller.setMode(mode, tripID: trip.id) }
                    }
                }
                Divider()
                Button("Delete This Trip…", systemImage: "trash", role: .destructive) { tripToDelete = trip }
            } label: {
                Label(
                    // A weak guess is shown as an estimate, never as a question.
                    "\(trip.mode.title)\(trip.confidence < 0.5 && trip.source != .photo ? " (estimated)" : "") · " + (trip.source == .photo
                        ? "between photos"
                        : "\(FootprintFormat.duration(trip.duration)) · \(FootprintFormat.distance(trip.distance))"),
                    systemImage: trip.mode.symbol
                )
                .font(.footnote)
                .foregroundStyle(FootprintPalette.secondary)
                .frame(minHeight: 32)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityHint("Change how you travelled, or delete the trip")
            .accessibilityIdentifier("footprint-trip")
            Spacer(minLength: 0)
        }
        .background(activeID == trip.id ? FootprintPalette.noteBackground : .clear, in: RoundedRectangle(cornerRadius: 10))
    }

    private var jumpCard: some View {
        let jumps = controller.jumps
        let count = jumps.reduce(0) { $0 + $1.times.count }
        let when = jumps.compactMap(\.times.first).map { FootprintFormat.time($0, zone: zone) }
        return VStack(alignment: .leading, spacing: 8) {
            Label(
                count == 1 ? "1 point jumps implausibly" : "\(count) points jump implausibly",
                systemImage: "bolt.trianglebadge.exclamationmark"
            )
            .font(.subheadline.weight(.bold))
            Text("At \(when.prefix(3).joined(separator: ", ")) the track leaps \(FootprintFormat.distance(jumps[0].distance)) away and back faster than 500 km/h.")
                .font(.footnote)
            HStack {
                Button(shownJump == nil ? "Show on Map" : "Hide") {
                    driver.stop()
                    shownJump = shownJump == nil ? jumps[0].coordinate : nil
                }
                Spacer()
                Button("Remove These Points") {
                    shownJump = nil
                    Task { await controller.remove(jumps) }
                }
                .accessibilityIdentifier("footprint-remove-jumps")
            }
            .font(.footnote.weight(.bold))
            .buttonStyle(.plain)
        }
        .foregroundStyle(FootprintPalette.noteText)
        .padding(12)
        .background(FootprintPalette.noteBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private func noteRow(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(FootprintPalette.noteText)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FootprintPalette.noteBackground, in: RoundedRectangle(cornerRadius: 12))
            .padding(.top, 6)
    }
}

// MARK: Naming a place

struct FootprintRenameSheet: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var controller: FootprintController
    var stay: FootprintStay
    var zone: TimeZone
    var saved: () -> Void

    @State private var name = ""
    @State private var suggestions: [FootprintPlaceCandidate]?
    @State private var showingDetails = false
    @State private var saves = 0
    @FocusState private var isFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Place name", text: $name)
                        .font(.body.weight(.bold))
                        .focused($isFocused)
                        .submitLabel(.done)
                        .onSubmit(save)
                        .accessibilityIdentifier("footprint-rename-field")
                }
                Section("Nearby on the map") {
                    if let suggestions {
                        if suggestions.isEmpty {
                            Text("No nearby places were found.").foregroundStyle(.secondary)
                        }
                        ForEach(suggestions) { place in
                            Button {
                                name = place.name
                            } label: {
                                LabeledContent(place.name, value: FootprintFormat.distance(place.distance))
                            }
                            .foregroundStyle(.primary)
                        }
                    } else {
                        ProgressView()
                    }
                }
                Section {
                    Button("Place Details…") { showingDetails = true }
                        .accessibilityIdentifier("footprint-place-details")
                } footer: {
                    Text("Your name is kept for every visit within 80 m.")
                }
            }
            .navigationTitle("Name this place")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(trimmed.isEmpty)
                        .accessibilityIdentifier("footprint-rename-save")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .sensoryFeedback(.success, trigger: saves)
        .task {
            name = controller.title(for: stay)
            isFocused = true
            suggestions = model.isLocationSurfacesEnabled
                ? await FootprintGeocoder.nearbyPlaces(stay.center) : []
        }
        .sheet(isPresented: $showingDetails) {
            FootprintPlaceView(controller: controller, stay: stay, zone: zone)
                .environment(model)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }

    private func save() {
        guard !trimmed.isEmpty else { return }
        saves += 1
        Task {
            await controller.rename(stay, to: trimmed)
            dismiss()
            saved()
        }
    }
}
