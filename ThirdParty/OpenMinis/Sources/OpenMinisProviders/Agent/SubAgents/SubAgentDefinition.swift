// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Providers/SubAgentDefinition.swift` and `SubAgentStore`: the roster of named
// sub agents the chat can delegate to (a built-in general one plus the user's),
// its limits, the name matching, the load-time clamp, and the roster section
// of the system prompt. Adapted for Daypost: an agent pins a model id on the
// active provider (or Auto) instead of a Model Group, there is no thinking
// override, and the roster is one JSON file on this device.
import Foundation
import Observation

public enum SubAgentLimits {
    /// Including the built-in one.
    public static let maxCount = 10
    public static let nameMaxLength = 40
    /// The only free text that reaches the main conversation.
    public static let descriptionMaxLength = 200
    public static let instructionsMaxLength = 4000
}

public struct SubAgentDefinition: Identifiable, Codable, Hashable, Sendable {
    public static let builtInId = "builtin.general"
    /// Upstream's wire name for the sub agent tool.
    public static let toolName = "subagent_task"
    public static let builtInName = "General Sub Agent"
    public static let builtInDescription =
        "Open-ended work that needs its own tool loop: going through many days of the journal, footprint or web pages, "
        + "digesting bulk output into a conclusion, or running independent branches in parallel."

    public let id: String
    public var name: String
    public var description: String
    public var instructions: String
    /// A model id on the active provider; nil = Auto (the chat picks with model_choice).
    public var model: String?
    public let isBuiltIn: Bool
    public var sortOrder: Int
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString, name: String, description: String, instructions: String = "",
        model: String? = nil, isBuiltIn: Bool = false, sortOrder: Int = 0, updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.instructions = instructions
        self.model = model
        self.isBuiltIn = isBuiltIn
        self.sortOrder = sortOrder
        self.updatedAt = updatedAt
    }

    public static func makeBuiltIn(sortOrder: Int = 0) -> SubAgentDefinition {
        SubAgentDefinition(id: builtInId, name: builtInName, description: builtInDescription, isBuiltIn: true, sortOrder: sortOrder)
    }

    /// Every field inside its limit; an empty name falls back.
    public func clamped() -> SubAgentDefinition {
        var copy = self
        copy.name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(SubAgentLimits.nameMaxLength))
        if copy.name.isEmpty { copy.name = isBuiltIn ? Self.builtInName : "Sub Agent" }
        copy.description = String(description.trimmingCharacters(in: .whitespacesAndNewlines).prefix(SubAgentLimits.descriptionMaxLength))
        copy.instructions = String(instructions.prefix(SubAgentLimits.instructionsMaxLength))
        if let model = copy.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            copy.model = model
        } else {
            copy.model = nil
        }
        return copy
    }
}

public enum SubAgentRoster {
    /// The built-in first, every field clamped, same-name duplicates dropped,
    /// at most `maxCount`.
    public static func normalize(_ input: [SubAgentDefinition]) -> [SubAgentDefinition] {
        var list = input.map { $0.clamped() }
        if !list.contains(where: { $0.id == SubAgentDefinition.builtInId }) {
            list.insert(.makeBuiltIn(), at: 0)
        }
        var seen = Set<String>()
        var out: [SubAgentDefinition] = []
        let builtIn = list.first { $0.id == SubAgentDefinition.builtInId }!
        out.append(builtIn)
        seen.insert(nameKey(builtIn.name))
        for def in list.sorted(by: { $0.sortOrder < $1.sortOrder }) where def.id != SubAgentDefinition.builtInId {
            guard out.count < SubAgentLimits.maxCount, seen.insert(nameKey(def.name)).inserted else { continue }
            out.append(def)
        }
        return out
    }

    /// Upstream's `resolve(name:in:)`: nil or empty → the built-in.
    public static func resolve(name: String?, in roster: [SubAgentDefinition]) -> SubAgentDefinition? {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return roster.first { $0.id == SubAgentDefinition.builtInId } ?? roster.first
        }
        return roster.first { nameKey($0.name) == nameKey(raw) }
    }

    public static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The "which sub agent for which job" section of the system prompt.
    public static func section(_ roster: [SubAgentDefinition]) -> String {
        guard !roster.isEmpty else { return "" }
        var lines = ["Available sub agents (pass the name as \(SubAgentDefinition.toolName).agent):"]
        for def in roster {
            let desc = String(def.description.prefix(SubAgentLimits.descriptionMaxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
            let model = def.model.map { "fixed — \($0)" } ?? "Auto — you choose with model_choice"
            lines.append("- \(def.name) — \(desc) Model: \(model).")
        }
        lines.append("Prefer a specific sub agent when its description matches; otherwise use the general one.")
        return lines.joined(separator: "\n")
    }
}

/// The roster on this device.
@MainActor
@Observable
public final class SubAgentRosterStore {
    public private(set) var agents: [SubAgentDefinition]
    @ObservationIgnored private let fileURL: URL

    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("agents.json")
        let saved = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([SubAgentDefinition].self, from: $0) } ?? []
        agents = SubAgentRoster.normalize(saved)
    }

    /// Reads the saved file again (after a backup is restored).
    public func reload() {
        let saved = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([SubAgentDefinition].self, from: $0) } ?? []
        agents = SubAgentRoster.normalize(saved)
    }

    public var canAdd: Bool { agents.count < SubAgentLimits.maxCount }

    /// Adds or replaces; refused when the name is taken by another agent or the roster is full.
    @discardableResult
    public func save(_ definition: SubAgentDefinition) -> Bool {
        var def = definition.clamped()
        def.updatedAt = Date()
        if agents.contains(where: { $0.id != def.id && SubAgentRoster.nameKey($0.name) == SubAgentRoster.nameKey(def.name) }) { return false }
        if let index = agents.firstIndex(where: { $0.id == def.id }) {
            agents[index] = def
        } else {
            guard canAdd else { return false }
            def.sortOrder = (agents.map(\.sortOrder).max() ?? 0) + 1
            agents.append(def)
        }
        agents = SubAgentRoster.normalize(agents)
        write()
        return true
    }

    public func delete(_ id: String) {
        guard id != SubAgentDefinition.builtInId else { return }
        agents.removeAll { $0.id == id }
        write()
    }

    private func write() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(agents) { try? data.write(to: fileURL, options: .atomic) }
    }
}
