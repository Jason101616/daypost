import LocalJournalCore
import Photos
import SwiftUI

enum FootprintPosterStyle: String, CaseIterable, Identifiable {
    case route, photos, year
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// What a poster is asked for.
struct FootprintPosterRequest: Identifiable {
    enum Scope: Equatable {
        case day(String)
        /// One year, or everything.
        case period(String?)
        /// The last week or this month, under the name the panel gives it.
        case recent(FootprintRange, title: String)
    }

    var scope: Scope
    var style = FootprintPosterStyle.route
    var id: String { "\(scope)|\(style.rawValue)" }
}

/// Everything one poster draws, already filtered for privacy.
private struct FootprintPosterContent {
    var kicker: String
    var headline: String
    var picture: FootprintTrackPicture?
    var photos: [CGImage] = []
    var showsPhotos = false
    var stats: [FootprintStat] = []
    var footer: String
    var emptyNote: String
}

/// 360×640 points, rendered at three times for 1080×1920.
private struct FootprintPosterView: View {
    static let size = CGSize(width: 360, height: 640)
    static let scale: CGFloat = 3
    static let inner: CGFloat = 312

    var content: FootprintPosterContent

    static func mapHeight(photos: Int) -> CGFloat {
        photos == 0 ? 330 : photos <= 3 ? 224 : 128
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(content.kicker.uppercased())
                    .font(.system(size: 11, weight: .black)).kerning(1.2)
                    .foregroundStyle(Color(red: 1, green: 0.906, blue: 0.651))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Trail.gradient)
            }
            Text(content.headline)
                .font(.system(size: 30, weight: .black))
                // Two rows of photos leave room for one line.
                .lineLimit(content.photos.count > 3 ? 1 : 2).minimumScaleFactor(0.6)
            if let picture = content.picture, !picture.isEmpty {
                FootprintTrackPictureView(picture: picture)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                Text(content.emptyNote)
                    .font(.system(size: 13))
                    .multilineTextAlignment(.center)
                    .opacity(0.75)
                    .padding(24)
                    .frame(width: Self.inner, height: Self.mapHeight(photos: content.photos.count))
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            }
            if !content.photos.isEmpty { photoGrid }
            Spacer(minLength: 0)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 10) {
                ForEach(content.stats) { stat in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(stat.value).font(.system(size: 22, weight: .black))
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                        Text(stat.title).font(.system(size: 11)).foregroundStyle(Color(red: 0.72, green: 0.745, blue: 0.9))
                    }
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(content.footer).lineLimit(2)
                Spacer(minLength: 8)
                Text("Daypost").fontWeight(.bold)
            }
            .font(.system(size: 11))
            .foregroundStyle(Color(red: 0.63, green: 0.655, blue: 0.82))
        }
        .padding(24)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .foregroundStyle(.white)
        .background(LinearGradient(
            colors: [FootprintPalette.night, Color(red: 0.165, green: 0.118, blue: 0.361), Color(red: 0.231, green: 0.122, blue: 0.369)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        ))
    }

    private var photoGrid: some View {
        let side = (Self.inner - 6) / 3
        let rows = stride(from: 0, to: content.photos.count, by: 3).map { start in
            Array(content.photos[start..<min(start + 3, content.photos.count)])
        }
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(rows[row].indices, id: \.self) { index in
                        Image(decorative: rows[row][index], scale: 1)
                            .resizable().scaledToFill()
                            .frame(width: side, height: side)
                            .clipped()
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Reads the footprint for a poster once, then lays it out for each choice.
@MainActor
private final class FootprintPosterSource {
    var days: [FootprintDay] = []
    var regions: [String: FootprintRegion] = [:]
    var names: [JournalLocationName] = []
    var frequentPlaces: [FootprintFrequentPlace] = []
    private var photoCache: [String: CGImage] = [:]

    func load(model: JournalAppModel) async {
        let store = FootprintStore(rootURL: model.store.rootURL)
        names = model.locationNames
        frequentPlaces = FootprintFrequentPlaces.current
        let loaded = await Task.detached(priority: .userInitiated) {
            (store.summaryDays(), FootprintRegionCache().load())
        }.value
        days = loaded.0
        regions = loaded.1
    }

    func year(of scope: FootprintPosterRequest.Scope) -> String {
        switch scope {
        case let .day(date): String(date.prefix(4))
        case let .period(year):
            year ?? FootprintYearSummary.years(in: days).last
                ?? String(FootprintCalendar.dayString(for: Date(), in: .current).prefix(4))
        case .recent: String(FootprintCalendar.dayString(for: Date(), in: .current).prefix(4))
        }
    }

    func shown(_ scope: FootprintPosterRequest.Scope, style: FootprintPosterStyle) -> [FootprintDay] {
        let filled = days.filter { !$0.isEmpty }
        if style == .year {
            let year = year(of: scope)
            return filled.filter { $0.date.hasPrefix(year) }
        }
        switch scope {
        case let .day(date): return filled.filter { $0.date == date }
        case let .period(year): return year.map { year in filled.filter { $0.date.hasPrefix(year) } } ?? filled
        case let .recent(range, _):
            let today = FootprintCalendar.dayString(for: Date(), in: .current)
            return filled.filter { range.includes($0.date, today: today) }
        }
    }

    func content(
        scope: FootprintPosterRequest.Scope, style: FootprintPosterStyle, trip: String?,
        hidesPrivate: Bool, showsNames: Bool, model: JournalAppModel
    ) async -> FootprintPosterContent {
        let shown = shown(scope, style: style)
        let privacy = hidesPrivate
            ? FootprintSharePrivacy(shared: Set(shown.map(\.date)), history: days, frequentPlaces: frequentPlaces, names: names)
            : .none
        let single = style == .year ? nil : trip
        let names = names
        let track = await Task.detached(priority: .userInitiated) {
            FootprintShareTrack(days: shown, trip: single, privacy: privacy, names: names)
        }.value

        var content = FootprintPosterContent(
            kicker: "Daypost", headline: "", footer: showsNames ? "" : "Place names hidden",
            emptyNote: shown.isEmpty ? "Nothing is recorded here."
                : hidesPrivate ? "No route left to draw: what there is lies near home, work or where you slept, or nothing was tracked."
                : "No route was tracked."
        )
        if style == .year {
            await fillYear(&content, scope: scope, showsNames: showsNames)
        } else {
            fill(&content, scope: scope, shown: shown, trip: single, track: track, showsNames: showsNames)
        }
        if style == .photos {
            content.showsPhotos = true
            content.photos = await photos(from: shown, trip: single, privacy: privacy, model: model)
        }
        content.picture = await FootprintTrackPicture.make(
            lines: track.lines, dots: single == nil ? track.dots : [],
            size: CGSize(width: FootprintPosterView.inner, height: FootprintPosterView.mapHeight(photos: content.photos.count)),
            // A map carries street names, so hiding names drops the map.
            scale: FootprintPosterView.scale, showsMap: showsNames
        )
        return content
    }

    private func fill(
        _ content: inout FootprintPosterContent, scope: FootprintPosterRequest.Scope,
        shown: [FootprintDay], trip: String?, track: FootprintShareTrack, showsNames: Bool
    ) {
        let summary = FootprintOverview(shown, regions: regions)
        switch scope {
        case let .day(date):
            let when = FootprintCalendar.interval(ofDay: date, in: .current)?.start
            content.kicker = "Daypost · " + (when?.formatted(.dateTime.month(.abbreviated).day().year()) ?? date)
            let weekday = when?.formatted(.dateTime.weekday(.wide)) ?? "day"
            let city = showsNames ? summary.cities.first?.name : nil
            content.headline = city.map { "A \(weekday) in \($0)" } ?? "One \(weekday)"
            guard let day = shown.first else { return }
            if let trip, let item = day.trips.first(where: { $0.id == trip }) {
                content.headline = item.mode == .unknown ? "One trip" : "\(item.mode.title) on \(weekday)"
                content.stats = [
                    .init("distance", FootprintFormat.distance(item.distance)),
                    .init("on the move", FootprintFormat.duration(item.duration)),
                ]
                content.footer = showsNames ? city ?? "" : content.footer
                return
            }
            if day.hasMeasuredDistance { content.stats.append(.init("distance", FootprintFormat.distance(day.totalDistance))) }
            content.stats.append(.init(day.stays.count == 1 ? "place" : "places", "\(day.stays.count)"))
            if day.movingDuration > 0 { content.stats.append(.init("on the move", FootprintFormat.duration(day.movingDuration))) }
            if day.photoCount > 0 { content.stats.append(.init(day.photoCount == 1 ? "photo" : "photos", "\(day.photoCount)")) }
            if showsNames { content.footer = track.placeNames.prefix(3).joined(separator: " · ") }
        case let .period(year):
            content.kicker = "Daypost · " + (year ?? "All time")
            content.headline = year.map { "My routes in \($0)" } ?? "Everywhere so far"
            fillTotals(&content, summary, showsNames: showsNames)
        case let .recent(_, title):
            content.kicker = "Daypost · " + title
            content.headline = "Where I've been"
            fillTotals(&content, summary, showsNames: showsNames)
        }
    }

    private func fillYear(_ content: inout FootprintPosterContent, scope: FootprintPosterRequest.Scope, showsNames: Bool) async {
        let input = (year(of: scope), days, regions, frequentPlaces, names)
        let summary = await Task.detached(priority: .userInitiated) {
            FootprintYearSummary(year: input.0, days: input.1, regions: input.2, frequentPlaces: input.3, names: input.4)
        }.value
        content.kicker = "Daypost · " + summary.year
        content.headline = "Your \(summary.year) in places"
        content.stats = [.init(summary.dayCount == 1 ? "day recorded" : "days recorded", summary.dayCount.formatted())]
        if summary.distance > 0 { content.stats.append(.init("travelled", FootprintFormat.distance(summary.distance))) }
        if !summary.cities.isEmpty {
            // With areas still unnamed, "new" cannot be claimed.
            if summary.unnamedAreas == 0 {
                content.stats.append(.init(summary.newCities.count == 1 ? "new city" : "new cities", "\(summary.newCities.count)"))
            } else {
                content.stats.append(.init(summary.cities.count == 1 ? "city" : "cities", "\(summary.cities.count)"))
            }
            content.stats.append(.init(summary.countries.count == 1 ? "country" : "countries", "\(summary.countries.count)"))
        }
        if showsNames {
            let names = summary.cities.prefix(3).map(\.name)
            content.footer = names.isEmpty ? "" : "Most days: " + names.joined(separator: " · ")
        }
    }

    private func fillTotals(_ content: inout FootprintPosterContent, _ summary: FootprintOverview, showsNames: Bool) {
        content.stats = [.init(summary.dayCount == 1 ? "day" : "days", summary.dayCount.formatted())]
        if summary.distance > 0 { content.stats.append(.init("travelled", FootprintFormat.distance(summary.distance))) }
        addPlaceCounts(&content, summary)
        if showsNames { content.footer = mostDays(summary) }
    }

    private func addPlaceCounts(_ content: inout FootprintPosterContent, _ summary: FootprintOverview) {
        guard !summary.cities.isEmpty else { return }
        content.stats.append(.init(summary.cities.count == 1 ? "city" : "cities", "\(summary.cities.count)"))
        content.stats.append(.init(summary.countries.count == 1 ? "country" : "countries", "\(summary.countries.count)"))
    }

    private func mostDays(_ summary: FootprintOverview) -> String {
        let names = summary.cities.prefix(3).map(\.name)
        return names.isEmpty ? "" : "Most days: " + names.joined(separator: " · ")
    }

    // MARK: Photos

    static let photoLimit = 6
    private static let datesSearched = 12

    /// Up to six photos from the shared days, spread across them.
    private func photos(
        from shown: [FootprintDay], trip: String?, privacy: FootprintSharePrivacy, model: JournalAppModel
    ) async -> [CGImage] {
        #if UI_TEST_SUPPORT
        if let tiles = FootprintUITestSeed.posterPhotosIfRequested(limit: Self.photoLimit) { return tiles }
        #endif
        guard model.mediaLibrary.authorizationState().canRead else { return [] }
        // Over long periods, the days with the most photos are enough.
        let picked = shown.count <= Self.datesSearched ? shown : Array(
            shown.sorted { ($0.photoCount, $0.date) > ($1.photoCount, $1.date) }.prefix(Self.datesSearched)
        ).sorted { $0.date < $1.date }
        var found: [MediaRef] = []
        for day in picked {
            let zone = TimeZone(identifier: day.timeZone) ?? .current
            guard var window = FootprintCalendar.interval(ofDay: day.date, in: zone) else { continue }
            if let trip {
                guard let item = day.trips.first(where: { $0.id == trip }) else { continue }
                window = DateInterval(start: item.start, end: max(item.end, item.start))
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            var refs = await model.mediaLibrary.mediaRefs(on: window.start, calendar: calendar)
            if !calendar.isDate(window.start, inSameDayAs: window.end) {
                refs += await model.mediaLibrary.mediaRefs(on: window.end, calendar: calendar)
            }
            found += refs.filter { ref in
                guard ref.mediaType == .photo, let taken = ref.creationDate, window.contains(taken) else { return false }
                let coordinate = ref.latitude.flatMap { latitude in
                    ref.longitude.map { FootprintCoordinate(latitude: latitude, longitude: $0) }
                }
                return privacy.allowsPhoto(coordinate: coordinate, taken: taken, days: [day])
            }
        }
        guard !found.isEmpty else { return [] }
        let step = max(Double(found.count) / Double(Self.photoLimit), 1)
        let spread = stride(from: 0.0, to: Double(found.count), by: step).prefix(Self.photoLimit).map { found[Int($0)] }
        var images: [CGImage] = []
        for ref in spread {
            if let image = await image(for: ref) { images.append(image) }
        }
        return images
    }

    private func image(for ref: MediaRef) async -> CGImage? {
        guard let identifier = ref.localIdentifier else { return nil }
        if let cached = photoCache[identifier] { return cached }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else { return nil }
        let loaded = await PhotoKitPreviewLoader.image(
            for: asset, targetSize: CGSize(width: 420, height: 420), contentMode: .aspectFill,
            deliveryMode: .highQualityFormat, resizeMode: .exact, isNetworkAccessAllowed: true, timeoutSeconds: 20
        )
        #if os(iOS)
        // Redrawn, so the camera's rotation is applied to the pixels.
        let image = loaded.value.flatMap { image in
            UIGraphicsImageRenderer(size: image.size).image { _ in image.draw(at: .zero) }.cgImage
        }
        #else
        let image = loaded.value?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        photoCache[identifier] = image
        return image
    }
}

/// Picks a style and what to leave out, shows the very picture that will be
/// sent, and shares it.
struct FootprintPosterSheet: View {
    var request: FootprintPosterRequest
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var style: FootprintPosterStyle
    @State private var trip: String?
    @AppStorage("footprint.share.hidePrivate") private var hidesPrivate = true
    @AppStorage("footprint.share.showNames") private var showsNames = true
    @State private var source = FootprintPosterSource()
    @State private var isLoaded = false
    @State private var rendered: CGImage?
    /// The choices `rendered` was made with; sharing waits for a match.
    @State private var renderedKey: String?
    @State private var note: String?

    init(request: FootprintPosterRequest) {
        self.request = request
        _style = State(initialValue: request.style)
    }

    private var key: String { "\(isLoaded)|\(style.rawValue)|\(trip ?? "")|\(hidesPrivate)|\(showsNames)" }
    private var isCurrent: Bool { renderedKey == key }

    private var trips: [FootprintTrip] {
        guard case .day = request.scope, style != .year else { return [] }
        return source.shown(request.scope, style: .route).first?.trips.filter { $0.source != .photo } ?? []
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                preview
                controls
            }
            .padding(16)
            .navigationTitle("Share Poster")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .accessibilityIdentifier("footprint-poster-close")
                }
            }
        }
        .presentationDetents([.large])
        .task {
            Analytics.shared.log(.footprintShareTapped)
            await source.load(model: model)
            isLoaded = true
        }
        .task(id: key) { await render() }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 720)
        #endif
    }

    private var preview: some View {
        ZStack {
            if let rendered {
                Image(decorative: rendered, scale: FootprintPosterView.scale)
                    .resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .opacity(isCurrent ? 1 : 0.5)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: "Poster preview, \(rendered.width) by \(rendered.height)"))
                    .accessibilityIdentifier("footprint-poster-preview")
            }
            if !isCurrent { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Picker("Style", selection: $style) {
                ForEach(FootprintPosterStyle.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("footprint-poster-style")
            if trips.count > 1 {
                Picker("Track", selection: $trip) {
                    Text("Whole day").tag(String?.none)
                    ForEach(trips) { item in
                        Text("\(item.mode == .unknown ? "Trip" : item.mode.title) · \(item.start.formatted(date: .omitted, time: .shortened)) · \(FootprintFormat.distance(item.distance))")
                            .tag(String?.some(item.id))
                    }
                }
                .accessibilityIdentifier("footprint-poster-track")
            }
            Toggle(isOn: $hidesPrivate) {
                label("Hide home, work and sleep", "Trims 500 m around them")
            }
            .accessibilityIdentifier("footprint-poster-privacy")
            Toggle(isOn: $showsNames) {
                label("Show place names", "Off shows only the route, with no map")
            }
            .accessibilityIdentifier("footprint-poster-names")
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("footprint-poster-note")
            }
            share
        }
    }

    private func label(_ title: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.subheadline)
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var share: some View {
        if let rendered, isCurrent {
            let image = Image(decorative: rendered, scale: 1)
            ShareLink(item: image, preview: SharePreview("Footprint poster", image: image)) {
                Text("Share Image")
            }
            .buttonStyle(FootprintPrimaryButtonStyle())
            .accessibilityIdentifier("footprint-poster-share")
        } else {
            // Never the previous picture: it may show what was just hidden.
            Button("Share Image") {}
                .buttonStyle(FootprintPrimaryButtonStyle())
                .disabled(true)
        }
    }

    private func render() async {
        guard isLoaded else { return }
        let wanted = key
        let content = await source.content(
            scope: request.scope, style: style, trip: trips.contains { $0.id == trip } ? trip : nil,
            hidesPrivate: hidesPrivate, showsNames: showsNames, model: model
        )
        guard !Task.isCancelled, wanted == key else { return }
        let renderer = ImageRenderer(
            content: FootprintPosterView(content: content).environment(\.colorScheme, .dark)
        )
        renderer.scale = FootprintPosterView.scale
        renderer.isOpaque = true
        rendered = renderer.cgImage
        renderedKey = rendered == nil ? nil : wanted
        if rendered == nil {
            note = "The picture could not be drawn."
        } else if content.showsPhotos, content.photos.isEmpty {
            note = model.mediaLibrary.authorizationState().canRead
                ? "No photo to add: none from this time, or all were taken somewhere hidden."
                : "Photos access is off, so no photos can be added."
        } else if showsNames, content.picture?.map == nil, content.picture?.isEmpty == false {
            note = "The map couldn't be loaded, so only the route is drawn."
        } else {
            note = nil
        }
    }
}

#if UI_TEST_SUPPORT
extension FootprintUITestSeed {
    /// Plain tiles, to see the photo layout where the library is switched off.
    static func posterPhotosIfRequested(limit: Int) -> [CGImage]? {
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_POSTER_PHOTOS"] == "1" else { return nil }
        return (0..<limit).compactMap { index in
            guard let context = CGContext(
                data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            context.setFillColor(red: CGFloat(index) / 6, green: 0.5, blue: 0.8, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
            return context.makeImage()
        }
    }
}
#endif
