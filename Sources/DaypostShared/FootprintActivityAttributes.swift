#if os(iOS)
import ActivityKit
import AppIntents
import Foundation

/// What the Live Activity shows. The app words every value, so the widget
/// only lays it out.
struct FootprintActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var updated: Date
        /// Optional, so an activity started by an earlier version still reads.
        var places: Int?
        var distance: String
        var height: String
        var speed: String
        var isPaused: Bool
    }
}

/// Set by the app. The intent runs in the app's process; the widget only
/// needs the type.
@MainActor
enum FootprintActivityActions {
    static var toggle: (@MainActor () -> Void)?
    /// Returns once the widgets and Control Center can read the result.
    static var setRecording: (@MainActor (Bool) async -> Void)?
}

/// The Control Center switch. As a Live Activity intent it runs in the app's
/// process, where the recorder is.
@available(iOS 18.0, *)
struct SetFootprintRecordingIntent: SetValueIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Recording"
    static let isDiscoverable = false

    @Parameter(title: "Recording")
    var value: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        await FootprintActivityActions.setRecording?(value)
        return .result()
    }
}

struct ToggleFootprintRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause or Resume Recording"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        FootprintActivityActions.toggle?()
        return .result()
    }
}
#endif
