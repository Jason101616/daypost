// Written for Daypost, after OpenMinis's AppLockOverlay,
// FaceIDProtectionSettingsView and SessionLockStore
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): Face ID (or the device
// passcode) to open Daypost, and to open Assistant chats the user locked.
// iPhone and iPad, as upstream.
import SwiftUI
import LocalJournalCore
import LocalAuthentication

enum DaypostBiometrics {
    static var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    static var name: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Passcode"
        }
    }

    static var icon: String {
        switch name {
        case "Face ID": "faceid"
        case "Touch ID": "touchid"
        case "Optic ID": "opticid"
        default: "lock"
        }
    }

    /// Biometrics, falling back to the device passcode (upstream's policy).
    static func authenticate(_ reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

@MainActor
@Observable
final class DaypostLock {
    static let shared = DaypostLock()

    private(set) var appIsLocked: Bool
    /// Covers the app in the app switcher (upstream's privacy screen).
    private(set) var showsPrivacyScreen = false
    private(set) var lockedChats: Set<UUID>

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var appUnlockedAt: Date?
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var chatUnlockedAt: [UUID: Date] = [:]

    private enum Keys {
        static let app = "daypost.appLock"
        static let appIdle = "daypost.appLockIdleSeconds"
        static let chats = "assistant.chatLock"
        static let chatIdle = "assistant.chatLockIdleSeconds"
        static let locked = "assistant.lockedChats"
    }

    private init() {
        let defaults = UserDefaults.standard
        appIsLocked = defaults.bool(forKey: Keys.app)
        lockedChats = Set((defaults.stringArray(forKey: Keys.locked) ?? []).compactMap(UUID.init(uuidString:)))
    }

    var appLockEnabled: Bool {
        get { access(keyPath: \.appLockEnabled); return defaults.bool(forKey: Keys.app) }
        set { withMutation(keyPath: \.appLockEnabled) { defaults.set(newValue, forKey: Keys.app) } }
    }

    var appIdleSeconds: Int {
        get { access(keyPath: \.appIdleSeconds); return defaults.object(forKey: Keys.appIdle) as? Int ?? AssistantLockRules.defaultAppIdle }
        set { withMutation(keyPath: \.appIdleSeconds) { defaults.set(newValue, forKey: Keys.appIdle) } }
    }

    var chatLockEnabled: Bool {
        get { access(keyPath: \.chatLockEnabled); return defaults.bool(forKey: Keys.chats) }
        set { withMutation(keyPath: \.chatLockEnabled) { defaults.set(newValue, forKey: Keys.chats) } }
    }

    var chatIdleSeconds: Int {
        get { access(keyPath: \.chatIdleSeconds); return defaults.object(forKey: Keys.chatIdle) as? Int ?? AssistantLockRules.defaultChatIdle }
        set { withMutation(keyPath: \.chatIdleSeconds) { defaults.set(newValue, forKey: Keys.chatIdle) } }
    }

    // MARK: App

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            showsPrivacyScreen = false
            let away = backgroundedAt.map { Date().timeIntervalSince($0) }
            backgroundedAt = nil
            appIsLocked = AssistantLockRules.appLocked(
                enabled: appLockEnabled, available: DaypostBiometrics.isAvailable, unlockedAt: appUnlockedAt,
                backgroundedFor: away, idle: appIdleSeconds, now: Date()
            )
            if appIsLocked { appUnlockedAt = nil }
        case .inactive:
            if appLockEnabled { showsPrivacyScreen = true }
        case .background:
            backgroundedAt = backgroundedAt ?? Date()
            if appLockEnabled { showsPrivacyScreen = true }
        @unknown default:
            break
        }
    }

    func unlockApp() async {
        if await DaypostBiometrics.authenticate("Unlock Daypost") {
            appUnlockedAt = Date()
            withAnimation(.easeOut(duration: 0.25)) { appIsLocked = false }
        }
    }

    /// Turning it on asks first, as upstream, so it can't lock out a user
    /// whose Face ID does not work.
    func setAppLock(_ on: Bool) async {
        guard on else { appLockEnabled = false; return }
        if await DaypostBiometrics.authenticate("Turn on \(DaypostBiometrics.name) for Daypost") {
            appLockEnabled = true
            appUnlockedAt = Date()
        }
    }

    // MARK: Chats

    func isLocked(_ chat: UUID) -> Bool {
        chatLockEnabled && DaypostBiometrics.isAvailable && lockedChats.contains(chat)
            && !AssistantLockRules.chatOpen(unlockedAt: chatUnlockedAt[chat], idle: chatIdleSeconds, now: Date())
    }

    func hasLock(_ chat: UUID) -> Bool { lockedChats.contains(chat) }

    func setChatLock(_ on: Bool) async {
        guard on else { chatLockEnabled = false; return }
        if await DaypostBiometrics.authenticate("Turn on \(DaypostBiometrics.name) for Assistant chats") {
            chatLockEnabled = true
        }
    }

    func lock(_ chat: UUID) {
        lockedChats.insert(chat)
        chatUnlockedAt[chat] = nil
        saveLocked()
    }

    /// Removing a lock asks first.
    func removeLock(_ chat: UUID) async {
        guard await DaypostBiometrics.authenticate("Remove the lock from this chat") else { return }
        lockedChats.remove(chat)
        chatUnlockedAt[chat] = nil
        saveLocked()
    }

    func removeAllLocks() async {
        guard await DaypostBiometrics.authenticate("Remove all chat locks") else { return }
        lockedChats = []
        chatUnlockedAt = [:]
        saveLocked()
    }

    /// True when the chat may open (unlocked now, or not locked).
    func unlock(_ chat: UUID) async -> Bool {
        guard isLocked(chat) else { return true }
        guard await DaypostBiometrics.authenticate("Open this locked chat") else { return false }
        chatUnlockedAt[chat] = Date()
        return true
    }

    func forget(_ chat: UUID) {
        guard lockedChats.remove(chat) != nil else { return }
        chatUnlockedAt[chat] = nil
        saveLocked()
    }

    private func saveLocked() {
        defaults.set(lockedChats.map(\.uuidString).sorted(), forKey: Keys.locked)
    }
}

/// Upstream's lock screen over the whole app.
struct DaypostLockOverlay: View {
    private var lock: DaypostLock { .shared }
    @State private var authenticating = false

    var body: some View {
        if lock.appIsLocked {
            ZStack {
                Rectangle().fill(.background).ignoresSafeArea()
                VStack(spacing: 24) {
                    Image(systemName: DaypostBiometrics.icon).font(.system(size: 48)).foregroundStyle(.secondary)
                    Text("Daypost is Locked").font(.title2.bold())
                    Button {
                        unlock()
                    } label: {
                        Label("Unlock", systemImage: DaypostBiometrics.icon)
                            .font(.headline)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(authenticating)
                    .accessibilityIdentifier("app-unlock")
                }
            }
            .transition(.opacity)
            .onAppear(perform: unlock)
        } else if lock.showsPrivacyScreen {
            Rectangle().fill(.background).ignoresSafeArea()
        }
    }

    private func unlock() {
        guard !authenticating else { return }
        authenticating = true
        Task {
            await lock.unlockApp()
            authenticating = false
        }
    }
}

/// Me › Assistant › Face ID: upstream's settings screen.
struct DaypostLockSettingsView: View {
    private var lock: DaypostLock { .shared }

    var body: some View {
        Form {
            if !DaypostBiometrics.isAvailable {
                Section {
                    Text("Set up \(DaypostBiometrics.name == "Passcode" ? "a passcode" : DaypostBiometrics.name) in Settings to lock Daypost.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Lock Daypost", isOn: Binding(get: { lock.appLockEnabled }, set: { on in Task { await lock.setAppLock(on) } }))
                    .accessibilityIdentifier("lock-app")
                if lock.appLockEnabled {
                    Picker("Require unlock", selection: Binding(get: { lock.appIdleSeconds }, set: { lock.appIdleSeconds = $0 })) {
                        ForEach(AssistantLockRules.idleOptions, id: \.self) { Text(AssistantLockRules.label($0)).tag($0) }
                    }
                }
            } footer: {
                Text("\(DaypostBiometrics.name) (or the device passcode) is needed to open Daypost: your journal, footprint and Assistant.")
            }
            Section {
                Toggle("Lock Chats", isOn: Binding(get: { lock.chatLockEnabled }, set: { on in Task { await lock.setChatLock(on) } }))
                    .accessibilityIdentifier("lock-chats")
                if lock.chatLockEnabled {
                    Picker("Re-lock after", selection: Binding(get: { lock.chatIdleSeconds }, set: { lock.chatIdleSeconds = $0 })) {
                        ForEach(AssistantLockRules.idleOptions, id: \.self) { Text(AssistantLockRules.label($0)).tag($0) }
                    }
                    LabeledContent("Locked chats", value: "\(lock.lockedChats.count)")
                    if !lock.lockedChats.isEmpty {
                        Button("Remove All Locks", role: .destructive) { Task { await lock.removeAllLocks() } }
                    }
                }
            } footer: {
                Text("Lock a chat from its menu in All Chats. A locked chat needs \(DaypostBiometrics.name) before it opens.")
            }
        }
        .navigationTitle("\(DaypostBiometrics.name) Lock")
    }
}
