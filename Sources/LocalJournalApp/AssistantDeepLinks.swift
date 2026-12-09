// The Assistant's links and Home Screen quick actions, after OpenMinis's
// DeepLinkRouter and QuickActionRouter (GPL-3.0, commit 1a71df0):
// daypost://assistant/new, /sessions/<id>, /settings/<page> and /share, and
// long-press on the app icon for New Chat or Chat with Voice. Upstream's
// Chat with Camera is left out: Daypost's composer picks photos, it has no
// camera.
#if os(iOS)
import LocalJournalCore
import SwiftUI
import UIKit

@MainActor
@Observable
final class AssistantLinks {
    static let shared = AssistantLinks()

    struct Request: Equatable {
        let id = UUID()
        let route: AssistantDeepLink
    }

    struct SettingsSheet: Identifiable {
        let id = UUID()
        let page: AssistantDeepLink.Page?
    }

    /// A link or quick action waiting for the Assistant's view (which may
    /// not exist yet on a cold launch).
    var pending: Request?
    var settings: SettingsSheet?

    enum QuickAction: String {
        case newChat = "daypost.assistant.newChat"
        case voiceChat = "daypost.assistant.voiceChat"
    }

    /// Upstream registers its items at launch; Daypost only while the
    /// Assistant is turned on.
    static func registerQuickActions(available: Bool) {
        UIApplication.shared.shortcutItems = available ? [
            UIApplicationShortcutItem(
                type: QuickAction.newChat.rawValue, localizedTitle: String(localized: "New Chat"),
                localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: "bubble.left.and.bubble.right"),
                userInfo: nil),
            UIApplicationShortcutItem(
                type: QuickAction.voiceChat.rawValue, localizedTitle: String(localized: "Chat with Voice"),
                localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: "mic.fill"),
                userInfo: nil),
        ] : []
    }

    @discardableResult
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        switch QuickAction(rawValue: item.type) {
        case .newChat: pending = Request(route: .newChat(dictating: false))
        case .voiceChat: pending = Request(route: .newChat(dictating: true))
        case nil: return false
        }
        return true
    }

    func open(_ url: URL) -> Bool {
        guard let route = AssistantDeepLink(url: url) else { return false }
        pending = Request(route: route)
        return true
    }
}

/// Quick actions arrive through the app and scene delegates (cold launch
/// and warm tap), as upstream's AppDelegate.
final class AssistantAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { AssistantLinks.shared.handle(item) }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = AssistantSceneDelegate.self
        return configuration
    }
}

final class AssistantSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(AssistantLinks.shared.handle(shortcutItem))
    }
}

/// Carries out a link once the Assistant's view is there.
struct AssistantLinkHandling: ViewModifier {
    let model: JournalAppModel
    @State private var links = AssistantLinks.shared
    @State private var hub = AssistantHub.shared

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in _ = links.open(url) }
            .onChange(of: links.pending, initial: true) { _, request in
                guard let request else { return }
                links.pending = nil
                perform(request.route)
            }
            .task { AssistantLinks.registerQuickActions(available: hub.isAvailable) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                AssistantLinks.registerQuickActions(available: hub.isAvailable)
            }
            .sheet(item: $links.settings) { sheet in
                AssistantLinkedSettings(page: sheet.page) { links.settings = nil }
                    .environment(model)
                    .aiSheetSize()
            }
    }

    private func perform(_ route: AssistantDeepLink) {
        hub.startScheduler(model: model)
        switch route {
        case .share:
            AssistantShareInbox.deliver(model: model)
        case .newChat(let dictating):
            guard hub.isAvailable else {
                links.settings = .init(page: nil)
                return
            }
            hub.openNew(model: model)
            AssistantDictation.shared.startsOnOpen = dictating
        case .chat(let id):
            Task {
                if DaypostLock.shared.isLocked(id), !(await DaypostLock.shared.unlock(id)) { return }
                try? hub.openFromShortcut(id)
            }
        case .settings(let page):
            let wasOpen = hub.isPresented
            hub.isPresented = false
            Task {
                // One sheet at a time: let the chat's sheet go first.
                if wasOpen { try? await Task.sleep(for: .milliseconds(450)) }
                links.settings = .init(page: page)
            }
        }
    }
}

/// A settings page opened by a link, in its own sheet; the home when nil.
struct AssistantLinkedSettings: View {
    let page: AssistantDeepLink.Page?
    let done: () -> Void
    @Environment(JournalAppModel.self) private var model

    var body: some View {
        if let page {
            NavigationStack {
                destination(page)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", action: done).accessibilityIdentifier("assistant-link-done")
                        }
                    }
            }
        } else {
            AssistantSettingsView(onClose: done)
        }
    }

    @ViewBuilder
    private func destination(_ page: AssistantDeepLink.Page) -> some View {
        switch page {
        case .soul: AssistantSoulView()
        case .memory: AssistantMemoryView()
        case .skills: AssistantSkillsView()
        case .subAgents: AssistantSubAgentsView()
        case .browser: AssistantBrowserSettingsView()
        case .files: AssistantFilesView()
        case .scheduled: AssistantScheduledView(model: model, onOpen: done)
        case .thinking: AssistantThinkingView()
        case .usage: AssistantQuotaView()
        case .lock: DaypostLockSettingsView()
        case .voice: AssistantVoiceSettingsView()
        case .mcpServers: AssistantMCPServersView()
        case .chats: AssistantChatsView(model: model, onOpen: done)
        case .backup: AssistantBackupView()
        case .storage: AssistantStorageView()
        }
    }
}
#endif
