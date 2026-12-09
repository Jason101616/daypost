// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Chat/AIChatViewModel+UserAsk.swift`: the user_ask definition
// (upstream's schema and `UserAskPromptText.toolDescription`) and its
// setting. The chat runs it itself (`AssistantChat.runAsk`): the card is
// shown, the loop waits for the answer, a timeout or Stop, and upstream's
// `UserAskResolver` writes the result.
import Foundation

public struct UserAskTool: AssistantTool {
    public static let name = "user_ask"
    /// Upstream's wait choices in minutes; 0 waits until answered.
    public static let timeoutChoices = [1, 2, 5, 10, 30, 60, 0]
    public static let defaultTimeoutMinutes = 5

    public init() {}

    public var spec: AssistantToolSpec {
        let option = AgentSchemaNode.object(description: nil, properties: [
            (name: "label", node: .string(description: "Max 12 chars.")),
            (name: "description", node: .string(description: "One line.")),
        ], required: ["label"])
        let question = AgentSchemaNode.object(description: nil, properties: [
            (name: "type", node: .string(description: "Required. options = a decision; confirm = approval for one action.", enumValues: ["options", "confirm"])),
            (name: "question", node: .string(description: "Required. options: the question only, one sentence. confirm: the exact action (real command or target).")),
            (name: "header", node: .string(description: "Short chip, max 12 chars.")),
            (name: "options", node: .array(description: "type=options only. 2-4 genuinely different choices, best first. Omit for an open-ended question.", items: option, minItems: 2, maxItems: 4)),
            (name: "multi_select", node: .boolean(description: "type=options only.")),
            (name: "impact", node: .string(description: "type=confirm only: what can be lost, and whether it can be undone.")),
            (name: "risk", node: .string(description: "type=confirm only. Card colour only (high = red).", enumValues: ["medium", "high"])),
            (name: "default", node: .string(description: "type=options only, optional: 0-based index (e.g. \"0\") of the option you would pick. Never applied; returned to you on timeout as a suggestion.")),
        ], required: ["type", "question"])
        var spec = AssistantToolSpec(
            name: Self.name, description: UserAskPromptText.toolDescription,
            parameters: [.init("questions", .stringArray, "Required. 1-4 question objects, each with `type` and `question`.", required: true)],
            scope: .none, effect: .read
        )
        spec.schemas["questions"] = .array(description: "Required. 1-4 question objects, each with `type` and `question`.", items: question, minItems: 1, maxItems: 4)
        return spec
    }

    /// Never called: the chat answers user_ask itself.
    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        .failure("user_ask is not available here.")
    }
}

/// A schema is plain values (strings, numbers, nested schemas).
extension AgentSchemaNode: @unchecked Sendable {}
