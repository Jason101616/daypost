import XCTest
@testable import OpenMinisProviders

/// Upstream's Face ID lock timing.
final class LockRulesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func locked(enabled: Bool = true, available: Bool = true, unlockedAgo: TimeInterval?, away: TimeInterval?, idle: Int) -> Bool {
        AssistantLockRules.appLocked(
            enabled: enabled, available: available, unlockedAt: unlockedAgo.map { now.addingTimeInterval(-$0) },
            backgroundedFor: away, idle: idle, now: now
        )
    }

    func testOffOrUnavailableNeverLocks() {
        XCTAssertFalse(locked(enabled: false, unlockedAgo: nil, away: nil, idle: -1))
        XCTAssertFalse(locked(available: false, unlockedAgo: nil, away: nil, idle: -1))
    }

    func testLocksAtLaunch() {
        XCTAssertTrue(locked(unlockedAgo: nil, away: nil, idle: 0), "nothing unlocked yet")
    }

    func testLockOnExitHasAFifteenSecondGrace() {
        XCTAssertFalse(locked(unlockedAgo: 600, away: 10, idle: -1))
        XCTAssertTrue(locked(unlockedAgo: 600, away: 15, idle: -1))
        XCTAssertFalse(locked(unlockedAgo: 600, away: nil, idle: -1), "only coming back from the background counts")
    }

    func testTimedAndNever() {
        XCTAssertFalse(locked(unlockedAgo: 299, away: 299, idle: 300))
        XCTAssertTrue(locked(unlockedAgo: 300, away: 1, idle: 300))
        XCTAssertFalse(locked(unlockedAgo: 99_999, away: 99_999, idle: 0))
    }

    func testChatUnlockWindow() {
        XCTAssertFalse(AssistantLockRules.chatOpen(unlockedAt: nil, idle: 300, now: now))
        XCTAssertTrue(AssistantLockRules.chatOpen(unlockedAt: now.addingTimeInterval(-299), idle: 300, now: now))
        XCTAssertFalse(AssistantLockRules.chatOpen(unlockedAt: now.addingTimeInterval(-300), idle: 300, now: now))
        XCTAssertTrue(AssistantLockRules.chatOpen(unlockedAt: now.addingTimeInterval(-99_999), idle: 0, now: now))
    }

    func testOptionsAndLabels() {
        XCTAssertEqual(AssistantLockRules.idleOptions, [-1, 30, 60, 300, 600, 900, 3600, 0])
        XCTAssertEqual(AssistantLockRules.idleOptions.map(AssistantLockRules.label),
                       ["Lock on exit", "30 seconds", "1 minute", "5 minutes", "10 minutes", "15 minutes", "1 hour", "Never auto-lock"])
    }
}
