#if os(iOS)
import LocalJournalCore
import Observation
import SwiftUI

/// Saved days as the journal needs them, read once each.
@MainActor
@Observable
final class FootprintDayCache {
    static let shared = FootprintDayCache()

    private var days: [String: FootprintDay?] = [:]
    @ObservationIgnored private var loading = Set<String>()
    @ObservationIgnored private var root: URL?

    func day(_ date: String) -> FootprintDay? { days[date] ?? nil }

    func load(_ date: String, root: URL, refresh: Bool = false) async {
        if self.root != root {
            self.root = root
            days = [:]
            loading = []
        }
        guard refresh || days[date] == nil, loading.insert(date).inserted else { return }
        let loaded = await Task.detached(priority: .utility) {
            try? FootprintStore(rootURL: root).day(date)
        }.value
        loading.remove(date)
        if self.root == root { days[date] = .some(loaded) }
    }
}

/// The thinned route of a day, for small drawings such as the editor strip.
enum FootprintMiniTrail {
    static func path(_ day: FootprintDay) -> [FootprintCoordinate] {
        FootprintPath.thinned(day.trips.sorted { $0.start < $1.start }.flatMap(\.drawnCoordinates), to: 12)
    }
}

/// A route scaled to fill its frame, north up.
struct TrailShape: Shape {
    var path: [FootprintCoordinate]

    func path(in rect: CGRect) -> Path {
        let xs = path.map(\.longitude), ys = path.map(\.latitude)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
            return Path()
        }
        let width = max(maxX - minX, 0.0001), height = max(maxY - minY, 0.0001)
        let scale = min(rect.width / width, rect.height / height)
        let offsetX = rect.midX - width * scale / 2, offsetY = rect.midY - height * scale / 2
        var drawn = Path()
        for (index, coordinate) in path.enumerated() {
            let point = CGPoint(
                x: offsetX + (coordinate.longitude - minX) * scale,
                y: offsetY + (maxY - coordinate.latitude) * scale
            )
            if index == 0 { drawn.move(to: point) } else { drawn.addLine(to: point) }
        }
        return drawn
    }
}

/// Under an entry: the places of that day, and the way into the day's map.
struct EditorFootprintSection: View {
    @Environment(JournalAppModel.self) private var model
    var date: Date

    @State private var chosen: String?
    @State private var showingDay = false

    private var dayString: String { FootprintRouter.dayString(forCalendarDate: date) }

    var body: some View {
        let day = FootprintDayCache.shared.day(dayString)
        VStack(alignment: .leading, spacing: 10) {
            if model.isLocationSurfacesEnabled, let day, !day.isEmpty {
                if !day.stays.isEmpty { chips(day) }
                strip(day)
            }
        }
        .task(id: dayString) {
            await FootprintDayCache.shared.load(dayString, root: model.store.rootURL, refresh: true)
        }
        .fullScreenCover(isPresented: $showingDay, onDismiss: {
            Task { await FootprintDayCache.shared.load(dayString, root: model.store.rootURL, refresh: true) }
        }) {
            FootprintDayScreen(date: dayString)
                .environment(model)
                .preferredColorScheme(.light)
        }
    }

    private func title(_ stay: FootprintStay) -> String {
        FootprintPlaceNames.title(for: stay, in: model.locationNames) ?? "Unnamed place"
    }

    private func chips(_ day: FootprintDay) -> some View {
        let zone = TimeZone(identifier: day.timeZone) ?? .current
        return VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(day.stays) { stay in
                        let isChosen = chosen == stay.id
                        Button {
                            withAnimation(Motion.snap) { chosen = isChosen ? nil : stay.id }
                        } label: {
                            Text(title(stay))
                                .font(.footnote.weight(.bold))
                                .lineLimit(1)
                                .foregroundStyle(isChosen ? .white : FootprintPalette.ink)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .background(isChosen ? FootprintPalette.night : FootprintPalette.card, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("editor-place-chip")
                    }
                }
            }
            .scrollIndicators(.hidden)
            if let stay = day.stays.first(where: { $0.id == chosen }) {
                Text("\(title(stay)) · \(FootprintFormat.time(stay.arrival, zone: zone)) – \(FootprintFormat.time(stay.departure, zone: zone)) · stayed \(FootprintFormat.duration(stay.duration))")
                    .font(.footnote)
                    .foregroundStyle(FootprintPalette.secondary)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .sensoryFeedback(.selection, trigger: chosen)
    }

    private func strip(_ day: FootprintDay) -> some View {
        Button {
            showingDay = true
        } label: {
            HStack(spacing: 12) {
                TrailShape(path: FootprintMiniTrail.path(day))
                    .stroke(Trail.gradient, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .padding(10)
                    .frame(width: 96, height: 60)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text((["Footprint", day.stays.count == 1 ? "1 place" : "\(day.stays.count) places"]
                        + (day.hasMeasuredDistance ? [FootprintFormat.distance(day.totalDistance)] : []))
                        .joined(separator: " · "))
                        .font(.subheadline.weight(.black))
                        .foregroundStyle(.white)
                    Text("Tap to replay the day")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(FootprintPalette.night, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("editor-footprint-strip")
    }
}
#endif
