import XCTest
@testable import OpenMinisProviders

private final class FakeHealth: HealthReader, @unchecked Sendable {
    var asked: [[String]] = []
    var reads: [(String, Date, Date, Int)] = []
    var allowed = true
    var isAvailable: Bool { true }
    func requestRead(_ metrics: [HealthMetric]) async -> Bool {
        asked.append(metrics.map(\.name))
        return allowed
    }
    func read(_ metric: HealthMetric, start: Date, end: Date, limit: Int) async throws -> HealthResult {
        reads.append((metric.name, start, end, limit))
        return HealthResult(["days": [["date": "2026-12-08", "value": 4321]], "total": 4321])
    }
}

final class HealthToolsTests: XCTestCase {
    private var tool: (any AssistantTool, FakeHealth) {
        let health = FakeHealth()
        return (HealthTools.all(health)[0], health)
    }

    func testReadOnlyAndAskedForOncePerChat() {
        let (tool, _) = tool
        XCTAssertEqual(tool.spec.scope, .health)
        XCTAssertEqual(tool.spec.effect, .read)
        XCTAssertEqual(tool.spec.name, "health_read")
    }

    func testAsksHealthKitOnlyForTheMetricsOfTheCall() async throws {
        let (tool, health) = tool
        let output = try await tool.run(AssistantArguments(["metrics": ["steps"], "days": 3]))
        XCTAssertEqual(health.asked, [["steps"]])
        XCTAssert(output.text.contains("\"total\" : 4321"))
        XCTAssert(output.text.contains("\"unit\" : \"count\""))
        XCTAssert(output.text.contains("\"range\""))
        XCTAssertEqual(health.reads.first?.3, 100)
    }

    func testBatchKeepsTheAskedNamesAndAppliesLimitPerMetric() async throws {
        let (tool, health) = tool
        let output = try await tool.run(AssistantArguments(["metrics": "hrv-sdnn,steps"]))
        XCTAssertEqual(health.asked, [["hrv", "steps"]])
        XCTAssert(output.text.contains("\"hrv-sdnn\""))
        XCTAssertEqual(health.reads.map(\.3), [20, 20])
    }

    func testRefusesUnknownMetricsWithoutAsking() async throws {
        let (tool, health) = tool
        let output = try await tool.run(AssistantArguments(["metrics": ["ecg"]]))
        XCTAssert(output.isError)
        XCTAssert(health.asked.isEmpty)
    }

    func testDeniedAccessReadsNothing() async throws {
        let (tool, health) = tool
        health.allowed = false
        let output = try await tool.run(AssistantArguments(["metrics": ["sleep"]]))
        XCTAssert(output.isError)
        XCTAssert(health.reads.isEmpty)
    }

    func testUpstreamDateOptions() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC
        let week = HealthTools.range(AssistantArguments([:]), now: now, calendar: calendar)!
        XCTAssertEqual(week.end, now)
        XCTAssertEqual(now.timeIntervalSince(week.start), 6 * 86400 + 8 * 3600)
        let relative = HealthTools.range(AssistantArguments(["start": "-2h"]), now: now, calendar: calendar)!
        XCTAssertEqual(now.timeIntervalSince(relative.start), 7200)
        let today = HealthTools.range(AssistantArguments(["today": true]), now: now, calendar: calendar)!
        XCTAssertEqual(now.timeIntervalSince(today.start), 8 * 3600)
        XCTAssertNil(HealthTools.range(AssistantArguments(["start": "2027-02-01"]), now: now, calendar: calendar))
    }
}
