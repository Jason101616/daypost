import Charts
import LocalJournalCore
import SwiftUI
#if os(iOS)
import CoreMotion
import Observation
#endif

/// Heights and short lengths in the units this device uses.
enum FootprintUnits {
    static var isMetric: Bool { Locale.current.measurementSystem == .metric }

    static func heightValue(_ metres: Double) -> Double { isMetric ? metres : metres * 3.28084 }

    static func height(_ metres: Double) -> String {
        "\(Int(heightValue(metres).rounded())) \(isMetric ? "m" : "ft")"
    }

    static func speed(_ metresPerSecond: Double) -> String {
        Measurement(value: max(0, metresPerSecond), unit: UnitSpeed.metersPerSecond)
            .converted(to: isMetric ? .kilometersPerHour : .milesPerHour)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1))))
    }
}

struct FootprintStat: Identifiable, Equatable {
    var title: String
    var value: String
    var id: String { title }

    init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }
}

/// Distance for each clock hour as a filled curve, height as a line on its
/// own scale. Drag to read an hour.
struct FootprintHourlyChart: View {
    var hours: [FootprintHour]
    var isToday: Bool

    @State private var chosen: Int?

    private var peak: Double { max(hours.map(\.distance).max() ?? 0, 100) }
    private var heights: [(hour: Int, metres: Double)] {
        hours.compactMap { hour in hour.altitude.map { (hour.hour, $0) } }
    }

    var body: some View {
        // Height shares the plot, scaled so its own range fills most of it.
        let low = min(heights.map(\.metres).min() ?? 0, 0)
        let high = max(heights.map(\.metres).max() ?? 0, low + 10)
        let selected = chosen.flatMap { index in hours.first { $0.hour == index } }
        VStack(alignment: .leading, spacing: 2) {
            Chart {
                ForEach(hours) { hour in
                    AreaMark(x: .value("Hour", hour.hour), y: .value("Distance", hour.distance))
                        .foregroundStyle(LinearGradient(
                            colors: [Trail.colors[2].opacity(0.55), Trail.colors[2].opacity(0.05)],
                            startPoint: .top, endPoint: .bottom
                        ))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Hour", hour.hour), y: .value("Distance", hour.distance), series: .value("Series", "Distance"))
                        .foregroundStyle(Trail.colors[2])
                        .interpolationMethod(.monotone)
                }
                ForEach(heights, id: \.hour) { item in
                    LineMark(
                        x: .value("Hour", item.hour), y: .value("Height", (item.metres - low) / (high - low) * peak),
                        series: .value("Series", "Height")
                    )
                    .foregroundStyle(Color.green)
                    .interpolationMethod(.monotone)
                }
                if let selected {
                    RuleMark(x: .value("Hour", selected.hour))
                        .foregroundStyle(FootprintPalette.secondary.opacity(0.4))
                }
            }
            .chartXScale(domain: 0...23)
            .chartYScale(domain: 0...(peak * 1.15))
            .chartXAxis {
                AxisMarks(values: Array(stride(from: 1, through: 23, by: 2))) { _ in
                    AxisValueLabel(anchor: .top).font(.caption2)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisValueLabel {
                        if let metres = value.as(Double.self) { Text(FootprintFormat.distance(metres)).font(.caption2) }
                    }
                }
                if !heights.isEmpty {
                    AxisMarks(position: .trailing, values: [0, peak / 2, peak]) { value in
                        AxisValueLabel {
                            if let drawn = value.as(Double.self) {
                                Text(FootprintUnits.height(low + drawn / peak * (high - low))).font(.caption2)
                            }
                        }
                    }
                }
            }
            .chartXSelection(value: $chosen)
            .frame(height: 88)
            Text(caption(selected))
                .font(.caption2).monospacedDigit()
                .foregroundStyle(FootprintPalette.secondary)
        }
        .sensoryFeedback(.selection, trigger: chosen)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Distance and height by hour")
        .accessibilityIdentifier("footprint-hourly")
    }

    private func caption(_ hour: FootprintHour?) -> String {
        guard let hour else {
            return heights.isEmpty ? "Distance by hour" : "Distance (blue) and height (green) by hour"
        }
        let height = hour.altitude.map { " · height \(FootprintUnits.height($0))" } ?? ""
        return "\(hour.hour)h–\(hour.hour + 1)h · \(FootprintFormat.distance(hour.distance))\(height)"
    }
}

/// The day's stays over the map: when, and where.
struct FootprintStayChips: View {
    var stays: [FootprintStay]
    /// How many rows there is room for; the count is always shown.
    var shown: Int
    var zone: TimeZone
    var title: (FootprintStay) -> String
    var select: (FootprintStay) -> Void
    var open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(stays.suffix(max(0, shown))) { stay in
                Button { select(stay) } label: {
                    Text("\(FootprintFormat.time(stay.arrival, zone: zone))  \(title(stay))")
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Trail.colors[2].opacity(0.88), in: Capsule())
                }
            }
            Button(action: open) {
                Label(stays.count == 1 ? "1 stay" : "\(stays.count) stays", systemImage: "mappin.and.ellipse")
                    .fontWeight(.bold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(FootprintPalette.night.opacity(0.9), in: Capsule())
            }
            .accessibilityIdentifier("footprint-stay-chips")
        }
        .buttonStyle(.plain)
        .font(.footnote)
        .foregroundStyle(.white)
        .frame(maxWidth: 230, alignment: .leading)
    }
}

struct FootprintShareContent: Identifiable {
    var title: String
    var lines: [[FootprintCoordinate]]
    var stats: [FootprintStat]
    var id: String { title }
}

/// A picture of the route and its numbers, without a map underneath.
private struct FootprintShareCard: View {
    var content: FootprintShareContent

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(content.title).font(.title3.weight(.bold))
            Canvas { context, size in
                let all = content.lines.flatMap { $0 }
                guard let minX = all.map(\.longitude).min(), let maxX = all.map(\.longitude).max(),
                      let minY = all.map(\.latitude).min(), let maxY = all.map(\.latitude).max() else { return }
                let width = max(maxX - minX, 0.001), height = max(maxY - minY, 0.001)
                let scale = min((size.width - 12) / width, (size.height - 12) / height)
                let left = (size.width - width * scale) / 2, top = (size.height - height * scale) / 2
                for line in content.lines {
                    var path = Path()
                    for (index, point) in line.enumerated() {
                        let place = CGPoint(x: left + (point.longitude - minX) * scale, y: top + (maxY - point.latitude) * scale)
                        if index == 0 { path.move(to: place) } else { path.addLine(to: place) }
                    }
                    context.stroke(path, with: .color(Trail.colors[1]), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                }
            }
            .frame(height: 220)
            HStack {
                ForEach(content.stats) { stat in
                    VStack(spacing: 2) {
                        Text(stat.value).font(.title3).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                        Text(stat.title).font(.caption).opacity(0.7)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            Text("Daypost").font(.caption.weight(.bold)).opacity(0.6)
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(width: 340)
        .background(FootprintPalette.night)
    }
}

struct FootprintShareSheet: View {
    var content: FootprintShareContent
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var scale
    @State private var picture: Image?

    var body: some View {
        VStack(spacing: 16) {
            FootprintShareCard(content: content)
                .clipShape(RoundedRectangle(cornerRadius: 20))
            if let picture {
                ShareLink(item: picture, preview: SharePreview(content.title, image: picture)) {
                    Text("Share picture")
                }
                .buttonStyle(FootprintPrimaryButtonStyle())
                .accessibilityIdentifier("footprint-share-picture")
            }
            Button("Close") { dismiss() }
                .accessibilityIdentifier("footprint-share-close")
        }
        .padding(20)
        .presentationDetents([.large])
        .task {
            Analytics.shared.log(.footprintShareTapped)
            let renderer = ImageRenderer(content: FootprintShareCard(content: content))
            renderer.scale = scale
            if let image = renderer.cgImage { picture = Image(decorative: image, scale: scale) }
        }
    }
}

#if os(iOS)
/// Step counts from the motion sensor, which keeps about a week.
@MainActor
@Observable
final class FootprintSteps {
    static let shared = FootprintSteps()

    @ObservationIgnored private let pedometer = CMPedometer()
    private(set) var authorization = CMPedometer.authorizationStatus()

    var isAvailable: Bool {
        #if UI_TEST_SUPPORT
        false
        #else
        CMPedometer.isStepCountingAvailable()
        #endif
    }

    var isAllowed: Bool { authorization == .authorized }
    var canAsk: Bool { isAvailable && authorization == .notDetermined }

    /// Asking for a count is how iOS shows its prompt.
    func request() async {
        let asks = canAsk
        _ = await query(from: Calendar.current.startOfDay(for: Date()), to: Date())
        if asks, authorization != .notDetermined {
            Analytics.shared.log(.permissionResult(kind: .motion, result: isAllowed ? .granted : .denied))
        }
    }

    /// Nil without permission or outside what the sensor remembers; never
    /// raises a prompt.
    func count(from: Date, to: Date) async -> Int? {
        authorization = CMPedometer.authorizationStatus()
        guard isAvailable, isAllowed, to > Date().addingTimeInterval(-7 * 86_400) else { return nil }
        return await query(from: from, to: min(to, Date()))
    }

    private func query(from: Date, to: Date) async -> Int? {
        guard isAvailable, to > from else { return nil }
        let steps: Int? = await withCheckedContinuation { continuation in
            pedometer.queryPedometerData(from: from, to: to) { @Sendable data, _ in
                continuation.resume(returning: data?.numberOfSteps.intValue)
            }
        }
        authorization = CMPedometer.authorizationStatus()
        return steps
    }
}

/// The newest height, speed or accuracy; tap for the next.
@available(iOS 18.0, *)
struct FootprintLiveCard: View {
    @State private var page = 0

    var body: some View {
        if let live = FootprintRecorder.shared.live, -live.time.timeIntervalSinceNow < 300 {
            let pages: [(String, String)] = [
                ("Height", live.altitude.map(FootprintUnits.height) ?? "—"),
                ("Speed", live.speed.map(FootprintUnits.speed) ?? "—"),
                ("Accuracy", live.horizontalAccuracy.map(FootprintUnits.height) ?? "—"),
            ]
            Button {
                withAnimation(Motion.snap) { page = (page + 1) % pages.count }
            } label: {
                VStack(spacing: 3) {
                    Text(pages[page].0).font(.caption2).opacity(0.8)
                    Text(pages[page].1).font(.headline).monospacedDigit().foregroundStyle(FootprintPalette.gold)
                    HStack(spacing: 3) {
                        ForEach(pages.indices, id: \.self) { index in
                            Capsule().fill(index == page ? FootprintPalette.gold : .white.opacity(0.35))
                                .frame(width: index == page ? 10 : 4, height: 4)
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(minWidth: 76)
                .background(FootprintPalette.night.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("footprint-live")
        }
    }
}
#endif
