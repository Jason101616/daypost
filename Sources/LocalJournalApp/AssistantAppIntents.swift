// Written for Daypost, after OpenMinis's App Intents (AskMinisIntent,
// SendPromptIntent, ListSessionsIntent, OpenSessionIntent, SessionEntity;
// https://github.com/OpenMinis/OpenMinis, GPL-3.0): the Assistant in
// Shortcuts and Siri. Ask opens the chat; Send answers in the background like
// a scheduled task and can wait for the reply. Locked chats stay locked.
#if os(iOS)
import AppIntents
import Foundation
import LocalJournalCore

private func text(_ key: String.LocalizationValue) -> String {
    String(localized: key, table: "Shortcuts")
}

struct AssistantChatEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Assistant Chat", table: "Shortcuts")
    )
    static let defaultQuery = AssistantChatQuery()

    var id: UUID
    var title: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

struct AssistantChatQuery: EntityQuery {
    @MainActor
    private func all() -> [AssistantChatEntity] {
        AssistantHub.shared.store.list().prefix(100).map { summary in
            AssistantChatEntity(id: summary.id, title: summary.title.isEmpty ? text("Untitled") : summary.title)
        }
    }

    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [AssistantChatEntity] {
        all().filter { identifiers.contains($0.id) }
    }

    @MainActor
    func suggestedEntities() async throws -> [AssistantChatEntity] { all() }
}

/// Waits for the app's first view when a Shortcut opened it cold.
@MainActor
private func readyHub() async throws -> AssistantHub {
    let hub = AssistantHub.shared
    for _ in 0..<30 where !hub.isReadyForShortcuts {
        try? await Task.sleep(for: .milliseconds(100))
    }
    guard hub.isAvailable else {
        throw AssistantShortcutError.message(text("Turn on AI in Daypost first: Me › AI."))
    }
    guard hub.isReadyForShortcuts else {
        throw AssistantShortcutError.message(text("Open Daypost once, then run this again."))
    }
    return hub
}

enum AssistantShortcutError: Error, CustomLocalizedStringResourceConvertible {
    case message(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .message(let text): "\(text)"
        }
    }
}

private func failure(_ error: Error) -> AssistantShortcutError {
    if let error = error as? AssistantShortcutError { return error }
    if case AssistantHub.ShortcutFailure.noChat = error {
        return .message(text("That chat is gone."))
    }
    return .message(text("Open Daypost once, then run this again."))
}

/// Upstream's Ask Minis: opens Daypost on the chat and sends the prompt.
struct AskAssistantIntent: AppIntent {
    static let title = LocalizedStringResource("Ask Assistant", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Opens the Assistant, sends your prompt and shows the chat. Starts a new chat unless you pick one.", table: "Shortcuts")
    )
    static let openAppWhenRun = true

    @Parameter(title: LocalizedStringResource("Prompt", table: "Shortcuts"),
               requestValueDialog: IntentDialog(LocalizedStringResource("What would you like to ask?", table: "Shortcuts")))
    var prompt: String

    @Parameter(title: LocalizedStringResource("Chat", table: "Shortcuts"))
    var chat: AssistantChatEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let hub = try await readyHub()
        if let id = chat?.id, !(await DaypostLock.shared.unlock(id)) {
            throw AssistantShortcutError.message(text("This chat is locked."))
        }
        do {
            _ = try hub.askFromShortcut(prompt, chat: chat?.id)
        } catch {
            throw failure(error)
        }
        return .result(dialog: IntentDialog(LocalizedStringResource("On it.", table: "Shortcuts")))
    }
}

/// Upstream's Send Prompt: answered in the background; with Wait for Reply
/// the reply comes back for the next action.
struct SendToAssistantIntent: AppIntent {
    static let title = LocalizedStringResource("Send to Assistant", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Sends a prompt to the Assistant without opening Daypost. Turn on Wait for Reply to get the answer back.", table: "Shortcuts")
    )
    static let openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("Prompt", table: "Shortcuts"))
    var prompt: String

    @Parameter(title: LocalizedStringResource("Chat", table: "Shortcuts"))
    var chat: AssistantChatEntity?

    @Parameter(title: LocalizedStringResource("Wait for Reply", table: "Shortcuts"), default: false)
    var waitForReply: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Send \(\.$prompt) to \(\.$chat)", table: "Shortcuts") {
            \.$waitForReply
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let hub = try await readyHub()
        if let id = chat?.id, DaypostLock.shared.isLocked(id) {
            throw AssistantShortcutError.message(text("This chat is locked. Open it in Daypost."))
        }
        let sent: (id: UUID, before: Int)
        do {
            sent = try hub.sendFromShortcut(prompt, chat: chat?.id)
        } catch {
            throw failure(error)
        }
        guard waitForReply else {
            let reply = text("Sent.")
            return .result(value: reply, dialog: IntentDialog(stringLiteral: reply))
        }
        let deadline = Date().addingTimeInterval(AssistantShortcuts.waitLimit)
        var outcome = AssistantShortcuts.Outcome.stillWorking
        while true {
            try? await Task.sleep(for: .milliseconds(500))
            guard let state = hub.shortcutState(sent.id) else { outcome = .noReply; break }
            outcome = AssistantShortcuts.outcome(
                state.conversation, after: sent.before, running: state.running, awaitingConsent: state.awaitingConsent
            )
            if outcome != .stillWorking || Date() >= deadline { break }
        }
        let reply = switch outcome {
        case .answered(let answer): answer
        case .needsConsent: text("The Assistant needs your OK in the chat. Open Daypost to answer.")
        case .stillWorking: text("Still working. The reply will be in the chat.")
        case .noReply: text("No reply. Open the chat in Daypost to see why.")
        }
        return .result(value: reply, dialog: IntentDialog(stringLiteral: reply))
    }
}

/// Upstream's List Sessions.
struct ListAssistantChatsIntent: AppIntent {
    static let title = LocalizedStringResource("List Assistant Chats", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Lists your Assistant chats with their titles and IDs.", table: "Shortcuts")
    )
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let chats = AssistantHub.shared.store.list()
        guard !chats.isEmpty else { return .result(value: text("No chats yet.")) }
        let lock = DaypostLock.shared
        let lines = chats.map { summary in
            AssistantShortcuts.listLine(
                title: lock.chatLockEnabled && lock.hasLock(summary.id) ? text("Locked chat") : summary.title,
                updatedAt: summary.updatedAt, id: summary.id
            )
        }
        return .result(value: lines.joined(separator: "\n"))
    }
}

/// Upstream's Open Session.
struct OpenAssistantChatIntent: AppIntent {
    static let title = LocalizedStringResource("Open Assistant Chat", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Opens an Assistant chat in Daypost.", table: "Shortcuts")
    )
    static let openAppWhenRun = true

    @Parameter(title: LocalizedStringResource("Chat", table: "Shortcuts"))
    var chat: AssistantChatEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let hub = try await readyHub()
        guard await DaypostLock.shared.unlock(chat.id) else {
            throw AssistantShortcutError.message(text("This chat is locked."))
        }
        do {
            try hub.openFromShortcut(chat.id)
        } catch {
            throw failure(error)
        }
        return .result()
    }
}
struct AssistantWebAppEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Web App", table: "Shortcuts")
    )
    static let defaultQuery = AssistantWebAppQuery()

    var id: UUID
    var title: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

struct AssistantWebAppQuery: EntityQuery {
    @MainActor
    private func all() -> [AssistantWebAppEntity] {
        AssistantHub.shared.webApps.all().map { AssistantWebAppEntity(id: $0.id, title: $0.title) }
    }

    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [AssistantWebAppEntity] {
        all().filter { identifiers.contains($0.id) }
    }

    @MainActor
    func suggestedEntities() async throws -> [AssistantWebAppEntity] { all() }
}

/// Upstream's OpenWebAppIntent: what a Home Screen shortcut runs. Everything
/// stays on the device; the page opens full screen in Daypost.
struct OpenWebAppIntent: AppIntent {
    static let title = LocalizedStringResource("Open Web App", table: "Shortcuts")
    static let description = IntentDescription(
        LocalizedStringResource("Opens a web app the Assistant made, full screen in Daypost. Add the shortcut to your Home Screen to open it like an app.", table: "Shortcuts")
    )
    static let openAppWhenRun = true

    @Parameter(title: LocalizedStringResource("Web App", table: "Shortcuts"))
    var webApp: AssistantWebAppEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let hub = AssistantHub.shared
        for _ in 0..<30 where !hub.isReadyForShortcuts {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let app = hub.webApps.app(webApp.id) else {
            throw AssistantShortcutError.message(text("That web app is gone."))
        }
        hub.openWebApp = app
        return .result()
    }
}
#endif
