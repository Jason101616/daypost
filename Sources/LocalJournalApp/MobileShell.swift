#if os(iOS)
import LocalJournalCore
import SwiftUI

enum JournalRootTab: String, Hashable {
    case editor
    case today
    case journals
    case trips
    case footprint
    case me

    static let bar: [JournalRootTab] = [.today, .journals, .trips, .footprint, .me]

    var title: String {
        switch self {
        case .editor: "Entry"
        case .today: "Today"
        case .journals: "Journal"
        case .trips: "Trips"
        case .footprint: "Footprint"
        case .me: "Me"
        }
    }

    var symbol: String {
        switch self {
        case .editor: "square.and.pencil"
        case .today: "sun.max"
        case .journals: "book.closed"
        case .trips: "suitcase"
        case .footprint: "point.bottomleft.forward.to.point.topright.scurvepath"
        case .me: "person.crop.circle"
        }
    }

    /// Where a launch lands: the tab last used, Journal otherwise.
    @MainActor static func initial(stored: String) -> JournalRootTab {
        // Automated probes and UI tests measure the journal list.
        if InstalledVisualAcceptanceProbe.isRequested
            || InstalledBusinessBehaviorProbe.isRequested
            || ProcessInfo.processInfo.environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_PROBE"] == "1" {
            return .journals
        }
        #if UI_TEST_SUPPORT
        return ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_INITIAL_TAB"]
            .flatMap(JournalRootTab.init) ?? .journals
        #else
        let tab = JournalRootTab(rawValue: stored) ?? .journals
        return tab == .editor ? .journals : tab
        #endif
    }
}

/// The dot on the Footprint tab: gold while recording, red when something
/// needs fixing, nothing when recording is off or paused.
@MainActor
enum FootprintTabDot {
    static var color: Color? {
        guard let recording = FootprintRecordingSnapshot.current,
              recording.settings.isOn else { return nil }
        if !recording.isAllowed || !recording.hasAlways || !recording.isPrecise { return .red }
        return recording.settings.isPaused(at: Date()) ? nil : FootprintPalette.gold
    }
}

struct MobileTabBar: View {
    var selected: JournalRootTab
    var select: (JournalRootTab) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(JournalRootTab.bar, id: \.self) { tab in
                item(tab)
            }
        }
        .padding(.top, 6)
        .frame(height: 52, alignment: .top)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            Color.white
                .overlay(alignment: .top) { Color.black.opacity(0.1).frame(height: 0.5) }
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private func item(_ tab: JournalRootTab) -> some View {
        let isSelected = tab == selected
        let dot = tab == .footprint ? FootprintTabDot.color : nil
        return Button {
            select(tab)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 20, weight: isSelected ? .bold : .regular))
                    .symbolEffect(.bounce, value: isSelected)
                    .frame(height: 24)
                    .overlay(alignment: .topTrailing) {
                        if let dot {
                            Circle()
                                .fill(dot)
                                .frame(width: 8, height: 8)
                                .offset(x: 5, y: -1)
                        }
                    }
                Text(tab.title)
                    .font(.system(size: 10, weight: isSelected ? .heavy : .semibold))
            }
            .foregroundStyle(isSelected ? FootprintPalette.night : Color(white: 0.55))
            .animation(.easeInOut(duration: 0.3), value: dot)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityValue(dot == nil ? "" : dot == .red ? "Needs attention" : "Recording")
        .accessibilityIdentifier("mobile-tab-\(tab.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif
