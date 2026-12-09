import LocalJournalCore
import MapKit
import SwiftUI

/// All time and each year as a row of cards to swipe through, over a map of
/// where that time was spent.
struct FootprintOverviewView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var openDay: (String) -> Void

    private enum Route: Hashable {
        case places(String, countries: Bool)
        case days(String, place: String)
    }

    @State private var state = FootprintOverviewModel()
    private let resolver = FootprintRegionResolver.shared
    @State private var selected: String? = "all"
    /// Follows `selected` once the swipe has settled, so the map never works
    /// under a moving finger.
    @State private var mapped = "all"
    @State private var story: YearStory?
    @State private var storyDay: String?
    @State private var poster: FootprintPosterRequest?
    @ScaledMetric(relativeTo: .body) private var cardHeight: CGFloat = 372

    private struct YearStory: Identifiable {
        var year: String?
        var id: String { year ?? "latest" }
    }

    private var cards: [FootprintPeriodCard] { state.snapshot?.cards ?? [] }
    private var current: FootprintPeriodCard? { cards.first { $0.id == selected } ?? cards.first }
    private var position: Int { cards.firstIndex { $0.id == current?.id } ?? 0 }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let height = min(cardHeight, geometry.size.height * 0.74)
                ZStack(alignment: .bottom) {
                    FootprintAtlasMap(
                        dots: (cards.first { $0.id == mapped } ?? cards.first)?.dots ?? [],
                        bottomInset: height + 52,
                        page: { step($0) }
                    )
                    .equatable()
                    if cards.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .frame(height: height)
                            .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 22))
                            .padding(16)
                    } else {
                        pager(height: height)
                    }
                }
            }
            .background(FootprintPalette.card)
            .foregroundStyle(FootprintPalette.ink)
            .navigationTitle("Overview")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Share Poster", systemImage: "square.and.arrow.up") {
                        poster = FootprintPosterRequest(scope: .period(current?.year))
                    }
                    .disabled((current?.dayCount ?? 0) == 0)
                    .accessibilityIdentifier("footprint-overview-share")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("footprint-overview-done")
                }
            }
            .navigationDestination(for: Route.self, destination: destination)
            #if UI_TEST_SUPPORT && os(iOS)
            .overlay(alignment: .topLeading) { FootprintFrameMeter(id: "footprint-overview-pacing") }
            .task(id: cards.count > 1) {
                await FootprintFrameMeter.page(through: cards.map(\.id)) { id in
                    withAnimation(Motion.snap) { selected = id }
                }
            }
            #endif
        }
        .task {
            await state.load(rootURL: model.store.rootURL)
            if model.isLocationSurfacesEnabled { resolver.resolve(state.snapshot?.unresolved ?? []) }
        }
        // Names arrive in batches; the numbers follow in one quiet step after
        // each pause, and once more when naming is done.
        .task(id: resolver.revision) {
            guard resolver.revision > 0 else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { await state.rebuild(rootURL: model.store.rootURL) }
        }
        .onChange(of: resolver.isRunning) { _, running in
            if !running { Task { await state.rebuild(rootURL: model.store.rootURL) } }
        }
        .task(id: selected) {
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { mapped = selected ?? "all" }
        }
        .sensoryFeedback(.selection, trigger: selected)
        .onAppear { Analytics.shared.logOncePerSession(.footprintOverviewOpened) }
        .sheet(item: $poster) { FootprintPosterSheet(request: $0).environment(model) }
        .modifier(FootprintCover(item: $story, onDismiss: {
            // Open the day only once the story is gone.
            if let day = storyDay {
                openDay(day)
                dismiss()
            }
        }) { story in
            FootprintYearStoryView(year: story.year) { storyDay = $0 }
                .environment(model)
                .preferredColorScheme(.dark)
        })
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 600)
        #endif
    }

    // MARK: Cards

    private func pager(height: CGFloat) -> some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 10) {
                    ForEach(cards) { card in
                        FootprintPeriodCardView(card: card, isNaming: isNaming, left: state.snapshot?.unresolved.count ?? 0) { countries in
                            Route.places(card.id, countries: countries)
                        } place: { place in
                            Route.days(card.id, place: place.id)
                        }
                        .containerRelativeFrame(.horizontal)
                        .frame(height: height)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 24, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
            .scrollPosition(id: $selected)
            .scrollIndicators(.hidden)
            .frame(height: height)
            .accessibilityIdentifier("overview-pager")
            ZStack {
                pageDots
                HStack {
                    Spacer()
                    Button {
                        story = YearStory(year: current?.year ?? cards.dropFirst().first?.year)
                    } label: {
                        Image(systemName: "sparkles").font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.regularMaterial, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Year Summary")
                    .accessibilityIdentifier("footprint-year-summary")
                }
                .padding(.trailing, 24)
            }
        }
        .padding(.bottom, 8)
    }

    /// Moves to the next or previous card, if there is one.
    private func step(_ by: Int) {
        let target = position + by
        guard cards.indices.contains(target) else { return }
        withAnimation(Motion.snap) { selected = cards[target].id }
    }

    /// One dot for each card, a handful at a time with the current one
    /// stretched; the ones at the edges of a longer row shrink to say more
    /// lie beyond.
    private var pageDots: some View {
        let count = cards.count
        let shown = min(count, 7)
        let first = min(max(position - shown / 2, 0), max(count - shown, 0))
        return HStack(spacing: 7) {
            ForEach(first..<first + shown, id: \.self) { index in
                let isEdge = shown < count && ((index == first && first > 0) || (index == first + shown - 1 && first + shown < count))
                Capsule()
                    .fill(index == position ? FootprintPalette.night : FootprintPalette.ink.opacity(0.3))
                    .frame(width: index == position ? 20 : isEdge ? 5 : 8, height: index == position ? 8 : isEdge ? 5 : 8)
                    .contentShape(Rectangle().inset(by: -8))
                    .onTapGesture { step(index - position) }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .animation(Motion.snap, value: position)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(position + 1) of \(count)")
        .accessibilityAdjustableAction { direction in step(direction == .increment ? 1 : -1) }
        .accessibilityIdentifier("footprint-overview-position")
    }

    private var isNaming: Bool {
        resolver.isRunning && state.snapshot?.unresolved.isEmpty == false
    }

    // MARK: Drill-down

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case let .places(period, countries):
            let card = cards.first { $0.id == period }
            List((countries ? card?.countries : card?.cities) ?? []) { place in
                NavigationLink(value: Route.days(period, place: place.id)) {
                    LabeledContent(place.name, value: place.days.count == 1 ? "1 day" : "\(place.days.count) days")
                }
                .accessibilityIdentifier("footprint-region-\(place.name)")
            }
            .navigationTitle(countries ? "Countries" : "Cities")
        case let .days(period, id):
            if let card = cards.first(where: { $0.id == period }),
               let place = (card.cities + card.countries).first(where: { $0.id == id }) {
                days(of: place)
            }
        }
    }

    private func days(of place: FootprintOverview.Place) -> some View {
        List(place.days, id: \.self) { date in
            Button {
                openDay(date)
                dismiss()
            } label: {
                Text(title(of: date)).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("footprint-region-day")
        }
        .navigationTitle(place.name)
    }

    private func title(of date: String) -> String {
        guard let start = FootprintCalendar.interval(ofDay: date, in: .current)?.start else { return date }
        return start.formatted(.dateTime.weekday(.abbreviated).year().month(.abbreviated).day())
    }
}

/// One period: its big numbers and the places most of its days went to.
private struct FootprintPeriodCardView<Link: Hashable>: View {
    var card: FootprintPeriodCard
    var isNaming: Bool
    var left: Int
    var all: (_ countries: Bool) -> Link
    var place: (FootprintOverview.Place) -> Link

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(card.year ?? "All time").font(.title3.weight(.bold))
                    Spacer()
                    if card.year == nil, let first = card.firstDay,
                       let start = FootprintCalendar.interval(ofDay: first, in: .current)?.start {
                        Text("since \(start.formatted(.dateTime.month(.abbreviated).year()))")
                            .font(.callout).foregroundStyle(FootprintPalette.caption)
                    }
                }
                // Measured routes first; photo legs only ever as a labelled guess.
                if card.distance > 0 || card.estimatedDistance > 0 {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(distance).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                            .accessibilityIdentifier("footprint-overview-distance")
                        Text(distanceCaption).font(.callout).foregroundStyle(FootprintPalette.caption)
                    }
                }
                HStack(alignment: .top, spacing: 8) {
                    total(card.dayCount, card.dayCount == 1 ? "day" : "days")
                        .accessibilityIdentifier("footprint-overview-days")
                    NavigationLink(value: all(false)) {
                        total(card.cities.count, card.cities.count == 1 ? "city" : "cities")
                    }
                    .disabled(card.cities.isEmpty)
                    .accessibilityIdentifier("footprint-overview-cities")
                    NavigationLink(value: all(true)) {
                        total(card.countries.count, card.countries.count == 1 ? "country" : "countries")
                    }
                    .disabled(card.countries.isEmpty)
                    .accessibilityIdentifier("footprint-overview-countries")
                }
                .buttonStyle(.plain)
                Divider()
                if card.dayCount == 0 {
                    note("No days saved yet.")
                } else if card.cities.isEmpty {
                    note("Place names appear here as they arrive.")
                }
                VStack(spacing: 0) {
                    ForEach(card.cities.prefix(isNaming ? 3 : 4)) { item in
                        NavigationLink(value: place(item)) {
                            HStack {
                                Text(item.name).font(.body.weight(.semibold)).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(item.days.count == 1 ? "1 day" : "\(item.days.count) days")
                                    .font(.callout).monospacedDigit()
                                    .foregroundStyle(FootprintPalette.caption)
                                    .contentTransition(.numericText())
                            }
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("footprint-region-\(item.name)")
                    }
                }
                if isNaming, card.dayCount > 0 { note("Naming places · \(left) left").monospacedDigit().contentTransition(.numericText()) }
            }
            .padding(18)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(.white, in: RoundedRectangle(cornerRadius: 22))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview-card-\(card.id)")
    }

    /// Recorded when there is any; otherwise the photo guess, marked with a tilde.
    private var distanceText: String {
        card.distance > 0
            ? FootprintFormat.distance(card.distance)
            : "~" + FootprintFormat.distance(card.estimatedDistance)
    }

    private var distanceCaption: String {
        if card.distance <= 0 { return "estimated from photos" }
        guard card.estimatedDistance > 0 else { return "recorded" }
        return "recorded · + ~\(FootprintFormat.distance(card.estimatedDistance)) from photos"
    }

    /// The number large and its unit small.
    private var distance: AttributedString {
        let words = distanceText.split(separator: " ", maxSplits: 1)
        var text = AttributedString(String(words.first ?? ""))
        text.font = .largeTitle.weight(.bold)
        if words.count > 1 {
            var unit = AttributedString(" " + words[1])
            unit.font = .title3
            text += unit
        }
        return text
    }

    private func total(_ value: Int, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value.formatted()).font(.title.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                .contentTransition(.numericText())
            Text(title).font(.callout).foregroundStyle(FootprintPalette.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value) \(title)")
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(FootprintPalette.caption)
    }
}

/// Where a period was mostly spent: a handful of dots and nothing else. It is
/// fitted into the part the cards leave free, and cannot be panned, so a
/// sideways swipe anywhere turns the cards instead.
private struct FootprintAtlasMap: View, Equatable {
    var dots: [FootprintCoordinate]
    var bottomInset: CGFloat
    var page: (Int) -> Void
    @State private var camera = MapCameraPosition.automatic

    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.dots == right.dots && left.bottomInset == right.bottomInset
    }

    var body: some View {
        GeometryReader { geometry in
            Map(position: $camera, interactionModes: [.zoom]) {
                ForEach(dots, id: \.self) { dot in
                    Annotation("", coordinate: dot.mapCoordinate) {
                        Circle().fill(Trail.colors[1])
                            .stroke(.white, lineWidth: 2)
                            .frame(width: 11, height: 11)
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
            .onAppear { fit(in: geometry.size) }
            .onChange(of: dots) { fit(in: geometry.size) }
            .onChange(of: geometry.size) { fit(in: geometry.size) }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 24).onEnded { drag in
                guard abs(drag.translation.width) > abs(drag.translation.height) * 1.2,
                      abs(drag.translation.width) > 40 else { return }
                // Dragging left moves on to the next, older card.
                page(drag.translation.width < 0 ? 1 : -1)
            }
        )
    }

    /// Centres the places in what the cards leave visible: the region is made
    /// taller by the covered share and its centre moved south by half of it.
    private func fit(in size: CGSize) {
        guard let bounds = FootprintBounds(FootprintPeriodCard.focus(of: dots)), size.height > 0 else { return }
        let visible = max(size.height - bottomInset, size.height * 0.25)
        let share = size.height / visible
        let latitude = min(max(bounds.latitudeSpan * 1.35, 0.05), 150)
        let total = min(latitude * share, 170)
        let centre = bounds.center.latitude - (total - latitude) / 2
        camera = .region(MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: min(max(centre, -85), 85), longitude: bounds.center.longitude
            ),
            span: MKCoordinateSpan(
                latitudeDelta: total,
                longitudeDelta: min(max(bounds.longitudeSpan * 1.35, 0.05), 330)
            )
        ))
    }
}

/// Picks a stretch of a day to remove, showing both ends on the map.
struct FootprintRangeCutView: View {
    @Environment(\.dismiss) private var dismiss
    var day: FootprintDay
    var span: DateInterval
    var zone: TimeZone
    var remove: (Date, Date) -> Void

    @State private var start = 0.25
    @State private var end = 0.75
    @State private var confirming = false

    private var from: Date { time(min(start, end)) }
    private var to: Date { time(max(start, end)) }

    private func time(_ fraction: Double) -> Date {
        span.start.addingTimeInterval(span.duration * fraction)
    }

    private var affected: String {
        let stays = day.stays.filter { $0.arrival < to && $0.departure > from }.count
        let trips = day.trips.filter { $0.start < to && $0.end > from }.count
        func counted(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
        return "\(FootprintFormat.duration(to.timeIntervalSince(from))) · touches \(counted(stays, "stay")) and \(counted(trips, "trip"))"
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Map {
                    ForEach(day.trips) { trip in
                        MapPolyline(coordinates: trip.coordinates.map(\.mapCoordinate))
                            .stroke(FootprintPalette.color(for: trip.mode), lineWidth: 4)
                    }
                    if let a = day.position(at: from) {
                        Marker("From", coordinate: a.mapCoordinate).tint(.green)
                    }
                    if let b = day.position(at: to) {
                        Marker("To", coordinate: b.mapCoordinate).tint(.red)
                    }
                }
                .frame(minHeight: 220)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                slider("From", from, $start)
                slider("To", to, $end)
                Text(affected).font(.footnote).foregroundStyle(.secondary)
                Button("Remove This Range…") { confirming = true }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .disabled(to.timeIntervalSince(from) < 60)
                    .accessibilityIdentifier("footprint-range-remove")
            }
            .padding(16)
            .navigationTitle("Remove a time range")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .confirmationDialog(
                "Remove \(FootprintFormat.time(from, zone: zone)) to \(FootprintFormat.time(to, zone: zone))?",
                isPresented: $confirming, titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    remove(from, to)
                    dismiss()
                }
            } message: {
                Text("Places and routes in this stretch leave the day. You can restore them from this day.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 560)
        #endif
    }

    private func slider(_ title: String, _ value: Date, _ fraction: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline.weight(.bold))
                Spacer()
                Text(FootprintFormat.time(value, zone: zone)).font(.subheadline.weight(.bold)).monospacedDigit()
            }
            Slider(value: fraction)
                .tint(FootprintPalette.night)
                .accessibilityLabel(title)
                .accessibilityIdentifier("footprint-range-\(title.lowercased())")
        }
    }
}
