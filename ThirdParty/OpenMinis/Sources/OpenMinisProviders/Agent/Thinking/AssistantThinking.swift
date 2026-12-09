// Written for Daypost, after OpenMinis's thinking settings
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): the per-chat thinking
// level (`AIChatViewModel+ThinkingLevel`) and the user's thinking rules
// (`ThinkingRulesSection`, `ThinkingRuleEditorView`) for OpenAI-compatible
// endpoints. The resolver, wire formats and built-in rules are upstream's,
// unchanged (`Upstream/Providers/Thinking`); a user rule here becomes an
// upstream `ThinkingRule` of kind `.custom`, placed above the built-ins in
// `ThinkingRuleCache`, exactly where upstream's own editor puts it. Daypost
// has one OpenAI-compatible connection at a time, so the rules belong to it
// rather than to a provider instance.
import Foundation
import Observation

/// Upstream's `ThinkingLevel`, public for the app's pickers.
public enum AssistantThinkingLevel: String, CaseIterable, Codable, Sendable {
    case off, low, medium, high, xhigh, max

    var upstream: ThinkingLevel { ThinkingLevel(rawValue: rawValue) ?? .off }
}

public struct AssistantThinkingRule: Codable, Identifiable, Equatable, Sendable {
    /// Upstream editor's choices (`ThinkingRuleEditorView.FormatChoice`).
    public enum Format: String, Codable, CaseIterable, Sendable {
        case omitEverything, reasoningEffort, reasoningEffortNested, booleanToggle, extraBodyToggle,
             deepSeekSibling, qwenDual, qwenRootOnly

        /// Upstream's labels.
        public var label: String {
            switch self {
            case .omitEverything: "Send nothing"
            case .reasoningEffort: "reasoning_effort (root)"
            case .reasoningEffortNested: "reasoning.effort (nested)"
            case .booleanToggle: "Boolean toggle"
            case .extraBodyToggle: "extra_body toggle"
            case .deepSeekSibling: "thinking + reasoning_effort"
            case .qwenDual: "enable_thinking + budget"
            case .qwenRootOnly: "enable_thinking only"
            }
        }

        public var needsPath: Bool { self == .booleanToggle || self == .extraBodyToggle }
    }

    public var id: UUID
    /// Model ids it applies to: a glob with `*`; empty for every model.
    public var pattern: String
    public var format: Format
    /// The field for a toggle (`enable_thinking`, `chat_template_kwargs.thinking`).
    public var path: String
    /// What "off" sends for an effort format; empty sends nothing.
    public var offValue: String

    public init(id: UUID = UUID(), pattern: String = "", format: Format = .reasoningEffort, path: String = "", offValue: String = "") {
        self.id = id
        self.pattern = pattern
        self.format = format
        self.path = path
        self.offValue = offValue
    }

    /// The upstream rule, nil while a toggle has no field path.
    var upstream: ThinkingRule? {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        let off = offValue.trimmingCharacters(in: .whitespaces)
        let wire: ThinkingWireFormat
        switch format {
        case .omitEverything: wire = .omitEverything
        case .reasoningEffort: wire = .reasoningEffort(offValue: off.isEmpty ? nil : off)
        case .reasoningEffortNested: wire = .reasoningEffortNested(offValue: off.isEmpty ? nil : off)
        case .deepSeekSibling: wire = .deepSeekSibling
        case .qwenDual: wire = .qwenDual
        case .qwenRootOnly: wire = .qwenRootOnly
        case .booleanToggle, .extraBodyToggle:
            let field = path.trimmingCharacters(in: .whitespaces)
            guard !field.isEmpty else { return nil }
            wire = format == .booleanToggle ? .booleanToggle(path: field) : .extraBodyToggle(path: field)
        }
        return ThinkingRule(
            kind: .custom,
            scope: trimmed.isEmpty ? .allModels : .modelPattern(trimmed),
            wireFormat: wire,
            label: "daypost-\(id.uuidString.prefix(8).lowercased())"
        )
    }

    /// Upstream's glob matching, for the editor's "applies to" line.
    public func matches(_ modelID: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        return (trimmed.isEmpty ? ThinkingRule.Scope.allModels : .modelPattern(trimmed)).matches(modelID)
    }
}

@MainActor
@Observable
public final class AssistantThinkingRules {
    /// The provider instance id Daypost's OpenAI-compatible requests carry.
    nonisolated public static let instanceID = "daypost-openai-compatible"

    public private(set) var rules: [AssistantThinkingRule] = []
    @ObservationIgnored let directory: URL

    public init(directory: URL) {
        self.directory = directory
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([AssistantThinkingRule].self, from: data) {
            rules = saved
        }
        install()
    }

    private var fileURL: URL { directory.appendingPathComponent("thinking-rules.json") }

    /// Reads the saved file again (after a backup is restored).
    public func reload() {
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([AssistantThinkingRule].self, from: data) {
            rules = saved
        }
    }

    /// First match wins, as upstream: the order is the priority.
    public func save(_ rule: AssistantThinkingRule) {
        if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = rule } else { rules.append(rule) }
        persist()
    }

    public func delete(_ id: UUID) {
        rules.removeAll { $0.id == id }
        persist()
    }

    public func move(from source: IndexSet, to destination: Int) {
        rules.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(rules) { try? data.write(to: fileURL, options: .atomic) }
        install()
    }

    private func install() {
        ThinkingRuleCache.shared.set(rules.compactMap(\.upstream), for: Self.instanceID)
    }

    /// Which rule a model id gets: the user's first match, else upstream's
    /// built-in one, by its label (for the settings screen).
    nonisolated public static func describe(modelID: String, level: AssistantThinkingLevel) -> String {
        var body: [String: Any] = [:]
        let model = LLMModel(id: modelID, displayName: modelID, provider: "")
        OpenAIAgentProvider.injectThinkingParams(into: &body, model: model, level: level.upstream, providerInstanceId: instanceID)
        guard !body.isEmpty, let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else {
            return "nothing"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
