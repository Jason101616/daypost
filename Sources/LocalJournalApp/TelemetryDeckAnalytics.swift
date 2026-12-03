// Compiled only when Config/Analytics.xcconfig sets ANALYTICS.
#if ANALYTICS && canImport(TelemetryDeck)
import Foundation
import LocalJournalCore
import TelemetryDeck

/// Sends Daypost's own events to TelemetryDeck and nothing else on its own:
/// the SDK's session and install signals are off. `Analytics` serialises calls.
final class TelemetryDeckAnalytics: AnalyticsProvider, @unchecked Sendable {
    private let appID: String
    private var configuration: TelemetryDeck.Config?

    init(appID: String) { self.appID = appID }

    var transmits: Bool { true }

    func start(installID: UUID) {
        let configuration = TelemetryDeck.Config(appID: appID)
        // Always set, so the SDK never falls back to the vendor identifier.
        configuration.defaultUser = installID.uuidString
        configuration.sendNewSessionBeganSignal = false
        configuration.sessionStatsEnabled = false
        configuration.urlSession = URLSession(configuration: .ephemeral)
        configuration.logHandler = nil
        self.configuration = configuration
        TelemetryDeck.initialize(config: configuration)
    }

    func send(_ event: AnalyticsEvent) {
        guard configuration != nil else { return }
        TelemetryDeck.signal(event.name, parameters: event.parameters)
    }

    func stop() {
        if let configuration {
            configuration.analyticsDisabled = true
            self.configuration = nil
            TelemetryDeck.terminate()
        }
        // Signals saved for a later send would otherwise survive opting out.
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent("telemetrysignalcache"))
        }
    }
}
#endif
