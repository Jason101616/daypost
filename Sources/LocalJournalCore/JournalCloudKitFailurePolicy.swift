import Foundation

/// The only safe outbox action for a transport failure. Remote errors never
/// revoke a completed local commit or discard its durable publication work.
public enum JournalCloudKitOutboxAction: String, Hashable, Codable, Sendable {
    case retain
}

/// Account-scoped failures close the generation fence. Other failures can
/// retain the current generation while waiting for their explicit recovery.
public enum JournalCloudKitGenerationAction: String, Hashable, Codable, Sendable {
    case continueCurrent
    case stopCurrent
}

/// Restart-persistable result of classifying one content-free transport fault.
public struct JournalCloudKitFailureDecision: Hashable, Codable, Sendable {
    public let failure: SyncTransportFailure
    public let disposition: SyncRetryDisposition
    public let outboxAction: JournalCloudKitOutboxAction
    public let preservesLocalCommit: Bool
    public let acknowledgementAllowed: Bool
    public let generationAction: JournalCloudKitGenerationAction
    public let userStatus: JournalRemoteDurabilityStatus

    public func permitsImmediateRetry(at tick: UInt64) -> Bool {
        let notBeforeTick: UInt64
        switch disposition {
        case .retryScheduled(let scheduledTick),
             .tokenRefetchRequired(let scheduledTick):
            notBeforeTick = scheduledTick
        case .accountActionRequired,
             .quotaBlocked,
             .remoteResetRequired,
             .quarantined:
            return false
        }

        // UInt64.max is a saturated sentinel. Treating it as due could turn a
        // clock overflow into an immediate polling loop.
        return notBeforeTick != UInt64.max && tick >= notBeforeTick
    }
}

public enum JournalCloudKitCallbackRejection: String, Hashable, Codable, Sendable {
    case noActiveAttempt
    case staleAccountGeneration
    case recordBindingMismatch
    case staleAttempt
}

/// A callback can either acknowledge one exact prepared component, preserve a
/// classified failure, or be rejected before it changes durable state.
public enum JournalCloudKitCallbackDecision: Hashable, Codable, Sendable {
    case acknowledge(SyncComponentID)
    case failure(JournalCloudKitFailureDecision)
    case rejected(JournalCloudKitCallbackRejection)
}

/// Pure transport-failure and callback-fence policy. This type imports no
/// CloudKit APIs, owns no payload bytes, and performs no external operation.
public enum JournalCloudKitFailurePolicy {
    public static let maximumJitterTicks: UInt64 = 8

    public static func decision(
        for failure: SyncTransportFailure,
        currentTick: UInt64,
        attempt: UInt32,
        requestedJitterTicks: UInt64
    ) -> JournalCloudKitFailureDecision {
        let jitter = min(requestedJitterTicks, maximumJitterTicks)
        let disposition: SyncRetryDisposition
        let generationAction: JournalCloudKitGenerationAction
        let userStatus: JournalRemoteDurabilityStatus

        switch failure {
        case .requestRateLimited(let retryAfterTicks):
            disposition = .retryScheduled(
                notBeforeTick: adding(
                    max(retryAfterTicks, 1),
                    and: jitter,
                    to: currentTick
                )
            )
            generationAction = .continueCurrent
            userStatus = .retryScheduled

        case .networkUnavailable,
             .networkFailure,
             .serviceUnavailable,
             .zoneBusy,
             .partialFailure:
            let exponent = min(Int(saturatingSubtractOne(attempt)), 6)
            let backoff = UInt64(1) << UInt64(exponent)
            disposition = .retryScheduled(
                notBeforeTick: adding(backoff, and: jitter, to: currentTick)
            )
            generationAction = .continueCurrent
            userStatus = .retryScheduled

        case .changeTokenExpired:
            disposition = .tokenRefetchRequired(
                notBeforeTick: adding(1, and: jitter, to: currentTick)
            )
            generationAction = .continueCurrent
            userStatus = .retryScheduled

        case .quotaExceeded:
            disposition = .quotaBlocked
            generationAction = .continueCurrent
            userStatus = .quotaBlocked

        case .notAuthenticated,
             .accountTemporarilyUnavailable,
             .restricted:
            disposition = .accountActionRequired
            generationAction = .stopCurrent
            userStatus = .accountActionRequired

        case .zoneNotFound, .userDeletedZone:
            disposition = .remoteResetRequired
            generationAction = .continueCurrent
            userStatus = .remoteResetRequired

        case .serverRecordChanged,
             .limitExceeded,
             .assetNotAvailable,
             .missingStagedFile,
             .unknown:
            disposition = .quarantined
            generationAction = .continueCurrent
            userStatus = .quarantined
        }

        return JournalCloudKitFailureDecision(
            failure: failure,
            disposition: disposition,
            outboxAction: .retain,
            preservesLocalCommit: true,
            acknowledgementAllowed: false,
            generationAction: generationAction,
            userStatus: userStatus
        )
    }

    public static func callbackDecision(
        for result: RemoteRecordResult,
        expectedBinding: SyncRecordBinding,
        expectedAttempt: SyncSendAttemptIdentity?,
        currentGeneration: SyncAccountGeneration,
        currentTick: UInt64,
        requestedJitterTicks: UInt64
    ) -> JournalCloudKitCallbackDecision {
        guard expectedBinding.accountGeneration == currentGeneration,
              result.binding.accountGeneration == currentGeneration,
              result.callbackAccountGeneration == currentGeneration else {
            return .rejected(.staleAccountGeneration)
        }
        guard let expectedAttempt else {
            return .rejected(.noActiveAttempt)
        }
        guard result.binding == expectedBinding else {
            return .rejected(.recordBindingMismatch)
        }
        guard result.attempt == expectedAttempt.attempt,
              result.leaseToken == expectedAttempt.leaseToken else {
            return .rejected(.staleAttempt)
        }

        switch result.outcome {
        case .success:
            return .acknowledge(expectedBinding.component)
        case .failure(let failure):
            return .failure(
                decision(
                    for: failure,
                    currentTick: currentTick,
                    attempt: result.attempt,
                    requestedJitterTicks: requestedJitterTicks
                )
            )
        }
    }

    private static func saturatingSubtractOne(_ value: UInt32) -> UInt32 {
        value > 0 ? value - 1 : 0
    }

    private static func adding(
        _ first: UInt64,
        and second: UInt64,
        to value: UInt64
    ) -> UInt64 {
        let (firstResult, firstOverflow) = value.addingReportingOverflow(first)
        guard !firstOverflow else { return UInt64.max }
        let (secondResult, secondOverflow) = firstResult.addingReportingOverflow(second)
        return secondOverflow ? UInt64.max : secondResult
    }
}
