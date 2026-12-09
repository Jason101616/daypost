import LocalJournalCore
import MapKit
import SwiftUI

/// How the track and the map look, shared by every footprint map.
enum FootprintStyle {
    static let colorKey = "footprint.style.color"
    static let widthKey = "footprint.style.width"
    static let opacityKey = "footprint.style.opacity"
    static let mapKey = "footprint.style.map"
    static let connectKey = "footprint.style.connect"

    /// The first is Daypost's own gradient.
    static let colors: [(name: String, color: Color?)] = [
        ("Daypost", nil), ("Red", .red), ("Orange", .orange), ("Gold", FootprintPalette.gold),
        ("Green", .green), ("Blue", .blue), ("White", .white),
    ]

    enum Map: String, CaseIterable, Identifiable {
        case muted, standard, light, satellite, globe
        var id: String { rawValue }
        var title: String {
            switch self {
            case .muted: "Dark"
            case .standard: "Standard"
            case .light: "Light"
            case .satellite: "Satellite"
            case .globe: "3D Globe"
            }
        }
        var scheme: ColorScheme { self == .light ? .light : .dark }

        func style(places: Bool) -> MapStyle {
            let points: PointOfInterestCategories = places ? .all : .excludingAll
            return switch self {
            case .muted, .light: .standard(emphasis: .muted, pointsOfInterest: points)
            case .standard: .standard(pointsOfInterest: points)
            case .satellite: .hybrid(pointsOfInterest: points)
            // Realistic imagery becomes a globe when zoomed far out.
            case .globe: .imagery(elevation: .realistic)
            }
        }
    }

    static func shape(_ index: Int) -> AnyShapeStyle {
        guard colors.indices.contains(index), let color = colors[index].color else { return AnyShapeStyle(Trail.gradient) }
        return AnyShapeStyle(color)
    }
}

/// Track colour, width, opacity, what gets joined, and the map underneath.
struct FootprintStylePanel: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(FootprintStyle.colorKey) private var color = 0
    @AppStorage(FootprintStyle.widthKey) private var width = 6.0
    @AppStorage(FootprintStyle.opacityKey) private var opacity = 1.0
    @AppStorage(FootprintStyle.mapKey) private var map = FootprintStyle.Map.muted
    @AppStorage(FootprintStyle.connectKey) private var connect = 500.0

    var body: some View {
        NavigationStack {
            Form {
                Section("Map") {
                    Picker("Style", selection: $map) {
                        ForEach(FootprintStyle.Map.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("footprint-style-map")
                }
                Section("Track colour") {
                    HStack {
                        ForEach(FootprintStyle.colors.indices, id: \.self) { index in
                            Button { color = index } label: {
                                Circle()
                                    .fill(FootprintStyle.shape(index))
                                    .frame(width: 30, height: 30)
                                    .overlay(Circle().stroke(Color.primary, lineWidth: color == index ? 3 : 0.5))
                                    .frame(maxWidth: .infinity, minHeight: 40)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(FootprintStyle.colors[index].name)
                            .accessibilityAddTraits(color == index ? .isSelected : [])
                            .accessibilityIdentifier("footprint-style-color-\(index)")
                        }
                    }
                }
                Section("Track") {
                    slider("Width", value: $width, in: 2...12, step: 1, shown: "\(Int(width)) pt")
                    slider("Opacity", value: $opacity, in: 0.3...1, step: 0.05, shown: "\(Int((opacity * 100).rounded()))%")
                }
                Section {
                    slider("Connect distance", value: $connect, in: 200...2_000, step: 100, shown: FootprintFormat.distance(connect))
                } footer: {
                    Text("Recorded points farther apart than this are not joined. Applies to today and days built from now on.")
                }
                Section {
                    Button("Reset Style") {
                        color = 0
                        width = 6
                        opacity = 1
                        map = .muted
                        connect = 500
                    }
                }
            }
            .navigationTitle("Style")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("footprint-style-done")
                }
            }
        }
        // The map stays visible, so changes can be judged.
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .onChange(of: connect) { FootprintLive.shared.styleRevision += 1 }
    }

    private func slider(
        _ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double, shown: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(title, value: shown)
            Slider(value: value, in: range, step: step).accessibilityLabel(title)
        }
    }
}

/// The full-screen map: a rail of tools, the day's numbers, and a date strip.
struct FootprintMapModeOverlay: View {
    var date: String
    var today: String
    var places: Int
    /// Time spent travelling, for a single day.
    var moving: TimeInterval?
    var distance: Double?
    var speeds: (average: Double, top: Double)?
    var locate: () -> Void
    var style: () -> Void
    var search: () -> Void
    var info: () -> Void
    var show: (String) -> Void
    var pickDate: () -> Void
    var overview: () -> Void
    var leave: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            HStack(alignment: .bottom) {
                stats
                Spacer(minLength: 8)
                rail
            }
            .padding(.horizontal, 12)
            bar
        }
        .padding(.bottom, 8)
    }

    private var stats: some View {
        VStack(alignment: .leading, spacing: 3) {
            line("Distance", distance.map(FootprintFormat.distance) ?? "—")
            line("Places", places.formatted())
            if let moving, moving > 0 { line("On the move", FootprintFormat.duration(moving)) }
            line("Average speed", speeds.map { FootprintUnits.speed($0.average) } ?? "—")
            line("Top speed", speeds.map { FootprintUnits.speed($0.top) } ?? "—")
        }
        .font(.footnote)
        .foregroundStyle(.white)
        .padding(10)
        .background(FootprintPalette.night.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("footprint-map-stats")
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(title).opacity(0.75)
            Text(value).fontWeight(.bold).monospacedDigit().foregroundStyle(FootprintPalette.gold)
        }
    }

    private var rail: some View {
        VStack(spacing: 8) {
            tool("location.fill", "Loc", "footprint-rail-loc", locate)
            tool("paintbrush.fill", "Style", "footprint-rail-style", style)
            tool("magnifyingglass", "Search", "footprint-rail-search", search)
            tool("info.circle", "Info", "footprint-rail-info", info)
        }
    }

    private func tool(_ symbol: String, _ title: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.subheadline.weight(.bold))
                Text(title).font(.caption2)
            }
            .foregroundStyle(.white)
            .frame(width: 50, height: 46)
            .background(FootprintPalette.night.opacity(0.88), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var yesterday: String {
        FootprintCalendar.interval(ofDay: today, in: .current).map {
            FootprintCalendar.dayString(for: $0.start.addingTimeInterval(-3_600), in: .current)
        } ?? today
    }

    private var bar: some View {
        HStack(spacing: 6) {
            round("rectangle.bottomhalf.inset.filled", "Show panel", "footprint-map-exit", leave)
            chip(date != today && date != yesterday ? date : "Custom", date != today && date != yesterday, "footprint-carousel-custom", pickDate)
            chip("Today", date == today, "footprint-carousel-today") { show(today) }
            chip("Yesterday", date == yesterday, "footprint-carousel-yesterday") { show(yesterday) }
            round("globe", "Overview", "footprint-map-globe", overview)
        }
        .padding(.horizontal, 12)
    }

    private func chip(_ title: String, _ selected: Bool, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.bold))
                .lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(selected ? FootprintPalette.night : .white)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(selected ? FootprintPalette.gold : FootprintPalette.night.opacity(0.88), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private func round(_ symbol: String, _ label: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(FootprintPalette.night.opacity(0.88), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

/// Looks a place up in Apple Maps and moves the map there.
struct FootprintSearchSheet: View {
    var go: (FootprintCoordinate) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var searched = false

    var body: some View {
        NavigationStack {
            List {
                if searched, results.isEmpty { Text("Nothing found.").foregroundStyle(.secondary) }
                ForEach(results, id: \.self) { item in
                    Button {
                        let coordinate = item.placemark.coordinate
                        go(FootprintCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude))
                        dismiss()
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.name ?? "Place")
                            if let detail = item.placemark.title {
                                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search places")
            .onSubmit(of: .search) {
                Task {
                    let request = MKLocalSearch.Request()
                    request.naturalLanguageQuery = query
                    results = (try? await MKLocalSearch(request: request).start().mapItems) ?? []
                    searched = true
                }
            }
            .navigationTitle("Search")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("footprint-search-cancel")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

extension Array where Element == (name: String, color: Color?) {
    /// The chosen colour; nil keeps Daypost's own.
    subscript(safe index: Int) -> Color? { indices.contains(index) ? self[index].color : nil }
}
