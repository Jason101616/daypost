import Charts
import LocalJournalCore
import MapKit
import Observation
import SwiftUI

/// Lifetime totals, and the cities and countries behind them. Region names are
/// looked up a few at a time and remembered on this device.
@MainActor
@Observable
final class FootprintOverviewModel {
    private(set) var overview: FootprintOverview?
    private(set) var lifetime: FootprintLifetime?
    private(set) var isLookingUp = false
    /// The last pass gave up, most likely offline or throttled.
    private(set) var lookupStalled = false
    /// A year, or everything.
    private(set) var period: String?
    private(set) var years: [FootprintLifetime.Year] = []
    @ObservationIgnored private var allDays: [FootprintDay] = []

    func choose(_ year: String?) {
        period = year
        let days = shown(allDays)
        overview = FootprintOverview(days, regions: FootprintRegionCache().load())
        lifetime = FootprintLifetime(days)
    }

    private func shown(_ days: [FootprintDay]) -> [FootprintDay] {
        period.map { year in days.filter { $0.date.hasPrefix(year) } } ?? days
    }

    func run(model: JournalAppModel) async {
        let store = FootprintStore(rootURL: model.store.rootURL)
        let cache = FootprintRegionCache()
        let loaded = await Task.detached(priority: .userInitiated) {
            let days = store.summaryDays()
            let regions = cache.load()
            return (days, regions, FootprintOverview(days, regions: regions), FootprintLifetime(days))
        }.value
        let days = loaded.0
        var regions = loaded.1
        overview = loaded.2
        lifetime = loaded.3
        allDays = days
        years = loaded.3.years
        guard model.isLocationSurfacesEnabled else { return }
        isLookingUp = true
        lookupStalled = false
        defer { isLookingUp = false }
        var failures = 0
        for pending in loaded.2.unresolved {
            guard !Task.isCancelled else { return }
            if let region = await FootprintGeocoder.region(for: pending.coordinate) {
                failures = 0
                regions[pending.cell] = region
                cache.save(regions)
                let known = regions
                let visible = shown(days)
                overview = await Task.detached { FootprintOverview(visible, regions: known) }.value
            } else {
                failures += 1
                if failures == 3 {
                    lookupStalled = true
                    return
                }
            }
            // Apple throttles geocoding.
            try? await Task.sleep(for: .seconds(1.5))
        }
        lookupStalled = overview?.unresolved.isEmpty == false
    }
}

/// Lifetime totals, the places the days were spent, and days per year.
struct FootprintOverviewView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var openDay: (String) -> Void

    private enum Kind: Hashable { case cities, countries }

    @State private var state = FootprintOverviewModel()
    @State private var attempt = 0
    @State private var kind = Kind.cities
    @State private var appeared = false
    @State private var detent = FootprintDetent.medium
    @State private var sheetHeight: CGFloat = 360
    @State private var story: YearStory?
    @State private var storyDay: String?

    private struct YearStory: Identifiable {
        var year: String?
        var id: String { year ?? "latest" }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // The atlas: everywhere in the period, under a sheet of totals.
                FootprintHomeMap(
                    day: nil, lifetime: state.lifetime, showsUser: false,
                    bottomInset: sheetHeight, topInset: 20, select: { _ in }
                )
                FootprintDrawer(detent: $detent, visibleHeight: $sheetHeight) {
                    periodBar
                } content: {
                    if let overview = state.overview, let lifetime = state.lifetime {
                        VStack(spacing: 14) {
                            header(overview, since: lifetime.firstDay, photoDays: lifetime.photoOnlyDays)
                                .clipShape(RoundedRectangle(cornerRadius: 18))
                                .padding(.horizontal, 16)
                            Button {
                                story = YearStory(year: state.period ?? state.years.last?.year)
                            } label: {
                                Label("Year Summary", systemImage: "sparkles")
                            }
                            .buttonStyle(FootprintPrimaryButtonStyle())
                            .padding(.horizontal, 16)
                            .accessibilityIdentifier("footprint-year-summary")
                            if overview.dayCount == 0 {
                                Text("No days saved yet.")
                                    .foregroundStyle(FootprintPalette.secondary)
                                    .padding(24)
                            } else {
                                ranking(overview).padding(.horizontal, 16)
                                if state.period == nil { yearChart(lifetime.years).padding(.horizontal, 16) }
                                lookupNote(overview).padding(.horizontal, 16)
                            }
                        }
                        .padding(.bottom, 24)
                        .onAppear {
                            withAnimation(Motion.adapt(.spring(duration: 0.7, bounce: 0.1), reduceMotion: reduceMotion)) {
                                appeared = true
                            }
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(40)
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
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("footprint-overview-done")
                }
            }
            .navigationDestination(for: String.self) { id in
                if let overview = state.overview {
                    if id == "all-cities" || id == "all-countries" {
                        everyPlace(id == "all-cities" ? overview.cities : overview.countries)
                    } else if let place = (overview.cities + overview.countries).first(where: { $0.id == id }) {
                        days(of: place)
                    }
                }
            }
        }
        .task(id: attempt) { await state.run(model: model) }
        .onAppear { Analytics.shared.logOncePerSession(.footprintOverviewOpened) }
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

    private var periodBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                periodButton("All time", nil)
                ForEach(state.years.reversed()) { periodButton($0.year, $0.year) }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
    }

    private func periodButton(_ title: String, _ year: String?) -> some View {
        Button { withAnimation(Motion.snap) { state.choose(year) } } label: {
            Text(title)
                .font(.footnote.weight(.bold))
                .foregroundStyle(state.period == year ? .white : FootprintPalette.ink)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(state.period == year ? FootprintPalette.night : FootprintPalette.card, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("footprint-atlas-\(year ?? "all")")
    }

    // MARK: Totals

    private func header(_ overview: FootprintOverview, since: String?, photoDays: Int) -> some View {
        let kilometers = overview.distance / 1000
        return VStack(alignment: .leading, spacing: 16) {
            if let since, let start = FootprintCalendar.interval(ofDay: since, in: .current)?.start {
                Text("SINCE \(start.formatted(.dateTime.year().month(.abbreviated).day()).uppercased())")
                    .font(.footnote.weight(.black))
                    .foregroundStyle(.white.opacity(0.7))
            }
            // With nothing but photos there is no honest distance to show.
            if overview.distance > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    CountingText(target: overview.distance) { FootprintFormat.distance($0) }
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .font(.system(size: 48, weight: .black))
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("footprint-overview-distance")
                    if photoDays > 0 {
                        Text("From recorded and imported routes. Days known only from photos add none.")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    } else if kilometers >= 400 {
                        Text("≈ \((kilometers / 40_075).formatted(.number.precision(.fractionLength(2)))) × around the Earth")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
            }
            HStack(spacing: 8) {
                total(overview.dayCount, overview.dayCount == 1 ? "day" : "days")
                total(overview.cities.count, overview.cities.count == 1 ? "city" : "cities")
                total(overview.countries.count, overview.countries.count == 1 ? "country" : "countries")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(FootprintPalette.night)
    }

    private func total(_ value: Int, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            CountingText(target: Double(value)) { "\(Int($0).formatted())" }
                .font(.title2.weight(.black))
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(.white.opacity(0.7))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value) \(title)")
    }

    // MARK: Ranking

    private func ranking(_ overview: FootprintOverview) -> some View {
        let places = kind == .cities ? overview.cities : overview.countries
        let most = Double(max(places.first?.days.count ?? 1, 1))
        return VStack(alignment: .leading, spacing: 12) {
            Text("Where you spend your days").font(.headline.weight(.black))
            SlidingSegments(
                items: [(Kind.cities, "Cities", "footprint-rank-cities"), (Kind.countries, "Countries", "footprint-rank-countries")],
                selection: kind
            ) { kind = $0 }
            if places.isEmpty {
                Text("Names appear here as they are looked up.")
                    .font(.footnote).foregroundStyle(FootprintPalette.secondary)
            }
            ForEach(Array(places.prefix(5).enumerated()), id: \.element.id) { index, place in
                NavigationLink(value: place.id) {
                    HStack(spacing: 10) {
                        Text("\(index + 1)").font(.footnote.weight(.black))
                            .foregroundStyle(Color(white: 0.55)).frame(width: 18, alignment: .leading)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(place.name).font(.subheadline.weight(.bold)).lineLimit(1)
                                Spacer()
                                Text(place.days.count == 1 ? "1 day" : "\(place.days.count) days")
                                    .font(.footnote).monospacedDigit()
                                    .foregroundStyle(FootprintPalette.secondary)
                            }
                            GeometryReader { geometry in
                                Capsule().fill(FootprintPalette.card)
                                    .overlay(alignment: .leading) {
                                        Capsule()
                                            .fill(LinearGradient(colors: Trail.colors, startPoint: .leading, endPoint: .trailing))
                                            .frame(width: max(8, geometry.size.width * Double(place.days.count) / most))
                                            .scaleEffect(x: appeared ? 1 : 0.01, anchor: .leading)
                                    }
                            }
                            .frame(height: 6)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("footprint-region-\(place.name)")
            }
            if places.count > 5 {
                NavigationLink(value: kind == .cities ? "all-cities" : "all-countries") {
                    Text("See all \(places.count) \(kind == .cities ? "cities" : "countries")")
                        .font(.footnote.weight(.bold))
                }
            }
        }
        .padding(14)
        .background(.white, in: RoundedRectangle(cornerRadius: 18))
        .sensoryFeedback(.selection, trigger: kind)
    }

    private func everyPlace(_ places: [FootprintOverview.Place]) -> some View {
        List(places) { place in
            NavigationLink(value: place.id) {
                LabeledContent(place.name, value: place.days.count == 1 ? "1 day" : "\(place.days.count) days")
            }
            .accessibilityIdentifier("footprint-region-\(place.name)")
        }
        .navigationTitle("All places")
    }

    // MARK: Years

    private func yearChart(_ years: [FootprintLifetime.Year]) -> some View {
        let current = String(Calendar.current.component(.year, from: Date()))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Days recorded").font(.headline.weight(.black))
                Spacer()
                if let now = years.first(where: { $0.year == current }) {
                    Text("\(current) · \(now.days) so far").font(.footnote).foregroundStyle(FootprintPalette.secondary)
                }
            }
            Chart(years) { item in
                BarMark(x: .value("Year", item.year), y: .value("Days", appeared ? item.days : 0), width: .ratio(years.count < 4 ? 0.2 : 0.7))
                    .foregroundStyle(item.year == current ? FootprintPalette.gold : FootprintPalette.night)
                    .cornerRadius(4)
            }
            .chartYAxis(.hidden)
            .frame(height: 110)
        }
        .padding(14)
        .background(.white, in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder
    private func lookupNote(_ overview: FootprintOverview) -> some View {
        if !overview.unresolved.isEmpty {
            if state.isLookingUp {
                ProgressView("Looking up names · \(overview.unresolved.count) areas to go")
            } else if state.lookupStalled {
                VStack(spacing: 8) {
                    Text("Some areas are not named yet. Names need a connection, and Apple limits how fast they arrive.")
                        .font(.footnote)
                    Button("Try Again") { attempt += 1 }
                }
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

/// Counts up to a total once; rolling digits alone would not count.
private struct CountingText: View {
    var target: Double
    var format: (Double) -> String
    @State private var started = false

    var body: some View {
        KeyframeAnimator(initialValue: 0.0, trigger: started) { value in
            Text(format(started ? value : 0)).monospacedDigit()
        } keyframes: { _ in
            CubicKeyframe(target, duration: Motion.countDuration)
        }
        .task { started = true }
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
                Text(title).font(.subheadline.weight(.black))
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
