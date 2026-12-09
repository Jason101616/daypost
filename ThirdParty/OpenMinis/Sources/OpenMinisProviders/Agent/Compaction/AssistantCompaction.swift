// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0):
// `Agent/Chat/ContextPolicy.swift` (the window tiers and the token estimate)
// and `Agent/Chat/AIChatViewModel+Compaction.swift` (the compaction engine's
// system prompt and request, the transcript it summarizes, the
// `<context-summary>` envelope, keeping the last three user turns whole, the
// split-in-half retry on any size-like failure, the per-model fallback, the
// output budget and the stall / overall deadlines). Adapted for Daypost: the
// marker is a value on the conversation rather than a database row, there is
// no offload tier and no ratio calibration (the provider's reported input
// tokens are used as a floor instead), windows come from a small family table
// instead of the models.dev catalog, and a user-chosen helper model is tried
// before the chat's own.
import Foundation

/// Where the summary starts: messages before `firstKeptMessageID` are sent
/// as `summary` instead.
public struct AssistantCompaction: Codable, Equatable, Sendable {
    public var summary: String
    public var firstKeptMessageID: UUID
    public var createdAt: Date
    /// The model that wrote the summary.
    public var model: String

    public init(summary: String, firstKeptMessageID: UUID, createdAt: Date, model: String) {
        self.summary = summary
        self.firstKeptMessageID = firstKeptMessageID
        self.createdAt = createdAt
        self.model = model
    }
}

/// Upstream's `ContextPolicy` tiers, compaction part.
public struct AssistantContextPolicy: Equatable, Sendable {
    /// Tokens used must exceed this to compact on its own. 0 = never.
    public let compactThreshold: Int
    public let manualCompactAllowed: Bool

    public init(contextWindow: Int) {
        if contextWindow < 32_000 {
            compactThreshold = 0
            manualCompactAllowed = false
        } else if contextWindow < 64_000 {
            compactThreshold = 0
            manualCompactAllowed = true
        } else if contextWindow < 128_000 {
            compactThreshold = contextWindow - 10_000
            manualCompactAllowed = true
        } else {
            compactThreshold = contextWindow - 20_000
            manualCompactAllowed = true
        }
    }

    /// Upstream's estimate: letters / 4.5, digits / 2, other ASCII 0.35, any
    /// non-ASCII scalar 1.
    public static func estimateTokens(_ text: String) -> Int {
        var letters = 0, digits = 0, asciiOther = 0, nonASCII = 0
        for b in text.utf8 {
            if b >= 0x80 {
                if b & 0xC0 != 0x80 { nonASCII += 1 }
            } else if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) {
                letters += 1
            } else if b >= 48 && b <= 57 {
                digits += 1
            } else {
                asciiOther += 1
            }
        }
        let tokens = Double(letters) / 4.5 + Double(digits) / 2.0 + Double(asciiOther) * 0.35 + Double(nonASCII)
        return Int(tokens.rounded(.up))
    }

    /// A rough figure for an image, as upstream counts a typical photo.
    static let imageTokens = 1_600

    static func estimateTokens(_ messages: [AgentMessage]) -> Int {
        messages.reduce(0) { total, message in
            total + message.parts.reduce(0) { sum, part in
                switch part {
                case .text(let text): return sum + estimateTokens(text)
                case .toolUse(let id, let name, let input, _):
                    let json = (try? JSONSerialization.data(withJSONObject: input)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    return sum + estimateTokens(id) + estimateTokens(name) + estimateTokens(json) + 20
                case .toolResult(let id, _, let content, _, let image, _, _, _, _):
                    return sum + estimateTokens(id) + estimateTokens(content) + 10 + (image == nil ? 0 : imageTokens)
                case .imageData:
                    return sum + imageTokens
                }
            }
        }
    }
}

enum AssistantCompactor {
    /// Upstream's `compactKeepRecentUserTurns`.
    static let keepRecentUserTurns = 3

    static let systemPrompt = """
    You are a context compaction engine. Your summary will REPLACE the original messages in the \
    conversation context window. The agent will read your summary as past context, then proceed \
    based on the user's NEXT message — your summary is background, not a standing work order. \
    Write the summary in the same language the user used in the conversation.

    MUST PRESERVE (never omit or shorten):
    - All file paths, directory names, URLs, UUIDs, and identifiers — copy verbatim
    - Commands executed and their outcomes (success/failure/output)
    - What was requested and what was done (record as past events, not as ongoing goals)
    - Key decisions made and their rationale
    - Errors encountered and how they were resolved
    - Important constraints, rules, or user preferences mentioned
    - Any tool calls and their results that affect current state

    STRUCTURE:
    1. Start with a one-line description of what the conversation was about (use past tense — \
       "User asked X, agent did Y", NOT "Goal: X").
    2. Then a concise narrative of what happened, preserving technical details.
    3. End with a "What had been done so far" section listing completed work — NOT a "todo" \
       or "pending" list. Do not invent ongoing objectives or carry-over tasks from old turns; \
       if the user wants to continue, they will say so in their next message.

    PRIORITIZE recent context over older history — recent decisions and recent file/path \
    references are most useful for continuity.

    Do NOT translate or alter code snippets, file paths, identifiers, or error messages. \
    Be concise but never lose information the agent needs.
    """

    static func userMessage(_ conversationText: String) -> String {
        """
        Compact this conversation into a context summary:

        \(conversationText)

        ---
        END OF CONVERSATION TO COMPACT.

        Now generate a structured context summary following the system prompt instructions. \
        Do NOT continue the conversation above — summarize it. Write everything in past tense, \
        framed as "what was discussed / what was done", NOT as an ongoing goal or todo list.
        """
    }

    static func wrapped(_ summary: String) -> String {
        """
        <context-summary>
        The following is a summary of the earlier conversation that was compacted to save context space.
        Treat it as background context only. The user's most recent message (below or in the next turn) takes precedence — if it changes the task, the goal, or any numbers/scope, follow the new instruction and do not resume the old plan from this summary. Do not re-run discovery (reading memory, scanning skills, re-reading files) unless the new instruction requires it.

        \(summary)
        </context-summary>
        """
    }

    /// Upstream's `buildConversationTextForSummary`, over Daypost's messages.
    static func conversationText(_ messages: [AssistantMessage]) -> String {
        var lines: [String] = []
        for message in messages {
            let role = message.role == .assistant ? "Assistant" : "User"
            for part in message.parts {
                switch part {
                case .text(let text):
                    if !text.isEmpty { lines.append("[\(role)] \(text)") }
                case .image:
                    lines.append("[\(role)] [Image attached]")
                case .toolCall(let call):
                    let input = call.arguments
                    var details: [String] = []
                    for key in ["path", "file_path", "date", "query", "url", "server", "tool"] {
                        if let value = input[key] as? String { details.append(value) }
                    }
                    if details.isEmpty, let content = (input["content"] ?? input["body"]) as? String {
                        details.append(String(content.prefix(200)))
                    }
                    lines.append("[Tool] \(call.name): \(details.joined(separator: " | "))")
                case .toolResult(let result):
                    lines.append("[Result\(result.isError ? " ERROR" : "")] \(result.name): \(String(result.content.prefix(500)))")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Index of the message where the kept tail starts: the third user turn
    /// from the end that the user wrote (tool results are user turns on the
    /// wire but are not counted). Nil when there is nothing older to fold.
    static func keepIndex(in messages: [AssistantMessage], from start: Int, keep: Int = keepRecentUserTurns) -> Int? {
        var seen = 0
        for index in messages.indices.reversed() where index >= start {
            guard messages[index].role == .user else { continue }
            seen += 1
            if seen == keep { return index > start ? index : nil }
        }
        return nil
    }

    /// Upstream's `isSegmentRetryableError`: split on anything but
    /// cancellation, the network, quota / auth, and timeouts.
    static func isSegmentRetryable(_ error: Error) -> Bool {
        if error is CancellationError || error is TimedOut { return false }
        if let llm = error as? LLMError {
            switch llm {
            case .cancelled, .networkError, .rateLimited, .invalidAPIKey, .transientError: return false
            default: return true
            }
        }
        if (error as NSError).domain == NSURLErrorDomain { return false }
        return true
    }

    /// The window a model reads, by family. Daypost does not bundle upstream's
    /// models.dev catalog, so this errs small: a smaller guess only compacts sooner.
    static func contextWindow(for connection: OpenMinisConnection) -> Int {
        let id = connection.model.lowercased()
        if id.contains("gemini") { return 1_000_000 }
        if id.contains("claude") { return 200_000 }
        if id.hasPrefix("gpt-5") || id.contains("/gpt-5") || id.contains("gpt-4.1") { return 400_000 }
        return 128_000
    }

    struct SizeError: LocalizedError {
        var estimate: Int
        var window: Int
        var errorDescription: String? { "compact input too large: ~\(estimate) tokens estimated against a \(window)-token window" }
    }

    struct TimedOut: LocalizedError {
        var errorDescription: String? { "The summary stopped arriving." }
    }

    /// One summary request on one connection, with upstream's output budget
    /// and its 120 s idle / 900 s overall deadlines.
    static func summarizeOnce(
        _ conversationText: String, connection: OpenMinisConnection, window: Int,
        client: any AssistantModelClient, stallLimit: TimeInterval = 120, overallLimit: TimeInterval = 900
    ) async throws -> String {
        let reserve = 1024
        let estimate = conversationText.count / 4 + 600 + 200
        let available = window - estimate
        guard available >= reserve else { throw SizeError(estimate: estimate, window: window) }
        let maxTokens = min(8192, available)
        let stream = try await client.stream(
            connection: connection, seesImages: false,
            messages: [AgentMessage(role: .user, parts: [.text(userMessage(conversationText))])],
            system: systemPrompt, tools: [], maxTokens: maxTokens
        )
        let progress = Progress()
        let consume = Task { () -> String in
            var text = ""
            for try await event in stream {
                try Task.checkCancellation()
                await progress.touch()
                if case .textDelta(let delta) = event { text += delta }
            }
            return text
        }
        let watchdog = Task {
            let started = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let last = await progress.last
                if Date().timeIntervalSince(last) > stallLimit || Date().timeIntervalSince(started) > overallLimit {
                    await progress.timeOut()
                    consume.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        do {
            let text = try await withTaskCancellationHandler {
                try await consume.value
            } onCancel: {
                consume.cancel()
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw LLMError.providerError(message: "The summary came back empty.") }
            return trimmed
        } catch {
            if await progress.timedOut { throw TimedOut() }
            throw error
        }
    }

    actor Progress {
        private(set) var last = Date()
        private(set) var timedOut = false
        func touch() { last = Date() }
        func timeOut() { timedOut = true }
    }

    /// Tries each connection in turn (a quota, auth or capacity failure moves
    /// on); any other failure splits the messages in half, up to depth 3, and
    /// joins the halves' summaries.
    static func summarize(
        _ messages: [AssistantMessage], previous: String?, connections: [OpenMinisConnection],
        client: any AssistantModelClient, window: (OpenMinisConnection) -> Int, depth: Int = 0
    ) async throws -> (summary: String, model: String) {
        var text = conversationText(messages)
        if let previous { text = "Previous context summary:\n\(previous)\n\nNew conversation to merge:\n\(text)" }
        do {
            try Task.checkCancellation()
            var lastError: Error?
            for connection in connections {
                do {
                    let summary = try await summarizeOnce(text, connection: connection, window: window(connection), client: client)
                    return (summary, connection.model)
                } catch let error as LLMError where error.isFallbackable && !(error.isProviderSizeLike) {
                    lastError = error
                    continue
                }
            }
            throw lastError ?? LLMError.providerError(message: "No model available for summarization")
        } catch where isSegmentRetryable(error) && messages.count >= 2 && depth < 3 {
            let mid = messages.count / 2
            let first = try await summarize(Array(messages[..<mid]), previous: previous, connections: connections, client: client, window: window, depth: depth + 1)
            try Task.checkCancellation()
            let second = try await summarize(Array(messages[mid...]), previous: nil, connections: connections, client: client, window: window, depth: depth + 1)
            return (first.summary + "\n\n" + second.summary, second.model)
        }
    }
}

extension LLMError {
    /// A provider error that reads as "too long": tried on a smaller input,
    /// not on the next model.
    var isProviderSizeLike: Bool {
        guard case .providerError(let message) = self else { return false }
        let lower = message.lowercased()
        return ["too long", "too large", "context", "token limit", "maximum", "exceed"].contains { lower.contains($0) }
    }
}
