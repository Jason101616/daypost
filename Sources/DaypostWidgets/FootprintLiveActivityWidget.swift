import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct DaypostWidgets: WidgetBundle {
    var body: some Widget {
        FootprintTodayWidget()
        FootprintLiveActivityWidget()
        AssistantLiveActivityWidget()
        if #available(iOS 18.0, *) {
            FootprintRecordingControl()
        }
    }
}

let night = Color(red: 0.106, green: 0.129, blue: 0.314)
let gold = Color(red: 1, green: 0.769, blue: 0.180)

struct FootprintLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FootprintActivityAttributes.self) { context in
            LockScreenTiles(state: context.state)
                .activityBackgroundTint(night)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Daypost", systemImage: "shoeprints.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(gold)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    toggle(state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        pair("Distance", state.distance)
                        pair("Places", places(state))
                        pair("Height", state.height)
                        pair("Speed", state.speed)
                    }
                }
            } compactLeading: {
                Image(systemName: state.isPaused ? "pause.fill" : "shoeprints.fill").foregroundStyle(gold)
            } compactTrailing: {
                Text(state.distance).font(.caption.weight(.semibold)).monospacedDigit()
            } minimal: {
                // Only the number fits here.
                Text(state.distance.prefix { $0 != " " })
                    .font(.caption2.weight(.semibold)).monospacedDigit().foregroundStyle(gold)
                    .minimumScaleFactor(0.6)
            }
            .keylineTint(gold)
        }
    }

    private func pair(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private func places(_ state: FootprintActivityAttributes.ContentState) -> String {
    state.places.map(String.init) ?? "—"
}

private func toggle(_ state: FootprintActivityAttributes.ContentState) -> some View {
    Button(intent: ToggleFootprintRecordingIntent()) {
        Label(state.isPaused ? "Resume" : "Pause", systemImage: state.isPaused ? "play.fill" : "pause.fill")
            .font(.caption.weight(.semibold))
    }
    .tint(gold)
}

/// Three tiles: when it was updated, today so far, and right now.
private struct LockScreenTiles: View {
    var state: FootprintActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 8) {
            tile {
                Label("Daypost", systemImage: "shoeprints.fill")
                    .font(.caption.weight(.bold)).foregroundStyle(gold)
                Text("Updated \(state.updated, style: .time)").font(.caption2).opacity(0.75)
                toggle(state)
            }
            tile {
                Text("Today").font(.caption.weight(.bold)).foregroundStyle(gold)
                row("Distance", state.distance)
                row("Places", places(state))
            }
            tile {
                Text(state.isPaused ? "Paused" : "Live").font(.caption.weight(.bold)).foregroundStyle(gold)
                row("Altitude", state.height)
                row("Speed", state.speed)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
    }

    private func row(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption2).opacity(0.65)
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
        }
    }

    private func tile<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4, content: content)
            .frame(maxWidth: .infinity, minHeight: 84, maxHeight: .infinity, alignment: .topLeading)
            .padding(8)
            .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
    }
}
