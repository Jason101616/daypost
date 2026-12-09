// The Assistant's links, after OpenMinis's DeepLinkRouter (GPL-3.0, commit
// 1a71df0): upstream's `minis://sessions/<id>`, `minis://settings/<page>` and
// `minis://share` become `daypost://assistant/...`, keeping upstream's
// aliases for the pages Daypost has. As upstream, an unknown settings page
// opens the settings home, so a link a model wrote never strands the user.
import Foundation

public enum AssistantDeepLink: Equatable, Sendable {
    case share
    /// A new chat; `dictating` starts the microphone (upstream's Chat with Voice).
    case newChat(dictating: Bool)
    case chat(UUID)
    /// nil: the Assistant's settings home.
    case settings(Page?)

    public enum Page: String, CaseIterable, Sendable {
        case soul, memory, skills, subAgents = "sub-agents", browser, files, scheduled, thinking
        case usage, lock, voice, mcpServers = "mcp-servers", chats, backup, storage

        /// Upstream's spellings, and Daypost's own page names.
        static let aliases: [String: Page] = [
            "usage-stats": .usage, "usage_stats": .usage, "quota": .usage, "balance": .usage,
            "mcp_servers": .mcpServers, "mcp": .mcpServers,
            "sub_agents": .subAgents, "subagents": .subAgents,
            "sessions": .chats, "backup-restore": .backup, "backup_restore": .backup,
            "face-id": .lock, "face_id": .lock,
        ]

        public init?(path: String) {
            let key = path.lowercased()
            guard let page = Page(rawValue: key) ?? Self.aliases[key] else { return nil }
            self = page
        }
    }

    public static let scheme = "daypost"
    static let host = "assistant"

    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == Self.host else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard let first = parts.first?.lowercased() else { self = .newChat(dictating: false); return }
        switch first {
        case "share":
            self = .share
        case "new":
            let voice = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "voice" }?.value
            self = .newChat(dictating: voice == "1" || voice == "true")
        case "voice":
            self = .newChat(dictating: true)
        case "session", "sessions", "chat", "chats":
            guard parts.count > 1 else {
                self = first.hasSuffix("s") ? .settings(.chats) : .newChat(dictating: false)
                return
            }
            guard let id = UUID(uuidString: parts[1]) else { return nil }
            self = .chat(id)
        case "settings":
            self = .settings(parts.count > 1 ? Page(path: parts[1]) : nil)
        default:
            return nil
        }
    }

    public var url: URL {
        let path: String
        switch self {
        case .share: path = "share"
        case .newChat(let dictating): path = dictating ? "new?voice=1" : "new"
        case .chat(let id): path = "sessions/\(id.uuidString)"
        case .settings(let page): path = "settings" + (page.map { "/" + $0.rawValue } ?? "")
        }
        return URL(string: "\(Self.scheme)://\(Self.host)/\(path)")!
    }
}
