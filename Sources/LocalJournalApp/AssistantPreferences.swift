// The Assistant's settings: which kinds of data it may use (all off at
// first) and the user's own mail account, whose app password is kept in the
// Keychain by `AssistantSecretStore`.
import Foundation
import LocalJournalCore

final class AssistantPreferences: @unchecked Sendable {
    static let optionalScopes: [AssistantScope] = [.journal, .footprint, .trips, .photos, .calendar, .web, .email, .mcp, .memory]

    /// Upstream's device kits (NativeOffloads). Some need App ID capabilities
    /// (HomeKit, WeatherKit, NFC) or iOS 26 (AlarmKit): the App Store iPhone app only.
    static let deviceScopes: [AssistantScope] = {
        #if os(iOS) && DAYPOST_DEVICE_KITS
        [.location, .maps, .weather, .health, .clipboard, .media, .speech, .language, .notifications, .alarms, .home, .nfc]
        #else
        []
        #endif
    }()

    private let defaults: UserDefaults
    private let secrets: AssistantSecretStore

    init(defaults: UserDefaults = .standard, secrets: AssistantSecretStore = AssistantSecretStore()) {
        self.defaults = defaults
        self.secrets = secrets
    }

    var enabledScopes: Set<AssistantScope> {
        get {
            let raw = defaults.stringArray(forKey: Keys.scopes) ?? []
            return Set(raw.compactMap(AssistantScope.init(rawValue:)))
        }
        set {
            defaults.set(newValue.filter { $0 != .none }.map(\.rawValue).sorted(), forKey: Keys.scopes)
        }
    }

    func setScope(_ scope: AssistantScope, enabled: Bool) {
        var scopes = enabledScopes
        if enabled { scopes.insert(scope) } else { scopes.remove(scope) }
        enabledScopes = scopes
    }

    var policy: AssistantPolicy {
        var scopes = enabledScopes
        // Email needs an account as well as the switch.
        if mailAccount == nil { scopes.remove(.email) }
        // Adding a folder in Files is the switch for folders; each chat still asks.
        scopes.insert(.folders)
        return AssistantPolicy(enabledScopes: scopes)
    }

    /// memory_write asks before it saves (on until the user turns it off).
    var memoryAsks: Bool {
        get { defaults.object(forKey: Keys.memoryAsks) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.memoryAsks) }
    }

    /// A lighter model on the same provider for summaries (upstream's helper
    /// / sub model). Empty: the chat's own model.
    var helperModel: String {
        get { defaults.string(forKey: Keys.helperModel) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.helperModel) }
    }

    /// The chat may delegate to sub agents (on unless turned off, as upstream).
    var subAgentsEnabled: Bool {
        get { defaults.object(forKey: Keys.subAgents) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.subAgents) }
    }

    /// The Assistant may open pages in its own browser (on, as upstream).
    var browserEnabled: Bool {
        get { defaults.object(forKey: Keys.browser) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.browser) }
    }

    /// Clicking, typing, scripts and cookies on a page are approved first.
    var browserAsks: Bool {
        get { defaults.object(forKey: Keys.browserAsks) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.browserAsks) }
    }

    /// New browser tabs ask for desktop pages.
    var browserDesktop: Bool {
        get { defaults.bool(forKey: Keys.browserDesktop) }
        set { defaults.set(newValue, forKey: Keys.browserDesktop) }
    }

    /// Saving or editing the Assistant's own files is approved first (off,
    /// as upstream; deleting always asks).
    /// Upstream's Enable Logging switch (off by default, as upstream).
    var loggingEnabled: Bool {
        get { defaults.bool(forKey: Keys.logging) }
        set { defaults.set(newValue, forKey: Keys.logging) }
    }

    /// Upstream's User Interaction switch: user_ask cards (on by default).
    var userAskEnabled: Bool {
        get { defaults.object(forKey: Keys.userAsk) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.userAsk) }
    }

    /// How long a card waits for an answer, in minutes; 0 waits until answered.
    var userAskTimeout: Int {
        get { defaults.object(forKey: Keys.userAskTimeout) as? Int ?? UserAskTool.defaultTimeoutMinutes }
        set { defaults.set(newValue, forKey: Keys.userAskTimeout) }
    }

    var filesAsk: Bool {
        get { defaults.bool(forKey: Keys.filesAsk) }
        set { defaults.set(newValue, forKey: Keys.filesAsk) }
    }

    var mailAccount: MailAccount? {
        get {
            defaults.data(forKey: Keys.mail).flatMap { try? JSONDecoder().decode(MailAccount.self, from: $0) }
        }
        set {
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Keys.mail)
        }
    }

    func saveMail(_ account: MailAccount, password: String) throws {
        if let old = mailAccount { try? secrets.remove(Self.secretAccount(old)) }
        try secrets.save(password, Self.secretAccount(account))
        mailAccount = account
    }

    func mailPassword() throws -> String {
        guard let account = mailAccount, let password = secrets.read(Self.secretAccount(account)) else {
            throw AssistantSecretStore.Missing()
        }
        return password
    }

    func removeMail() {
        if let account = mailAccount { try? secrets.remove(Self.secretAccount(account)) }
        mailAccount = nil
        setScope(.email, enabled: false)
    }

    /// Chats go to the user's own iCloud (private database) and to their
    /// other devices. On unless turned off; journal sync follows iCloud too.
    var syncsChats: Bool {
        get { defaults.object(forKey: Keys.sync) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.sync) }
    }

    private static func secretAccount(_ account: MailAccount) -> String {
        "mail:\(account.username)@\(account.host):\(account.port)"
    }

    /// How hard the Assistant thinks in chats that set nothing else.
    var thinkingLevel: AssistantThinkingLevel {
        get { defaults.string(forKey: Keys.thinking).flatMap(AssistantThinkingLevel.init(rawValue:)) ?? .off }
        set { defaults.set(newValue.rawValue, forKey: Keys.thinking) }
    }

    private enum Keys {
        static let userAsk = "assistant.userAsk.enabled"
        static let logging = "assistant.logging.enabled"
        static let userAskTimeout = "assistant.userAsk.timeoutMinutes"
        static let thinking = "assistant.thinkingLevel"
        static let scopes = "assistant.enabledScopes"
        static let mail = "assistant.mailAccount"
        static let sync = "assistant.syncChats"
        static let memoryAsks = "assistant.memoryAsks"
        static let helperModel = "assistant.helperModel"
        static let subAgents = "assistant.subAgents"
        static let browser = "assistant.browser"
        static let browserAsks = "assistant.browserAsks"
        static let browserDesktop = "assistant.browserDesktop"
        static let filesAsk = "assistant.filesAsk"
    }
}

