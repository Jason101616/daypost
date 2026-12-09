// Written for Daypost, after OpenMinis's App Intents (ListSessionsIntent,
// SendPromptIntent, SendPromptResult; https://github.com/OpenMinis/OpenMinis,
// GPL-3.0): the text a Shortcuts action returns for the Assistant's chats.
// Upstream's choices: a chat list line is "Title (age) — id", and a waited-for
// run returns the replies written after the prompt.
import Foundation

public enum AssistantShortcuts {
    /// Upstream waits for the run; Shortcuts gives an action about 30 seconds
    /// in the background, so Daypost stops waiting a little before that.
    public static let waitLimit: TimeInterval = 25

    public enum Outcome: Equatable, Sendable {
        /// The run ended; the replies after the prompt.
        case answered(String)
        /// A tool needs the user's OK in the chat.
        case needsConsent
        /// Still working when the wait ended.
        case stillWorking
        /// The run ended without a reply (stopped, failed).
        case noReply
    }

    /// Upstream's ListSessionsIntent line.
    public static func listLine(title: String, updatedAt: Date, id: UUID, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        let name = title.isEmpty ? "Untitled" : title
        return "\(name) (\(formatter.localizedString(for: updatedAt, relativeTo: now))) — \(id.uuidString)"
    }

    /// The Assistant's words after the first `count` messages.
    public static func reply(in conversation: AssistantConversation, after count: Int) -> String {
        conversation.messages.dropFirst(count)
            .filter { $0.role == .assistant }
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }

    public static func outcome(_ conversation: AssistantConversation, after count: Int, running: Bool, awaitingConsent: Bool) -> Outcome {
        if awaitingConsent { return .needsConsent }
        if running { return .stillWorking }
        let text = reply(in: conversation, after: count)
        return text.isEmpty ? .noReply : .answered(text)
    }
}
