// Written for Daypost. The Assistant's conversation as stored on the device:
// plain Codable values, converted to the ported `AgentMessage`s per request.
import Foundation

public struct AssistantImage: Codable, Equatable, Sendable {
    public var data: Data
    public var mimeType: String

    public init(data: Data, mimeType: String = "image/jpeg") {
        self.data = data
        self.mimeType = mimeType
    }
}

public enum AssistantToolStatus: String, Codable, Equatable, Sendable {
    case running, done, failed, declined, cancelled
}

public struct AssistantToolCall: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// The model's `tool_title`, shown on the row; empty when it gave none.
    public var title: String
    public var argumentsJSON: String
    public var status: AssistantToolStatus

    public init(id: String, name: String, title: String, argumentsJSON: String, status: AssistantToolStatus = .running) {
        self.id = id
        self.name = name
        self.title = title
        self.argumentsJSON = argumentsJSON
        self.status = status
    }

    public var arguments: [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

public struct AssistantToolResult: Codable, Equatable, Sendable {
    public var callId: String
    public var name: String
    public var content: String
    public var isError: Bool
    public var images: [AssistantImage]

    public init(callId: String, name: String, content: String, isError: Bool, images: [AssistantImage] = []) {
        self.callId = callId
        self.name = name
        self.content = content
        self.isError = isError
        self.images = images
    }
}

public enum AssistantPart: Codable, Equatable, Sendable {
    case text(String)
    case image(AssistantImage)
    case toolCall(AssistantToolCall)
    case toolResult(AssistantToolResult)
}

public struct AssistantMessage: Codable, Equatable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable {
        case user, assistant
        /// Tool results, sent to the model as a user turn; not shown as a bubble.
        case tool
    }

    public var id: UUID
    public var role: Role
    public var parts: [AssistantPart]
    public var createdAt: Date
    /// The reply stopped before the model finished (stopped, network lost).
    public var isInterrupted: Bool
    /// What the provider reported for the request that produced this reply
    /// (upstream's per-message usage snapshot, with the model that served it).
    public var usage: AssistantUsage?

    public init(id: UUID = UUID(), role: Role, parts: [AssistantPart], createdAt: Date = Date(), isInterrupted: Bool = false) {
        self.id = id
        self.role = role
        self.parts = parts
        self.createdAt = createdAt
        self.isInterrupted = isInterrupted
    }

    public var text: String {
        parts.compactMap { if case .text(let text) = $0 { return text } else { return nil } }.joined()
    }

    public var toolCalls: [AssistantToolCall] {
        parts.compactMap { if case .toolCall(let call) = $0 { return call } else { return nil } }
    }

    public var images: [AssistantImage] {
        parts.compactMap { if case .image(let image) = $0 { return image } else { return nil } }
    }
}

/// Tokens one request used (upstream's `TokenUsage` with its model snapshot).
public struct AssistantUsage: Codable, Equatable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var model: String

    public init(input: Int, output: Int, cacheRead: Int = 0, cacheWrite: Int = 0, model: String) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.model = model
    }

    /// The request's context: everything the model read.
    public var context: Int { input + cacheRead + cacheWrite }
    public var total: Int { input + output + cacheRead + cacheWrite }
}

/// Upstream's `ContextUsage`: the context against the model's window, with
/// its 70% / 80% tiers.
public struct AssistantContextUsage: Equatable, Sendable {
    public static let warningFraction = 0.7
    public static let criticalFraction = 0.8

    public enum Tier: Equatable, Sendable { case normal, warning, critical }

    public let usedTokens: Int
    public let windowTokens: Int

    public init(usedTokens: Int, windowTokens: Int) {
        self.usedTokens = usedTokens
        self.windowTokens = windowTokens
    }

    public var fraction: Double { windowTokens > 0 ? Double(usedTokens) / Double(windowTokens) : 0 }
    public var percent: Int { Int((fraction * 100).rounded()) }
    public var tier: Tier {
        if fraction >= Self.criticalFraction { return .critical }
        if fraction >= Self.warningFraction { return .warning }
        return .normal
    }
    /// Upstream's figures: "42%" and "54k / 128k".
    public var percentText: String { "\(percent)%" }
    public var sizeText: String { "\(TokenCount.short(usedTokens)) / \(TokenCount.short(windowTokens))" }
}

/// Upstream's `TokenCountFormatter.short`: 950, 1k, 54.3k.
public enum TokenCount {
    public static func short(_ count: Int) -> String {
        guard count >= 1000 else { return "\(count)" }
        if count >= 1_000_000 {
            let m = Double(count) / 1_000_000
            return m.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(m))M" : String(format: "%.1fM", m)
        }
        let k = Double(count) / 1000
        return k.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(k))k" : String(format: "%.1fk", k)
    }
}

public struct AssistantConversation: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var messages: [AssistantMessage]
    /// Data the user let this conversation read ("Allow" on the in-chat ask).
    public var grantedScopes: Set<AssistantScope>
    /// Where it was opened from, for the first system note (a day, a trip).
    public var context: String?
    /// The summary that stands in for the older messages, once compacted.
    public var compaction: AssistantCompaction?
    /// The model this conversation is bound to; nil follows the provider's.
    public var model: String?
    /// Who named the chat: a model id (the helper's title), "user" (renamed
    /// by hand), or nil while it still carries the first words asked.
    public var titleSource: String?
    /// The helper's task category ("travel", "writing", …), for the list icon.
    public var category: String?
    /// The folder it is filed in (an `AssistantFolder` id); nil is the list.
    public var folderID: UUID?
    /// When it was pinned to the top of the list; nil when not pinned.
    public var pinnedAt: Date?
    /// MCP servers turned on or off for this chat only, by name (upstream's
    /// mcp_session_overrides); absent servers follow their own switch.
    public var mcpOverrides: [String: Bool]?
    /// This chat's thinking level (`AssistantThinkingLevel`); nil follows
    /// the default.
    public var thinkingLevel: String?
    /// Upstream's /memory: true stops memory writes in this chat (reads stay).
    public var memoryWritesOff: Bool?
    /// Upstream's context offload: parts sent as a stub naming a file, by
    /// "r:<call id>" (tool output) or "u:<call id>" (file_write content).
    public var offloads: [String: AssistantOffload]?

    public init(
        id: UUID = UUID(), title: String = "", createdAt: Date = Date(),
        messages: [AssistantMessage] = [], grantedScopes: Set<AssistantScope> = [], context: String? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.messages = messages
        self.grantedScopes = grantedScopes
        self.context = context
    }
}

// MARK: - To the ported agent messages

extension AssistantConversation {
    /// Characters of tool output kept in a request before the oldest are cut.
    static let toolTextBudget = 160_000
    /// Upstream's request image budget (`kImageContextKeepCount`,
    /// `kRequestImageMaxBytes`, `kPerImageMaxBytes`): the newest 20 images,
    /// at most 25 MB of base64 on the wire, each counted at most 5 MB.
    /// Older ones become a note.
    public static let imageKeepCount = 20
    public static let requestImageMaxBytes = 25 * 1024 * 1024
    public static let perImageMaxBytes = 5 * 1024 * 1024

    /// Which images go out: walking newest to oldest, the most recent win
    /// the budget (upstream's `planRequestBudget`). Keys are
    /// "<message id>#<part>#<image>".
    func sentImageKeys() -> Set<String> {
        var kept = Set<String>()
        var count = 0
        var bytes = 0
        for message in messages.reversed() {
            for (partIndex, part) in message.parts.enumerated().reversed() {
                let images: [AssistantImage]
                switch part {
                case .image(let image): images = [image]
                case .toolResult(let result): images = result.images
                default: continue
                }
                for (imageIndex, image) in images.enumerated().reversed() {
                    let wire = min((image.data.count + 2) / 3 * 4, Self.perImageMaxBytes)
                    guard count < Self.imageKeepCount, bytes + wire <= Self.requestImageMaxBytes else { continue }
                    kept.insert("\(message.id)#\(partIndex)#\(imageIndex)")
                    count += 1
                    bytes += wire
                }
            }
        }
        return kept
    }

    /// The history as the providers take it. Tool calls of an interrupted reply
    /// that never got a result are left out: a `tool_use` without its
    /// `tool_result` is refused by every API (upstream's `isInterrupted` rule).
    /// A tool output as sent: upstream's stub once it was offloaded.
    func sentText(_ result: AssistantToolResult) -> String {
        guard let moved = offloads?[Self.resultKey(result.callId)] else { return result.content }
        return AssistantOffloadText.resultStub(tokens: moved.tokens, bytes: moved.bytes, path: moved.path)
    }

    func agentMessages(
        reasoning: [UUID: (content: String?, echo: ReasoningEcho?)] = [:], seesImages: Bool = true
    ) -> [AgentMessage] {
        let answered = Set(messages.flatMap { message in
            message.parts.compactMap { part -> String? in
                if case .toolResult(let result) = part { return result.callId }
                return nil
            }
        })
        // Newest images and tool output are kept; older ones are trimmed.
        let keepsImages = seesImages ? sentImageKeys() : []
        var toolTextLeft = Self.toolTextBudget
        var keepsToolText = Set<String>()
        for message in messages.reversed() {
            for case .toolResult(let result) in message.parts where sentText(result).count <= toolTextLeft {
                keepsToolText.insert(result.callId)
                toolTextLeft -= sentText(result).count
            }
        }

        // After a compaction only the kept tail is sent, with the summary
        // put in front of its first user turn (upstream's v2 inline form).
        var start = 0
        var summary: String?
        if let compaction, let anchor = messages.firstIndex(where: { $0.id == compaction.firstKeptMessageID }) {
            start = anchor
            summary = AssistantCompactor.wrapped(compaction.summary)
        }

        var out: [AgentMessage] = []
        for message in messages[start...] {
            let imageNote = seesImages
                ? "[An earlier image, no longer sent to fit the request's image budget (20 images, 25 MB).]"
                : "[An image, which this model cannot see.]"
            var parts: [AgentContentPart] = []
            for (partIndex, part) in message.parts.enumerated() {
                func sends(_ imageIndex: Int) -> Bool { keepsImages.contains("\(message.id)#\(partIndex)#\(imageIndex)") }
                switch part {
                case .text(let text):
                    if !text.isEmpty { parts.append(.text(text)) }
                case .image(let image):
                    parts.append(sends(0) ? .imageData(data: image.data, mimeType: image.mimeType) : .text(imageNote))
                case .toolCall(let call):
                    guard answered.contains(call.id) else { continue }
                    var input = call.arguments
                    if let moved = offloads?[Self.argumentKey(call.id)] {
                        input["content"] = AssistantOffloadText.argumentNotice(tokens: moved.tokens, bytes: moved.bytes, path: moved.path)
                    }
                    parts.append(.toolUse(id: sanitizeToolId(call.id), name: call.name, input: input))
                case .toolResult(let result):
                    let content = keepsToolText.contains(result.callId)
                        ? sentText(result)
                        : "[Earlier tool output removed to keep the conversation short. Call the tool again if you need it.]"
                    let first = sends(0) ? result.images.first : nil
                    let dropped = result.images.indices.filter { !sends($0) }.count
                    parts.append(.toolResult(
                        id: sanitizeToolId(result.callId), name: result.name,
                        content: dropped > 0 ? content + "\n" + imageNote : content,
                        isError: result.isError, imageData: first?.data, imageMimeType: first?.mimeType
                    ))
                    for (imageIndex, extra) in result.images.enumerated().dropFirst() where sends(imageIndex) {
                        parts.append(.imageData(data: extra.data, mimeType: extra.mimeType))
                    }
                }
            }
            if let pending = summary, message.role != .assistant {
                parts.insert(.text(pending), at: 0)
                summary = nil
            }
            guard !parts.isEmpty else { continue }
            let role: AgentMessage.Role = message.role == .assistant ? .assistant : .user
            // Consecutive same-role turns are merged: some APIs refuse two user turns in a row.
            if let last = out.last, last.role == role {
                out[out.count - 1].parts.append(contentsOf: parts)
            } else {
                var agent = AgentMessage(role: role, parts: parts, isInterrupted: message.isInterrupted)
                if role == .assistant, let saved = reasoning[message.id] {
                    agent.reasoningContent = saved.content
                    agent.reasoningEcho = saved.echo
                }
                out.append(agent)
            }
        }
        // A request cannot start with the assistant.
        while out.first?.role == .assistant { out.removeFirst() }
        return out
    }
}
