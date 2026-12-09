// Written for Daypost, after OpenMinis's read-aloud (AIChatViewModel+Speech,
// VoiceOutputPreferences; https://github.com/OpenMinis/OpenMinis, GPL-3.0):
// the rules for reading the Assistant's replies aloud as they stream. Upstream's
// choices, unchanged: its sentence enders, its speed steps, Chinese text read
// with a Chinese voice and everything else with an English one, and the system
// voice fed each finished piece as it arrives.
import Foundation

public enum AssistantSpeech {
    /// Upstream's `speechEndersForCut`.
    public static let enders: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";"]
    /// Upstream's `VoiceOutputPreferences.speedSteps`.
    public static let speedSteps: [Float] = [1.0, 1.25, 1.5, 2.0]

    public static func nextSpeed(after speed: Float) -> Float {
        let index = speedSteps.firstIndex(of: speed) ?? 0
        return speedSteps[(index + 1) % speedSteps.count]
    }

    public static func speedLabel(_ speed: Float) -> String {
        speed == speed.rounded() ? "\(Int(speed))×" : "\(speed)×"
    }

    /// Upstream's makeUtterance language: any Han character reads in Chinese.
    public static func language(for text: String) -> String {
        text.range(of: "\\p{Han}", options: .regularExpression) != nil ? "zh-CN" : "en-US"
    }

    /// Whole sentences of `pending` ready to read, and what is left. A cut is
    /// never inside an unclosed ``` block, which upstream's sanitizer drops
    /// whole. `force` (the reply ended) reads everything.
    public static func take(_ pending: String, force: Bool) -> (speak: String, rest: String) {
        if force { return (pending, "") }
        var limit = pending.endIndex
        let fences = pending.ranges(of: "```")
        if fences.count % 2 == 1, let open = fences.last { limit = open.lowerBound }
        var cut: String.Index?
        var index = pending.startIndex
        while index < limit {
            let character = pending[index]
            index = pending.index(after: index)
            if character == "\n" || enders.contains(character) {
                // "3.5" or "e.g." mid-word is not an end: wait for a space.
                if character == ".", index < limit, !pending[index].isWhitespace { continue }
                if character == ".", index == pending.endIndex { continue }
                cut = index
            }
        }
        guard let cut else { return ("", pending) }
        return (String(pending[..<cut]), String(pending[cut...]))
    }
}

/// Follows one chat's replies: the text of each Assistant message not read yet.
public struct AssistantSpeechStream: Equatable, Sendable {
    public private(set) var messageID: UUID?
    public private(set) var read = 0

    public init() {}

    /// Starts after what is already there, so turning reading on mid-reply
    /// doesn't go back to its start.
    public mutating func skip(messageID: UUID?, text: String) {
        self.messageID = messageID
        read = text.count
    }

    /// The next piece of the newest Assistant message to read, if any.
    public mutating func feed(messageID: UUID, text: String, finished: Bool) -> String? {
        if messageID != self.messageID {
            self.messageID = messageID
            read = 0
        }
        guard text.count > read else { return nil }
        let pending = String(text.dropFirst(read))
        let piece = AssistantSpeech.take(pending, force: finished)
        guard !piece.speak.isEmpty else { return nil }
        read += piece.speak.count
        return piece.speak
    }
}
