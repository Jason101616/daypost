import SwiftUI
import UIKit
import WidgetKit

// Widgets only read what the app last wrote; nothing is computed here.

struct FootprintEntry: TimelineEntry {
    var date: Date
    /// Nil until Daypost has written one.
    var snapshot: FootprintWidgetSnapshot?
}

struct FootprintProvider: TimelineProvider {
    private func entry(at date: Date, _ stored: FootprintWidgetSnapshot?) -> FootprintEntry {
        FootprintEntry(date: date, snapshot: stored?.current(at: date))
    }

    func placeholder(in context: Context) -> FootprintEntry {
        FootprintEntry(date: Date(), snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (FootprintEntry) -> Void) {
        completion(entry(at: Date(), FootprintWidgetStore.shared?.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FootprintEntry>) -> Void) {
        let now = Date()
        let stored = FootprintWidgetStore.shared?.read()
        // The day turning over and a pause running out need no app.
        let turns = [stored?.dayEnd, stored?.pausedUntil].compactMap { $0 }
            .filter { $0 > now && $0 < now.addingTimeInterval(86_400) }
        let entries = ([now] + turns.sorted()).map { entry(at: $0, stored) }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600))))
    }
}

struct FootprintTodayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DaypostFootprintToday", provider: FootprintProvider()) { entry in
            FootprintTodayView(entry: entry)
                .widgetURL(URL(string: "daypost://footprint/today"))
        }
        .configurationDisplayName("Today's Footprint")
        .description("Today's track, distance and places.")
        .supportedFamilies([
            .systemSmall, .systemMedium, .systemLarge,
            .accessoryCircular, .accessoryRectangular, .accessoryInline
        ])
        .contentMarginsDisabled()
    }
}

private struct FootprintTodayView: View {
    @Environment(\.widgetFamily) private var family
    var entry: FootprintEntry

    private var places: Int { entry.snapshot?.stays ?? 0 }
    private var placesTitle: String { places == 1 ? "place" : "places" }
    private var distance: String { length(entry.snapshot?.distance ?? 0) }
    private var weekDistance: String { length(entry.snapshot?.week.reduce(0) { $0 + $1.distance } ?? 0) }

    private func length(_ metres: Double) -> String {
        Measurement(value: metres, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }
    private var recording: FootprintWidgetSnapshot.Recording {
        entry.snapshot?.recording(at: entry.date) ?? .off
    }
    private var status: (title: String, color: Color) {
        switch recording {
        case .recording: ("Recording", gold)
        case .paused: ("Paused", .white.opacity(0.45))
        case .off: ("Off", .white.opacity(0.45))
        case .needsAttention: ("Check location", .red)
        }
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: recording == .recording ? "shoeprints.fill" : "pause.fill").font(.caption2)
                    // The number, with its unit underneath.
                    Text(distance.prefix { $0 != " " }).font(.headline).monospacedDigit().minimumScaleFactor(0.5)
                    Text(distance.drop { $0 != " " }.dropFirst()).font(.system(size: 9))
                }
                .padding(4)
            }
            .containerBackground(for: .widget) {}
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                Label("Today", systemImage: "shoeprints.fill").font(.headline).widgetAccentable()
                Text("\(distance) · \(places) \(placesTitle)").monospacedDigit()
                Text(status.title).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .containerBackground(for: .widget) {}
        case .accessoryInline:
            Label("Today · \(distance) · \(places) \(placesTitle)", systemImage: "shoeprints.fill")
                .containerBackground(for: .widget) {}
        case .systemMedium:
            HStack(spacing: 0) {
                TrackMap(snapshot: entry.snapshot)
                    .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 8) {
                    header
                    figure(distance, "distance")
                    figure("\(places)", placesTitle)
                    figure(weekDistance, "last 7 days")
                }
                .padding(14)
                .frame(width: 138, alignment: .leading)
            }
            .onNight()
        case .systemLarge:
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    header
                    HStack {
                        figure(distance, "distance").frame(maxWidth: .infinity, alignment: .leading)
                        figure("\(places)", placesTitle).frame(maxWidth: .infinity, alignment: .leading)
                        figure(weekDistance, "last 7 days").frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(14)
                TrackMap(snapshot: entry.snapshot)
                WeekBars(week: entry.snapshot?.week ?? [])
                    .frame(height: 84)
                    .padding(14)
            }
            .onNight()
        default:
            VStack(alignment: .leading, spacing: 6) {
                header
                Spacer(minLength: 0)
                Text(distance).font(.system(size: 30, weight: .heavy, design: .rounded)).monospacedDigit()
                Text("today").font(.caption2).opacity(0.65)
                Text("\(places) \(placesTitle)").font(.headline).monospacedDigit()
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(14)
            .onNight()
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Circle().fill(status.color).frame(width: 8, height: 8)
            Text("Today").font(.caption.weight(.bold)).foregroundStyle(gold)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Today, \(status.title)")
    }

    private func figure(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.headline).monospacedDigit()
            Text(title).font(.caption2).opacity(0.65)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

private extension View {
    func onNight() -> some View {
        foregroundStyle(.white).containerBackground(for: .widget) { night }
    }
}

/// Today's routes over the streets the app saved, or on their own when it has
/// none that fit.
private struct TrackMap: View {
    var snapshot: FootprintWidgetSnapshot?

    var body: some View {
        let coordinates = snapshot?.coordinates ?? []
        let saved = snapshot?.map
        let image = saved == nil ? nil : FootprintWidgetStore.shared.flatMap { UIImage(contentsOfFile: $0.mapURL.path) }
        let frame = image == nil ? FootprintWidgetSnapshot.MapFrame.fitting(coordinates) : saved
        ZStack {
            Color.white.opacity(0.07)
            if let snapshot, let frame {
                GeometryReader { proxy in
                    // The square frame fits inside the tile; the saved map is
                    // wider than the frame, to fill wide tiles.
                    let side = min(proxy.size.width, proxy.size.height)
                    let place: ([Double]) -> CGPoint = {
                        let unit = frame.unit(latitude: $0[0], longitude: $0[1])
                        return CGPoint(
                            x: proxy.size.width / 2 + (unit.x - 0.5) * side,
                            y: proxy.size.height / 2 + (unit.y - 0.5) * side
                        )
                    }
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: side * FootprintWidgetSnapshot.MapFrame.imageAspect, height: side)
                            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    }
                    Path { path in
                        for route in snapshot.track {
                            path.addLines(route.map(place))
                        }
                    }
                    .stroke(
                        image == nil ? gold : Color(red: 0.898, green: 0.282, blue: 0.498),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                    )
                    ForEach(Array(snapshot.places.enumerated()), id: \.offset) { _, coordinate in
                        Circle()
                            .fill(night)
                            .overlay(Circle().stroke(gold, lineWidth: 2))
                            .frame(width: 8, height: 8)
                            .position(place(coordinate))
                    }
                }
                .widgetAccentable()
            } else {
                Text("No track yet today").font(.caption2).foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center).padding(8)
            }
        }
        // Cropping the saved map loses its mark, so it is put back.
        .overlay(alignment: .bottomLeading) {
            if image != nil {
                Text("\u{F8FF} Maps")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.65))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.85), in: Capsule())
                    .padding(.leading, 12)
                    .padding(.bottom, 8)
            }
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(frame == nil ? "No track yet today" : "Map of today's track")
    }
}

/// Distance on each of the last seven days.
private struct WeekBars: View {
    var week: [FootprintWidgetSnapshot.Day]

    var body: some View {
        let peak = max(week.map(\.distance).max() ?? 0, 1)
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(Array(week.enumerated()), id: \.element.date) { index, day in
                VStack(spacing: 4) {
                    GeometryReader { proxy in
                        VStack {
                            Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(index == week.count - 1 ? gold : .white.opacity(0.3))
                                .frame(height: max(3, proxy.size.height * day.distance / peak))
                        }
                    }
                    Text(weekday(day.date)).font(.caption2).opacity(0.65)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(weekday(day.date)), "
                        + Measurement(value: day.distance, unit: UnitLength.meters)
                        .formatted(.measurement(width: .wide, usage: .road))
                )
            }
        }
    }

    private func weekday(_ day: String) -> String {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = Calendar.current.date(
            from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)
        ) else { return "" }
        return date.formatted(.dateTime.weekday(.narrow))
    }
}
