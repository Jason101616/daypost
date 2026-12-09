#if os(iOS)
import LocalJournalCore
import MapKit
import SwiftUI

/// Home: today's map, the entry to write, and the same date in earlier years.
struct TodayView: View {
    @Environment(JournalAppModel.self) private var model
    var isActive: Bool
    var openFootprint: () -> Void
    var openImport: (String) -> Void
    var write: (_ withDraft: Bool) -> Void
    var openEntry: (JournalEntry) -> Void
    var openTrip: (String) -> Void

    @State private var day: FootprintDay?
    @State private var aiSetup: DiaryAISetupModel?
    @State private var draftsAfterSetup = false
    @State private var city: String?
    @State private var photoCount = 0
    @State private var revision = 0
    @State private var backfill = FootprintPhotoBackfill.shared
    @State private var trips = TripLibrary.shared
    @State private var tripFootprint = TripFootprints.Reading()

    private var isRecording: Bool {
        guard let recording = FootprintRecordingSnapshot.current else { return false }
        return recording.isHealthy
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                header
                askBar
                if model.isLocationSurfacesEnabled { mapCard }
                draftCard
                tripCard
                if DiaryAISettings.shared.isEnabled { assistantCard }
                if showsAIChecklist { aiChecklistCard }
                onThisDay
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(FootprintPalette.card.ignoresSafeArea())
        .foregroundStyle(FootprintPalette.ink)
        .refreshable { await load() }
        .task(id: "\(isActive)|\(model.canMutateJournal)|\(backfill.revision)|\(revision)|\(FootprintLive.shared.revision)") {
            guard isActive else { return }
            await load()
        }
        .accessibilityIdentifier("today-screen")
        // Drafting waits for the setup sheet to be gone before opening the entry.
        .sheet(item: $aiSetup, onDismiss: {
            guard draftsAfterSetup else { return }
            draftsAfterSetup = false
            write(true)
        }) { setup in
            DiaryAISetupView(model: setup, offersDraft: true) { draftNow in
                draftsAfterSetup = draftNow
                aiSetup = nil
            }
            .aiSheetSize()
        }
    }

    private func load() async {
        if #available(iOS 18.0, *), model.canMutateJournal {
            await FootprintRecordedDays.refreshIfNewFixes(model: model)
        }
        let store = FootprintStore(rootURL: model.store.rootURL)
        let date = FootprintCalendar.dayString(for: Date(), in: .current)
        let loaded = await Task.detached(priority: .userInitiated) { () -> (FootprintDay?, String?) in
            let day = try? store.day(date)
            let regions = FootprintRegionCache().load()
            let city = day?.stays.last.flatMap { regions[FootprintRegion.cell(for: $0.center)]?.city }
            return (day, city)
        }.value
        day = loaded.0
        city = loaded.1
        await trips.reload(rootURL: model.store.rootURL)
        if let current = trips.current() {
            tripFootprint = await TripFootprints.read(current.trip, rootURL: model.store.rootURL)
        }
        photoCount = model.mediaLibrary.authorizationState().canRead
            ? await model.mediaLibrary.mediaRefs(on: Date(), calendar: .current).count
            : 0
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text([Date().formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()), city]
                .compactMap { $0 }.joined(separator: " · ").uppercased())
                .font(.footnote.weight(.black))
                .foregroundStyle(Color(red: 0.427, green: 0.267, blue: 0.788))
            Text("Today").font(.largeTitle.weight(.black))
                .accessibilityAddTraits(.isHeader)
        }
    }

    /// The clipboard is read only on this tap, so iOS shows no paste banner.
    private var askBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle").foregroundStyle(Trail.colors[2])
            Text("Paste a guide link or its text")
                .font(.subheadline)
                .foregroundStyle(Color(white: 0.5))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                Task { @MainActor in openImport(text) }
            }
            .labelStyle(.titleOnly)
            .tint(FootprintPalette.night)
            .accessibilityIdentifier("today-paste")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(minHeight: 52)
        .background(.white, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: Trip

    /// Only while a trip is under way.
    @ViewBuilder
    private var tripCard: some View {
        if let current = trips.current() {
            let trip = current.trip
            let stops = trip.days[current.dayIndex].stops
            let actuals = TripActuals.make(
                trip: trip, footprints: model.isLocationSurfacesEnabled ? tripFootprint.days : [:],
                today: TripLibrary.today
            )
            Button { openTrip(trip.id) } label: {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(trip.title) · Day \(current.dayIndex + 1) of \(trip.days.count)")
                            .font(.headline.weight(.black))
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        Text("Trip").font(.footnote.weight(.bold)).foregroundStyle(TripPalette.violet)
                    }
                    if !stops.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(stops.prefix(8).enumerated()), id: \.element.id) { index, stop in
                                if index > 0 {
                                    Capsule()
                                        .fill(actuals.isVisited(stops[index - 1].id) ? FootprintPalette.gold : Color(white: 0.89))
                                        .frame(height: 3)
                                }
                                TripStateBadge(state: actuals.state(of: stop.id), size: 22)
                            }
                            if stops.count > 8 {
                                Text("+\(stops.count - 8)").font(.caption.weight(.black))
                            }
                        }
                        .accessibilityHidden(true)
                    }
                    Text(tripLine(stops, actuals: actuals))
                        .font(.subheadline)
                        .foregroundStyle(FootprintPalette.secondary)
                        .multilineTextAlignment(.leading)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.white, in: RoundedRectangle(cornerRadius: 22))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(trip.title), day \(current.dayIndex + 1) of \(trip.days.count). \(tripLine(stops, actuals: actuals))")
            .accessibilityIdentifier("today-trip")
        }
    }

    private func tripLine(_ stops: [TripStop], actuals: TripActuals) -> String {
        guard !stops.isEmpty else { return "Nothing planned today." }
        let visited = actuals.visitedCount(of: stops)
        guard let next = stops.first(where: { actuals.state(of: $0.id) == .next }) else {
            return "All \(stops.count) of today’s places visited."
        }
        var line = "Next: \(next.name)"
        if !next.time.isEmpty { line += " · planned \(next.time)" }
        if visited > 0 { line += " · \(visited) of \(stops.count) visited" }
        return line
    }

    /// Today's planned places, drawn dashed on the map card.
    private var plannedToday: [CLLocationCoordinate2D] {
        guard let current = trips.current() else { return [] }
        return current.trip.days[current.dayIndex].stops.compactMap { $0.coordinate?.mapCoordinate }
    }

    // MARK: Map

    private var mapCard: some View {
        Button(action: openFootprint) {
            ZStack(alignment: .bottomLeading) {
                if day?.isEmpty == false || !plannedToday.isEmpty {
                    Map(initialPosition: .automatic, interactionModes: []) {
                        if plannedToday.count > 1 {
                            MapPolyline(coordinates: plannedToday)
                                .stroke(.white.opacity(0.6), style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [3, 6]))
                        }
                        ForEach(Array(plannedToday.enumerated()), id: \.offset) { _, coordinate in
                            Annotation("", coordinate: coordinate) {
                                Circle().strokeBorder(.white, style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
                                    .frame(width: 12, height: 12)
                            }
                        }
                        ForEach(day?.trips ?? []) { trip in
                            MapPolyline(coordinates: trip.drawnCoordinates.map(\.mapCoordinate))
                                .stroke(Trail.gradient, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                        }
                        ForEach(day?.stays ?? []) { stay in
                            Annotation("", coordinate: stay.center.mapCoordinate) {
                                Circle().fill(.white).frame(width: 12, height: 12)
                                    .overlay(Circle().stroke(Trail.colors[1], lineWidth: 3))
                            }
                        }
                    }
                    .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
                    .environment(\.colorScheme, .dark)
                    .id("\(day?.date ?? "")-\(day?.stays.count ?? 0)-\(day?.trips.count ?? 0)-\(plannedToday.count)")
                    .allowsHitTesting(false)
                } else {
                    FootprintPalette.night
                    Text("No route yet today")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack(spacing: 6) {
                    Circle().fill(isRecording ? FootprintPalette.gold : Color(white: 0.7))
                        .frame(width: 7, height: 7)
                    Text(mapSummary).font(.caption.weight(.black))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(FootprintPalette.night.opacity(0.9), in: Capsule())
                .padding(12)
                if !plannedToday.isEmpty {
                    Text("dashed = plan")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(22)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .frame(height: 176)
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Open today in Footprint. \(mapSummary)")
        .accessibilityIdentifier("today-map")
    }

    private var mapSummary: String {
        let status = isRecording ? "Recording" : FootprintRecordingSnapshot.current?.status ?? "Footprint"
        guard let day, !day.isEmpty else { return status }
        let places = day.stays.count == 1 ? "1 place" : "\(day.stays.count) places"
        guard day.hasMeasuredDistance else { return "\(status) · \(places)" }
        return "\(status) · \(FootprintFormat.distance(day.totalDistance)) · \(places)"
    }

    // MARK: Entry

    private var draftCard: some View {
        let places = day?.stays.count ?? 0
        let hasSources = places > 0 || photoCount > 0
        return VStack(alignment: .leading, spacing: 12) {
            Text(hasSources ? "Your day is ready to write" : "Write about today")
                .font(.headline.weight(.black))
            if hasSources {
                HStack(spacing: 6) {
                    if places > 0 { chip(places == 1 ? "1 place" : "\(places) places") }
                    if photoCount > 0 { chip(photoCount == 1 ? "1 photo" : "\(photoCount) photos") }
                }
            }
            HStack(spacing: 8) {
                // Always here: without setup it opens the setup, then drafts.
                Button { write(true) } label: { Text("Draft with AI") }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .accessibilityIdentifier("today-draft")
                Button { write(false) } label: {
                    Text("Write myself")
                        .font(.body.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .overlay(Capsule().stroke(Color(white: 0.84)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("today-write")
            }
            if !DiaryAISettings.shared.isEnabled, !showsAIChecklist {
                Text("Drafts use your own AI key. Writing by hand always works.")
                    .font(.caption)
                    .foregroundStyle(FootprintPalette.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white, in: RoundedRectangle(cornerRadius: 22))
    }

    // MARK: Assistant

    private var assistantCard: some View {
        Button {
            AssistantHub.shared.open(.today, model: model)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.title3.weight(.bold))
                    .frame(width: 40, height: 40)
                    .background(FootprintPalette.card, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ask Assistant").font(.headline.weight(.black))
                    Text("Your days, photos, calendar and email, with your own AI key.")
                        .font(.footnote)
                        .foregroundStyle(FootprintPalette.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(FootprintPalette.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white, in: RoundedRectangle(cornerRadius: 22))
            .contentShape(RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("today-assistant")
    }

    // MARK: Connect AI

    private var showsAIChecklist: Bool {
        let settings = DiaryAISettings.shared
        return !settings.checklist.isComplete && !settings.isChecklistHidden
    }

    private var aiChecklistCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Connect AI").font(.headline.weight(.black))
                Spacer()
                Button("Hide") { DiaryAISettings.shared.isChecklistHidden = true }
                    .font(.footnote.weight(.bold))
                    .accessibilityIdentifier("ai-checklist-hide")
            }
            Text("Optional. Three steps to a first draft with your own AI account.")
                .font(.footnote)
                .foregroundStyle(FootprintPalette.secondary)
            DiaryAIChecklistView(checklist: DiaryAISettings.shared.checklist) { step in
                switch step {
                case .provider: aiSetup = DiaryAISettings.shared.setupModel()
                case .model: aiSetup = DiaryAISettings.shared.setupModel(startingAt: .model)
                case .draft: write(true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white, in: RoundedRectangle(cornerRadius: 22))
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.bold))
            .foregroundStyle(FootprintPalette.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 9))
    }

    // MARK: On This Day

    private var earlierEntries: [JournalEntry] {
        let year = Calendar.current.component(.year, from: Date())
        return model.onThisDayEntries(for: Date())
            .filter { Calendar.current.component(.year, from: $0.date) < year }
    }

    @ViewBuilder
    private var onThisDay: some View {
        let entries = earlierEntries
        VStack(alignment: .leading, spacing: 10) {
            Text("On This Day").font(.headline.weight(.black)).padding(.horizontal, 4)
            if entries.isEmpty {
                Text("Entries from this date in earlier years appear here.")
                    .font(.footnote)
                    .foregroundStyle(FootprintPalette.secondary)
                    .padding(.horizontal, 4)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(entries) { entry in
                            memoryCard(entry)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned)
            }
        }
    }

    private func memoryCard(_ entry: JournalEntry) -> some View {
        let years = Calendar.current.component(.year, from: Date())
            - Calendar.current.component(.year, from: entry.date)
        return Button { openEntry(entry) } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    if let ref = entry.visibleMediaRefs.first {
                        Color.clear.overlay {
                            AssetThumbnailView(ref: ref, quality: .grid, showsAvailabilityBadge: false)
                        }
                        .clipped()
                    } else {
                        Trail.gradient
                    }
                    Text(years == 1 ? "1 year ago" : "\(years) years ago")
                        .font(.caption2.weight(.black))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(FootprintPalette.night.opacity(0.75), in: Capsule())
                        .padding(10)
                }
                .frame(height: 110)
                .clipped()
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayTitle ?? entry.dateString)
                        .font(.subheadline.weight(.black))
                        .lineLimit(1)
                    Text(entry.excerpt)
                        .font(.caption)
                        .foregroundStyle(FootprintPalette.secondary)
                        .lineLimit(1)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 230)
            .background(.white)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("today-memory")
    }
}
#endif
