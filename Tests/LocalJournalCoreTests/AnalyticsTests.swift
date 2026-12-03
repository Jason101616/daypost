import XCTest
@testable import LocalJournalCore

private final class RecordingProvider: AnalyticsProvider, @unchecked Sendable {
    var transmits = true
    var sent: [AnalyticsEvent] = []
    var startedIDs: [UUID] = []
    var stops = 0
    func start(installID: UUID) { startedIDs.append(installID) }
    func send(_ event: AnalyticsEvent) { sent.append(event) }
    func stop() { stops += 1 }
}

private final class MemoryStorage: AnalyticsStorage, @unchecked Sendable {
    var values: [String: String] = [:]
    func string(for key: String) -> String? { values[key] }
    func set(_ value: String?, for key: String) { values[key] = value }
}

final class AnalyticsTests: XCTestCase {
    private let storage = MemoryStorage()
    private let provider = RecordingProvider()

    private func make() -> Analytics {
        Analytics(storage: storage, provider: provider)
    }

    func testIsOnByDefaultAndGrantsOnlyAnalytics() {
        let analytics = make()
        XCTAssertTrue(analytics.isEnabled)
        XCTAssertEqual(AnalyticsConsentLevel.allCases.filter { analytics.allows($0) }, [.analytics])
        XCTAssertNil(analytics.installID, "No ID before anything is sent")
        analytics.log(.tripCreated)
        XCTAssertEqual(provider.sent, [.tripCreated])
        XCTAssertEqual(provider.startedIDs, [analytics.installID].compactMap { $0 })
    }

    func testOptingOutStopsSendingAndDeletesTheID() {
        let analytics = make()
        analytics.log(.tripCreated)
        analytics.isEnabled = false
        XCTAssertEqual(provider.stops, 1)
        XCTAssertNil(analytics.installID)
        analytics.log(.tripStopAdded)
        analytics.logOnce(.widgetAdded)
        analytics.sessionBegan()
        XCTAssertEqual(provider.sent, [.tripCreated])
        XCTAssertNil(analytics.installID)
        XCTAssertFalse(make().isEnabled, "The choice is remembered")
    }

    func testResetRotatesTheID() throws {
        let analytics = make()
        analytics.log(.tripCreated)
        let first = try XCTUnwrap(analytics.installID)
        analytics.resetInstallID()
        let second = try XCTUnwrap(analytics.installID)
        XCTAssertNotEqual(first, second)
        analytics.log(.tripCreated)
        XCTAssertEqual(provider.startedIDs, [first, second])
    }

    func testNoopBuildCreatesNoID() {
        let analytics = Analytics(storage: storage)
        analytics.log(.tripCreated)
        XCTAssertFalse(analytics.transmits)
        XCTAssertNil(analytics.installID)
        XCTAssertEqual(analytics.recent.map(\.event), [.tripCreated])
    }

    func testHeldEventsWaitForTheDisclosureAndHonourTheSwitch() {
        let analytics = make()
        analytics.holdUntilDisclosure()
        analytics.log(.onboardingViewed)
        XCTAssertTrue(provider.sent.isEmpty)
        XCTAssertTrue(analytics.recent.isEmpty)
        analytics.releaseHold()
        XCTAssertEqual(provider.sent, [.onboardingViewed])

        analytics.holdUntilDisclosure()
        analytics.log(.onboardingFinished)
        analytics.isEnabled = false
        analytics.isEnabled = true
        analytics.releaseHold()
        XCTAssertEqual(provider.sent, [.onboardingViewed], "Switching off drops what was held")
    }

    func testRecentKeepsTheLastTwoHundred() {
        let analytics = make()
        analytics.log(.onboardingViewed)
        for _ in 0..<Analytics.recentLimit { analytics.log(.tripCreated) }
        XCTAssertEqual(analytics.recent.count, Analytics.recentLimit)
        XCTAssertFalse(analytics.recent.contains { $0.event == .onboardingViewed })
    }

    func testPermissionReportsAnswersNotStandingState() {
        let analytics = make()
        analytics.permission(.photos, .granted)
        XCTAssertTrue(provider.sent.isEmpty, "Already settled when first seen")
        analytics.permission(.location, nil)
        analytics.permission(.location, .granted)
        analytics.permission(.location, .granted)
        analytics.permission(.location, .denied)
        XCTAssertEqual(provider.sent, [
            .permissionResult(kind: .location, result: .granted),
            .permissionResult(kind: .location, result: .denied),
        ])
    }

    func testSessionsAndOnceFlags() {
        let analytics = make()
        analytics.sessionBegan()
        analytics.sessionBegan()
        analytics.tabViewed(.trips)
        analytics.tabViewed(.trips)
        analytics.logOncePerSession(.entryEdited(source: .manual))
        analytics.logOncePerSession(.entryEdited(source: .manual))
        analytics.logOnce(.widgetAdded)
        analytics.logOnce(.widgetAdded)
        analytics.sessionEnded()
        XCTAssertEqual(provider.sent, [
            .appOpened(dayIndex: .day0), .tabViewed(tab: .trips),
            .entryEdited(source: .manual), .widgetAdded, .sessionEnded(length: .under10s),
        ])
    }

    func testBuckets() {
        XCTAssertEqual([0, 1, 2, 7, 8, 30, 31].map(AnalyticsDayBucket.init(days:)),
                       [.day0, .day1, .days2to7, .days2to7, .days8to30, .days8to30, .days31plus])
        XCTAssertEqual([9, 10, 60, 300, 1800].map { AnalyticsSessionBucket(seconds: $0) },
                       [.under10s, .under1m, .under5m, .under30m, .over30m])
    }

    func testFailureClassesDropDetail() {
        let secret = "sk-secret at 1 Main Street"
        XCTAssertEqual(AnalyticsAIFailure(DiaryDraftError.rejected(secret)), .rejected)
        XCTAssertEqual(AnalyticsTripImportFailure(TripLinkError.blocked), .linkBlocked)
        XCTAssertEqual(AnalyticsTripImportFailure(DiaryDraftError.network(secret)), .ai)
    }

    // MARK: No content

    func testEveryValueIsAShortFixedToken() {
        for name in AnalyticsEvent.Name.allCases {
            let samples = AnalyticsEvent.samples(of: name)
            XCTAssertFalse(samples.isEmpty)
            for event in samples {
                XCTAssertEqual(event.kind, name)
                for (key, value) in event.parameters {
                    for token in [key, value] {
                        XCTAssertNotNil(token.range(of: "^[a-z0-9_]{1,32}$", options: .regularExpression), token)
                    }
                }
            }
        }
    }

    /// The compiler stops content at call sites only while no case takes a
    /// free-form type.
    func testEventCasesTakeOnlyClosedTypes() throws {
        let source = try String(contentsOf: repository.appendingPathComponent(
            "Sources/LocalJournalCore/AnalyticsEvents.swift"), encoding: .utf8)
        let declaration = try XCTUnwrap(source.components(separatedBy: "public enum AnalyticsEvent: ").last?
            .components(separatedBy: "public enum Name").first)
        let types = declaration.matches(of: /[a-zA-Z]+: ([A-Za-z\[\]?]+)[,)]/).map { String($0.1) }
        XCTAssertFalse(types.isEmpty)
        for type in types {
            XCTAssertTrue(type.hasPrefix("Analytics") && !type.hasSuffix("?"), "\(type) is not a closed analytics enum")
        }
    }

    // MARK: Documentation

    func testDocumentListsExactlyTheEvents() throws {
        let document = try String(contentsOf: repository.appendingPathComponent("docs/analytics-events.md"), encoding: .utf8)
        let events = try XCTUnwrap(document.components(separatedBy: "\n## Events\n").last?
            .components(separatedBy: "\n## ").first)
        let table = events.components(separatedBy: "\n").filter { $0.hasPrefix("|") }.joined(separator: "\n")
        XCTAssertEqual(table, AnalyticsEvent.catalogueTable,
                       "Replace the table in docs/analytics-events.md with:\n\(AnalyticsEvent.catalogueTable)")
    }

    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
