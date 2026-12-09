// Written for Daypost, after OpenMinis's Face ID protection
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0, `SessionLockStore`):
// the timing rules for locking the whole app and single Assistant chats.
// Upstream's choices and decisions, unchanged: "Lock on exit" (with a
// 15-second grace for a glance at another app), timed re-locks, "Never", and
// a chat that stays open for the idle window after it was unlocked.
import Foundation

public enum AssistantLockRules {
    /// Upstream's choices in seconds: -1 lock on exit, 0 never.
    public static let idleOptions = [-1, 30, 60, 300, 600, 900, 3600, 0]
    public static let lockOnExitGrace: TimeInterval = 15
    /// Upstream's defaults: the app locks on exit, a chat after 5 minutes.
    public static let defaultAppIdle = -1
    public static let defaultChatIdle = 300

    public static func label(_ seconds: Int) -> String {
        switch seconds {
        case -1: "Lock on exit"
        case 0: "Never auto-lock"
        case 3600: "1 hour"
        case let s where s < 60: "\(s) seconds"
        case 60: "1 minute"
        case let s: "\(s / 60) minutes"
        }
    }

    /// Upstream's `evaluateAppLock` on coming to the front.
    public static func appLocked(
        enabled: Bool, available: Bool, unlockedAt: Date?, backgroundedFor: TimeInterval?, idle: Int, now: Date
    ) -> Bool {
        guard enabled, available else { return false }
        guard let unlockedAt else { return true }
        if idle < 0 { return (backgroundedFor ?? 0) >= lockOnExitGrace }
        if idle == 0 { return false }
        return now.timeIntervalSince(unlockedAt) >= TimeInterval(idle)
    }

    /// Upstream's `isCurrentlyUnlocked` for a locked chat.
    public static func chatOpen(unlockedAt: Date?, idle: Int, now: Date) -> Bool {
        guard let unlockedAt else { return false }
        if idle <= 0 { return true }
        return now.timeIntervalSince(unlockedAt) < TimeInterval(idle)
    }
}
