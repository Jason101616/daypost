import Foundation

/// When automatic writing setup is tried again after a pass left writing off.
/// Pure so the retry ladder and the watchdog can be tested without the app.
public enum JournalWritingSetupRetryPolicy {
    /// Seconds to wait before each successive automatic re-check.
    public static let retryDelaysSeconds: [UInt64] = [15, 30, 60, 120, 300]

    /// The watchdog starts at most one fresh pass per this many seconds.
    public static let watchdogIntervalSeconds: TimeInterval = 60

    public struct Retry: Equatable, Sendable {
        public let delaySeconds: UInt64
        public let nextAttempt: Int
    }

    /// The next bounded re-check, or nil when the ladder is spent. An iCloud
    /// wait or a writable inspection with no live writer keeps retrying at
    /// the slowest step instead of giving up.
    public static func nextRetry(
        attempt: Int,
        isWaitingForICloud: Bool,
        isWriterBuildPending: Bool
    ) -> Retry? {
        let delays = retryDelaysSeconds
        guard attempt < delays.count || isWaitingForICloud || isWriterBuildPending
        else { return nil }
        return Retry(
            delaySeconds: delays[min(max(attempt, 0), delays.count - 1)],
            nextAttempt: min(max(attempt, 0) + 1, delays.count)
        )
    }

    public struct WatchdogInputs: Equatable, Sendable {
        public var canMutateJournal: Bool
        public var isLoadingJournal: Bool
        public var isICloudJournalUnavailable: Bool
        public var hasProductionAccessController: Bool
        public var isPreparationPassRunning: Bool
        public var isRetryScheduled: Bool
        public var isUpdatingProductionAccess: Bool
        public var hasBlockers: Bool

        public init(
            canMutateJournal: Bool,
            isLoadingJournal: Bool,
            isICloudJournalUnavailable: Bool,
            hasProductionAccessController: Bool,
            isPreparationPassRunning: Bool,
            isRetryScheduled: Bool,
            isUpdatingProductionAccess: Bool,
            hasBlockers: Bool
        ) {
            self.canMutateJournal = canMutateJournal
            self.isLoadingJournal = isLoadingJournal
            self.isICloudJournalUnavailable = isICloudJournalUnavailable
            self.hasProductionAccessController = hasProductionAccessController
            self.isPreparationPassRunning = isPreparationPassRunning
            self.isRetryScheduled = isRetryScheduled
            self.isUpdatingProductionAccess = isUpdatingProductionAccess
            self.hasBlockers = hasBlockers
        }
    }

    /// Whether the watchdog should start a fresh automatic pass: writing is
    /// off, nothing is already working on it, no blocker explains it, and the
    /// last watchdog start was long enough ago.
    public static func watchdogShouldStartPass(
        _ inputs: WatchdogInputs,
        lastStart: Date?,
        now: Date
    ) -> Bool {
        guard !inputs.canMutateJournal,
              !inputs.isLoadingJournal,
              !inputs.isICloudJournalUnavailable,
              inputs.hasProductionAccessController,
              !inputs.isPreparationPassRunning,
              !inputs.isRetryScheduled,
              !inputs.isUpdatingProductionAccess,
              !inputs.hasBlockers
        else { return false }
        if let lastStart,
           now.timeIntervalSince(lastStart) < watchdogIntervalSeconds {
            return false
        }
        return true
    }
}
