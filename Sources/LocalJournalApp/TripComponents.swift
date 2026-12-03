import LocalJournalCore
import MapKit
import SwiftUI

/// One colour per day, repeating on long trips. The first three are the
/// trail's.
enum TripPalette {
    private static let days = Trail.colors + [
        Color(red: 0.490, green: 0.714, blue: 0.910),
        Color(red: 0.447, green: 0.788, blue: 0.690),
        FootprintPalette.gold,
    ]

    static func color(day: Int) -> Color { days[max(0, day) % days.count] }

    static let violet = Color(red: 0.427, green: 0.267, blue: 0.788)
}

extension TripStop {
    /// A booked journey reads as where it goes.
    var title: String {
        switch type {
        case .place: name
        case .stay: "\(name) (stay)"
        case .transport: endName.map { "\(name) → \($0)" } ?? name
        }
    }
}

extension TripStop {
    var categoryTitle: String {
        if type == .stay { return "Stay" }
        if type == .transport { return transportMode?.title ?? "Journey" }
        return switch category {
        case .sight: "Sights"
        case .food: "Food"
        case .drinks: "Drinks"
        case .nature: "Nature"
        case .shopping: "Shopping"
        case .fun: "Fun"
        case .stay: "Stay"
        case .transport: "Transport"
        case nil: "Place"
        }
    }

    var categorySymbol: String {
        if type == .stay { return "bed.double.fill" }
        if type == .transport { return (transportMode ?? .flight).symbol }
        return switch category {
        case .sight: "building.columns.fill"
        case .food: "fork.knife"
        case .drinks: "cup.and.saucer.fill"
        case .nature: "leaf.fill"
        case .shopping: "bag.fill"
        case .fun: "star.fill"
        case .stay: "bed.double.fill"
        case .transport: "tram.fill"
        case nil: "mappin"
        }
    }
}

/// MapKit offers no photograph, so a place wears its category.
struct TripPlaceTile: View {
    var stop: TripStop
    var size: CGFloat = 48

    var body: some View {
        Image(systemName: stop.categorySymbol)
            .font(.system(size: size * 0.4, weight: .bold))
            .foregroundStyle(FootprintPalette.night)
            .frame(width: size, height: size)
            .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: size * 0.25))
            .accessibilityHidden(true)
    }
}

extension TripLegMode {
    var title: String {
        switch self {
        case .walk: "Walk"
        case .bike: "Bike"
        case .drive: "Drive"
        case .ride: "Ride"
        case .transit: "Transit"
        case .flight: "Flight"
        case .train: "Train"
        case .ship: "Ship"
        }
    }

    var symbol: String {
        switch self {
        case .walk: "figure.walk"
        case .bike: "bicycle"
        case .drive: "car.fill"
        case .ride: "car.top.door.front.left.open"
        case .transit: "bus.fill"
        case .flight: "airplane"
        case .train: "tram.fill"
        case .ship: "ferry.fill"
        }
    }
}

extension Trip {
    /// "Dec 1 – 5", or how many days when no date is set.
    var dateLine: String {
        guard let startDate, let start = TripCalendar.noon(of: startDate),
              let end = endDate.flatMap(TripCalendar.noon(of:)) else {
            if days.isEmpty { return "Ideas · no days yet" }
            return days.count == 1 ? "1 day · no dates yet" : "\(days.count) days · no dates yet"
        }
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "UTC")!
        let first = start.formatted(style)
        return days.count == 1 ? first : "\(first) – \(end.formatted(style))"
    }

    var placeLine: String {
        var parts = [stops.count == 1 ? "1 place" : "\(stops.count) places"]
        if !toPlan.isEmpty { parts.append("\(toPlan.count) to plan") }
        if days.count > 1 { parts.append("\(days.count) days") }
        return parts.joined(separator: " · ")
    }

    var statusLine: String? {
        switch status(today: TripLibrary.today) {
        case .undated, .finished: nil
        case let .upcoming(until): until == 1 ? "Tomorrow" : "In \(until) days"
        case let .active(index): "Day \(index + 1) of \(days.count)"
        }
    }

    func dayLabel(_ index: Int) -> String {
        var label = "Day \(index + 1)"
        if days.indices.contains(index), !days[index].title.isEmpty { label += " · \(days[index].title)" }
        return label
    }

    func dayDateLine(_ index: Int) -> String? {
        guard let date = date(ofDay: index).flatMap(TripCalendar.noon(of:)) else { return nil }
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "UTC")!
        return date.formatted(style)
    }
}

/// What the map and list put side by side once a trip's dates have begun.
enum TripLayer: String, CaseIterable, Hashable {
    case plan, actual, both

    var title: String { rawValue.capitalized }
}

/// Planned stops and the legs between them, dashed where no directions are
/// known. Once the trip has begun the plan turns dashed white and what was
/// actually done is drawn in the trail's colours.
struct TripMapView: View {
    var trip: Trip
    /// Nil shows every day.
    var day: Int?
    var interactive = true
    /// Nil before the trip begins.
    var actuals: TripActuals?
    var layer = TripLayer.plan
    var showsRoute = true
    /// Places with no day yet, drawn faintly.
    var ideas: [TripStop] = []
    /// Room kept free for what lies over the map.
    var insets = EdgeInsets()

    private var routes: TripRouteStore { .shared }

    private struct Pin: Identifiable {
        var id: String
        var number: Int
        var day: Int
        var name: String
        var coordinate: CLLocationCoordinate2D
    }

    private var showsPlan: Bool { actuals == nil || layer != .actual }
    private var shownActuals: [TripActuals.Day] {
        guard layer != .plan, let actuals else { return [] }
        return actuals.days.filter { day == nil || $0.index == day }
    }

    private var pins: [Pin] {
        guard showsPlan else { return [] }
        return trip.days.indices.flatMap { index -> [Pin] in
            if let day, day != index { return [] }
            return trip.days[index].stops.enumerated().compactMap { offset, stop in
                stop.coordinate.map {
                    Pin(id: stop.id, number: offset + 1, day: index, name: stop.name, coordinate: $0.mapCoordinate)
                }
            }
        }
    }

    var body: some View {
        let pins = pins
        let actual = shownActuals
        let walked = actual.flatMap(\.routes)
        let stays = actual.flatMap(\.stays)
        let extras = actual.flatMap(\.unplanned)
        let waiting = showsPlan ? ideas.filter { $0.coordinate != nil } : []
        let points = pins.map(\.coordinate) + stays.map(\.center.mapCoordinate)
            + waiting.compactMap { $0.coordinate?.mapCoordinate }
        Group {
            if points.isEmpty {
                ZStack {
                    FootprintPalette.night
                    Text(showsPlan ? "Places you add appear here." : "No footprint on these dates yet.")
                        .padding(.bottom, insets.bottom)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding()
                }
            } else {
                Map(initialPosition: camera(points), interactionModes: interactive ? .all : []) {
                    if showsPlan, showsRoute {
                        ForEach(routes.legs(of: trip, day: day)) { leg in
                            MapPolyline(coordinates: leg.coordinates)
                                .stroke(
                                    actuals == nil ? TripPalette.color(day: leg.day) : .white.opacity(0.75),
                                    style: StrokeStyle(
                                        lineWidth: actuals == nil && leg.isRouted ? 5 : 3,
                                        lineCap: .round, lineJoin: .round,
                                        dash: actuals == nil && leg.isRouted ? [] : [4, 7]
                                    )
                                )
                        }
                    }
                    ForEach(walked) { route in
                        MapPolyline(coordinates: route.drawnCoordinates.map(\.mapCoordinate))
                            .stroke(Trail.gradient, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                    }
                    // Without the plan's pins, the places it reached still show.
                    if !showsPlan {
                        ForEach(stays.filter { stay in !extras.contains { $0.id == stay.id } }) { stay in
                            Annotation("", coordinate: stay.center.mapCoordinate) {
                                Circle().fill(.white).frame(width: 14, height: 14)
                                    .overlay(Circle().stroke(Trail.colors[1], lineWidth: 3))
                            }
                        }
                    }
                    ForEach(extras) { stay in
                        Annotation("", coordinate: stay.center.mapCoordinate) {
                            Image(systemName: "plus")
                                .font(.caption2.weight(.black))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(Trail.colors[1], in: Circle())
                        }
                    }
                    ForEach(waiting) { stop in
                        Annotation(stop.name, coordinate: stop.coordinate!.mapCoordinate) {
                            Image(systemName: stop.categorySymbol)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(FootprintPalette.night)
                                .frame(width: 20, height: 20)
                                .background(.white.opacity(0.85), in: Circle())
                        }
                    }
                    ForEach(pins) { pin in
                        Annotation(pin.name, coordinate: pin.coordinate) { marker(pin) }
                    }
                }
                .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
                // Keeps pins clear of whatever lies over the map.
                .safeAreaPadding(insets)
                .environment(\.colorScheme, .dark)
                // A new set of places gets a new camera.
                .id("\(day ?? -1)|\(trip.stops.map(\.id).joined())|\(waiting.count)|\(actuals?.days.flatMap(\.stays).count ?? 0)")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(planned: pins.count, stays: stays.count))
    }

    private func accessibilitySummary(planned: Int, stays: Int) -> String {
        var parts = ["Trip map"]
        if showsPlan { parts.append(planned == 1 ? "1 planned place" : "\(planned) planned places") }
        if layer != .plan, actuals != nil { parts.append(stays == 1 ? "1 place visited" : "\(stays) places visited") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private func marker(_ pin: Pin) -> some View {
        if let actuals, !actuals.isVisited(pin.id) {
            Circle()
                .strokeBorder(.white, style: StrokeStyle(lineWidth: 2.5, dash: [3, 3]))
                .frame(width: 18, height: 18)
        } else {
            Text("\(pin.number)")
                .font(.caption2.weight(.black))
                .foregroundStyle(FootprintPalette.night)
                .frame(width: 22, height: 22)
                .background(actuals == nil ? .white : FootprintPalette.gold, in: Circle())
                .overlay(Circle().stroke(TripPalette.color(day: pin.day), lineWidth: 3))
        }
    }

    private func camera(_ points: [CLLocationCoordinate2D]) -> MapCameraPosition {
        var rect = MKMapRect.null
        for point in points {
            rect = rect.union(MKMapRect(origin: MKMapPoint(point), size: MKMapSize(width: 1, height: 1)))
        }
        let minimum = 1_500 * MKMapPointsPerMeterAtLatitude(points[0].latitude)
        let width = max(rect.width * 1.4, minimum)
        let height = max(rect.height * 1.5, minimum)
        return .rect(MKMapRect(
            x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height
        ))
    }
}

/// How a planned stop turned out. A status, not a control.
struct TripStateBadge: View {
    var state: TripActuals.StopState
    var size: CGFloat = 26

    var body: some View {
        ZStack {
            switch state {
            case .visited:
                Circle().fill(FootprintPalette.gold)
                Image(systemName: "checkmark").font(.system(size: size * 0.45, weight: .black))
            case .skipped:
                Circle().fill(Color(white: 0.945))
                Image(systemName: "minus").font(.system(size: size * 0.45, weight: .black))
                    .foregroundStyle(Color(white: 0.56))
            case .next:
                Circle().strokeBorder(FootprintPalette.night, lineWidth: 3)
            case .planned:
                Circle().strokeBorder(Color(red: 0.79, green: 0.80, blue: 0.86), style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
            }
        }
        .foregroundStyle(FootprintPalette.night)
        .frame(width: size, height: size)
        .accessibilityLabel(label)
    }

    private var label: String {
        switch state {
        case .visited: "Visited"
        case .skipped: "Skipped"
        case .next: "Next"
        case .planned: "Planned"
        }
    }
}

/// The coloured banner for a state that needs a choice.
struct TripNotice<Actions: View>: View {
    enum Tone { case warning, info, plain }

    var symbol: String
    var title: String
    var message: String
    var tone: Tone = .info
    var identifier: String
    @ViewBuilder var actions: Actions

    private var colors: (fill: Color, border: Color, icon: Color) {
        switch tone {
        case .warning: (FootprintPalette.noteBackground, Color(red: 0.95, green: 0.84, blue: 0.54), FootprintPalette.gold)
        case .info: (Color(red: 0.945, green: 0.925, blue: 0.988), Color(red: 0.84, green: 0.78, blue: 0.96), Color(red: 0.545, green: 0.361, blue: 0.965))
        case .plain: (Color(red: 0.945, green: 0.949, blue: 0.969), Color(red: 0.89, green: 0.90, blue: 0.94), Color(white: 0.56))
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(colors.icon, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.black))
                    .accessibilityIdentifier(identifier)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(FootprintPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                actions.padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .foregroundStyle(FootprintPalette.ink)
        .background(colors.fill, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(colors.border))
    }
}

/// The small filled and quiet buttons a notice offers.
struct TripPillButtonStyle: ButtonStyle {
    var filled = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.black))
            .foregroundStyle(filled ? .white : FootprintPalette.secondary)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(filled ? FootprintPalette.night : .clear, in: RoundedRectangle(cornerRadius: 12))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Rectangle())
    }
}

/// A secondary capsule beside `FootprintPrimaryButtonStyle`.
struct TripOutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.bold))
            .foregroundStyle(FootprintPalette.night)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(.white, in: Capsule())
            .overlay(Capsule().stroke(Color(white: 0.84)))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Capsule())
    }
}

extension View {
    /// Sheets on the Mac need a size of their own.
    func tripSheetSize(width: CGFloat = 520, height: CGFloat = 620) -> some View {
        #if os(macOS)
        self.frame(minWidth: width, idealWidth: width, minHeight: height, idealHeight: height)
        #else
        self
        #endif
    }

    func tripInlineTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
