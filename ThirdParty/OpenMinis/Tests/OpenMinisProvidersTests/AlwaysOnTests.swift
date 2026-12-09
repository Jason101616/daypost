import XCTest
@testable import OpenMinisProviders

/// Upstream's Always On rules.
final class AlwaysOnTests: XCTestCase {
    func testTheChatsChoiceWinsAndScreenSaverNowImpliesIt() {
        XCTAssertFalse(AssistantAlwaysOn.effective(chatOverride: nil, global: false, screenSaverNow: false))
        XCTAssertTrue(AssistantAlwaysOn.effective(chatOverride: nil, global: true, screenSaverNow: false))
        XCTAssertFalse(AssistantAlwaysOn.effective(chatOverride: false, global: true, screenSaverNow: false))
        XCTAssertTrue(AssistantAlwaysOn.effective(chatOverride: true, global: false, screenSaverNow: false))
        XCTAssertTrue(AssistantAlwaysOn.effective(chatOverride: false, global: false, screenSaverNow: true))
    }

    func testIdleDelay() {
        XCTAssertNil(AssistantAlwaysOn.idleDelay(setting: 0, screenSaverNow: false), "off by default")
        XCTAssertEqual(AssistantAlwaysOn.idleDelay(setting: 0, screenSaverNow: true), 30)
        XCTAssertEqual(AssistantAlwaysOn.idleDelay(setting: 120, screenSaverNow: true), 120)
        XCTAssertEqual(AssistantAlwaysOn.idleChoices, [0, 30, 60, 120, 300])
    }

    func testArmedOnlyWhileTheVisibleChatRuns() {
        XCTAssertTrue(AssistantAlwaysOn.armed(effective: true, visible: true, running: true, active: true, voiceOver: false))
        XCTAssertFalse(AssistantAlwaysOn.armed(effective: true, visible: true, running: false, active: true, voiceOver: false))
        XCTAssertFalse(AssistantAlwaysOn.armed(effective: true, visible: false, running: true, active: true, voiceOver: false))
        XCTAssertFalse(AssistantAlwaysOn.armed(effective: true, visible: true, running: true, active: false, voiceOver: false))
        XCTAssertFalse(AssistantAlwaysOn.armed(effective: true, visible: true, running: true, active: true, voiceOver: true))
        XCTAssertFalse(AssistantAlwaysOn.armed(effective: false, visible: true, running: true, active: true, voiceOver: false))
    }

    func testOverridesAreCapped() {
        var many: [String: Bool] = [:]
        for i in 0..<510 { many[String(format: "k%04d", i)] = true }
        let bounded = AssistantAlwaysOn.bounded(many)
        XCTAssertEqual(bounded.count, 500)
        XCTAssertNil(bounded["k0000"])
        XCTAssertNotNil(bounded["k0509"])
    }

    func testStepText() {
        XCTAssertEqual(AssistantAlwaysOn.step(.runningTool(title: "Searching your journal")), "Searching your journal")
        XCTAssertEqual(AssistantAlwaysOn.step(.waiting), "Thinking…")
    }

    func testDriftStaysInBoundsAndMovesFarEnough() {
        let bounds = CGSize(width: 400, height: 800)
        let content = CGSize(width: 200, height: 200)
        var current = CGSize.zero
        var values: [CGFloat] = [0.1, 0.9, 0.5, 0.7, 0.3, 0.2, 0.8, 0.6]
        for _ in 0..<20 {
            let next = AssistantAlwaysOnDrift.next(from: current, bounds: bounds, content: content) {
                let v = values.removeFirst(); values.append(v); return v
            }
            XCTAssertLessThanOrEqual(abs(next.width), 100)
            XCTAssertLessThanOrEqual(abs(next.height), 300)
            XCTAssertLessThanOrEqual(hypot(next.width, next.height), 60.001, "within 15% of the short side")
            current = next
        }
        XCTAssertEqual(AssistantAlwaysOnDrift.next(from: .zero, bounds: .zero, content: content), .zero)
    }
}
