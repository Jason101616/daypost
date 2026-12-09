#if os(iOS)
import AppIntents
import Foundation
import LocalJournalCore

// Shortcuts and Siri. Chinese titles are in Sources/DaypostShortcuts.

enum FootprintModeOption: String, AppEnum {
    case batterySaver, balanced, highAccuracy

    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Recording Mode", table: "Shortcuts")
    )
    static let caseDisplayRepresentations: [FootprintModeOption: DisplayRepresentation] = [
        .batterySaver: DisplayRepresentation(
            title: LocalizedStringResource("Battery Saver", table: "Shortcuts"),
            synonyms: [LocalizedStringResource("Power Saver", table: "Shortcuts")]
        ),
        .balanced: DisplayRepresentation(
            title: LocalizedStringResource("Balanced", table: "Shortcuts"),
            synonyms: [LocalizedStringResource("Normal", table: "Shortcuts")]
        ),
        .highAccuracy: DisplayRepresentation(
            title: LocalizedStringResource("High Accuracy", table: "Shortcuts"),
            synonyms: [LocalizedStringResource("Precise", table: "Shortcuts")]
        )
    ]

    var detail: FootprintRecordingDetail {
        switch self {
        case .batterySaver: .placesOnly
        case .balanced: .balanced
        case .highAccuracy: .precise
        }
    }
}

private func say(_ text: LocalizedStringResource) -> IntentDialog {
    IntentDialog(text)
}

private let needsNewerSystem = LocalizedStringResource("Recording needs iOS 18 or later.", table: "Shortcuts")
private let isOffNow = LocalizedStringResource("Recording is off.", table: "Shortcuts")

/// A Live Activity intent, so the lock screen can start from the background.
struct StartFootprintRecordingIntent: LiveActivityIntent {
    static let title = LocalizedStringResource("Start Recording", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Start or resume recording your footprint.", table: "Shortcuts")
    )

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard #available(iOS 18.0, *) else { return .result(dialog: say(needsNewerSystem)) }
        let outcome = FootprintRecorder.shared.start()
        if outcome == .started { FootprintLiveActivityController.shared.startFromIntent() }
        await FootprintWidgetPublisher.shared.flush()
        let reply = switch outcome {
        case .started: LocalizedStringResource("Recording started.", table: "Shortcuts")
        case .alreadyOn: LocalizedStringResource("Already recording.", table: "Shortcuts")
        case .needsApp: LocalizedStringResource(
            "Open Daypost and turn on recording in Footprint first.", table: "Shortcuts"
        )
        }
        return .result(dialog: say(reply))
    }
}

struct StopFootprintRecordingIntent: LiveActivityIntent {
    static let title = LocalizedStringResource("Stop Recording", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Turn footprint recording off.", table: "Shortcuts")
    )

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard #available(iOS 18.0, *) else { return .result(dialog: say(needsNewerSystem)) }
        let recorder = FootprintRecorder.shared
        guard recorder.settings.isOn else { return .result(dialog: say(isOffNow)) }
        recorder.stop()
        await FootprintWidgetPublisher.shared.flush()
        return .result(dialog: say(LocalizedStringResource("Recording stopped.", table: "Shortcuts")))
    }
}

struct PauseFootprintRecordingIntent: LiveActivityIntent {
    static let title = LocalizedStringResource("Pause Recording", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Pause footprint recording for one hour.", table: "Shortcuts")
    )

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard #available(iOS 18.0, *) else { return .result(dialog: say(needsNewerSystem)) }
        let recorder = FootprintRecorder.shared
        guard recorder.settings.isOn else { return .result(dialog: say(isOffNow)) }
        recorder.pause(until: Date().addingTimeInterval(3600))
        await FootprintWidgetPublisher.shared.flush()
        return .result(dialog: say(LocalizedStringResource("Recording paused for one hour.", table: "Shortcuts")))
    }
}

struct SwitchFootprintModeIntent: AppIntent {
    static let title = LocalizedStringResource("Switch Recording Mode", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Choose Battery Saver, Balanced or High Accuracy.", table: "Shortcuts")
    )

    @Parameter(title: LocalizedStringResource("Mode", table: "Shortcuts"))
    var mode: FootprintModeOption

    static var parameterSummary: some ParameterSummary {
        Summary("Switch to \(\.$mode)", table: "Shortcuts")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard #available(iOS 18.0, *) else { return .result(dialog: say(needsNewerSystem)) }
        FootprintRecorder.shared.setDetail(mode.detail)
        await FootprintWidgetPublisher.shared.flush()
        let reply = switch mode {
        case .batterySaver: LocalizedStringResource("Switched to Battery Saver.", table: "Shortcuts")
        case .balanced: LocalizedStringResource("Switched to Balanced.", table: "Shortcuts")
        case .highAccuracy: LocalizedStringResource("Switched to High Accuracy.", table: "Shortcuts")
        }
        return .result(dialog: say(reply))
    }
}

struct ShowTodayFootprintIntent: AppIntent {
    static let title = LocalizedStringResource("Show Today's Footprint", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Open the Footprint tab on today.", table: "Shortcuts")
    )
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        FootprintDeepLink.shared.showToday()
        return .result()
    }
}

/// Every phrase must name the app. The Chinese for each is in
/// `zh-Hans.lproj/AppShortcuts.strings`, keyed by the English here.
struct DaypostShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartFootprintRecordingIntent(),
            phrases: [
                "Start recording with \(.applicationName)",
                "Start \(.applicationName) recording"
            ],
            shortTitle: LocalizedStringResource("Start Recording", table: "Shortcuts"),
            systemImageName: "play.circle"
        )
        AppShortcut(
            intent: StopFootprintRecordingIntent(),
            phrases: [
                "Stop recording with \(.applicationName)",
                "Stop \(.applicationName) recording"
            ],
            shortTitle: LocalizedStringResource("Stop Recording", table: "Shortcuts"),
            systemImageName: "stop.circle"
        )
        AppShortcut(
            intent: PauseFootprintRecordingIntent(),
            phrases: [
                "Pause recording with \(.applicationName)",
                "Pause \(.applicationName) recording"
            ],
            shortTitle: LocalizedStringResource("Pause Recording", table: "Shortcuts"),
            systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: SwitchFootprintModeIntent(),
            phrases: [
                "Switch \(.applicationName) to \(\.$mode)",
                "Use \(\.$mode) in \(.applicationName)",
                "Switch \(.applicationName) recording mode"
            ],
            shortTitle: LocalizedStringResource("Switch Mode", table: "Shortcuts"),
            systemImageName: "location.circle"
        )
        AppShortcut(
            intent: ShowTodayFootprintIntent(),
            phrases: [
                "Show today's footprint in \(.applicationName)",
                "Show my \(.applicationName) footprint"
            ],
            shortTitle: LocalizedStringResource("Today's Footprint", table: "Shortcuts"),
            systemImageName: "shoeprints.fill"
        )
        AppShortcut(
            intent: AskAssistantIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Ask the \(.applicationName) Assistant",
                "New \(.applicationName) chat"
            ],
            shortTitle: LocalizedStringResource("Ask Assistant", table: "Shortcuts"),
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: SendToAssistantIntent(),
            phrases: [
                "Send a prompt to \(.applicationName)",
                "Send to the \(.applicationName) Assistant"
            ],
            shortTitle: LocalizedStringResource("Send to Assistant", table: "Shortcuts"),
            systemImageName: "paperplane"
        )
        AppShortcut(
            intent: ListAssistantChatsIntent(),
            phrases: [
                "List \(.applicationName) chats",
                "Show \(.applicationName) chats"
            ],
            shortTitle: LocalizedStringResource("List Chats", table: "Shortcuts"),
            systemImageName: "list.bullet"
        )
        AppShortcut(
            intent: OpenAssistantChatIntent(),
            phrases: [
                "Open a \(.applicationName) chat"
            ],
            shortTitle: LocalizedStringResource("Open Chat", table: "Shortcuts"),
            systemImageName: "bubble.left.and.bubble.right"
        )
    }
}
#endif
