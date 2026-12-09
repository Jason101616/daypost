import LocalJournalCore
import MapKit
import SwiftUI

enum FootprintDetent: CaseIterable {
    case compact, medium, full
}

/// A sheet that lives inside the screen, so the map stays usable and other
/// sheets can still be presented over both.
struct FootprintDrawer<Header: View, Content: View>: View {
    @Binding var detent: FootprintDetent
    @Binding var visibleHeight: CGFloat
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content

    @State private var headerHeight: CGFloat = 120
    @State private var contentHeight: CGFloat = 280
    @GestureState private var drag: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let full = geometry.size.height
            let compact = min(headerHeight, full)
            // Resting height shows the whole panel, but leaves the map a third.
            let medium = min(max(compact + contentHeight, compact + 130), max(full * 0.78, compact))
            let resting = detent == .compact ? compact : detent == .medium ? medium : full
            let height = min(max(resting - drag, compact), full)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    Button {
                        withAnimation(Motion.page) { detent = next }
                    } label: {
                        Capsule()
                            .fill(FootprintPalette.secondary.opacity(0.35))
                            .frame(width: 40, height: 5)
                            .frame(maxWidth: .infinity, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Resize panel")
                    .accessibilityIdentifier("footprint-drawer-handle")
                    header
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture()
                        .updating($drag) { value, state, _ in state = value.translation.height }
                        .onEnded { value in
                            let landing = resting - value.predictedEndTranslation.height
                            let options: [(FootprintDetent, CGFloat)] = [(.compact, compact), (.medium, medium), (.full, full)]
                            withAnimation(Motion.page) {
                                detent = options.min { abs($0.1 - landing) < abs($1.1 - landing) }?.0 ?? .medium
                            }
                        }
                )
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
                ScrollView {
                    content.onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
                }
            }
            .frame(height: height, alignment: .top)
            .clipped()
            .background(alignment: .top) {
                UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24)
                    .fill(.white)
                    .shadow(color: .black.opacity(0.18), radius: 14, y: -2)
                    .ignoresSafeArea(edges: .bottom)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .sensoryFeedback(.selection, trigger: detent)
            // The map frames its content above the panel, up to half height.
            .onChange(of: detent == .compact ? compact : medium, initial: true) { _, value in
                visibleHeight = value
            }
        }
    }

    private var next: FootprintDetent {
        switch detent {
        case .compact: .medium
        case .medium: .full
        case .full: .compact
        }
    }
}

struct FootprintHomeMap: View {
    var day: FootprintDay?
    var lifetime: FootprintLifetime?
    var marker: FootprintCoordinate? = nil
    var showsUser: Bool
    var bottomInset: CGFloat
    var topInset: CGFloat = 60
    /// The Entries layer.
    var entries: [EntryMapPoint] = []
    /// The Photos layer: stays where photos were taken.
    var showsPhotos = false
    /// Bumped to centre on the device.
    var recenter = 0
    /// A place to move to, such as a search result; `count` repeats a jump.
    var jump: (to: FootprintCoordinate, count: Int)? = nil
    @AppStorage(FootprintStyle.colorKey) private var trackColor = 0
    @AppStorage(FootprintStyle.widthKey) private var trackWidth = 6.0
    @AppStorage(FootprintStyle.opacityKey) private var trackOpacity = 1.0
    @AppStorage(FootprintStyle.mapKey) private var mapKind = FootprintStyle.Map.muted
    var openEntry: (JournalEntry) -> Void = { _ in }
    /// The stay the map is zoomed to, with the words of its callout.
    var focus: FootprintStay? = nil
    var focusLabel = ""
    var openDetails: (FootprintStay) -> Void = { _ in }
    /// Stretches nobody recorded, drawn lighter.
    var inferred: [(leg: FootprintLeg, route: FootprintInferredRoute)] = []
    /// The unrecorded lines of the days in a range view, drawn lighter.
    var inferredLines: [[FootprintCoordinate]] = []
    /// Range views only.
    var showsHeat = false
    var showsFog = false
    /// A tap on the map away from any pin.
    var deselect: () -> Void = {}
    var select: (FootprintStay) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var camera = MapCameraPosition.automatic
    @State private var fogCamera = FootprintFogCamera()
    /// How much of the day's routes has been drawn in.
    @State private var drawn = 1.0

    /// Changes when there is something new to frame.
    private var contentID: String {
        if let day { return "\(day.date)-\(day.stays.count)-\(day.trips.count)-\(entries.count)-\(inferred.filter { !$0.route.isArc }.count)" }
        if let lifetime { return "all-\(lifetime.days)-\(lifetime.firstDay ?? "")-\(entries.count)" }
        return "empty-\(showsUser)-\(entries.count)"
    }

    private var framed: [FootprintCoordinate] {
        let pins = entries.map { FootprintCoordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        if let day {
            return pins + day.stays.map(\.center) + day.trips.flatMap(\.coordinates)
                + inferred.flatMap(\.route.coordinates)
        }
        if let lifetime { return pins + lifetime.places + lifetime.lines.flatMap { $0 } }
        return pins
    }

    var body: some View {
        MapReader { proxy in
        Map(position: $camera) {
            if showsHeat, let lifetime { FootprintHeatContent(heat: lifetime.heat) }
            if showsUser { UserAnnotation() }
            if let day { dayContent(day) }
            ForEach(Array(inferredLines.enumerated()), id: \.offset) { _, line in
                MapPolyline(coordinates: line.map(\.mapCoordinate))
                    .stroke(Trail.colors[1].opacity(0.4), style: Self.route(2))
            }
            ForEach(inferred, id: \.leg.id) { item in
                inferredContent(item.leg, item.route)
            }
            if let lifetime {
                ForEach(Array(lifetime.lines.enumerated()), id: \.offset) { index, line in
                    MapPolyline(coordinates: line.map(\.mapCoordinate))
                        .stroke(
                            (FootprintStyle.colors[safe: trackColor] ?? Trail.colors[index % Trail.colors.count])
                                .opacity(0.75 * trackOpacity),
                            lineWidth: max(1.5, trackWidth * 0.42)
                        )
                }
                ForEach(Array(lifetime.places.enumerated()), id: \.offset) { _, place in
                    Annotation("", coordinate: place.mapCoordinate) {
                        Circle().fill(Trail.colors[1].opacity(0.7)).frame(width: 7, height: 7)
                    }
                }
            }
            ForEach(entries) { point in
                Annotation("", coordinate: point.footprintCoordinate) {
                    Button {
                        if let entry = point.entries.first { openEntry(entry) }
                    } label: {
                        pin("book.closed.fill", FootprintPalette.gold, FootprintPalette.night)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Entry at \(point.title)")
                    .accessibilityIdentifier("footprint-entry-pin")
                }
            }
            if let marker {
                Annotation("", coordinate: marker.mapCoordinate) {
                    Circle()
                        .fill(FootprintPalette.gold)
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(.white, lineWidth: 4))
                        .shadow(radius: 3)
                }
            }
        }
        .onMapCameraChange(frequency: .continuous) { if showsFog { fogCamera.moves += 1 } }
        .overlay {
            if showsFog, let lifetime {
                FootprintFogLayer(proxy: proxy, camera: fogCamera, lines: lifetime.lines, places: lifetime.places)
            }
        }
        // Zoomed to a place, the neighbours' names help to recognise it.
        .mapStyle(mapKind.style(places: focus != nil))
        .environment(\.colorScheme, mapKind.scheme)
        .onChange(of: jump?.count) {
            guard let jump else { return }
            withAnimation(.smooth(duration: 0.8)) {
                camera = .region(MKCoordinateRegion(
                    center: jump.to.mapCoordinate, latitudinalMeters: 1_500, longitudinalMeters: 1_500
                ))
            }
        }
        .onTapGesture { deselect() }
        .onChange(of: focus?.id) { frame() }
        .safeAreaPadding(.top, topInset)
        .safeAreaPadding(.bottom, bottomInset)
        .onChange(of: contentID, initial: true) { frame() }
        .onChange(of: recenter) {
            withAnimation(.smooth(duration: 0.8)) { camera = .userLocation(fallback: camera) }
        }
        .task(id: day.map { $0.date }) { await draw() }
        .accessibilityLabel(day.map {
            "Map of the day's route through \($0.stays.count) places"
                + (inferred.isEmpty ? "" : ", \(inferred.count) estimated route\(inferred.count == 1 ? "" : "s")")
        } ?? "Footprint map")
        }
    }

    /// Faint until replay reaches it, then lighter than a recorded line.
    @MapContentBuilder
    private func inferredContent(_ leg: FootprintLeg, _ route: FootprintInferredRoute) -> some MapContent {
        if route.coordinates.count >= 2 {
            MapPolyline(coordinates: route.coordinates.map(\.mapCoordinate))
                .stroke(Trail.colors[0].opacity(0.55), style: Self.isFlight(route.coordinates) ? Self.flight : Self.route(4))
        }
        if route.isArc, let middle = FootprintPath.point(along: route.coordinates, fraction: 0.5) {
            Annotation("", coordinate: middle.mapCoordinate) {
                Image(systemName: leg.symbol)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(5)
                    .background(FootprintPalette.night.opacity(0.85), in: Circle())
                    .accessibilityHidden(true)
            }
        }
    }

    /// One hop too long to have been travelled on the ground.
    private static func isFlight(_ line: [FootprintCoordinate]) -> Bool {
        zip(line, line.dropFirst()).contains { $0.distance(to: $1) > 250_000 }
    }

    private static var flight: StrokeStyle {
        StrokeStyle(lineWidth: 3, lineCap: .round, dash: [8, 8])
    }

    /// A dashed great-circle arc marked with a plane, never a solid road-like line.
    @MapContentBuilder
    private func flightContent(_ from: FootprintCoordinate, _ to: FootprintCoordinate) -> some MapContent {
        let arc = FootprintInferredRoute.arc(from: from, to: to).coordinates
        MapPolyline(coordinates: arc.map(\.mapCoordinate))
            .stroke(Trail.colors[0].opacity(0.8), style: Self.flight)
        if let middle = FootprintPath.point(along: arc, fraction: 0.5) {
            Annotation("Flight", coordinate: middle.mapCoordinate) {
                Image(systemName: "airplane")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(5)
                    .background(FootprintPalette.night.opacity(0.85), in: Circle())
            }
        }
    }

    @MapContentBuilder
    private func dayContent(_ day: FootprintDay) -> some MapContent {
        // What joins the routes to each other and to the places.
        ForEach(Array(FootprintReplayTrack.joins(day: day, estimated: inferred).enumerated()), id: \.offset) { _, line in
            if Self.isFlight(line) {
                flightContent(line[0], line[line.count - 1])
            } else {
                MapPolyline(coordinates: line.map(\.mapCoordinate))
                    .stroke(Trail.colors[0].opacity(0.55), style: Self.route(4))
            }
        }
        ForEach(Array(day.trips.enumerated()), id: \.element.id) { index, trip in
            let parts = FootprintPath.split(trip.drawnCoordinates, at: fraction(index: index, count: day.trips.count))
            let played = parts.played.isEmpty && parts.rest.isEmpty ? trip.drawnCoordinates : parts.played
            if trip.mode == .flight || Self.isFlight(trip.drawnCoordinates), let from = trip.drawnCoordinates.first,
               let to = trip.drawnCoordinates.last {
                flightContent(from, to)
            } else if played.count >= 2 {
                MapPolyline(coordinates: played.map(\.mapCoordinate))
                    .stroke(FootprintStyle.shape(trackColor).opacity(trackOpacity), style: Self.route(trackWidth))
            }
        }
        ForEach(Array(day.stays.enumerated()), id: \.element.id) { index, stay in
            Annotation("", coordinate: stay.center.mapCoordinate) {
                Button { select(stay) } label: {
                    if focus?.id == stay.id {
                        Circle()
                            .fill(FootprintPalette.gold)
                            .frame(width: 24, height: 24)
                            .overlay(Circle().stroke(.white, lineWidth: 5))
                            .shadow(radius: 4)
                            .frame(width: 40, height: 40)
                            .overlay(alignment: .bottom) { callout(stay).offset(y: -40) }
                            .contentShape(Circle())
                    } else if showsPhotos, stay.photoCount > 0 {
                        pin("camera.fill", .white, Trail.colors[1])
                    } else {
                        Circle()
                            .fill(.white)
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(Trail.colors[index % Trail.colors.count], lineWidth: 5))
                            .frame(width: 30, height: 30)
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Place \(index + 1)")
            }
        }
    }

    private func callout(_ stay: FootprintStay) -> some View {
        Button { openDetails(stay) } label: {
            HStack(spacing: 6) {
                Text(focusLabel).lineLimit(1)
                Image(systemName: "info.circle")
            }
            .font(.footnote.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(FootprintPalette.night, in: Capsule())
            .frame(maxWidth: 240)
            .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("footprint-callout")
    }

    private func pin(_ symbol: String, _ fill: Color, _ ink: Color) -> some View {
        Image(systemName: symbol)
            .font(.caption.weight(.bold))
            .foregroundStyle(ink)
            .frame(width: 28, height: 28)
            .background(fill, in: Circle())
            .overlay(Circle().stroke(.white, lineWidth: 2))
    }

    private static func route(_ width: CGFloat) -> StrokeStyle {
        StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
    }

    /// Routes draw one after another.
    private func fraction(index: Int, count: Int) -> Double {
        min(max(drawn * Double(count) - Double(index), 0), 1)
    }

    private func frame() {
        if let focus {
            // Street level; the safe-area insets keep it clear of the panel.
            let region = MKCoordinateRegion(
                center: focus.center.mapCoordinate, latitudinalMeters: 450, longitudinalMeters: 450
            )
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.8)) { camera = .region(region) }
            return
        }
        let points = framed
        guard !points.isEmpty else {
            camera = showsUser ? .userLocation(fallback: .automatic) : .automatic
            return
        }
        let latitudes = points.map(\.latitude), longitudes = points.map(\.longitude)
        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: (latitudes.min()! + latitudes.max()!) / 2,
                longitude: (longitudes.min()! + longitudes.max()!) / 2
            ),
            span: MKCoordinateSpan(
                latitudeDelta: min(max((latitudes.max()! - latitudes.min()!) * 1.4, 0.01), 150),
                longitudeDelta: min(max((longitudes.max()! - longitudes.min()!) * 1.4, 0.01), 300)
            )
        )
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.8)) { camera = .region(region) }
    }

    private func draw() async {
        guard day != nil, !reduceMotion else {
            drawn = 1
            return
        }
        drawn = 0
        for step in 1...30 {
            try? await Task.sleep(for: .seconds(Motion.drawDuration / 30))
            guard !Task.isCancelled else { break }
            drawn = Double(step) / 30
        }
        drawn = 1
    }
}

extension EntryMapPoint {
    var footprintCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

extension FootprintCoordinate {
    var mapCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct FootprintPlaceView: View {
    @Environment(\.dismiss) private var dismiss
    var controller: FootprintController
    var stay: FootprintStay
    var zone: TimeZone

    @State private var photos: [MediaRef] = []
    @State private var visits: (count: Int, since: String?) = (0, nil)
    @State private var candidates: [FootprintPlaceCandidate]?
    @State private var renaming = false
    @State private var newName = ""
    @State private var arrivalRestored = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ZStack(alignment: .topTrailing) {
                    Map(initialPosition: .region(MKCoordinateRegion(
                        center: stay.center.mapCoordinate, latitudinalMeters: 400, longitudinalMeters: 400
                    )), interactionModes: []) {
                        MapCircle(center: stay.center.mapCoordinate, radius: stay.radius)
                            .foregroundStyle(.pink.opacity(0.18))
                        Marker(controller.title(for: stay), coordinate: stay.center.mapCoordinate)
                    }
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    Button { dismiss() } label: { Text("Done").foregroundStyle(.white) }
                        .buttonStyle(.borderedProminent)
                        .tint(FootprintPalette.night)
                        .padding(10)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(controller.title(for: stay)).font(.title3.weight(.bold))
                    if stay.source == .photo {
                        Text("Built from photo times and places").font(.footnote)
                            .foregroundStyle(FootprintPalette.secondary)
                    }
                    if controller.isLookedUpName(stay) {
                        Text("Name from nearby places").font(.footnote)
                            .foregroundStyle(FootprintPalette.secondary)
                    }
                }
                HStack(spacing: 8) {
                    tile("Arrived", FootprintFormat.time(arrivalRestored ? stay.unadjustedArrival ?? stay.arrival : stay.arrival, zone: zone))
                    tile("Left", FootprintFormat.time(stay.departure, zone: zone))
                    tile("Stayed", FootprintFormat.duration(stay.duration))
                }
                if let original = stay.unadjustedArrival, !arrivalRestored {
                    HStack(alignment: .top) {
                        Image(systemName: "camera")
                        Text("Arrival moved from \(FootprintFormat.time(original, zone: zone)) to \(FootprintFormat.time(stay.arrival, zone: zone)) to match your first photo here.")
                        Spacer()
                        Button("Undo") {
                            arrivalRestored = true
                            Task { await controller.undoArrivalAdjustment(stay.id) }
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(FootprintPalette.noteText)
                    .padding(12)
                    .background(FootprintPalette.noteBackground, in: RoundedRectangle(cornerRadius: 14))
                }
                if !photos.isEmpty { photoGrid }
                actions
            }
            .padding(16)
        }
        .foregroundStyle(FootprintPalette.ink)
        .background(.white)
        .frame(minWidth: 360, minHeight: 560)
        .task {
            photos = await controller.photos(during: stay)
            visits = await controller.visits(to: stay.center)
        }
        .alert("Rename for your journal", isPresented: $renaming) {
            TextField("Place name", text: $newName)
            Button("Save") { Task { await controller.rename(stay, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func since(_ day: String?) -> String {
        guard let day, let start = FootprintCalendar.interval(ofDay: day, in: zone)?.start else { return "" }
        return " · since \(start.formatted(.dateTime.month(.abbreviated).year()))"
    }

    private func tile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(FootprintPalette.secondary)
            Text(value).font(.headline.weight(.bold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 14))
    }

    private var photoGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Photos from this stay").font(.subheadline.weight(.bold))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
                ForEach(Array(photos.prefix(8))) { ref in
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .overlay { AssetThumbnailView(ref: ref, quality: .grid, showsAvailabilityBadge: false) }
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            if photos.count > 8 {
                Text("and \(photos.count - 8) more").font(.caption).foregroundStyle(FootprintPalette.secondary)
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                Task { candidates = await FootprintGeocoder.nearbyPlaces(stay.center) }
            } label: { row("Not here? Choose a nearby place") }
            if let candidates {
                if candidates.isEmpty {
                    Text("No nearby places were found.").font(.footnote).padding(14)
                }
                ForEach(candidates) { candidate in
                    Button {
                        Task {
                            await controller.rename(stay, to: candidate.name)
                            self.candidates = nil
                        }
                    } label: { row("\(candidate.name) · \(FootprintFormat.distance(candidate.distance))") }
                }
            }
            Divider()
            Button {
                newName = controller.title(for: stay)
                renaming = true
            } label: { row("Rename for your journal") }
            if visits.count > 0 {
                Divider()
                row("Visited on ^[\(visits.count) day](inflect: true)\(since(visits.since))")
            }
            #if os(iOS)
            if #available(iOS 18.0, *) {
                Divider()
                Menu {
                    ForEach(["Home", "Work"], id: \.self) { name in
                        Button("Set as \(name)") { setFrequentPlace(name) }
                    }
                    Button("Add as Frequent Place") { setFrequentPlace(controller.title(for: stay)) }
                } label: { row("Frequent place…") }
            }
            #endif
            Divider()
            Button(role: .destructive) {
                Task {
                    await controller.removeStay(stay.id)
                    dismiss()
                }
            } label: { row("Remove this stay from the day").foregroundStyle(.red) }
        }
        .buttonStyle(.plain)
        .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    #if os(iOS)
    @available(iOS 18.0, *)
    private func setFrequentPlace(_ name: String) {
        let recorder = FootprintRecorder.shared
        var places = recorder.settings.frequentPlaces ?? []
        places.removeAll { $0.name == name || $0.coordinate.distance(to: stay.center) <= FootprintFrequentPlace.radius }
        places.append(FootprintFrequentPlace(name: name, coordinate: stay.center))
        recorder.setFrequentPlaces(places)
        Task { await controller.rename(stay, to: name) }
    }
    #endif

    private func row(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
    }
}
