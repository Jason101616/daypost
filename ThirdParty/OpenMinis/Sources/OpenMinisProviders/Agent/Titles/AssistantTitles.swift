// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Chat/AIChatViewModel+TitleGeneration.swift`: after the first answer
// the helper model names the chat from its first exchange (and the latest
// one, if there is more), with upstream's summary (200 characters per
// excerpt), prompt, system prompt and JSON answer {title, category}.
// Adapted for Daypost: no folder auto-grouping, and the title follows the
// language the user writes in (Daypost's interface is English only).
import Foundation

public enum AssistantTitler {
    public static let categories = ["code", "writing", "research", "analysis", "creative", "chat", "math", "translation", "health", "finance", "travel", "education", "design", "productivity", "support", "other"]

    static let systemPrompt = "You generate concise titles for conversations. You MUST respond with a single valid JSON object: {\"title\": \"...\", \"category\": \"...\"}. No other text."

    static func excerpt(_ message: AssistantMessage, limit: Int = 200) -> String {
        let text = message.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// Upstream's conversation summary: the first exchange, and the last one
    /// when the chat has gone on.
    static func summary(_ messages: [AssistantMessage]) -> String? {
        let users = messages.filter { $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let answers = messages.filter { $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let firstUser = users.first, let firstAnswer = answers.first else { return nil }
        var summary = "[Start of conversation]\nUser: \(excerpt(firstUser))\n\nAssistant: \(excerpt(firstAnswer))"
        if let lastUser = users.last, lastUser.id != firstUser.id {
            summary += "\n\n[... middle of conversation omitted ...]\n\nUser: \(excerpt(lastUser))"
            if let lastAnswer = answers.last, lastAnswer.id != firstAnswer.id {
                summary += "\n\nAssistant: \(excerpt(lastAnswer))"
            }
        }
        return summary
    }

    static func prompt(_ summary: String) -> String {
        """
        Based on the following conversation, generate a short title (max 6 words) that captures the topic. \
        Also pick a task category from: \(categories.joined(separator: ", ")).

        Write the title in the language the user writes in. Keep proper nouns as they are.

        You MUST respond with valid JSON only. Example:
        {"title": "Debug Login Page Issue", "category": "code"}

        Conversation:
        \(summary)
        """
    }

    /// The title and category from the model's answer, tolerating code
    /// fences and text around the JSON.
    static func parse(_ response: String) -> (title: String, category: String?)? {
        guard let start = response.firstIndex(of: "{"), let end = response.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(response[start...end].utf8)) as? [String: Any],
              var title = object["title"] as? String else { return nil }
        title = title.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”「」#*")))
        guard !title.isEmpty else { return nil }
        if title.count > 60 { title = String(title.prefix(60)) }
        let category = (object["category"] as? String).map { $0.lowercased() }.flatMap { categories.contains($0) ? $0 : nil }
        return (title, category)
    }

    /// Asks each connection in turn; nil when none answers usably.
    static func generate(_ messages: [AssistantMessage], connections: [OpenMinisConnection], client: any AssistantModelClient) async -> (title: String, category: String?, model: String)? {
        guard let summary = summary(messages) else { return nil }
        for connection in connections {
            guard !Task.isCancelled else { return nil }
            do {
                let stream = try await client.stream(
                    connection: connection, seesImages: false,
                    messages: [AgentMessage(role: .user, parts: [.text(prompt(summary))])],
                    system: systemPrompt, tools: [], maxTokens: 1024
                )
                var text = ""
                for try await event in stream { if case .textDelta(let delta) = event { text += delta } }
                if let parsed = parse(text) { return (parsed.title, parsed.category, connection.model) }
            } catch {
                continue
            }
        }
        return nil
    }
}
