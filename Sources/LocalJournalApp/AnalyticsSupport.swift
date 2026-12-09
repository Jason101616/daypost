import CoreLocation
import LocalJournalCore
import Observation
import SwiftUI
#if os(iOS)
import UIKit
import WidgetKit
#else
import AppKit
#endif

private struct AnalyticsDefaultsStorage: AnalyticsStorage {
    func string(for key: String) -> String? { UserDefaults.standard.string(forKey: key) }
    func set(_ value: String?, for key: String) { UserDefaults.standard.set(value, forKey: key) }
}

extension Analytics {
    /// Call `Analytics.shared.log(_:)`. Sends nothing until
    /// `AnalyticsBootstrap` installs a sender.
    static let shared = Analytics(storage: AnalyticsDefaultsStorage())
}

/// Picks where analytics go, once, at launch.
@MainActor
enum AnalyticsBootstrap {
    static func install() {
        // Automated runs of a shipping build are not usage.
        guard !InstalledVisualAcceptanceProbe.isRequested,
              !InstalledBusinessBehaviorProbe.isRequested,
              ProcessInfo.processInfo.environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_PROBE"] != "1"
        else { return }
        #if ANALYTICS && canImport(TelemetryDeck)
        let appID = (Bundle.main.object(forInfoDictionaryKey: "DaypostAnalyticsAppID") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !appID.isEmpty {
            let provider = TelemetryDeckAnalytics(appID: appID)
            Analytics.shared.install(provider)
            if !Analytics.shared.isEnabled { provider.stop() }
        }
        #endif
        #if os(iOS)
        // A new user sees the switch on the last welcome page before anything goes.
        if AppOnboarding.isNeeded { Analytics.shared.holdUntilDisclosure() }
        #endif
    }
}

/// One session per stay in the foreground. It follows the application's own
/// notifications: `scenePhase` does not reliably report "active" here. The Mac
/// has no background, so there a session runs until the app is hidden or quits.
struct AnalyticsSessionTracking: ViewModifier {
    #if os(iOS)
    private static let began = UIApplication.willEnterForegroundNotification
    private static let ended = UIApplication.didEnterBackgroundNotification
    private static let quitting = UIApplication.willTerminateNotification
    #else
    private static let began = NSApplication.didBecomeActiveNotification
    private static let ended = NSApplication.didHideNotification
    private static let quitting = NSApplication.willTerminateNotification
    #endif

    func body(content: Content) -> some View {
        content
            .onAppear {
                #if os(iOS)
                // A relaunch by a location event is not someone opening the app.
                guard UIApplication.shared.applicationState != .background else { return }
                #endif
                begin()
            }
            .onReceive(Self.posts(Self.began)) { _ in begin() }
            .onReceive(Self.posts(Self.ended)) { _ in Analytics.shared.sessionEnded() }
            .onReceive(Self.posts(Self.quitting)) { _ in Analytics.shared.sessionEnded() }
    }

    private static func posts(_ name: Notification.Name) -> NotificationCenter.Publisher {
        NotificationCenter.default.publisher(for: name)
    }

    private func begin() {
        Analytics.shared.sessionBegan()
        #if os(iOS)
        guard Analytics.shared.transmits else { return }
        WidgetCenter.shared.getCurrentConfigurations { result in
            if case let .success(widgets) = result, !widgets.isEmpty { Analytics.shared.logOnce(.widgetAdded) }
        }
        #endif
    }
}

extension Analytics {
    /// Reads what the user has answered about location, never where they are.
    func locationPermission(_ status: CLAuthorizationStatus, isPrecise: Bool) {
        switch status {
        case .notDetermined:
            permission(.location, nil)
            permission(.precise, nil)
            permission(.always, nil)
        case .denied, .restricted:
            permission(.location, .denied)
        default:
            permission(.location, .granted)
            permission(.precise, isPrecise ? .granted : .limited)
            permission(.always, status == .authorizedAlways ? .granted : nil)
        }
    }
}

extension AnalyticsTripImportKind {
    init(_ source: TripImportModel.Source) {
        switch source {
        case .link: self = .link
        case .text: self = .text
        case .screenshots: self = .screenshot
        }
    }
}

#if os(iOS)
extension AnalyticsTab {
    init(_ tab: JournalRootTab) {
        switch tab {
        case .editor: self = .entry
        case .today: self = .today
        case .journals: self = .journals
        case .trips: self = .trips
        case .footprint: self = .footprint
        case .me: self = .me
        }
    }
}
#endif

// MARK: - Controls

/// The switch, shared so the welcome pages and Me always agree.
@MainActor
@Observable
final class AnalyticsPreference {
    static let shared = AnalyticsPreference()
    var isOn = Analytics.shared.isEnabled {
        didSet { Analytics.shared.isEnabled = isOn }
    }
}

/// The disclosure on the last welcome page.
struct AnalyticsDisclosure: View {
    @State private var preference = AnalyticsPreference.shared

    var body: some View {
        Toggle(isOn: $preference.isOn) {
            Text("Help improve Daypost — anonymous usage stats, never your entries or places. You can turn this off anytime.")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("onboarding-analytics")
    }
}

/// The rows under Me › Privacy.
struct AnalyticsPrivacyRows: View {
    @State private var preference = AnalyticsPreference.shared
    @State private var showingSent = false
    @State private var didReset = false

    var body: some View {
        // A build without analytics sends nothing, so the switch shows off and
        // can't be turned on; the saved preference is left untouched.
        let transmits = Analytics.shared.transmits
        Toggle(isOn: Binding(
            get: { transmits && preference.isOn },
            set: { if transmits { preference.isOn = $0 } }
        )) {
            Label("Share anonymous usage stats", systemImage: "chart.bar")
        }
        .disabled(!transmits)
        .accessibilityIdentifier("settings-analytics")
        Text(Analytics.shared.transmits
            ? "Which features get used, plus basic app and device details. Never your entries, photos, places, routes or AI keys."
            : "This copy of Daypost was built without analytics, so nothing is sent.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("See what’s sent") { showingSent = true }
                .accessibilityIdentifier("settings-analytics-sent")
            Spacer()
            Button(didReset ? "ID reset" : "Reset analytics ID") {
                Analytics.shared.resetInstallID()
                didReset = true
            }
            .disabled(didReset)
            .accessibilityIdentifier("settings-analytics-reset")
        }
        .controlSize(.small)
        .sheet(isPresented: $showingSent) { AnalyticsSentView() }
    }
}

struct AnalyticsSentView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var records: [AnalyticsRecord] = []

    private var transmits: Bool { Analytics.shared.transmits }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(transmits ? "What’s sent" : "What would be sent").font(.title3.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .accessibilityIdentifier("analytics-sent-done")
            }
            Text("The last \(Analytics.recentLimit) events since Daypost was opened. The TelemetryDeck software adds app version, device model, system version, language, region, time zone and time of day, display and accessibility settings, and a random ID.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if records.isEmpty {
                Text("Nothing yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(records.reversed()) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.event.name).font(.callout.monospaced())
                        let detail = record.event.parameters.sorted { $0.key < $1.key }
                            .map { "\($0.key): \($0.value)" }.joined(separator: ", ")
                        Text([record.date.formatted(date: .omitted, time: .standard), detail]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .listStyle(.plain)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 480)
        #endif
        .onAppear { records = Analytics.shared.recent }
    }
}
