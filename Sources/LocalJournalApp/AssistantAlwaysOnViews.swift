// Written for Daypost, after OpenMinis's AlwaysOnController and
// AlwaysOnOverlay (https://github.com/OpenMinis/OpenMinis, GPL-3.0): keeps
// the screen on while the open Assistant chat works and, with the Screen
// Saver on, covers it with a black screen showing the current step after the
// chosen idle time. iPhone and iPad only, as upstream (not on the Mac).
import SwiftUI
import LocalJournalCore
#if os(iOS)
import UIKit
#endif

@MainActor
@Observable
final class AssistantAlwaysOnController {
    static let shared = AssistantAlwaysOnController()

    private(set) var isShowing = false
    private(set) var tick = 0
    private(set) var runningSince: Date?
    /// "Use Screen Saver" was chosen for this chat; ends when unchecked or
    /// the chat is left.
    private(set) var screenSaverNowChat: UUID?

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var visibleChat: AssistantChat?
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var active = true

    private enum Keys {
        static let global = "assistant.keepScreenAwake"
        static let idle = "assistant.alwaysOnIdleSeconds"
        static let overrides = "assistant.alwaysOn.overrides"
    }

    /// Upstream's Keep Screen Awake during tasks (off by default).
    var keepsScreenOn: Bool {
        get { access(keyPath: \.keepsScreenOn); return defaults.bool(forKey: Keys.global) }
        set { withMutation(keyPath: \.keepsScreenOn) { defaults.set(newValue, forKey: Keys.global) }; refresh() }
    }

    var idleSeconds: Int {
        get { access(keyPath: \.idleSeconds); return defaults.integer(forKey: Keys.idle) }
        set { withMutation(keyPath: \.idleSeconds) { defaults.set(newValue, forKey: Keys.idle) }; refresh() }
    }

    private var overrides: [String: Bool] {
        get { access(keyPath: \.overrides); return (defaults.dictionary(forKey: Keys.overrides) as? [String: Bool]) ?? [:] }
        set { withMutation(keyPath: \.overrides) { defaults.set(AssistantAlwaysOn.bounded(newValue), forKey: Keys.overrides) } }
    }

    func keepsScreenOn(_ chat: UUID) -> Bool {
        AssistantAlwaysOn.effective(
            chatOverride: overrides[chat.uuidString], global: keepsScreenOn, screenSaverNow: screenSaverNowChat == chat
        )
    }

    /// The chat's ⋯ › Keep Screen On.
    func setKeepsScreenOn(_ on: Bool, for chat: UUID) {
        overrides[chat.uuidString] = on
        if !on, screenSaverNowChat == chat { screenSaverNowChat = nil }
        refresh()
    }

    /// The chat's ⋯ › Use Screen Saver: during a run the screen goes black
    /// shortly after, as upstream.
    func setScreenSaverNow(_ on: Bool, for chat: UUID) {
        screenSaverNowChat = on ? chat : nil
        refresh()
        guard on else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard screenSaverNowChat == chat, isArmed, !isShowing else { return }
            show()
        }
    }

    /// The Assistant on screen, or nil when it went away.
    func chatChanged(_ chat: AssistantChat?, visible: Bool) {
        if !visible || chat?.conversation.id != screenSaverNowChat { screenSaverNowChat = nil }
        visibleChat = chat
        self.visible = visible && chat != nil
        lastActivity = Date()
        refresh()
    }

    func scenePhaseChanged(active: Bool) {
        self.active = active
        if active { lastActivity = Date() } else if isShowing { hide() }
        refresh()
    }

    /// A touch or a keystroke: the black screen goes and the wait restarts.
    func userActivity() {
        lastActivity = Date()
        if isShowing { hide() }
        // A pending wait re-checks the last touch when it ends, so a scroll's
        // stream of touches costs nothing here.
        if isArmed, idleTask == nil { scheduleIdle() }
    }

    private var idleDelay: TimeInterval? {
        AssistantAlwaysOn.idleDelay(
            setting: idleSeconds,
            screenSaverNow: visibleChat.map { $0.conversation.id == screenSaverNowChat } ?? false
        )
    }

    private var isArmed: Bool {
        #if os(iOS)
        guard let chat = visibleChat, !ProcessInfo.processInfo.isiOSAppOnMac else { return false }
        return AssistantAlwaysOn.armed(
            effective: keepsScreenOn(chat.conversation.id), visible: visible, running: chat.isRunning,
            active: active, voiceOver: UIAccessibility.isVoiceOverRunning
        )
        #else
        return false
        #endif
    }

    /// Re-decides after any change: the screen lease, the run's start, the
    /// idle timer, the black screen.
    func refresh() {
        let armed = isArmed
        #if os(iOS)
        if UIApplication.shared.isIdleTimerDisabled != armed { UIApplication.shared.isIdleTimerDisabled = armed }
        #endif
        if armed { runningSince = runningSince ?? Date() } else { runningSince = nil }
        guard armed, idleDelay != nil else {
            idleTask?.cancel()
            idleTask = nil
            if isShowing { hide() }
            return
        }
        if !isShowing, idleTask == nil { scheduleIdle() }
    }

    private func scheduleIdle() {
        idleTask?.cancel()
        idleTask = nil
        guard let idle = idleDelay else { return }
        let delay = max(0, lastActivity.addingTimeInterval(idle).timeIntervalSinceNow)
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.idleTask = nil
            guard self.isArmed, !self.isShowing, let idle = self.idleDelay else { return }
            if Date().timeIntervalSince(self.lastActivity) < idle - 0.05 { return self.scheduleIdle() }
            self.show()
        }
    }

    private func show() {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
        isShowing = true
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.isShowing else { return }
                self.tick += 1
            }
        }
    }

    private func hide() {
        isShowing = false
        tick = 0
        tickTask?.cancel()
        tickTask = nil
    }
}

/// Upstream's black screen: a slow pulse, the current step, the chat and how
/// long it has run, drifting to spare the display; a touch anywhere returns.
struct AssistantAlwaysOnView: View {
    let chat: AssistantChat
    private var controller: AssistantAlwaysOnController { .shared }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGSize = .zero
    @State private var contentSize: CGSize = .zero

    private var calm: Bool { reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                content
                    .background(GeometryReader { g in
                        Color.clear
                            .onAppear { contentSize = g.size }
                            .onChange(of: g.size) { _, size in contentSize = size }
                    })
                    .offset(offset)
                    .animation(.easeInOut(duration: 1.5), value: offset)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onChange(of: controller.tick) { _, tick in
                guard tick > 0, tick % AssistantAlwaysOnDrift.interval == 0 else { return }
                offset = AssistantAlwaysOnDrift.next(from: offset, bounds: geo.size, content: contentSize)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in controller.userActivity() })
        #if os(iOS)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        #endif
        .accessibilityIdentifier("assistant-always-on")
    }

    private var content: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(.white.opacity(calm ? 0.2 : (controller.tick.isMultiple(of: 2) ? 0.12 : 0.35)), lineWidth: 2)
                    .frame(width: 84, height: 84)
                    .animation(calm ? nil : .easeInOut(duration: 1), value: controller.tick)
                Image(systemName: "sparkles").font(.system(size: 34)).foregroundStyle(.white.opacity(0.8))
            }
            Text(AssistantAlwaysOn.step(chat.phase))
                .font(.title3.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center).lineLimit(3)
            Text(chat.conversation.title.isEmpty ? "Assistant" : chat.conversation.title)
                .font(.footnote).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
            if let since = controller.runningSince {
                Text(since, style: .timer).font(.footnote.monospacedDigit()).foregroundStyle(.white.opacity(0.4))
            }
        }
        .padding(32)
        .frame(maxWidth: 360)
    }
}
