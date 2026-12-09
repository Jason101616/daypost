// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0):
// `Agent/Chat/AIChatViewModel+Offloading.swift` and the offload tier of
// `ContextPolicy`. When a request nears the model's window, the largest
// finished tool outputs and file_write / file_edit contents in the older part
// of the chat are saved as files in the Assistant's workspace and replaced in
// what is sent by upstream's stubs, which name the file for file_read; the
// newest four messages, unanswered calls, stubs and outputs read back from
// the offload folder are never moved. Adapted for Daypost: the chat keeps
// what it shows (the stub replaces the text only in the request, recorded per
// call in `AssistantConversation.offloads`), images stay with the existing
// image budget, and no scan cache or time budget is needed for chats this size.
import Foundation

/// Upstream's offload tiers (`ContextPolicy`): offload when this many tokens
/// are used, down to the target. 0 = never.
public struct AssistantOffloadPolicy: Equatable, Sendable {
    public let threshold: Int
    public let target: Int

    public init(contextWindow: Int) {
        if contextWindow < 32_000 {
            threshold = 0; target = 0
        } else if contextWindow < 64_000 {
            threshold = contextWindow - 10_000; target = contextWindow - 15_000
        } else if contextWindow < 128_000 {
            threshold = contextWindow - 20_000; target = contextWindow - 30_000
        } else {
            threshold = contextWindow - 40_000; target = contextWindow - 60_000
        }
    }
}

/// Where offloaded text goes: a hidden folder per chat in the workspace, so
/// file_read reaches it and the chat's deletion removes it.
public struct AssistantOffloadStore: Sendable {
    public let workspace: AssistantWorkspace
    public static let folder = ".offloads"

    public init(workspace: AssistantWorkspace) { self.workspace = workspace }

    /// Upstream's file name: "<tool>_<last 12 of the call id>.txt". Returns the
    /// path the Assistant uses, nil when it could not be written.
    public func save(_ content: String, chat: UUID, toolName: String, callId: String) -> String? {
        let name = (toolName.isEmpty ? "tool" : toolName.replacingOccurrences(of: "/", with: "_"))
            + "_" + String(callId.suffix(12)).replacingOccurrences(of: "/", with: "_") + ".txt"
        let path = "/\(Self.folder)/\(chat.uuidString.lowercased())/tools/\(name)"
        guard let url = workspace.resolve(path) else { return nil }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url, options: .atomic)
            return path
        } catch {
            return nil
        }
    }

    public func removeAll(chat: UUID) {
        if let url = workspace.resolve("/\(Self.folder)/\(chat.uuidString.lowercased())") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Upstream's readback guard: a path into the offload store.
    public static func isOffloadPath(_ path: String) -> Bool {
        path.contains("/\(folder)/") || path.hasPrefix("\(folder)/")
    }
}

enum AssistantOffloadText {
    static let prefix = "[CONTEXT OFFLOADED]"
    static let noticeTag = "[Minis System Notice]"

    /// Upstream's stub for a tool output.
    static func resultStub(tokens: Int, bytes: Int, path: String) -> String {
        "\(prefix) Content (~\(tokens) tokens, \(bytes) bytes) saved to: \(path)\nUse file_read tool to retrieve if needed."
    }

    /// Upstream's `<system-reminder>` notice for a pruned file_write / file_edit argument.
    static func argumentNotice(tokens: Int, bytes: Int, path: String) -> String {
        """
        <system-reminder>
        \(noticeTag) The original content (~\(tokens) tokens, \(bytes) bytes) \
        of this tool argument has been pruned to save context and offloaded to: \(path)

        CRITICAL: This is a placeholder notice, NOT actual file content. NEVER pass this \
        placeholder or reuse it in subsequent file_write or file_edit calls. If you need the \
        original content, call file_read on the offloaded path first.
        </system-reminder>
        """
    }

    /// Upstream's `isOffloadedStub`: either form, anchored at the start.
    static func isStub(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(prefix) { return true }
        return trimmed.hasPrefix("<system-reminder>") && trimmed.contains(noticeTag)
    }
}

/// One moved part, as recorded on the conversation.
public struct AssistantOffload: Codable, Equatable, Sendable {
    public var path: String
    public var tokens: Int
    public var bytes: Int
}

extension AssistantConversation {
    static func resultKey(_ callId: String) -> String { "r:\(callId)" }
    static func argumentKey(_ callId: String) -> String { "u:\(callId)" }

    struct OffloadCandidate {
        var key: String
        var callId: String
        var toolName: String
        var content: String
        var tokens: Int
    }

    /// Upstream's candidates, largest first: finished tool outputs over 500
    /// characters and file_write / file_edit contents over 500, after the
    /// compaction anchor and before the newest four messages; never a stub,
    /// an output read back from the offload folder, or one already moved.
    func offloadCandidates(from start: Int) -> [OffloadCandidate] {
        let end = messages.count - min(4, messages.count)
        guard start < end else { return [] }
        var calls: [String: AssistantToolCall] = [:]
        var answered = Set<String>()
        for message in messages {
            for part in message.parts {
                switch part {
                case .toolCall(let call): calls[call.id] = call
                case .toolResult(let result): answered.insert(result.callId)
                default: break
                }
            }
        }
        let moved = offloads ?? [:]
        var found: [OffloadCandidate] = []
        for message in messages[start..<end] {
            for part in message.parts {
                switch part {
                case .toolResult(let result):
                    let key = Self.resultKey(result.callId)
                    guard moved[key] == nil, result.content.count > 500, !AssistantOffloadText.isStub(result.content) else { continue }
                    if let call = calls[result.callId], call.name == "file_read",
                       let path = call.arguments["path"] as? String, AssistantOffloadStore.isOffloadPath(path) {
                        continue
                    }
                    found.append(OffloadCandidate(
                        key: key, callId: result.callId, toolName: result.name, content: result.content,
                        tokens: AssistantContextPolicy.estimateTokens(result.content)
                    ))
                case .toolCall(let call):
                    guard call.name == "file_write" || call.name == "file_edit", answered.contains(call.id) else { continue }
                    let key = Self.argumentKey(call.id)
                    guard moved[key] == nil, let content = call.arguments["content"] as? String,
                          content.count > 500, !AssistantOffloadText.isStub(content) else { continue }
                    found.append(OffloadCandidate(
                        key: key, callId: call.id, toolName: call.name, content: content,
                        tokens: AssistantContextPolicy.estimateTokens(content)
                    ))
                default:
                    break
                }
            }
        }
        return found.sorted { $0.tokens > $1.tokens }
    }
}
