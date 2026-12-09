import LocalJournalCore
import SwiftUI

/// One plan: the map behind, and over it a sheet with the summary, each day
/// and the places still waiting for one.
struct TripDetailView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    var tripID: String
    var connectAI: () -> Void

    @State private var library = TripLibrary.shared
    @State private var network = TripNetwork.shared
    @State private var tab = Tab.summary
    @State private var didChooseTab = false
    @State private var isExpanded = false
    @State private var showsRoute = true
    @State private var collapsed = Set<Section>()
    @State private var showsAllDays = false

    @State private var isSelecting = false
    @State private var selection = Set<String>()
    @State private var transfer: Transfer?
    @State private var undo: Undo?

    @State private var addingTo: Section?
    @State private var editing: TripStop?
    @State private var remarking: Remark?
    @State private var remarkText = ""
    @State private var leg: LegSelection?
    @State private var optimising: DaySlot?
    @State private var showingForm = false
    @State private var importing = false
    @State private var asking = false
    @State private var confirmingDelete = false

    @State private var layer = TripLayer.both
    @State private var footprint = TripFootprints.Reading()
    @State private var addedCount = 0

    private enum Tab: Hashable {
        case summary
        case day(Int)
        case ideas

        var day: Int? { if case let .day(index) = self { index } else { nil } }
    }

    /// A day of the plan, or the ideas.
    private enum Section: Hashable, Identifiable {
        case day(Int)
        case ideas

        var id: Self { self }
        var day: Int? { if case let .day(index) = self { index } else { nil } }
    }

    private struct DaySlot: Identifiable { var id: Int }

    private struct LegSelection: Identifiable {
        var id: String
        var day: Int
    }

    private enum Remark: Equatable {
        case day(String)
        case stop(String)
    }

    private enum Transfer: String, Identifiable {
        case move, copy
        var id: String { rawValue }
    }

    private struct Undo: Identifiable {
        var id = UUID()
        var message: String
        var before: Trip
    }

    private enum Row: Identifiable {
        case header(Section)
        case stop(TripStop, Section, number: Int?)
        case leg(TripLeg)
        case unplanned(FootprintStay, day: Int, zone: String)
        case add(Section)
        case gap

        var id: String {
            switch self {
            case let .header(section): "header-\(section)"
            case let .stop(stop, _, _): stop.id
            case let .leg(leg): "leg-\(leg.id)"
            case let .unplanned(stay, day, _): "unplanned-\(day)-\(stay.id)"
            case let .add(section): "add-\(section)"
            case .gap: "gap"
            }
        }
    }

    private static let categoryColor = Color(red: 0.62, green: 0.44, blue: 0)

    var body: some View {
        Group {
            if let trip = library.trip(tripID) {
                screen(trip)
            } else {
                ContentUnavailableView("Trip not found", systemImage: "suitcase")
            }
        }
        .tripInlineTitle()
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    /// The tab as it can be shown: a day that is gone falls back.
    private func shownTab(_ trip: Trip) -> Tab {
        if let index = tab.day, !trip.days.indices.contains(index) {
            return trip.days.isEmpty ? .ideas : .day(trip.days.count - 1)
        }
        return tab
    }

    /// Once the dates have begun, and only while location screens are on.
    private func actuals(_ trip: Trip) -> TripActuals? {
        guard model.isLocationSurfacesEnabled else { return nil }
        switch trip.status(today: TripLibrary.today) {
        case .active, .finished:
            return TripActuals.make(trip: trip, footprints: footprint.days, today: TripLibrary.today)
        case .undated, .upcoming:
            return nil
        }
    }

    private var footprintRevision: Int {
        #if os(iOS)
        FootprintLive.shared.revision
        #else
        0
        #endif
    }

    // MARK: Screen

    private func screen(_ trip: Trip) -> some View {
        let actuals = actuals(trip)
        let current = shownTab(trip)
        let legKey = trip.days.indices.flatMap { trip.legs(ofDay: $0) }
            .map { $0.id + $0.mode.rawValue }.joined()
        return GeometryReader { geometry in
            let top = isExpanded || isSelecting ? 64 : max(200, geometry.size.height * 0.38)
            ZStack(alignment: .top) {
                TripMapView(
                    trip: trip, day: current.day, actuals: actuals, layer: layer, showsRoute: showsRoute,
                    ideas: current == .ideas || trip.stops.isEmpty ? trip.toPlan : [],
                    insets: EdgeInsets(top: actuals == nil ? 56 : 100, leading: 0, bottom: 28, trailing: 0)
                )
                .frame(height: top + 24)
                mapControls(trip, comparing: actuals != nil)
                sheet(trip, tab: current, actuals: actuals)
                    .frame(height: max(0, geometry.size.height - top))
                    .offset(y: top)
            }
            .animation(Motion.page, value: top)
        }
        .background(Color.white)
        .foregroundStyle(FootprintPalette.ink)
        .sensoryFeedback(.impact(weight: .light), trigger: addedCount)
        .onAppear { chooseFirstTab(trip) }
        // Follows the footprint as new fixes rebuild today.
        .task(id: "\(trip.startDate ?? "")|\(trip.days.count)|\(footprintRevision)|\(scenePhase == .active)") {
            guard scenePhase == .active else { return }
            footprint = await TripFootprints.read(trip, rootURL: model.store.rootURL)
        }
        .task(id: "\(legKey)|\(network.isOffline)") {
            await TripRouteStore.shared.fetch(trip)
        }
        .task(id: undo?.id) {
            guard undo != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { undo = nil }
        }
        .sheet(item: $addingTo) { section in
            TripPlaceSearchView(
                trip: trip, title: section.day.map { "Add to Day \($0 + 1)" } ?? "Add to Ideas"
            ) { stop in add(stop, to: section) }
            .tripSheetSize()
        }
        .sheet(item: $editing) { stop in
            TripStopSheet(trip: trip, stop: stop).tripSheetSize()
        }
        .sheet(item: $leg) { selected in
            TripLegSheet(tripID: trip.id, day: selected.day, legID: selected.id)
                .presentationDetents([.height(560), .large])
                .tripSheetSize(width: 420, height: 560)
        }
        .sheet(item: $transfer) { kind in
            transferSheet(trip, transfer: kind)
                .presentationDetents([.height(220), .medium])
                .tripSheetSize(width: 420, height: 240)
        }
        .modifier(TripPlanDialogs(
            trip: trip, optimisingDay: Binding(get: { optimising?.id }, set: { optimising = $0.map(DaySlot.init) }),
            showingForm: $showingForm, importing: $importing, confirmingDelete: $confirmingDelete,
            isRemarking: Binding(get: { remarking != nil }, set: { if !$0 { remarking = nil } }),
            asking: $asking, remarkText: $remarkText, saveRemark: saveRemark,
            optimised: { undo = Undo(message: "Route reordered", before: $0) },
            delete: {
                Task {
                    await library.delete(tripID)
                    dismiss()
                }
            }
        ))
    }

    private func chooseFirstTab(_ trip: Trip) {
        guard !didChooseTab else { return }
        didChooseTab = true
        if case let .active(index) = trip.status(today: TripLibrary.today) {
            tab = .day(index)
        } else if trip.days.isEmpty || (trip.stops.isEmpty && !trip.toPlan.isEmpty) {
            tab = .ideas
        } else {
            tab = .day(0)
        }
    }

    private func mapControls(_ trip: Trip, comparing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { dismiss() } label: { roundLabel("chevron.left") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("trip-back")
                Spacer()
                Button { showsRoute.toggle() } label: { roundLabel(showsRoute ? "eye" : "eye.slash") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showsRoute ? "Hide route" : "Show route")
                    .accessibilityIdentifier("trip-route-toggle")
                Menu {
                    Button("Edit trip", systemImage: "pencil") { showingForm = true }
                    Button("Import a guide", systemImage: "doc.text.magnifyingglass") { importing = true }
                    Button("Delete trip", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                } label: {
                    roundLabel("gearshape")
                }
                .disabled(!model.canMutateJournal)
                .accessibilityLabel("Trip settings")
                .accessibilityIdentifier("trip-menu")
            }
            if comparing {
                SlidingSegments(
                    items: TripLayer.allCases.map { ($0, $0.title, "trip-layer-\($0.rawValue)") },
                    selection: layer, onDark: true
                ) { layer = $0 }
                .frame(width: 220)
                .background(FootprintPalette.night.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private func roundLabel(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.bold))
            .foregroundStyle(FootprintPalette.ink)
            .frame(width: 40, height: 40)
            .background(.white, in: Circle())
            .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
    }

    // MARK: Sheet

    private func sheet(_ trip: Trip, tab current: Tab, actuals: TripActuals?) -> some View {
        VStack(spacing: 0) {
            handle
            if isSelecting {
                selectionHeader
            } else if !isExpanded {
                titleBlock(trip)
            }
            tabs(trip, current: current)
            if network.isOffline {
                Label("Offline. The plan stays readable; search and directions wait.", systemImage: "wifi.slash")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(FootprintPalette.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .accessibilityIdentifier("trip-offline-note")
            }
            if current == .summary {
                summary(trip, actuals: actuals)
            } else {
                if let actuals, let day = current.day { comparison(trip, day: day, actuals: actuals) }
                placeList(trip, tab: current, actuals: isSelecting || layer == .plan ? nil : actuals)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26)
                .fill(.white)
                .shadow(color: .black.opacity(0.12), radius: 8, y: -2)
        )
        .overlay(alignment: .bottom) { bottomBar(trip) }
    }

    private var handle: some View {
        Capsule()
            .fill(Color(red: 0.835, green: 0.847, blue: 0.898))
            .frame(width: 38, height: 5)
            .frame(maxWidth: .infinity, minHeight: 24)
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.toggle() }
            .gesture(DragGesture(minimumDistance: 12).onEnded { value in
                isExpanded = value.translation.height < 0
            })
            .accessibilityElement()
            .accessibilityLabel(isExpanded ? "Show more map" : "Show more of the plan")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { isExpanded.toggle() }
            .accessibilityIdentifier("trip-handle")
    }

    private func titleBlock(_ trip: Trip) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(trip.title)
                .font(.title2.weight(.black))
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("trip-title")
            Button {
                showingForm = true
            } label: {
                Label(trip.startDate == nil ? "Tap to add dates" : trip.dateLine, systemImage: "calendar")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(FootprintPalette.secondary)
                    .frame(minHeight: 28)
            }
            .buttonStyle(.plain)
            .disabled(!model.canMutateJournal)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 2)
    }

    private var selectionHeader: some View {
        HStack {
            Text(selection.isEmpty ? "Select places" : selection.count == 1 ? "1 selected" : "\(selection.count) selected")
                .font(.title3.weight(.black))
                .accessibilityIdentifier("trip-selection-title")
            Spacer()
            Button("Done") {
                isSelecting = false
                selection = []
            }
            .buttonStyle(TripPillButtonStyle())
            .accessibilityIdentifier("trip-select-done")
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func tabs(_ trip: Trip, current: Tab) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 18) {
                tabButton("Summary", .summary, current, id: "trip-tab-summary")
                ForEach(trip.days.indices, id: \.self) { index in
                    let isToday = trip.status(today: TripLibrary.today) == .active(dayIndex: index)
                    tabButton(
                        isToday ? "Day \(index + 1) · Today" : "Day \(index + 1)", .day(index), current,
                        id: "trip-day-\(index + 1)"
                    )
                }
                tabButton(
                    trip.toPlan.isEmpty ? "Ideas" : "Ideas · \(trip.toPlan.count)", .ideas, current,
                    id: "trip-day-pool"
                )
                Button {
                    let next = trip.days.count
                    Task {
                        await library.update(tripID) { $0.addDay() }
                        tab = .day(next)
                    }
                } label: {
                    Image(systemName: "plus").font(.body.weight(.bold))
                        .foregroundStyle(FootprintPalette.secondary)
                        .frame(width: 36, height: 40)
                }
                .buttonStyle(.plain)
                .disabled(trip.days.count >= Trip.maxDays || !model.canMutateJournal)
                .accessibilityLabel("Add a day")
                .accessibilityIdentifier("trip-add-day")
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .overlay(alignment: .bottom) { Color.black.opacity(0.07).frame(height: 1) }
        .sensoryFeedback(.selection, trigger: current)
    }

    private func tabButton(_ title: String, _ value: Tab, _ current: Tab, id: String) -> some View {
        let isSelected = value == current
        return Button {
            withAnimation(Motion.snap) { tab = value }
        } label: {
            VStack(spacing: 5) {
                Text(title)
                    .font(.footnote.weight(isSelected ? .black : .bold))
                    .foregroundStyle(isSelected ? FootprintPalette.ink : Color(white: 0.52))
                Capsule().fill(isSelected ? TripPalette.violet : .clear).frame(width: 20, height: 3)
            }
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Summary

    private func summary(_ trip: Trip, actuals: TripActuals?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Overview").font(.subheadline.weight(.black))
                        .accessibilityIdentifier("trip-overview")
                    if trip.days.isEmpty {
                        Text("No days yet. Add one with + and move ideas onto it.")
                            .font(.footnote).foregroundStyle(FootprintPalette.secondary)
                    }
                    ForEach(0..<(showsAllDays ? trip.days.count : min(3, trip.days.count)), id: \.self) { index in
                        overviewDay(trip, index: index)
                    }
                    if !trip.days.isEmpty {
                        Button(showsAllDays ? "Show less" : "Expand all", systemImage: showsAllDays ? "chevron.up" : "chevron.down") {
                            showsAllDays.toggle()
                        }
                        .font(.footnote.weight(.bold))
                        .tint(TripPalette.violet)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 18))
                if let actuals {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Plan against footprint").font(.subheadline.weight(.black))
                        Text(comparisonText(trip, day: nil, actuals: actuals))
                            .font(.footnote).foregroundStyle(FootprintPalette.noteText)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(FootprintPalette.noteBackground, in: RoundedRectangle(cornerRadius: 18))
                }
                Button {
                    tab = .ideas
                } label: {
                    HStack {
                        Text("Ideas · \(trip.toPlan.count)").font(.subheadline.weight(.black))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.black))
                    }
                    .padding(16)
                    .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 18))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            .padding(.bottom, 80)
        }
    }

    private func overviewDay(_ trip: Trip, index: Int) -> some View {
        let day = trip.days[index]
        var areas: [String] = []
        for area in day.stops.compactMap(\.area) where !areas.contains(area) { areas.append(area) }
        return Button {
            tab = .day(index)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(TripPalette.color(day: index)).frame(width: 8, height: 8)
                    Text("Day \(index + 1)").font(.headline.weight(.black))
                    if let date = trip.dayDateLine(index) {
                        Text(date).font(.caption).foregroundStyle(FootprintPalette.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.black))
                        .foregroundStyle(Color(white: 0.7))
                }
                if !areas.isEmpty {
                    Text(areas.joined(separator: " – ")).font(.caption).foregroundStyle(Color(white: 0.52))
                }
                Text(day.stops.isEmpty ? "Nothing planned yet." : day.stops.map(\.title).joined(separator: " → "))
                    .font(.footnote)
                    .foregroundStyle(FootprintPalette.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(showsAllDays ? nil : 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("trip-overview-day")
    }

    // MARK: Places

    private func comparisonText(_ trip: Trip, day: Int?, actuals: TripActuals) -> String {
        let stops = day.map { trip.days[$0].stops } ?? trip.stops
        let extra = actuals.days.filter { day == nil || $0.index == day }.reduce(0) { $0 + $1.unplanned.count }
        var text = "\(actuals.visitedCount(of: stops)) of \(stops.count) planned visited"
        if extra > 0 { text += extra == 1 ? " · 1 extra stop" : " · \(extra) extra stops" }
        if footprint.isWaiting { text += " · waiting for iCloud" }
        return text
    }

    private func comparison(_ trip: Trip, day: Int, actuals: TripActuals) -> some View {
        Text(comparisonText(trip, day: day, actuals: actuals))
            .font(.footnote)
            .foregroundStyle(FootprintPalette.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .accessibilityIdentifier("trip-actual-summary")
    }

    /// `actuals` is nil while only the plan is shown.
    private func rows(_ trip: Trip, tab current: Tab, actuals: TripActuals?) -> [Row] {
        var rows: [Row] = []
        if let index = current.day {
            rows.append(.header(.day(index)))
            if !collapsed.contains(.day(index)) {
                rows += dayRows(trip, index: index, actuals: actuals)
                if actuals == nil || layer != .actual { rows.append(.add(.day(index))) }
            }
            if actuals != nil, layer == .actual { return rows }
            rows.append(.gap)
        }
        rows.append(.header(.ideas))
        if !collapsed.contains(.ideas) {
            rows += trip.toPlan.map { .stop($0, .ideas, number: nil) }
            rows.append(.add(.ideas))
        }
        return rows
    }

    private func dayRows(_ trip: Trip, index: Int, actuals: TripActuals?) -> [Row] {
        let stops = trip.days[index].stops
        let planned = stops.enumerated().map { Row.stop($0.element, .day(index), number: $0.offset + 1) }
        guard let actuals else {
            let legs = TripRouteStore.shared.legs(of: trip, day: index)
            return zip(stops, planned).flatMap { stop, row -> [Row] in
                // The way here comes before the stop; a booked journey after it.
                let before = legs.filter { $0.plan.toStopID == stop.id && !$0.plan.isBooked }.map { Row.leg($0) }
                let after = legs.filter { $0.plan.isBooked && $0.plan.fromStopID == stop.id }.map { Row.leg($0) }
                return before + [row] + after
            }
        }
        var rows = planned
        let extra = actuals.day(index)
        let arrival = { (row: Row) -> Date? in
            switch row {
            case let .stop(stop, _, _):
                if case let .visited(stay) = actuals.state(of: stop.id) { return stay.arrival }
                return nil
            case let .unplanned(stay, _, _): return stay.arrival
            default: return nil
            }
        }
        for stay in extra?.unplanned ?? [] {
            let row = Row.unplanned(stay, day: index, zone: extra?.timeZone ?? "")
            let after = rows.lastIndex { arrival($0).map { $0 <= stay.arrival } ?? false }
            rows.insert(row, at: after.map { $0 + 1 } ?? 0)
        }
        if layer == .actual {
            rows = rows.filter { arrival($0) != nil }.sorted { arrival($0)! < arrival($1)! }
        }
        return rows
    }

    private func placeList(_ trip: Trip, tab current: Tab, actuals: TripActuals?) -> some View {
        let rows = rows(trip, tab: current, actuals: actuals)
        return List {
            ForEach(rows) { row in
                rowView(row, trip: trip, actuals: actuals)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(Color.white)
                    .moveDisabled(!isMovable(row))
                    .deleteDisabled(true)
            }
            .onMove { source, destination in drag(rows, from: source, to: destination) }
            Color.clear.frame(height: 76).listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        #if os(iOS)
        .environment(\.editMode, .constant(isSelecting ? .active : .inactive))
        #endif
    }

    private func isMovable(_ row: Row) -> Bool {
        if case .stop = row { return isSelecting }
        return false
    }

    @ViewBuilder
    private func rowView(_ row: Row, trip: Trip, actuals: TripActuals?) -> some View {
        switch row {
        case let .header(section):
            header(trip, section: section)
        case let .stop(stop, section, number):
            stopRow(trip, stop: stop, section: section, number: number, actuals: actuals)
        case let .leg(item):
            legRow(item)
        case let .unplanned(stay, day, zone):
            unplannedRow(stay, day: day, zone: zone)
        case let .add(section):
            addRow(trip, section: section)
        case .gap:
            FootprintPalette.card.frame(height: 8).padding(.horizontal, -16)
        }
    }

    private func header(_ trip: Trip, section: Section) -> some View {
        HStack(spacing: 8) {
            if let index = section.day, trip.days.indices.contains(index) {
                Text("Day \(index + 1)").font(.title3.weight(.black))
                Button {
                    remarkText = trip.days[index].title
                    remarking = .day(trip.days[index].id)
                } label: {
                    Text(trip.days[index].title.isEmpty ? "Add remarks" : trip.days[index].title)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(trip.days[index].title.isEmpty ? Color(white: 0.62) : FootprintPalette.secondary)
                        .lineLimit(1)
                        .frame(minHeight: 32)
                }
                .buttonStyle(.borderless)
                .disabled(!model.canMutateJournal)
                Spacer(minLength: 4)
                if isSelecting {
                    Button {
                        optimising = DaySlot(id: index)
                    } label: {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                            .font(.body.weight(.bold))
                            .foregroundStyle(TripPalette.violet)
                            .frame(width: 36, height: 32)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Optimise Day \(index + 1)")
                    .accessibilityIdentifier("trip-optimise-\(index + 1)")
                } else {
                    Menu {
                        Button("Optimise route", systemImage: "wand.and.stars") { optimising = DaySlot(id: index) }
                        Button("Delete day", systemImage: "trash", role: .destructive) { deleteDay(trip, index: index) }
                        if !trip.days[index].stops.isEmpty { Text("Its places wait in Ideas.") }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 32, height: 32)
                    }
                    .disabled(!model.canMutateJournal)
                    .accessibilityLabel("Day \(index + 1) options")
                    .accessibilityIdentifier("trip-day-menu-\(index + 1)")
                }
            } else {
                Text("Ideas").font(.title3.weight(.black))
                Spacer(minLength: 4)
            }
            Button {
                withAnimation(Motion.snap) {
                    if collapsed.remove(section) == nil { collapsed.insert(section) }
                }
            } label: {
                Image(systemName: collapsed.contains(section) ? "chevron.down" : "chevron.up")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(Color(white: 0.55))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(collapsed.contains(section) ? "Expand" : "Collapse")
        }
        .padding(.top, 4)
    }

    private func open(_ stop: TripStop) {
        guard model.canMutateJournal else { return }
        if isSelecting {
            if selection.remove(stop.id) == nil { selection.insert(stop.id) }
        } else {
            editing = stop
        }
    }

    private func stopRow(
        _ trip: Trip, stop: TripStop, section: Section, number: Int?, actuals: TripActuals?
    ) -> some View {
        let state = section == .ideas ? nil : actuals?.state(of: stop.id)
        let isChosen = selection.contains(stop.id)
        let zone = section.day.flatMap { actuals?.day($0)?.timeZone }
        let detail = state.map { stateLine($0, stop: stop, zone: zone) } ?? stop.scheduleLine
        let title = number.map { "\($0). \(stop.title)" } ?? stop.title
        return VStack(alignment: .leading, spacing: 4) {
            Button { open(stop) } label: {
                HStack(alignment: .top, spacing: 12) {
                    if isSelecting {
                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isChosen ? TripPalette.violet : Color(white: 0.72))
                            .frame(width: 24, height: 40)
                    }
                    TripPlaceTile(stop: stop, size: isSelecting ? 40 : 52)
                        .overlay(alignment: .bottomTrailing) {
                            if let state { TripStateBadge(state: state, size: 20).background(.white, in: Circle()) }
                        }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(stop.categoryTitle)
                            .font(.caption2.weight(.black))
                            .foregroundStyle(Self.categoryColor)
                        Text(title)
                            .font(.subheadline.weight(.black))
                            .strikethrough(state == .skipped)
                            .foregroundStyle(state == .skipped ? Color(white: 0.52) : FootprintPalette.ink)
                            .multilineTextAlignment(.leading)
                        if !detail.isEmpty {
                            Text(detail).font(.caption).foregroundStyle(FootprintPalette.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        if stop.coordinate == nil {
                            Text("Not on the map").font(.caption2.weight(.black))
                                .foregroundStyle(FootprintPalette.noteText)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(stop.title)
            .accessibilityValue(isSelecting ? (isChosen ? "Selected" : "Not selected") : "")
            .accessibilityIdentifier(section == .ideas ? "trip-pool-stop" : "trip-stop")
            if !isSelecting, state == nil {
                Button {
                    remarkText = stop.notes
                    remarking = .stop(stop.id)
                } label: {
                    Label(stop.notes.isEmpty ? "Remark" : stop.notes, systemImage: "pencil")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color(white: 0.5))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(FootprintPalette.card, in: Capsule())
                }
                .buttonStyle(.borderless)
                .disabled(!model.canMutateJournal)
                .padding(.leading, 64)
                .accessibilityIdentifier("trip-remark")
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            if !isSelecting {
                ForEach(trip.days.indices.filter { Section.day($0) != section }, id: \.self) { target in
                    Button("Move to Day \(target + 1)") { move([stop.id], to: target, trip: trip) }
                }
                if section != .ideas {
                    Button("Move to Ideas", systemImage: "tray") { move([stop.id], to: nil, trip: trip) }
                }
                Button("Delete", systemImage: "trash", role: .destructive) { delete([stop.id], trip: trip) }
            }
        }
    }

    private func legRow(_ item: TripLeg) -> some View {
        Button {
            leg = LegSelection(id: item.plan.id, day: item.day)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: item.plan.mode.symbol)
                Text(item.summary).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption2.weight(.black))
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Color(red: 0.42, green: 0.47, blue: 0.6))
            .padding(.leading, isSelecting ? 76 : 64)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("\(item.plan.mode.title), \(item.summary)")
        .accessibilityIdentifier("trip-leg")
    }

    private func addRow(_ trip: Trip, section: Section) -> some View {
        Button {
            addingTo = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus")
                Text(trip.room == 0 ? "\(Trip.maxPlaces) places is the most a trip holds" : "Add")
                Spacer()
            }
            .font(.footnote.weight(.bold))
            .foregroundStyle(Color(white: 0.5))
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .overlay(Capsule().stroke(Color(white: 0.84), style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
            .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
        .disabled(trip.room == 0 || !model.canMutateJournal)
        .accessibilityLabel(section.day.map { "Add to Day \($0 + 1)" } ?? "Add to Ideas")
        .accessibilityIdentifier(section.day.map { "trip-add-place-\($0 + 1)" } ?? "trip-add-pool")
    }

    private func stateLine(_ state: TripActuals.StopState, stop: TripStop, zone: String?) -> String {
        let planned = stop.time.isEmpty ? "Planned" : "Planned \(stop.time)"
        switch state {
        case let .visited(stay):
            return "\(planned) · arrived \(clock(stay.arrival, zone: zone)), stayed \(FootprintFormat.duration(stay.duration))"
        case .skipped: return "\(planned) · skipped"
        case .next: return "Next · \(planned.lowercased())"
        case .planned: return planned
        }
    }

    private func clock(_ date: Date, zone: String?) -> String {
        var style = Date.FormatStyle.dateTime.hour().minute()
        style.timeZone = zone.flatMap { TimeZone(identifier: $0) } ?? .current
        return date.formatted(style)
    }

    private func name(of stay: FootprintStay, zone: String) -> String {
        FootprintPlaceNames.title(for: stay, in: model.locationNames) ?? "Stop at \(clock(stay.arrival, zone: zone))"
    }

    private func unplannedRow(_ stay: FootprintStay, day: Int, zone: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "plus")
                .font(.body.weight(.black))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(Trail.colors[1], in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name(of: stay, zone: zone)).font(.subheadline.weight(.black))
                Text("Not in plan · arrived \(clock(stay.arrival, zone: zone)), stayed \(FootprintFormat.duration(stay.duration))")
                    .font(.caption)
                    .foregroundStyle(FootprintPalette.secondary)
            }
            Spacer(minLength: 4)
            Button("Add to trip") { addToTrip(stay, day: day, zone: zone) }
                .font(.caption.weight(.black))
                .foregroundStyle(FootprintPalette.noteText)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(FootprintPalette.noteBackground, in: RoundedRectangle(cornerRadius: 10))
                .buttonStyle(.borderless)
                .disabled(!model.canMutateJournal)
                .accessibilityIdentifier("trip-add-unplanned")
        }
        .padding(.vertical, 4)
    }

    // MARK: Bottom bar

    private func bottomBar(_ trip: Trip) -> some View {
        VStack(spacing: 8) {
            if let undo {
                HStack {
                    Label(undo.message, systemImage: "checkmark.circle.fill")
                    Spacer()
                    Button("Undo") { revert(undo) }
                        .fontWeight(.black)
                        .tint(Color(red: 0.62, green: 0.82, blue: 1))
                        .accessibilityIdentifier("trip-undo")
                }
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(Color(white: 0.28), in: RoundedRectangle(cornerRadius: 16))
            }
            HStack(spacing: 8) {
                Spacer()
                if isSelecting {
                    if !selection.isEmpty {
                        pill("Move", filled: true, id: "trip-select-move") { transfer = .move }
                        pill("Copy", id: "trip-select-copy") { transfer = .copy }
                        pill("Delete", destructive: true, id: "trip-select-delete") {
                            delete(Array(selection), trip: trip)
                            selection = []
                        }
                    }
                } else {
                    Button { asking = true } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles").foregroundStyle(Trail.colors[2])
                            Text("Ask anything…").foregroundStyle(Color(white: 0.52))
                            Spacer(minLength: 0)
                        }
                        .font(.footnote.weight(.bold))
                        .padding(.horizontal, 16)
                        .frame(maxWidth: 220, minHeight: 48)
                        .background(.white, in: Capsule())
                        .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("trip-ask")
                    pill("Edit", symbol: "checklist", id: "trip-edit") { isSelecting = true }
                    Menu {
                        Button("Add a place", systemImage: "mappin.and.ellipse") {
                            addingTo = shownTab(trip).day.map { .day($0) } ?? .ideas
                        }
                        Button("Add a day", systemImage: "calendar.badge.plus") {
                            Task { await library.update(tripID) { $0.addDay() } }
                        }
                        .disabled(trip.days.count >= Trip.maxDays)
                        Button("Import a guide", systemImage: "doc.text.magnifyingglass") { importing = true }
                    } label: {
                        Image(systemName: "plus")
                            .font(.title3.weight(.black))
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .background(FootprintPalette.night, in: Circle())
                    }
                    .accessibilityLabel("Add")
                    .accessibilityIdentifier("trip-fab")
                }
            }
            .disabled(!model.canMutateJournal)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func pill(
        _ title: String, symbol: String? = nil, filled: Bool = false, destructive: Bool = false,
        id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.footnote.weight(.black))
            .foregroundStyle(filled ? .white : destructive ? Color.red : FootprintPalette.ink)
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background(filled ? FootprintPalette.night : .white, in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func transferSheet(_ trip: Trip, transfer kind: Transfer) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(kind == .move ? "Select a day to move to" : "Select a day to copy to")
                    .font(.headline.weight(.black))
                Spacer()
                Button("Close", systemImage: "xmark") { transfer = nil }.labelStyle(.iconOnly)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 10)], spacing: 10) {
                    ForEach(trip.days.indices, id: \.self) { index in
                        target("Day \(index + 1)", id: "trip-target-\(index + 1)") { send(trip, kind: kind, to: index) }
                    }
                    target("Ideas", id: "trip-target-ideas") { send(trip, kind: kind, to: nil) }
                }
            }
        }
        .padding(20)
        .foregroundStyle(FootprintPalette.ink)
        .preferredColorScheme(.light)
    }

    private func target(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.black))
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    // MARK: Changes

    private func add(_ stop: TripStop, to section: Section) {
        let day = section.day
        Task {
            await library.update(tripID) {
                if let day { $0.add(stop, toDay: day) } else { $0.addToPlan([stop]) }
            }
        }
        Analytics.shared.log(.tripStopAdded)
    }

    private func send(_ trip: Trip, kind: Transfer, to day: Int?) {
        let ids = Array(selection)
        transfer = nil
        selection = []
        if kind == .move {
            move(ids, to: day, trip: trip)
        } else {
            undo = Undo(message: "Copied", before: trip)
            Task { await library.update(tripID) { _ = $0.copy(ids, toDay: day) } }
        }
    }

    private func move(_ ids: [String], to day: Int?, trip: Trip) {
        undo = Undo(message: "Moved", before: trip)
        Task { await library.update(tripID) { $0.move(ids, toDay: day) } }
    }

    private func delete(_ ids: [String], trip: Trip) {
        undo = Undo(message: "Deleted", before: trip)
        Task { await library.update(tripID) { $0.remove(ids) } }
    }

    private func deleteDay(_ trip: Trip, index: Int) {
        let id = trip.days[index].id
        undo = Undo(message: "Day deleted", before: trip)
        tab = .ideas
        Task { await library.update(tripID) { $0.removeDay(id: id) } }
    }

    private func revert(_ change: Undo) {
        undo = nil
        let before = change.before
        Task { await library.update(tripID) { $0.restorePlaces(from: before) } }
    }

    private func saveRemark() {
        let text = remarkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = remarking else { return }
        remarking = nil
        Task {
            await library.update(tripID) { trip in
                switch target {
                case let .day(id):
                    if let index = trip.days.firstIndex(where: { $0.id == id }) { trip.days[index].title = text }
                case let .stop(id):
                    if var stop = trip.stop(id) {
                        stop.notes = text
                        trip.replace(stop)
                    }
                }
            }
        }
    }

    private func addToTrip(_ stay: FootprintStay, day: Int, zone: String) {
        guard let trip = library.trip(tripID), let actuals = actuals(trip) else { return }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = TimeZone(identifier: zone) ?? .current
        let time = local.dateComponents([.hour, .minute], from: stay.arrival)
        let stop = TripStop(
            name: name(of: stay, zone: zone), coordinate: stay.center,
            time: String(format: "%02d:%02d", time.hour ?? 0, time.minute ?? 0),
            durationMinutes: max(1, Int(stay.duration / 60))
        )
        let arrival = stay.arrival
        addedCount += 1
        Task { await library.update(tripID) { $0.addVisited(stop, arrival: arrival, toDay: day, actuals: actuals) } }
    }

    /// A drag lands in the section whose header is above it.
    private func drag(_ rows: [Row], from source: IndexSet, to destination: Int) {
        guard let first = source.first, case let .stop(stop, _, _) = rows[first] else { return }
        var moved = rows
        moved.move(fromOffsets: source, toOffset: destination)
        guard let landed = moved.firstIndex(where: { $0.id == stop.id }) else { return }
        var section: Section?
        var position = 0
        for row in moved[..<landed] {
            switch row {
            case let .header(found): (section, position) = (found, 0)
            case .stop: position += 1
            default: break
            }
        }
        // Above the first header means the top of that section.
        if section == nil {
            for case let .header(found) in moved {
                section = found
                break
            }
            position = 0
        }
        guard let section else { return }
        let slot = position
        let day = section.day
        Task {
            await library.update(tripID) { trip in
                if let day {
                    trip.moveStop(id: stop.id, toDay: day, at: slot)
                } else {
                    trip.moveToPlan(id: stop.id)
                    if let index = trip.toPlan.firstIndex(where: { $0.id == stop.id }) {
                        let item = trip.toPlan.remove(at: index)
                        trip.toPlan.insert(item, at: min(slot, trip.toPlan.count))
                    }
                }
            }
        }
    }
}

/// The plan's dialogs, apart so the screen type-checks in reasonable time.
private struct TripPlanDialogs: ViewModifier {
    @Environment(JournalAppModel.self) private var model
    var trip: Trip
    @Binding var optimisingDay: Int?
    @Binding var showingForm: Bool
    @Binding var importing: Bool
    @Binding var confirmingDelete: Bool
    @Binding var isRemarking: Bool
    @Binding var asking: Bool
    @Binding var remarkText: String
    var saveRemark: () -> Void
    var optimised: (Trip) -> Void
    var delete: () -> Void

    private struct Day: Identifiable { var id: Int }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { optimisingDay.map(Day.init) }, set: { optimisingDay = $0?.id })) { day in
                TripOptimiseView(trip: trip, day: day.id, applied: optimised).tripSheetSize()
            }
            .sheet(isPresented: $showingForm) {
                TripFormSheet(trip: trip).tripSheetSize(height: 560)
            }
            .sheet(isPresented: $importing) {
                TripChatView(target: trip) { _ in }
                    .environment(model)
                    .tripSheetSize()
            }
            .sheet(isPresented: $asking) {
                TripChatView(target: trip, asking: true) { _ in }
                    .environment(model)
                    .tripSheetSize()
            }
            .alert("Remark", isPresented: $isRemarking) {
                TextField("A few words", text: $remarkText)
                Button("Save", action: saveRemark)
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete “\(trip.title)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete trip", role: .destructive, action: delete)
            } message: {
                Text("The plan and its places are removed from every device using this journal. Your footprint and entries stay.")
            }
    }
}
