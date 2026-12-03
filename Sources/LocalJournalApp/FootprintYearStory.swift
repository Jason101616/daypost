import Charts
import LocalJournalCore
import Observation
import SwiftUI

/// Loads a year of footprint, and fills in city names as they arrive.
@MainActor
@Observable
final class FootprintYearModel {
    private(set) var summary: FootprintYearSummary?
    private(set) var years: [String] = []
    private(set) var year: String
    private(set) var isLookingUp = false
    @ObservationIgnored private var days: [FootprintDay] = []
    @ObservationIgnored private var regions: [String: FootprintRegion] = [:]
    @ObservationIgnored private var frequentPlaces: [FootprintFrequentPlace] = []
    @ObservationIgnored private var names: [JournalLocationName] = []

    init(year: String?) {
        self.year = year ?? String(FootprintCalendar.dayString(for: Date(), in: .current).prefix(4))
    }

    func choose(_ year: String) async {
        guard year != self.year else { return }
        self.year = year
        summary = nil
        await compute()
        await lookUp()
    }

    func load(model: JournalAppModel) async {
        let store = FootprintStore(rootURL: model.store.rootURL)
        names = model.locationNames
        frequentPlaces = FootprintFrequentPlaces.current
        let loaded = await Task.detached(priority: .userInitiated) {
            (store.summaryDays(), FootprintRegionCache().load())
        }.value
        days = loaded.0
        regions = loaded.1
        years = FootprintYearSummary.years(in: days)
        await compute()
        guard model.isLocationSurfacesEnabled else { return }
        await lookUp()
    }

    private func compute() async {
        let input = (year, days, regions, frequentPlaces, names)
        let result = await Task.detached(priority: .userInitiated) {
            FootprintYearSummary(year: input.0, days: input.1, regions: input.2, frequentPlaces: input.3, names: input.4)
        }.value
        if result.year == year { summary = result }
    }

    /// Cities decide what is new, so earlier years need names too.
    private func lookUp() async {
        guard !isLookingUp else { return }
        isLookingUp = true
        defer { isLookingUp = false }
        let cache = FootprintRegionCache()
        var failures = 0
        var tried = Set<String>()
        while !Task.isCancelled {
            let end = year + "-12-31"
            let pending = FootprintOverview(days.filter { $0.date <= end }, regions: regions)
                .unresolved.first { !tried.contains($0.cell) }
            guard let pending else { return }
            tried.insert(pending.cell)
            if let region = await FootprintGeocoder.region(for: pending.coordinate) {
                failures = 0
                regions[pending.cell] = region
                cache.save(regions)
                await compute()
            } else {
                failures += 1
                if failures == 3 { return }
            }
            // Apple throttles geocoding.
            try? await Task.sleep(for: .seconds(1.5))
        }
    }
}

/// The places the user marked on this device, such as home and work.
@MainActor
enum FootprintFrequentPlaces {
    static var current: [FootprintFrequentPlace] {
        #if os(iOS)
        if #available(iOS 18.0, *) { return FootprintRecorder.shared.settings.frequentPlaces ?? [] }
        #endif
        return []
    }
}

private enum FootprintYearPage: String, CaseIterable, Identifiable {
    case cover, distance, days, places, new, longest, farthest, favorite, month, trips, map, share, empty
    var id: String { rawValue }

    static func pages(for summary: FootprintYearSummary) -> [FootprintYearPage] {
        summary.isEmpty ? [.empty] : allCases.filter { $0 != .empty }
    }
}

/// A year of footprint, one card to a screen.
struct FootprintYearStoryView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var openDay: (String) -> Void

    @State private var state: FootprintYearModel
    @State private var page: String? = FootprintYearPage.cover.rawValue
    @State private var sharing: FootprintShareContent?

    init(year: String?, openDay: @escaping (String) -> Void) {
        self.openDay = openDay
        _state = State(initialValue: FootprintYearModel(year: year))
    }

    private var pages: [FootprintYearPage] { state.summary.map(FootprintYearPage.pages) ?? [] }
    private var index: Int { pages.firstIndex { $0.rawValue == page } ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            top
            if let summary = state.summary {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(pages) { item in
                            card(item, summary)
                                .containerRelativeFrame([.horizontal, .vertical])
                                .scrollTransition(axis: .horizontal) { [reduceMotion] content, phase in
                                    content
                                        .opacity(reduceMotion || phase.isIdentity ? 1 : 0.2)
                                        .scaleEffect(reduceMotion || phase.isIdentity ? 1 : 0.88)
                                }
                                .id(item.rawValue)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .id(summary.year)
                bottom
            } else {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(
            LinearGradient(
                colors: [FootprintPalette.night, Color(red: 0.231, green: 0.122, blue: 0.369)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .foregroundStyle(.white)
        .sensoryFeedback(.selection, trigger: page)
        .task { await state.load(model: model) }
        .sheet(item: $sharing) { FootprintShareSheet(content: $0) }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 660)
        #endif
    }

    // MARK: Frame

    private var top: some View {
        VStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(Array(pages.enumerated()), id: \.element) { offset, _ in
                    Capsule().fill(.white.opacity(offset <= index ? 0.95 : 0.25)).frame(height: 3)
                }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
            HStack {
                Button("Close") { dismiss() }
                    .accessibilityIdentifier("footprint-year-close")
                Spacer()
                Menu {
                    ForEach(choices.reversed(), id: \.self) { year in
                        Button(year) {
                            page = FootprintYearPage.cover.rawValue
                            Task { await state.choose(year) }
                        }
                    }
                } label: {
                    Label(state.year, systemImage: "chevron.up.chevron.down").font(.headline.weight(.black))
                }
                .menuStyle(.button)
                .accessibilityIdentifier("footprint-year-picker")
            }
            .buttonStyle(.plain)
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    private var choices: [String] { Set(state.years + [state.year]).sorted() }

    private var bottom: some View {
        HStack {
            step("chevron.left", "Previous card", id: "footprint-year-previous", to: index - 1)
            Spacer()
            Text("\(index + 1) of \(pages.count)")
                .font(.footnote).monospacedDigit().opacity(0.7)
                .accessibilityIdentifier("footprint-year-position")
            Spacer()
            step("chevron.right", "Next card", id: "footprint-year-next", to: index + 1)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    private func step(_ symbol: String, _ label: String, id: String, to target: Int) -> some View {
        Button {
            guard pages.indices.contains(target) else { return }
            withAnimation(reduceMotion ? nil : Motion.page) { page = pages[target].rawValue }
        } label: {
            Image(systemName: symbol)
                .font(.body.weight(.bold))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!pages.indices.contains(target))
        .opacity(pages.indices.contains(target) ? 1 : 0.3)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    // MARK: Cards

    @ViewBuilder
    private func card(_ item: FootprintYearPage, _ summary: FootprintYearSummary) -> some View {
        Group {
            switch item {
            case .cover: cover(summary)
            case .distance: distance(summary)
            case .days: days(summary)
            case .places: places(summary)
            case .new: newPlaces(summary)
            case .longest: longest(summary)
            case .farthest: farthest(summary)
            case .favorite: favorite(summary)
            case .month: month(summary)
            case .trips: trips(summary)
            case .map: yearMap(summary)
            case .share: closing(summary)
            case .empty: empty(summary)
            }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: 520, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("footprint-year-card-\(item.rawValue)")
    }

    /// Erased, so a card can return early with a different body.
    private func layout<Content: View>(
        _ kicker: String, _ value: String?, note: String? = nil, @ViewBuilder content: () -> Content = { EmptyView() }
    ) -> AnyView {
        AnyView(ViewThatFits(in: .vertical) {
            column(kicker, value, note: note, content: content())
            ScrollView { column(kicker, value, note: note, content: content()) }
        })
    }

    private func column<Content: View>(_ kicker: String, _ value: String?, note: String?, content: Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(kicker.uppercased())
                .font(.footnote.weight(.black)).kerning(1.5)
                .foregroundStyle(FootprintPalette.gold)
            if let value {
                Text(value)
                    .font(.system(size: 52, weight: .black))
                    .minimumScaleFactor(0.4).lineLimit(3)
                    .accessibilityIdentifier("footprint-year-value")
            }
            if let note {
                Text(note).font(.body).opacity(0.8).fixedSize(horizontal: false, vertical: true)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private func cover(_ summary: FootprintYearSummary) -> AnyView {
        var note = summary.dayCount == 1 ? "1 day with a footprint." : "\(summary.dayCount) days with a footprint."
        if summary.isFirstRecordedYear, let first = summary.firstDay {
            note += " Your footprint starts on \(date(first)), so this is a partial year."
        }
        if summary.isCurrentYear { note += " The year isn't over, so these are figures so far." }
        return layout("Your year in Footprint", summary.year, note: note) {
            Label("Swipe to begin", systemImage: "hand.draw").font(.footnote).opacity(0.7)
        }
    }

    private func distance(_ summary: FootprintYearSummary) -> AnyView {
        guard summary.distance > 0 else {
            return layout("Distance", "No distance", note: "Nothing this year followed a route. Photos say where you were, not how far you went.")
        }
        var note = "Recorded and imported routes only; gaps add nothing."
        if summary.movingDuration > 0 { note = "\(FootprintFormat.duration(summary.movingDuration)) on the move. " + note }
        if summary.photoOnlyDays > 0 {
            note += summary.photoOnlyDays == 1 ? " 1 day known only from photos is not counted." : " \(summary.photoOnlyDays) days known only from photos are not counted."
        }
        return layout("Distance travelled", FootprintFormat.distance(summary.distance), note: note) {
            if summary.distance >= 400_000 {
                Text("≈ \((summary.distance / 40_075_000).formatted(.number.precision(.fractionLength(2)))) × around the Earth")
                    .font(.headline)
            }
        }
    }

    private func days(_ summary: FootprintYearSummary) -> AnyView {
        let share = summary.daysElapsed > 0 ? Double(summary.dayCount) / Double(summary.daysElapsed) : 0
        return layout(
            "Days recorded", "\(summary.dayCount)",
            note: "of \(summary.daysElapsed) days \(summary.isCurrentYear ? "so far" : "in the year") — \(share.formatted(.percent.precision(.fractionLength(0))))."
        ) {
            ProgressView(value: min(share, 1)).tint(FootprintPalette.gold)
        }
    }

    private func places(_ summary: FootprintYearSummary) -> AnyView {
        let cities = summary.cities.count, countries = summary.countries.count
        let value = cities == 0 ? "—" : "\(cities) \(cities == 1 ? "city" : "cities")"
        let note = cities == 0
            ? lookupNote(summary) ?? "No city is known for this year's places."
            : "in \(countries) \(countries == 1 ? "country" : "countries"). Most days:"
        return layout("Where you were", value, note: note) {
            ForEach(summary.cities.prefix(5)) { city in
                row(city.name, city.days.count == 1 ? "1 day" : "\(city.days.count) days")
            }
            if cities > 0, let lookup = lookupNote(summary) { Text(lookup).font(.footnote).opacity(0.7) }
        }
    }

    private func newPlaces(_ summary: FootprintYearSummary) -> AnyView {
        let count = summary.newCities.count
        var note: String
        if summary.cities.isEmpty {
            note = lookupNote(summary) ?? "No city is known for this year's places."
        } else if summary.isFirstRecordedYear {
            note = "This is the first year on record, so every city counts as new."
        } else if count == 0 {
            note = "Familiar ground: every city this year appears in an earlier one."
        } else {
            note = "Not seen in any earlier year of your footprint."
        }
        if !summary.newCountries.isEmpty, !summary.isFirstRecordedYear {
            note += " New countries: \(summary.newCountries.joined(separator: ", "))."
        }
        return layout("New this year", summary.cities.isEmpty ? "—" : "\(count) new \(count == 1 ? "city" : "cities")", note: note) {
            ForEach(summary.newCities.prefix(8), id: \.self) { Text($0).font(.title3.weight(.bold)) }
            if count > 8 { Text("and \(count - 8) more").opacity(0.7) }
            if !summary.cities.isEmpty, let lookup = lookupNote(summary) { Text(lookup).font(.footnote).opacity(0.7) }
        }
    }

    private func lookupNote(_ summary: FootprintYearSummary) -> String? {
        guard summary.unnamedAreas > 0 else { return nil }
        return state.isLookingUp
            ? "Still looking up \(summary.unnamedAreas) \(summary.unnamedAreas == 1 ? "area" : "areas"); city counts may change."
            : "\(summary.unnamedAreas) \(summary.unnamedAreas == 1 ? "area has" : "areas have") no name yet, so city counts may be off. Names need a connection."
    }

    private func longest(_ summary: FootprintYearSummary) -> AnyView {
        guard let day = summary.longestDay else {
            return layout("Longest day", "—", note: "No day this year has a measured route.")
        }
        return layout(
            "Longest day", FootprintFormat.distance(day.distance),
            note: "\(date(day.date)) · \(day.places) \(day.places == 1 ? "place" : "places")"
        ) { openButton(day.date) }
    }

    private func farthest(_ summary: FootprintYearSummary) -> AnyView {
        guard summary.hasHome else {
            return layout("Farthest from home", "—", note: "Home isn't known yet. Name a place “Home”, or record three nights at one spot.")
        }
        guard let far = summary.farthest else {
            return layout("Farthest from home", "Close by", note: "Everywhere recorded this year was within 300 m of home.")
        }
        let place = [far.name, far.city].compactMap { $0 }.joined(separator: " · ")
        return layout(
            "Farthest from home", FootprintFormat.distance(far.distance),
            note: (place.isEmpty ? "" : place + "\n") + "\(date(far.date)) · in a straight line"
        ) { openButton(far.date) }
    }

    private func favorite(_ summary: FootprintYearSummary) -> AnyView {
        guard let spot = summary.mostVisited else {
            return layout("Most visited", "—", note: "No place other than home was visited on two different days.")
        }
        return layout(
            summary.hasHome ? "Most visited, home aside" : "Most visited",
            spot.name ?? spot.city ?? "Unnamed place",
            note: "\(spot.days) days · \(FootprintFormat.duration(spot.time)) there" + (spot.name != nil ? spot.city.map { " · " + $0 } ?? "" : "")
        )
    }

    private func month(_ summary: FootprintYearSummary) -> AnyView {
        let byDistance = summary.distance > 0
        let busiest = summary.busiestMonth
        let symbols = Calendar.current.shortMonthSymbols
        let name = busiest.map { Calendar.current.monthSymbols[$0.month - 1] } ?? "—"
        let note = busiest.map { month in
            byDistance
                ? "\(FootprintFormat.distance(month.distance)) over \(month.days) \(month.days == 1 ? "day" : "days")."
                : "\(month.days) \(month.days == 1 ? "day" : "days") recorded."
        }
        return layout("Busiest month", name, note: note) {
            Chart(summary.months) { item in
                BarMark(
                    x: .value("Month", symbols[item.month - 1]),
                    y: .value(byDistance ? "Distance" : "Days", byDistance ? item.distance / 1000 : Double(item.days))
                )
                .foregroundStyle(item.month == busiest?.month ? FootprintPalette.gold : Color.white.opacity(0.35))
                .cornerRadius(4)
            }
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks { value in
                    AxisValueLabel {
                        if let text = value.as(String.self) {
                            Text(String(text.prefix(1))).foregroundStyle(.white.opacity(0.7))
                        }
                    }
                }
            }
            .frame(height: 170)
            .accessibilityIdentifier("footprint-year-months")
            Text(byDistance ? "Distance by month" : "Days recorded by month").font(.footnote).opacity(0.7)
        }
    }

    private func trips(_ summary: FootprintYearSummary) -> AnyView {
        guard let first = summary.firstTrip, let last = summary.lastTrip else {
            let span = [summary.firstDay, summary.lastDay].compactMap { $0.map(date) }
            return layout(
                "First and last", "No routes",
                note: span.count == 2 ? "No route was measured. The year's days run from \(span[0]) to \(span[1])." : nil
            )
        }
        return layout(
            "First and last trip", summary.tripCount == 1 ? "1 trip" : "\(summary.tripCount.formatted()) trips"
        ) {
            tripRow(summary.tripCount == 1 ? "The only one" : "First", first)
            if summary.tripCount > 1 { tripRow(summary.isCurrentYear ? "Latest" : "Last", last) }
        }
    }

    private func tripRow(_ title: String, _ trip: FootprintYearSummary.Trip) -> some View {
        Button { open(trip.date) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title.uppercased()).font(.caption.weight(.black)).opacity(0.7)
                Text(date(trip.date)).font(.title3.weight(.bold))
                Text("\(trip.mode == .unknown ? "Trip" : trip.mode.title) · \(FootprintFormat.distance(trip.distance)) · \(FootprintFormat.time(trip.start, zone: TimeZone(identifier: trip.timeZone) ?? .current))")
                    .font(.subheadline).opacity(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    private func yearMap(_ summary: FootprintYearSummary) -> AnyView {
        layout("Your \(summary.year) on a map", nil, note: summary.lines.isEmpty ? "No measured routes, so only places are marked." : nil) {
            FootprintYearMap(summary: summary, isShown: page == FootprintYearPage.map.rawValue)
        }
    }

    private func closing(_ summary: FootprintYearSummary) -> AnyView {
        layout("That was \(summary.year)", summary.isCurrentYear ? "So far, so good" : "A year in places") {
            row("Days recorded", "\(summary.dayCount)")
            if summary.distance > 0 { row("Distance", FootprintFormat.distance(summary.distance)) }
            if !summary.cities.isEmpty {
                row("Cities", "\(summary.cities.count)")
                row("Countries", "\(summary.countries.count)")
            }
            Button { sharing = shareContent(summary) } label: {
                Label("Share This Year", systemImage: "square.and.arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(FootprintPalette.night)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("footprint-year-share")
        }
    }

    private func shareContent(_ summary: FootprintYearSummary) -> FootprintShareContent {
        var stats = [FootprintStat(summary.dayCount == 1 ? "day" : "days", "\(summary.dayCount)")]
        if summary.distance > 0 { stats.append(.init("distance", FootprintFormat.distance(summary.distance))) }
        if !summary.cities.isEmpty {
            stats.append(.init(summary.cities.count == 1 ? "city" : "cities", "\(summary.cities.count)"))
        }
        return FootprintShareContent(title: "Your \(summary.year) in places", lines: summary.lines, stats: stats)
    }

    private func empty(_ summary: FootprintYearSummary) -> AnyView {
        layout(
            summary.year, "Nothing yet",
            note: state.years.isEmpty
                ? "No footprint is saved. Turn on recording, or import photos or a track, and the year fills in."
                : "No footprint is saved for \(summary.year). Choose another year above."
        )
    }

    // MARK: Pieces

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline).lineLimit(1)
            Spacer(minLength: 8)
            Text(value).font(.headline.weight(.black)).monospacedDigit()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func openButton(_ day: String) -> some View {
        Button { open(day) } label: {
            Label("Open This Day", systemImage: "arrow.right.circle")
                .font(.subheadline.weight(.bold))
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("footprint-year-open-day")
    }

    private func open(_ day: String) {
        openDay(day)
        dismiss()
    }

    private func date(_ day: String) -> String {
        guard let start = FootprintCalendar.interval(ofDay: day, in: .current)?.start else { return day }
        return start.formatted(.dateTime.month(.wide).day().year())
    }
}

/// The whole year's routes on one still map, drawn in when the card arrives.
private struct FootprintYearMap: View {
    var summary: FootprintYearSummary
    var isShown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var picture: FootprintTrackPicture?
    @State private var drawn = 0.0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let picture {
                    FootprintTrackPictureView(picture: picture, drawn: drawn)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .task(id: "\(Int(geometry.size.width))|\(summary.lines.count)|\(summary.places.count)") {
                picture = await FootprintTrackPicture.make(
                    lines: summary.lines, dots: summary.places,
                    size: geometry.size, scale: displayScale, showsMap: true
                )
                draw()
            }
        }
        .frame(height: 360)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .onChange(of: isShown) { draw() }
        .accessibilityElement()
        .accessibilityLabel("Map of \(summary.year): \(summary.tripCount) routes and \(summary.places.count) places")
        .accessibilityIdentifier("footprint-year-map")
    }

    private func draw() {
        guard isShown else { return }
        if reduceMotion {
            drawn = 1
        } else {
            drawn = 0
            withAnimation(Motion.drawLong) { drawn = 1 }
        }
    }
}
