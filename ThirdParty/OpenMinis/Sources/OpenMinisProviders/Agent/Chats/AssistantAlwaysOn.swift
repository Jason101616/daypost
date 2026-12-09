// Written for Daypost, after OpenMinis's Always On mode
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0, `AlwaysOnController`,
// `AlwaysOnOverlay`): while the chat on screen runs a task the screen stays
// on, and with the Screen Saver on, after the chosen time without a touch a
// black screen shows only the current step until a tap. The decisions below
// are upstream's (the global switch, the per-chat override, "Use Screen
// Saver" for one chat with its 30-second fallback delay, the idle choices,
// the cap on saved overrides) and `AssistantAlwaysOnDrift` is upstream's
// burn-in drift, unchanged; the app draws the screen.
import CoreGraphics
import Foundation

public enum AssistantAlwaysOn {
    /// Upstream's Settings choices in seconds; 0 = Screen Saver off (the default).
    public static let idleChoices = [0, 30, 60, 120, 300]
    /// "Use Screen Saver" in a chat when Settings has it off.
    public static let forcedIdleDelay: TimeInterval = 30
    /// Upstream keeps at most this many per-chat choices.
    public static let maxSavedOverrides = 500

    /// The chat keeps the screen on: its own choice, else the global switch;
    /// "Use Screen Saver" for this chat implies it.
    public static func effective(chatOverride: Bool?, global: Bool, screenSaverNow: Bool) -> Bool {
        screenSaverNow || (chatOverride ?? global)
    }

    /// Seconds without a touch before the black screen; nil = never.
    public static func idleDelay(setting seconds: Int, screenSaverNow: Bool) -> TimeInterval? {
        if seconds > 0 { return TimeInterval(seconds) }
        return screenSaverNow ? forcedIdleDelay : nil
    }

    /// Held only while the visible chat runs, the app is in front and no
    /// VoiceOver user would be shut out (upstream's `isArmed`).
    public static func armed(effective: Bool, visible: Bool, running: Bool, active: Bool, voiceOver: Bool) -> Bool {
        effective && visible && running && active && !voiceOver
    }

    /// Upstream drops the oldest keys (by name) past the cap.
    public static func bounded(_ overrides: [String: Bool]) -> [String: Bool] {
        guard overrides.count > maxSavedOverrides else { return overrides }
        var bounded = overrides
        for key in overrides.keys.sorted().prefix(overrides.count - maxSavedOverrides) { bounded[key] = nil }
        return bounded
    }

    /// The step the black screen shows.
    public static func step(_ phase: AssistantChat.Phase) -> String {
        switch phase {
        case .idle: "Done"
        case .waiting: "Thinking…"
        case .streaming: "Writing…"
        case .runningTool(let title): title
        case .awaitingConsent: "Waiting for you"
        case .compacting: "Summarizing earlier messages…"
        }
    }
}

/// Upstream's `AlwaysOnDrift`: every 15 seconds the content moves to a new
/// point within 15% of the short side, at least 40% of that away.
public enum AssistantAlwaysOnDrift {
    public static let radiusFraction: CGFloat = 0.15
    public static let minStepFraction: CGFloat = 0.4
    public static let interval = 15

    public static func next(from current: CGSize, bounds: CGSize, content: CGSize,
                            random: () -> CGFloat = { CGFloat.random(in: 0...1) }) -> CGSize {
        let R = min(bounds.width, bounds.height) * radiusFraction
        guard R > 0 else { return .zero }
        let maxX = max(0, (bounds.width - content.width) / 2)
        let maxY = max(0, (bounds.height - content.height) / 2)
        func clamp(_ p: CGSize) -> CGSize {
            CGSize(width: min(max(p.width, -maxX), maxX), height: min(max(p.height, -maxY), maxY))
        }
        func farEnough(_ p: CGSize) -> Bool {
            hypot(p.width - current.width, p.height - current.height) >= minStepFraction * R
        }
        for _ in 0..<8 {
            let theta = random() * 2 * .pi
            let r = R * random().squareRoot()
            let candidate = clamp(CGSize(width: r * cos(theta), height: r * sin(theta)))
            if farEnough(candidate) { return candidate }
        }
        let len = hypot(current.width, current.height)
        let dir = len > 0.001 ? CGSize(width: -current.width / len, height: -current.height / len) : CGSize(width: 1, height: 0)
        return clamp(CGSize(width: dir.width * R, height: dir.height * R))
    }
}
