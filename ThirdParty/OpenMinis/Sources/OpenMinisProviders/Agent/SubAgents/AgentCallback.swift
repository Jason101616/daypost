// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Jobs/AgentCallback.swift`: the `<agent_callback>` envelope a sub
// agent's result arrives in as a new message in its parent conversation, so
// the model can tell it from the user and the chat can draw it as a card.
// Kept: kind, job, title, status, model, agent, elapsed, summary, the sibling
// line and the result, and a scheduled task's firing (fire, remaining,
// trigger, next_fire_at, its prompt); dropped: the model-identity attributes.
import Foundation

public struct AgentCallback: Equatable, Sendable {
    public enum Kind: String, Sendable { case progress, finished, scheduled }

    public static let tag = "agent_callback"

    public var kind: Kind
    public var jobId: String
    public var title: String
    /// running · done · cancelled · timeout · failed
    public var status: String
    public var model: String?
    public var agent: String?
    public var elapsed: String?
    public var summary: String?
    public var siblings: String?
    public var body: String
    /// A scheduled task's firing: which one, how many are left, its trigger
    /// and when it fires next (nil: no more).
    public var fireIndex: Int?
    public var remaining: Int?
    public var triggerLabel: String?
    public var nextFireAt: String?

    public init(kind: Kind, jobId: String, title: String, status: String, model: String? = nil, agent: String? = nil,
                elapsed: String? = nil, summary: String? = nil, siblings: String? = nil, body: String,
                fireIndex: Int? = nil, remaining: Int? = nil, triggerLabel: String? = nil, nextFireAt: String? = nil) {
        self.fireIndex = fireIndex
        self.remaining = remaining
        self.triggerLabel = triggerLabel
        self.nextFireAt = nextFireAt
        self.kind = kind
        self.jobId = jobId
        self.title = title
        self.status = status
        self.model = model
        self.agent = agent
        self.elapsed = elapsed
        self.summary = summary
        self.siblings = siblings
        self.body = body
    }

    public static func isCallbackText(_ text: String) -> Bool {
        text.hasPrefix("<\(tag) ") || text.hasPrefix("<\(tag)>")
    }

    static func bodyTag(for kind: Kind) -> String {
        switch kind {
        case .finished: "result"
        case .progress: "last_message"
        case .scheduled: "prompt"
        }
    }

    public var xml: String {
        var attrs: [(String, String)] = [("kind", kind.rawValue), ("job", jobId), ("title", title), ("status", status)]
        if let model, !model.isEmpty { attrs.append(("model", model)) }
        if let agent, !agent.isEmpty { attrs.append(("agent", agent)) }
        if let elapsed, !elapsed.isEmpty { attrs.append(("elapsed", elapsed)) }
        if let fireIndex, fireIndex > 0 { attrs.append(("fire", String(fireIndex))) }
        if let remaining, remaining >= 0 { attrs.append(("remaining", String(remaining))) }
        if let triggerLabel, !triggerLabel.isEmpty { attrs.append(("trigger", triggerLabel)) }
        if let nextFireAt, !nextFireAt.isEmpty { attrs.append(("next_fire_at", nextFireAt)) }
        let open = "<\(Self.tag) " + attrs.map { "\($0.0)=\"\(Self.escapeAttr($0.1))\"" }.joined(separator: " ") + ">"
        var lines = [open]
        if let summary, !summary.isEmpty { lines.append("<summary>\(Self.escapeText(summary))</summary>") }
        if let siblings, !siblings.isEmpty { lines.append("<other_sub_agents>\(Self.escapeText(siblings))</other_sub_agents>") }
        let bodyTag = Self.bodyTag(for: kind)
        lines += ["<\(bodyTag)>", body, "</\(bodyTag)>", "</\(Self.tag)>"]
        return lines.joined(separator: "\n")
    }

    public static func parse(_ text: String) -> AgentCallback? {
        guard isCallbackText(text), let close = text.firstIndex(of: ">") else { return nil }
        let attrs = parseAttributes(String(text[text.index(text.startIndex, offsetBy: tag.count + 1)..<close]))
        guard let kind = attrs["kind"].flatMap(Kind.init(rawValue:)), let job = attrs["job"] else { return nil }
        let rest = text[text.index(after: close)...]
        let bodyTag = Self.bodyTag(for: kind)
        var body = element(bodyTag, in: rest) ?? ""
        if body.hasPrefix("\n") { body.removeFirst() }
        if body.hasSuffix("\n") { body.removeLast() }
        return AgentCallback(
            kind: kind, jobId: job, title: attrs["title"] ?? "", status: attrs["status"] ?? "",
            model: attrs["model"], agent: attrs["agent"], elapsed: attrs["elapsed"],
            summary: element("summary", in: rest).map(unescapeText),
            siblings: element("other_sub_agents", in: rest).map(unescapeText),
            body: body,
            fireIndex: attrs["fire"].flatMap { Int($0) },
            remaining: attrs["remaining"].flatMap { Int($0) },
            triggerLabel: attrs["trigger"],
            nextFireAt: attrs["next_fire_at"]
        )
    }

    private static func parseAttributes(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        let pattern = #"([a-z_]+)="([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return out }
        let ns = s as NSString
        for match in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out[ns.substring(with: match.range(at: 1))] = unescapeAttr(ns.substring(with: match.range(at: 2)))
        }
        return out
    }

    private static func element(_ name: String, in s: Substring) -> String? {
        guard let open = s.range(of: "<\(name)>"), let close = s.range(of: "</\(name)>", options: .backwards),
              open.upperBound <= close.lowerBound else { return nil }
        return String(s[open.upperBound..<close.lowerBound])
    }

    private static func escapeAttr(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func unescapeAttr(_ s: String) -> String {
        s.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func escapeText(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
    }

    private static func unescapeText(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&amp;", with: "&")
    }
}
