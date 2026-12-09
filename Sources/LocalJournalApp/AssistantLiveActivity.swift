// Running Assistant chats in the Dynamic Island and on the lock screen, after
// OpenMinis's AgentLiveActivityManager (GPL-3.0, commit 1a71df0): started
// when a chat starts working, the chat on show rotating with each update,
// a check mark when all are done, then gone after a few minutes. Upstream's
// keep-alive tricks (silent audio, location) are not used; Daypost asks iOS
// for the usual extra time to finish a reply after leaving the app.
#if os(iOS)
import ActivityKit
import LocalJournalCore
import SwiftUI
import UIKit

@MainActor
final class AssistantLiveActivity {
    static let shared = AssistantLiveActivity()

    /// Upstream's switch (on unless turned off).
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "assistant.liveActivity") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "assistant.liveActivity")
            if !newValue { Task { await Self.endAll(nil) } }
        }
    }

    private var index = 0
    private var startDate: Date?
    private var lastState: AssistantActivityAttributes.ContentState?
    private var finishing = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var cleanedUp = false

    /// Called about once a second while the Assistant's view is alive.
    func tick(_ hub: AssistantHub) async {
        let running = hub.runningChats
        holdBackgroundTime(running.isEmpty == false)
        if !cleanedUp {
            // One left from before the app last quit has nothing behind it.
            cleanedUp = true
            if running.isEmpty { await Self.endAll(nil) }
        }
        guard isEnabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            if lastState != nil { await Self.endAll(nil); lastState = nil }
            return
        }
        if running.isEmpty {
            guard let last = lastState, !last.allCompleted, !finishing else { return }
            finishing = true
            var done = last
            done.sessions = done.sessions.map { var s = $0; s.isCompleted = true; s.status = String(localized: "Done"); return s }
            done.active = 0
            done.allCompleted = true
            done.finishedAt = Date()
            lastState = done
            // Upstream lingers on the finished state; Daypost for five minutes.
            await Self.endAll(ActivityContent(state: done, staleDate: nil), after: Date().addingTimeInterval(300))
            finishing = false
            startDate = nil
            return
        }
        index = (index + 1) % running.count
        let state = AssistantActivityAttributes.ContentState(
            name: hub.soulName, active: running.count,
            sessions: running.map(Self.session), index: index,
            allCompleted: false, finishedAt: nil)
        guard state != lastState else { return }
        lastState = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(120))
        if await Self.updateRunning(content) { return }
        // Only the app in front may start one.
        guard UIApplication.shared.applicationState != .background else { return }
        await Self.endAll(nil)
        let start = Date()
        startDate = start
        _ = try? Activity.request(attributes: AssistantActivityAttributes(startDate: start), content: content)
    }

    /// The lock screen shows titles and what a chat is doing, never what it said.
    static func session(_ chat: AssistantChat) -> AssistantActivityAttributes.Session {
        let id = chat.conversation.id
        let lock = DaypostLock.shared
        let hidden = lock.appLockEnabled || (lock.chatLockEnabled && lock.hasLock(id))
        let title = hidden ? String(localized: "Locked chat")
            : (chat.conversation.title.isEmpty ? String(localized: "New Chat") : chat.conversation.title)
        let (icon, status): (String, String) = switch chat.phase {
        case .idle, .waiting: ("hourglass", String(localized: "Thinking…"))
        case .streaming: ("text.bubble", String(localized: "Writing…"))
        case .runningTool(let name): ("wrench.and.screwdriver", hidden ? String(localized: "Using a tool…") : name)
        case .awaitingConsent: ("hand.raised", String(localized: "Waiting for your OK"))
        case .compacting: ("archivebox", String(localized: "Summarizing…"))
        }
        return .init(title: title, icon: icon, status: status, isCompleted: false)
    }

    /// The usual extra time iOS gives an app to finish what it started.
    private func holdBackgroundTime(_ needed: Bool) {
        if needed, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Assistant reply") { [weak self] in
                guard let self else { return }
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
        } else if !needed, backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // Activities are not Sendable, so they stay inside these.
    nonisolated private static func endAll(_ content: ActivityContent<AssistantActivityAttributes.ContentState>?,
                                           after date: Date? = nil) async {
        for activity in Activity<AssistantActivityAttributes>.activities {
            await activity.end(content, dismissalPolicy: date.map { .after($0) } ?? .immediate)
        }
    }

    nonisolated private static func updateRunning(_ content: ActivityContent<AssistantActivityAttributes.ContentState>) async -> Bool {
        guard let activity = Activity<AssistantActivityAttributes>.activities.first(where: {
            $0.activityState == .active || $0.activityState == .stale
        }) else { return false }
        await activity.update(content)
        return true
    }
}
#endif
