import Foundation

// Every analytics event Daypost can send. Payloads are closed enums, so no
// text the user wrote, no place, coordinate, prompt or key can be put in an
// event: there is no case that would hold it. `docs/analytics-events.md` is
// checked against this file by `AnalyticsTests`.

/// How far an event may travel. Only `analytics` is ever granted today.
public enum AnalyticsConsentLevel: Int, CaseIterable, Comparable, Sendable {
    /// Never leaves the device.
    case local = 0
    /// Content-free usage counts, on unless the user turns them off.
    case analytics = 1
    /// Reserved. Needs its own grant, which nothing offers.
    case personalization = 2
    /// Reserved and unused.
    case ads = 3

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var code: String { "L\(rawValue)" }
}

/// A payload value: one of a fixed list.
public protocol AnalyticsValue: RawRepresentable, CaseIterable, Hashable, Sendable where RawValue == String {}

public enum AnalyticsOnboardingStep: String, AnalyticsValue {
    case welcome, location, photos, ai
}

public enum AnalyticsPermission: String, AnalyticsValue {
    case location, precise, always, photos, health, motion, notifications
}

public enum AnalyticsPermissionResult: String, AnalyticsValue {
    case granted, denied, limited
    /// Asked, but iOS does not say what was chosen (Health reading).
    case requested
}

public enum AnalyticsTab: String, AnalyticsValue {
    case entry, today, journals, trips, footprint, me
}

public enum AnalyticsEntrySource: String, AnalyticsValue {
    case manual
    case aiDraft = "ai_draft"
}

public enum AnalyticsAISetupStep: String, AnalyticsValue {
    case providerSelected = "provider_selected"
    case keySaved = "key_saved"
    case keyTestPassed = "key_test_passed"
    case keyTestFailed = "key_test_failed"
    case consentShown = "consent_shown"
    case consentAgreed = "consent_agreed"
}

public enum AnalyticsAIFailure: String, AnalyticsValue {
    case noData = "no_data"
    case missingKey = "missing_key"
    case invalidKey = "invalid_key"
    case invalidAddress = "invalid_address"
    case modelUnavailable = "model_unavailable"
    case rateLimited = "rate_limited"
    case quotaExhausted = "quota_exhausted"
    case providerUnavailable = "provider_unavailable"
    case network
    case rejected
    case refused
    case emptyResponse = "empty_response"
    case other

    /// Keeps the kind of failure and drops any detail it carried.
    public init(_ error: any Error) {
        guard let error = (error as? DiaryAIFailure)?.error ?? error as? DiaryDraftError else {
            self = .other
            return
        }
        switch error {
        case .noData: self = .noData
        case .missingKey: self = .missingKey
        case .invalidKey, .invalidKeyFormat: self = .invalidKey
        case .invalidAddress: self = .invalidAddress
        case .modelUnavailable: self = .modelUnavailable
        case .rateLimited: self = .rateLimited
        case .quotaExhausted: self = .quotaExhausted
        case .providerUnavailable: self = .providerUnavailable
        case .network: self = .network
        case .rejected: self = .rejected
        case .refused: self = .refused
        case .emptyResponse: self = .emptyResponse
        }
    }
}

public enum AnalyticsTripImportKind: String, AnalyticsValue {
    case link, text, screenshot
}

public enum AnalyticsTripImportFailure: String, AnalyticsValue {
    case notALink = "not_a_link"
    case linkBlocked = "link_blocked"
    case linkHasNoText = "link_has_no_text"
    case offline
    case noText = "no_text"
    case noPlaces = "no_places"
    case unreadableReply = "unreadable_reply"
    case ai
    case other

    public init(_ error: any Error) {
        switch error {
        case let error as TripLinkError:
            switch error {
            case .notALink: self = .notALink
            case .blocked: self = .linkBlocked
            case .noText: self = .linkHasNoText
            case .offline: self = .offline
            case .failed: self = .other
            }
        case let error as TripExtractionError:
            switch error {
            case .emptyText: self = .noText
            case .noPlaces: self = .noPlaces
            case .unreadableReply, .truncated: self = .unreadableReply
            }
        case is DiaryDraftError, is DiaryAIFailure:
            self = .ai
        default:
            self = .other
        }
    }
}

public enum AnalyticsAssistantSource: String, AnalyticsValue {
    case today, entry, trip, me
}

public enum AnalyticsAssistantOutcome: String, AnalyticsValue {
    case answered, failed, stopped
}

/// The kind of data a tool used, never what it read.
public enum AnalyticsAssistantData: String, AnalyticsValue {
    case basics, journal, footprint, trips, photos, calendar, web, email, mcp, memory, device
}

public enum AnalyticsAssistantToolOutcome: String, AnalyticsValue {
    case done, failed, declined, cancelled
}

/// Whole days since analytics first saw this install.
public enum AnalyticsDayBucket: String, AnalyticsValue {
    case day0 = "d0"
    case day1 = "d1"
    case days2to7 = "d2_7"
    case days8to30 = "d8_30"
    case days31plus = "d31_plus"

    public init(days: Int) {
        switch days {
        case ..<1: self = .day0
        case 1: self = .day1
        case 2...7: self = .days2to7
        case 8...30: self = .days8to30
        default: self = .days31plus
        }
    }
}

public enum AnalyticsSessionBucket: String, AnalyticsValue {
    case under10s = "lt_10s"
    case under1m = "10s_1m"
    case under5m = "1m_5m"
    case under30m = "5m_30m"
    case over30m = "gt_30m"

    public init(seconds: TimeInterval) {
        switch seconds {
        case ..<10: self = .under10s
        case ..<60: self = .under1m
        case ..<300: self = .under5m
        case ..<1800: self = .under30m
        default: self = .over30m
        }
    }
}

/// Add a case here, in `Name`, and in `samples(of:)`; then update the doc.
/// Never give a case a `String`, number, date or URL.
public enum AnalyticsEvent: Hashable, Sendable {
    case onboardingViewed
    case onboardingStepCompleted(step: AnalyticsOnboardingStep)
    case onboardingFinished
    case onboardingSkipped(step: AnalyticsOnboardingStep)
    case permissionResult(kind: AnalyticsPermission, result: AnalyticsPermissionResult)
    case tabViewed(tab: AnalyticsTab)
    case entryCreated(source: AnalyticsEntrySource)
    case entryEdited(source: AnalyticsEntrySource)
    case aiSetupStep(step: AnalyticsAISetupStep)
    case aiDraftRequested
    case aiDraftSucceeded
    case aiDraftFailed(errorClass: AnalyticsAIFailure)
    case footprintDayOpened
    case footprintReplayPlayed
    case footprintOverviewOpened
    case footprintPlaceRenamed
    case footprintShareTapped
    case tripCreated
    case tripImportStarted(kind: AnalyticsTripImportKind)
    case tripImportSucceeded(kind: AnalyticsTripImportKind)
    case tripImportFailed(reasonClass: AnalyticsTripImportFailure)
    case tripStopAdded
    case assistantOpened(source: AnalyticsAssistantSource)
    case assistantTurn(outcome: AnalyticsAssistantOutcome)
    case assistantTool(data: AnalyticsAssistantData, outcome: AnalyticsAssistantToolOutcome)
    case widgetAdded
    case liveActivityStarted
    case appOpened(dayIndex: AnalyticsDayBucket)
    case sessionEnded(length: AnalyticsSessionBucket)

    public enum Name: String, CaseIterable, Sendable {
        case onboardingViewed = "onboarding_viewed"
        case onboardingStepCompleted = "onboarding_step_completed"
        case onboardingFinished = "onboarding_finished"
        case onboardingSkipped = "onboarding_skipped"
        case permissionResult = "permission_result"
        case tabViewed = "tab_viewed"
        case entryCreated = "entry_created"
        case entryEdited = "entry_edited"
        case aiSetupStep = "ai_setup_step"
        case aiDraftRequested = "ai_draft_requested"
        case aiDraftSucceeded = "ai_draft_succeeded"
        case aiDraftFailed = "ai_draft_failed"
        case footprintDayOpened = "footprint_day_opened"
        case footprintReplayPlayed = "footprint_replay_played"
        case footprintOverviewOpened = "footprint_overview_opened"
        case footprintPlaceRenamed = "footprint_place_renamed"
        case footprintShareTapped = "footprint_share_tapped"
        case tripCreated = "trip_created"
        case tripImportStarted = "trip_import_started"
        case tripImportSucceeded = "trip_import_succeeded"
        case tripImportFailed = "trip_import_failed"
        case tripStopAdded = "trip_stop_added"
        case assistantOpened = "assistant_opened"
        case assistantTurn = "assistant_turn"
        case assistantTool = "assistant_tool"
        case widgetAdded = "widget_added"
        case liveActivityStarted = "live_activity_started"
        case appOpened = "app_opened"
        case sessionEnded = "session_ended"
    }

    public var kind: Name {
        switch self {
        case .onboardingViewed: .onboardingViewed
        case .onboardingStepCompleted: .onboardingStepCompleted
        case .onboardingFinished: .onboardingFinished
        case .onboardingSkipped: .onboardingSkipped
        case .permissionResult: .permissionResult
        case .tabViewed: .tabViewed
        case .entryCreated: .entryCreated
        case .entryEdited: .entryEdited
        case .aiSetupStep: .aiSetupStep
        case .aiDraftRequested: .aiDraftRequested
        case .aiDraftSucceeded: .aiDraftSucceeded
        case .aiDraftFailed: .aiDraftFailed
        case .footprintDayOpened: .footprintDayOpened
        case .footprintReplayPlayed: .footprintReplayPlayed
        case .footprintOverviewOpened: .footprintOverviewOpened
        case .footprintPlaceRenamed: .footprintPlaceRenamed
        case .footprintShareTapped: .footprintShareTapped
        case .tripCreated: .tripCreated
        case .tripImportStarted: .tripImportStarted
        case .tripImportSucceeded: .tripImportSucceeded
        case .tripImportFailed: .tripImportFailed
        case .tripStopAdded: .tripStopAdded
        case .assistantOpened: .assistantOpened
        case .assistantTurn: .assistantTurn
        case .assistantTool: .assistantTool
        case .widgetAdded: .widgetAdded
        case .liveActivityStarted: .liveActivityStarted
        case .appOpened: .appOpened
        case .sessionEnded: .sessionEnded
        }
    }

    public var name: String { kind.rawValue }

    public var consentLevel: AnalyticsConsentLevel { .analytics }

    public var parameters: [String: String] {
        switch self {
        case let .onboardingStepCompleted(step), let .onboardingSkipped(step): ["step": step.rawValue]
        case let .permissionResult(kind, result): ["kind": kind.rawValue, "result": result.rawValue]
        case let .tabViewed(tab): ["tab": tab.rawValue]
        case let .entryCreated(source), let .entryEdited(source): ["source": source.rawValue]
        case let .aiSetupStep(step): ["step": step.rawValue]
        case let .aiDraftFailed(errorClass): ["error_class": errorClass.rawValue]
        case let .tripImportStarted(kind), let .tripImportSucceeded(kind): ["kind": kind.rawValue]
        case let .tripImportFailed(reason): ["reason_class": reason.rawValue]
        case let .assistantOpened(source): ["source": source.rawValue]
        case let .assistantTurn(outcome): ["outcome": outcome.rawValue]
        case let .assistantTool(data, outcome): ["data": data.rawValue, "outcome": outcome.rawValue]
        case let .appOpened(dayIndex): ["day_index": dayIndex.rawValue]
        case let .sessionEnded(length): ["length": length.rawValue]
        case .onboardingViewed, .onboardingFinished, .aiDraftRequested, .aiDraftSucceeded,
             .footprintDayOpened, .footprintReplayPlayed, .footprintOverviewOpened,
             .footprintPlaceRenamed, .footprintShareTapped, .tripCreated, .tripStopAdded,
             .widgetAdded, .liveActivityStarted: [:]
        }
    }
}

// MARK: - Catalogue

extension AnalyticsEvent {
    /// Every value each event of this name can carry.
    public static func samples(of name: Name) -> [AnalyticsEvent] {
        func each<V: AnalyticsValue>(_ make: (V) -> AnalyticsEvent) -> [AnalyticsEvent] {
            V.allCases.map(make)
        }
        return switch name {
        case .onboardingViewed: [.onboardingViewed]
        case .onboardingStepCompleted: each { .onboardingStepCompleted(step: $0) }
        case .onboardingFinished: [.onboardingFinished]
        case .onboardingSkipped: each { .onboardingSkipped(step: $0) }
        case .permissionResult:
            AnalyticsPermission.allCases.flatMap { kind in
                AnalyticsPermissionResult.allCases.map { .permissionResult(kind: kind, result: $0) }
            }
        case .tabViewed: each { .tabViewed(tab: $0) }
        case .entryCreated: each { .entryCreated(source: $0) }
        case .entryEdited: each { .entryEdited(source: $0) }
        case .aiSetupStep: each { .aiSetupStep(step: $0) }
        case .aiDraftRequested: [.aiDraftRequested]
        case .aiDraftSucceeded: [.aiDraftSucceeded]
        case .aiDraftFailed: each { .aiDraftFailed(errorClass: $0) }
        case .footprintDayOpened: [.footprintDayOpened]
        case .footprintReplayPlayed: [.footprintReplayPlayed]
        case .footprintOverviewOpened: [.footprintOverviewOpened]
        case .footprintPlaceRenamed: [.footprintPlaceRenamed]
        case .footprintShareTapped: [.footprintShareTapped]
        case .tripCreated: [.tripCreated]
        case .tripImportStarted: each { .tripImportStarted(kind: $0) }
        case .tripImportSucceeded: each { .tripImportSucceeded(kind: $0) }
        case .tripImportFailed: each { .tripImportFailed(reasonClass: $0) }
        case .tripStopAdded: [.tripStopAdded]
        case .assistantOpened: each { .assistantOpened(source: $0) }
        case .assistantTurn: each { .assistantTurn(outcome: $0) }
        case .assistantTool:
            AnalyticsAssistantData.allCases.flatMap { data in
                AnalyticsAssistantToolOutcome.allCases.map { .assistantTool(data: data, outcome: $0) }
            }
        case .widgetAdded: [.widgetAdded]
        case .liveActivityStarted: [.liveActivityStarted]
        case .appOpened: each { .appOpened(dayIndex: $0) }
        case .sessionEnded: each { .sessionEnded(length: $0) }
        }
    }

    /// The event table in `docs/analytics-events.md`.
    public static var catalogueTable: String {
        var rows = ["| Event | Level | Parameters |", "| --- | --- | --- |"]
        for name in Name.allCases {
            let samples = samples(of: name)
            let keys = Set(samples.flatMap(\.parameters.keys)).sorted()
            let parameters = keys.map { key in
                var values: [String] = []
                for value in samples.compactMap({ $0.parameters[key] }) where !values.contains(value) {
                    values.append(value)
                }
                return "`\(key)`: \(values.joined(separator: ", "))"
            }
            let level = samples.first?.consentLevel.code ?? ""
            rows.append("| `\(name.rawValue)` | \(level) | \(parameters.isEmpty ? "none" : parameters.joined(separator: "; ")) |")
        }
        return rows.joined(separator: "\n")
    }
}
