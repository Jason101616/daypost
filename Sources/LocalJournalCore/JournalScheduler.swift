import Foundation

public protocol JournalScheduler: Sendable {
    func sleep(for duration: Duration) async throws
    func sleep(nanoseconds: UInt64) async throws
}

public struct SystemJournalScheduler: JournalScheduler, Sendable {
    public init() {}

    public func sleep(for duration: Duration) async throws {
        try await Task<Never, Never>.sleep(for: duration)
    }

    public func sleep(nanoseconds: UInt64) async throws {
        try await Task<Never, Never>.sleep(nanoseconds: nanoseconds)
    }
}

/// Pure ordering policy for the bounded entry-hydration admission window.
///
/// The caller supplies an already-computed eligibility snapshot so filtering
/// remains linear before the final priority sort, even for very large journals.
public enum JournalEntryHydrationOrdering {
    public static func orderedUnhydratedLocators(
        _ locators: [StorageLocator],
        eligibleStorageIDs: Set<String>,
        hydratedStorageIDs: Set<String>,
        selectedStorageID: String?,
        visibleStorageIDs: Set<String>,
        priorityByStorageID: [String: Int]
    ) -> [StorageLocator] {
        locators
            .filter {
                eligibleStorageIDs.contains($0.storageBasename)
                    && !hydratedStorageIDs.contains($0.storageBasename)
            }
            .sorted {
                isPreferred(
                    $0,
                    over: $1,
                    selectedStorageID: selectedStorageID,
                    visibleStorageIDs: visibleStorageIDs,
                    priorityByStorageID: priorityByStorageID
                )
            }
    }

    /// Returns only the bounded admission frontier without sorting every
    /// unhydrated entry. The coordinator currently needs at most 16 rows, so
    /// this O(N log limit) heap selection avoids an O(N log N) main-actor sort
    /// for every File Provider completion.
    public static func highestPriorityUnhydratedLocators<Locators: Sequence>(
        _ locators: Locators,
        limit: Int,
        eligibleStorageIDs: Set<String>,
        hydratedStorageIDs: Set<String>,
        selectedStorageID: String?,
        visibleStorageIDs: Set<String>,
        priorityByStorageID: [String: Int]
    ) -> [StorageLocator] where Locators.Element == StorageLocator {
        guard limit > 0 else { return [] }
        var frontier: [StorageLocator] = []
        frontier.reserveCapacity(limit)

        for locator in locators {
            let storageID = locator.storageBasename
            guard eligibleStorageIDs.contains(storageID),
                  !hydratedStorageIDs.contains(storageID) else {
                continue
            }
            if frontier.count < limit {
                frontier.append(locator)
                siftWorstUp(
                    in: &frontier,
                    from: frontier.count - 1,
                    selectedStorageID: selectedStorageID,
                    visibleStorageIDs: visibleStorageIDs,
                    priorityByStorageID: priorityByStorageID
                )
            } else if let worst = frontier.first,
                      isPreferred(
                          locator,
                          over: worst,
                          selectedStorageID: selectedStorageID,
                          visibleStorageIDs: visibleStorageIDs,
                          priorityByStorageID: priorityByStorageID
                      ) {
                frontier[0] = locator
                siftWorstDown(
                    in: &frontier,
                    from: 0,
                    selectedStorageID: selectedStorageID,
                    visibleStorageIDs: visibleStorageIDs,
                    priorityByStorageID: priorityByStorageID
                )
            }
        }
        return frontier.sorted {
            isPreferred(
                $0,
                over: $1,
                selectedStorageID: selectedStorageID,
                visibleStorageIDs: visibleStorageIDs,
                priorityByStorageID: priorityByStorageID
            )
        }
    }

    /// Maintains a max-heap whose root is the least-preferred admitted row.
    /// Replacing only that root keeps selection O(N log limit), rather than
    /// shifting a sorted 16-row array for every one of 10,000 candidates.
    private static func siftWorstUp(
        in heap: inout [StorageLocator],
        from startIndex: Int,
        selectedStorageID: String?,
        visibleStorageIDs: Set<String>,
        priorityByStorageID: [String: Int]
    ) {
        var child = startIndex
        while child > 0 {
            let parent = (child - 1) / 2
            guard isPreferred(
                heap[parent],
                over: heap[child],
                selectedStorageID: selectedStorageID,
                visibleStorageIDs: visibleStorageIDs,
                priorityByStorageID: priorityByStorageID
            ) else { return }
            heap.swapAt(parent, child)
            child = parent
        }
    }

    private static func siftWorstDown(
        in heap: inout [StorageLocator],
        from startIndex: Int,
        selectedStorageID: String?,
        visibleStorageIDs: Set<String>,
        priorityByStorageID: [String: Int]
    ) {
        var parent = startIndex
        while true {
            let left = parent * 2 + 1
            guard left < heap.count else { return }
            let right = left + 1
            var worseChild = left
            if right < heap.count,
               isPreferred(
                   heap[left],
                   over: heap[right],
                   selectedStorageID: selectedStorageID,
                   visibleStorageIDs: visibleStorageIDs,
                   priorityByStorageID: priorityByStorageID
               ) {
                worseChild = right
            }
            guard isPreferred(
                heap[parent],
                over: heap[worseChild],
                selectedStorageID: selectedStorageID,
                visibleStorageIDs: visibleStorageIDs,
                priorityByStorageID: priorityByStorageID
            ) else { return }
            heap.swapAt(parent, worseChild)
            parent = worseChild
        }
    }

    private static func isPreferred(
        _ left: StorageLocator,
        over right: StorageLocator,
        selectedStorageID: String?,
        visibleStorageIDs: Set<String>,
        priorityByStorageID: [String: Int]
    ) -> Bool {
        let leftID = left.storageBasename
        let rightID = right.storageBasename
        if leftID == rightID { return false }
        if leftID == selectedStorageID { return true }
        if rightID == selectedStorageID { return false }
        let leftVisible = visibleStorageIDs.contains(leftID)
        let rightVisible = visibleStorageIDs.contains(rightID)
        if leftVisible != rightVisible { return leftVisible }
        let leftPriority = priorityByStorageID[leftID] ?? .max
        let rightPriority = priorityByStorageID[rightID] ?? .max
        if leftPriority != rightPriority {
            return leftPriority < rightPriority
        }
        return leftID > rightID
    }
}

/// Content-free File Provider state for one half of an entry pair, taken from
/// metadata attributes. It is only used to notice that a pair changed on disk;
/// it never carries journal content.
public struct JournalEntryFileObservation: Hashable, Sendable {
    public enum Availability: Hashable, Sendable {
        /// The local file is the newest version iCloud knows about.
        case current
        /// A complete local file exists, but iCloud has a newer version.
        case staleLocalCopy
        /// Nothing has been downloaded yet.
        case notDownloaded
        /// Metadata did not report a download status.
        case unknown
    }

    public var contentChangeDate: Date?
    public var size: Int?
    public var availability: Availability

    public init(
        contentChangeDate: Date?,
        size: Int?,
        availability: Availability
    ) {
        self.contentChangeDate = contentChangeDate
        self.size = size
        self.availability = availability
    }
}

public enum JournalEntryPairHalf: Hashable, Sendable {
    case markdown
    case sidecar
}

/// Per-entry freshness and retry bookkeeping for the iCloud receive stream.
/// It is pure state, so its decisions are testable without File Provider:
/// - a pair already shown is read again when its files change, or when the
///   shared timeline catalog lists a different revision;
/// - a read waits briefly for a newer version to finish downloading instead
///   of accepting an older local copy;
/// - a pair that keeps failing stops counting as "loading" after a bounded
///   number of attempts, and is tried again as soon as its files change.
public struct JournalEntryHydrationLedger: Sendable {
    public struct Policy: Equatable, Sendable {
        public var bootstrapBaseRetryDelay: TimeInterval
        public var bootstrapMaximumRetryDelay: TimeInterval
        public var baseRetryDelay: TimeInterval
        public var maximumRetryDelay: TimeInterval
        /// A pair is given up on only after this many failed reads...
        public var giveUpAfterAttempts: Int
        /// ...spread over at least this long, so a slow first download at
        /// launch is never mistaken for a broken pair.
        public var giveUpAfterInterval: TimeInterval
        /// Given-up pairs are still retried this often, in case the change
        /// that fixed them never reaches the metadata query.
        public var givenUpRetryInterval: TimeInterval
        /// How long a read waits for a newer version to download before it
        /// accepts the older local copy (the offline fallback).
        public var staleCopyGracePeriod: TimeInterval
        /// An unlisted pair with no files is called missing only after
        /// failing this long: a new catalog row can sync before its files,
        /// and hiding it in between would make the row flicker.
        public var confirmMissingAfterInterval: TimeInterval

        public init(
            bootstrapBaseRetryDelay: TimeInterval = 0.4,
            bootstrapMaximumRetryDelay: TimeInterval = 5,
            baseRetryDelay: TimeInterval = 1,
            maximumRetryDelay: TimeInterval = 30,
            giveUpAfterAttempts: Int = 6,
            giveUpAfterInterval: TimeInterval = 60,
            givenUpRetryInterval: TimeInterval = 120,
            staleCopyGracePeriod: TimeInterval = 10,
            confirmMissingAfterInterval: TimeInterval = 20
        ) {
            self.bootstrapBaseRetryDelay = bootstrapBaseRetryDelay
            self.bootstrapMaximumRetryDelay = bootstrapMaximumRetryDelay
            self.baseRetryDelay = baseRetryDelay
            self.maximumRetryDelay = maximumRetryDelay
            self.giveUpAfterAttempts = max(1, giveUpAfterAttempts)
            self.giveUpAfterInterval = giveUpAfterInterval
            self.givenUpRetryInterval = givenUpRetryInterval
            self.staleCopyGracePeriod = staleCopyGracePeriod
            self.confirmMissingAfterInterval = confirmMissingAfterInterval
        }
    }

    public enum ObservationEffect: Equatable, Sendable {
        case none
        /// A pair that is not shown yet changed on disk; read it now.
        case retryNow
        /// A pair already shown changed on disk; read it again.
        case refresh
        /// Neither half is listed any more. Confirm on disk before acting.
        case vanished
    }

    public enum ReadCompletion: Equatable, Sendable {
        /// Publish the entry that was read.
        case publish
        /// The pair changed while it was read. Drop the result; the pair is
        /// read again.
        case discard
        /// Read again no earlier than `notBefore`.
        case retry(notBefore: Date)
        /// Files are present but keep failing. Stop counting it as loading.
        case gaveUpUnreadable
        /// Neither file exists in the journal. Stop counting it as loading.
        case gaveUpMissing
        /// A re-read keeps failing. The version already shown stays.
        case keptPrevious
    }

    private struct PairObservation: Equatable, Sendable {
        var markdown: JournalEntryFileObservation?
        var sidecar: JournalEntryFileObservation?

        var isEmpty: Bool { markdown == nil && sidecar == nil }

        var hasStaleHalf: Bool {
            markdown?.availability == .staleLocalCopy
                || sidecar?.availability == .staleLocalCopy
        }

        /// Whether a pair read at `self` must be read again at `latest`.
        /// Eviction (current → not downloaded with the same bytes) is not a
        /// change: re-reading would download every evicted entry again.
        func requiresReread(at latest: PairObservation) -> Bool {
            Self.halfRequiresReread(markdown, latest.markdown)
                || Self.halfRequiresReread(sidecar, latest.sidecar)
        }

        private static func halfRequiresReread(
            _ read: JournalEntryFileObservation?,
            _ latest: JournalEntryFileObservation?
        ) -> Bool {
            switch (read, latest) {
            case (nil, nil):
                return false
            case (nil, .some):
                // Read before metadata listed it: what was read is unknown.
                return true
            case (.some, nil):
                // Leaving the listing is handled as a removal.
                return false
            case let (read?, latest?):
                if read.contentChangeDate != latest.contentChangeDate
                    || read.size != latest.size {
                    return true
                }
                if latest.availability == .staleLocalCopy {
                    return read.availability != .staleLocalCopy
                }
                return read.availability == .staleLocalCopy
                    && latest.availability == .current
            }
        }
    }

    private struct FailureRecord: Sendable {
        var attempts: Int
        var firstFailureAt: Date
        var notBefore: Date?
    }

    public let policy: Policy
    public private(set) var hydratedStorageIDs: Set<String> = []
    /// Hydrated pairs whose files changed since they were read.
    public private(set) var refreshStorageIDs: Set<String> = []
    public private(set) var unreadableStorageIDs: Set<String> = []
    public private(set) var missingStorageIDs: Set<String> = []
    private var observations: [String: PairObservation] = [:]
    private var observationsAtReadStart: [String: PairObservation] = [:]
    private var observationsAtHydration: [String: PairObservation] = [:]
    private var revisionsAtHydration: [String: Revision] = [:]
    private var locallyChangedDuringRead: Set<String> = []
    private var failures: [String: FailureRecord] = [:]
    private var staleCopySince: [String: Date] = [:]

    public init(policy: Policy = Policy()) {
        self.policy = policy
    }

    public func hasObservedFile(storageID: String) -> Bool {
        observations[storageID] != nil
    }

    public func isWaitingForNewerDownload(
        storageID: String,
        now: Date
    ) -> Bool {
        guard let since = staleCopySince[storageID] else { return false }
        return now.timeIntervalSince(since) < policy.staleCopyGracePeriod
    }

    /// Pairs that must not be read right now: in retry backoff, or waiting a
    /// moment for a newer version to finish downloading.
    public func blockedStorageIDs(now: Date) -> Set<String> {
        var blocked: Set<String> = []
        for (storageID, failure) in failures {
            if let notBefore = failure.notBefore, notBefore > now {
                blocked.insert(storageID)
            }
        }
        for (storageID, since) in staleCopySince
        where now.timeIntervalSince(since) < policy.staleCopyGracePeriod {
            blocked.insert(storageID)
        }
        return blocked
    }

    public func isBlocked(storageID: String, now: Date) -> Bool {
        if let notBefore = failures[storageID]?.notBefore, notBefore > now {
            return true
        }
        return isWaitingForNewerDownload(storageID: storageID, now: now)
    }

    /// Records File Provider's current state for one half. `nil` means the
    /// half is no longer listed.
    @discardableResult
    public mutating func observe(
        _ observation: JournalEntryFileObservation?,
        half: JournalEntryPairHalf,
        storageID: String,
        now: Date
    ) -> ObservationEffect {
        let previous = observations[storageID] ?? PairObservation()
        var pair = previous
        switch half {
        case .markdown:
            pair.markdown = observation
        case .sidecar:
            pair.sidecar = observation
        }
        guard pair != previous else { return .none }
        if pair.isEmpty {
            observations.removeValue(forKey: storageID)
        } else {
            observations[storageID] = pair
        }
        if pair.hasStaleHalf {
            if staleCopySince[storageID] == nil {
                staleCopySince[storageID] = now
            }
        } else {
            staleCopySince.removeValue(forKey: storageID)
        }
        // A real change on disk is new information. Earlier failures say
        // nothing about the new state, so the pair is tried again at once.
        failures.removeValue(forKey: storageID)
        unreadableStorageIDs.remove(storageID)
        missingStorageIDs.remove(storageID)
        if pair.isEmpty {
            return .vanished
        }
        guard hydratedStorageIDs.contains(storageID) else { return .retryNow }
        let read = observationsAtHydration[storageID] ?? PairObservation()
        guard read.requiresReread(at: pair) else { return .none }
        refreshStorageIDs.insert(storageID)
        return .refresh
    }

    /// The shared timeline catalog lists `revision` for this pair. Another
    /// revision than the one shown means the pair changed since it was read.
    @discardableResult
    public mutating func noteListedRevision(
        _ revision: Revision,
        storageID: String
    ) -> Bool {
        guard hydratedStorageIDs.contains(storageID),
              let shown = revisionsAtHydration[storageID],
              shown != revision
        else { return false }
        return refreshStorageIDs.insert(storageID).inserted
    }

    /// A foreground signal (row on screen, entry tapped) earns one immediate
    /// attempt. Failure history is kept so a stuck pair still settles.
    public mutating func clearBackoff(storageID: String) {
        failures[storageID]?.notBefore = nil
    }

    public mutating func beginRead(storageID: String) {
        observationsAtReadStart[storageID] = observations[storageID]
            ?? PairObservation()
        locallyChangedDuringRead.remove(storageID)
    }

    /// This device saved or deleted the pair. A read already in flight may
    /// have seen the older files, so its result must not replace the save.
    public mutating func noteLocalChange(storageID: String) {
        guard observationsAtReadStart[storageID] != nil else { return }
        locallyChangedDuringRead.insert(storageID)
    }

    /// A re-read result was dropped before it reached the screen (a local
    /// save landed first). Read the pair again.
    public mutating func requestReread(storageID: String) {
        guard hydratedStorageIDs.contains(storageID) else { return }
        refreshStorageIDs.insert(storageID)
    }

    public mutating func completeRead(
        storageID: String,
        revision: Revision?
    ) -> ReadCompletion {
        let start = observationsAtReadStart.removeValue(forKey: storageID)
            ?? PairObservation()
        let changedLocally = locallyChangedDuringRead.remove(storageID) != nil
        let latest = observations[storageID] ?? PairObservation()
        let wasHydrated = hydratedStorageIDs.contains(storageID)
        let changedWhileReading = start.requiresReread(at: latest)
        if changedLocally || (wasHydrated && changedWhileReading) {
            if wasHydrated {
                refreshStorageIDs.insert(storageID)
            }
            return .discard
        }
        failures.removeValue(forKey: storageID)
        unreadableStorageIDs.remove(storageID)
        missingStorageIDs.remove(storageID)
        hydratedStorageIDs.insert(storageID)
        observationsAtHydration[storageID] = start
        revisionsAtHydration[storageID] = revision
        if !changedWhileReading {
            refreshStorageIDs.remove(storageID)
        } else {
            // A first read still beats a placeholder, but the files moved on
            // while it ran; read them once more.
            refreshStorageIDs.insert(storageID)
        }
        return .publish
    }

    /// - Parameters:
    ///   - filesPresent: either half (or its download placeholder) exists.
    ///   - metadataComplete: the metadata query has gathered and consumed
    ///     its initial results, so an unlisted pair is really not listed.
    ///   - isBootstrap: the first-screen window, which retries faster.
    public mutating func failRead(
        storageID: String,
        filesPresent: Bool,
        metadataComplete: Bool,
        now: Date,
        isBootstrap: Bool
    ) -> ReadCompletion {
        observationsAtReadStart.removeValue(forKey: storageID)
        locallyChangedDuringRead.remove(storageID)
        var failure = failures[storageID] ?? FailureRecord(
            attempts: 0,
            firstFailureAt: now,
            notBefore: nil
        )
        failure.attempts += 1
        let exhausted = failure.attempts >= policy.giveUpAfterAttempts
            && now.timeIntervalSince(failure.firstFailureAt)
                >= policy.giveUpAfterInterval

        if hydratedStorageIDs.contains(storageID) {
            guard !exhausted else {
                failures.removeValue(forKey: storageID)
                refreshStorageIDs.remove(storageID)
                return .keptPrevious
            }
            let notBefore = now.addingTimeInterval(
                retryDelay(afterAttempt: failure.attempts, isBootstrap: isBootstrap)
            )
            failure.notBefore = notBefore
            failures[storageID] = failure
            return .retry(notBefore: notBefore)
        }

        if !filesPresent,
           metadataComplete,
           observations[storageID] == nil,
           now.timeIntervalSince(failure.firstFailureAt)
            >= policy.confirmMissingAfterInterval {
            failure.notBefore = now.addingTimeInterval(
                policy.givenUpRetryInterval
            )
            failures[storageID] = failure
            unreadableStorageIDs.remove(storageID)
            missingStorageIDs.insert(storageID)
            return .gaveUpMissing
        }
        missingStorageIDs.remove(storageID)
        if exhausted {
            failure.notBefore = now.addingTimeInterval(
                policy.givenUpRetryInterval
            )
            failures[storageID] = failure
            unreadableStorageIDs.insert(storageID)
            return .gaveUpUnreadable
        }
        let notBefore = now.addingTimeInterval(
            retryDelay(afterAttempt: failure.attempts, isBootstrap: isBootstrap)
        )
        failure.notBefore = notBefore
        failures[storageID] = failure
        return .retry(notBefore: notBefore)
    }

    /// The caller confirmed on disk that neither file exists any more (for
    /// example after both halves left the metadata query).
    public mutating func markMissing(storageID: String, now: Date) {
        hydratedStorageIDs.remove(storageID)
        refreshStorageIDs.remove(storageID)
        observationsAtHydration.removeValue(forKey: storageID)
        revisionsAtHydration.removeValue(forKey: storageID)
        staleCopySince.removeValue(forKey: storageID)
        unreadableStorageIDs.remove(storageID)
        missingStorageIDs.insert(storageID)
        failures[storageID] = FailureRecord(
            attempts: policy.giveUpAfterAttempts,
            firstFailureAt: now,
            notBefore: now.addingTimeInterval(policy.givenUpRetryInterval)
        )
    }

    public func retryDelay(
        afterAttempt attempt: Int,
        isBootstrap: Bool
    ) -> TimeInterval {
        let base = isBootstrap
            ? policy.bootstrapBaseRetryDelay
            : policy.baseRetryDelay
        let maximum = isBootstrap
            ? policy.bootstrapMaximumRetryDelay
            : policy.maximumRetryDelay
        let exponent = Double(min(max(attempt, 1) - 1, 5))
        return min(base * pow(2, exponent), maximum)
    }

    public mutating func reset() {
        self = JournalEntryHydrationLedger(policy: policy)
    }
}
