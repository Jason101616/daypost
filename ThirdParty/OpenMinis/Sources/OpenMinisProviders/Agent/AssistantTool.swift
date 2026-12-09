// Written for Daypost. Tools the Assistant may call, and the consent rules
// around them. Shaped after upstream's `AgentToolDefinition` (with its
// `tool_title`) and `UserAskCore` (the loop waits for the user's answer).
import Foundation

/// What a tool reads. Each is off until the user turns it on, and is asked
/// for again in each conversation.
public enum AssistantScope: String, Codable, CaseIterable, Hashable, Sendable {
    /// Needs no data (date, arithmetic). Always on, never asked.
    case none
    case journal, footprint, trips, photos, calendar, web, email
    /// The user's MCP servers.
    case mcp
    /// The Assistant's own memory (GLOBAL.md and its daily logs).
    case memory
    /// Device kits (upstream's NativeOffloads): Apple Weather, Home, NFC tags, alarms and timers.
    case weather, home, nfc, alarms
    case location, maps, clipboard, media, notifications, speech, language
    /// Apple Health, read only.
    case health
    /// Folders the user added in Files (upstream's mounted folders).
    case folders
}

/// What a tool does beyond reading.
public enum AssistantEffect: String, Codable, Sendable {
    /// Only reads. Asked once per conversation for its scope.
    case read
    /// Changes Daypost (saves a draft entry, adds a trip idea). Asked every time.
    case writeDaypost
    /// Creates or hands off something outside Daypost (an event, a reminder,
    /// an email in the composer). Asked every time, never done silently.
    case outside
}

public struct AssistantParameter: Sendable {
    public enum Kind: Sendable { case string, integer, boolean, stringArray }

    public var name: String
    public var kind: Kind
    public var description: String
    public var required: Bool
    public var enumValues: [String]?

    public init(_ name: String, _ kind: Kind, _ description: String, required: Bool = false, enumValues: [String]? = nil) {
        self.name = name
        self.kind = kind
        self.description = description
        self.required = required
        self.enumValues = enumValues
    }
}

public struct AssistantToolSpec: Sendable {
    public var name: String
    public var description: String
    public var parameters: [AssistantParameter]
    public var scope: AssistantScope
    public var effect: AssistantEffect
    /// Structured parameters the four kinds cannot express (user_ask's
    /// question objects), by name; they replace the plain schema.
    var schemas: [String: AgentSchemaNode] = [:]

    public init(name: String, description: String, parameters: [AssistantParameter], scope: AssistantScope, effect: AssistantEffect) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.scope = scope
        self.effect = effect
    }

    /// Upstream's canonical definition, with its `tool_title` first.
    var definition: AgentToolDefinition {
        var params: [String: AgentToolParam] = [
            "tool_title": AgentToolParam(
                type: .string,
                description: "A concise 5-10 word summary of what this call does, shown to the user. Use the user's language."
            ),
        ]
        for parameter in parameters {
            switch parameter.kind {
            case .string:
                params[parameter.name] = AgentToolParam(type: .string, description: parameter.description, enumValues: parameter.enumValues)
            case .integer:
                params[parameter.name] = AgentToolParam(type: .integer, description: parameter.description)
            case .boolean:
                params[parameter.name] = AgentToolParam(type: .boolean, description: parameter.description)
            case .stringArray where schemas[parameter.name] != nil:
                params[parameter.name] = AgentToolParam(type: .array, description: parameter.description, schema: schemas[parameter.name])
            case .stringArray:
                params[parameter.name] = AgentToolParam(
                    type: .array, description: parameter.description,
                    schema: .array(description: parameter.description, items: .string(description: nil))
                )
            }
        }
        return AgentToolDefinition(
            name: name, description: description, parameters: params,
            required: ["tool_title"] + parameters.filter(\.required).map(\.name),
            propertyOrdering: ["tool_title"] + parameters.map(\.name)
        )
    }
}

/// A tool's arguments as the model sent them, read leniently: models send
/// numbers as strings and single values where arrays were asked for.
public struct AssistantArguments: @unchecked Sendable {
    public let raw: [String: Any]

    public init(_ raw: [String: Any]) { self.raw = raw }

    public func string(_ name: String) -> String? {
        switch raw[name] {
        case let value as String:
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let value as NSNumber: return value.stringValue
        default: return nil
        }
    }

    public func int(_ name: String) -> Int? {
        switch raw[name] {
        case let value as Int: return value
        case let value as Double: return Int(value)
        case let value as String: return Int(value.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    public func bool(_ name: String) -> Bool? {
        switch raw[name] {
        case let value as Bool: return value
        case let value as String: return ["true", "yes", "1"].contains(value.lowercased())
        default: return nil
        }
    }

    public func strings(_ name: String) -> [String] {
        switch raw[name] {
        case let value as [String]: return value
        case let value as [Any]: return value.compactMap { $0 as? String }
        case let value as String:
            if let data = value.data(using: .utf8), let array = try? JSONSerialization.jsonObject(with: data) as? [String] {
                return array
            }
            return value.isEmpty ? [] : [value]
        default: return []
        }
    }

    public var title: String { string("tool_title") ?? "" }
}

public struct AssistantToolOutput: Sendable {
    public var text: String
    public var images: [AssistantImage]
    public var isError: Bool

    public init(_ text: String, images: [AssistantImage] = [], isError: Bool = false) {
        self.text = text
        self.images = images
        self.isError = isError
    }

    public static func failure(_ text: String) -> AssistantToolOutput { AssistantToolOutput(text, isError: true) }
}

/// Exactly what a writing or outside tool will do, shown before it does it.
public struct AssistantActionPreview: Equatable, Sendable {
    /// "Add to Calendar", "Save as draft entry", "Open reply in Mail".
    public var verb: String
    /// Field lines: ("Title", "Dentist"), ("When", "Fri 3 Dec, 15:00").
    public var fields: [Field]
    /// Longer text (an entry body, an email body).
    public var body: String?

    public struct Field: Equatable, Sendable {
        public var label: String
        public var value: String
        public init(_ label: String, _ value: String) {
            self.label = label
            self.value = value
        }
    }

    public init(verb: String, fields: [Field] = [], body: String? = nil) {
        self.verb = verb
        self.fields = fields
        self.body = body
    }
}

public protocol AssistantTool: Sendable {
    var spec: AssistantToolSpec { get }
    /// For `writeDaypost` and `outside` tools: what the user is asked to
    /// confirm. Return nil when the arguments are unusable (the call then
    /// fails without asking).
    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview?
    /// For `writeDaypost` and `outside` tools: false when the user set this
    /// call to run without asking (an MCP tool marked Allow).
    func needsConfirmation(_ arguments: AssistantArguments) async -> Bool
    /// For `read` tools: the scope this call reads, when it depends on the
    /// arguments (file_read of an added folder). Defaults to the spec's.
    func readScope(_ arguments: AssistantArguments) -> AssistantScope
    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput
}

public extension AssistantTool {
    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? { nil }
    func needsConfirmation(_ arguments: AssistantArguments) async -> Bool { true }
    func readScope(_ arguments: AssistantArguments) -> AssistantScope { spec.scope }
}

// MARK: - Consent

public enum AssistantConsentRequest: Equatable, Sendable {
    /// First read of a scope in this conversation.
    case read(AssistantScope, title: String)
    /// A change in Daypost or outside it; asked every time.
    case action(AssistantActionPreview, effect: AssistantEffect)
}

public enum AssistantConsentAnswer: Equatable, Sendable {
    case allow
    /// Reads only: allow this scope for the rest of the conversation. For
    /// actions it counts as `allow` (actions are asked every time).
    case allowForConversation
    case deny
}

/// The user's switches: which scopes the Assistant may use at all.
public struct AssistantPolicy: Equatable, Sendable {
    public var enabledScopes: Set<AssistantScope>

    public init(enabledScopes: Set<AssistantScope>) {
        self.enabledScopes = enabledScopes.union([.none])
    }

    public func offers(_ spec: AssistantToolSpec) -> Bool { enabledScopes.contains(spec.scope) }
}
