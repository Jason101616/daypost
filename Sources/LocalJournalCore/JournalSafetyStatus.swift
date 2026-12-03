import Foundation

/// The one question the sync indicator must answer: if this device were lost
/// or the app deleted right now, would any writing be lost?
public enum JournalSafetyLevel: String, Equatable, Sendable {
    /// Everything written so far has a copy in iCloud.
    case protected
    /// Writing is on its way to iCloud; deleting the app now could lose it.
    case syncing
    /// Some writing exists only on this device.
    case localOnly
}

public enum JournalSafetyReason: Equatable, Sendable {
    /// Every journal file reports that iCloud has a copy.
    case allUploaded
    /// iCloud is attaching the journal or downloading the latest copy.
    case connecting
    /// Connecting has lasted much longer than a normal launch.
    case connectionSlow
    /// This many entries are still uploading (0 when only shared journal
    /// files such as indexes are left).
    case uploading(pendingEntryCount: Int)
    /// Uploads have stayed pending, while online, far longer than normal.
    case uploadStalled(pendingEntryCount: Int)
    /// This device is offline, so nothing new can reach iCloud yet.
    case offline
    /// This build keeps the journal in local storage only.
    case iCloudNotUsed
    /// The iCloud journal is not available on this device right now (for
    /// example signed out of iCloud or iCloud Drive turned off).
    case iCloudUnavailable
    /// This many entries were written before iCloud was ready and do not have
    /// an iCloud recovery copy yet.
    case unprotectedLocalDrafts(count: Int)
    /// iCloud reported an upload error for at least one journal file.
    case uploadFailed(message: String)
    /// The journal needs attention before it can sync.
    case needsAttention(message: String)
    /// The open entry's latest edit could not be saved.
    case entryNotSaved
}

public struct JournalSafetyStatus: Equatable, Sendable {
    public var level: JournalSafetyLevel
    public var reason: JournalSafetyReason
    /// The last time every journal file was confirmed to be in iCloud.
    public var lastConfirmedProtectedAt: Date?

    public init(
        level: JournalSafetyLevel,
        reason: JournalSafetyReason,
        lastConfirmedProtectedAt: Date?
    ) {
        self.level = level
        self.reason = reason
        self.lastConfirmedProtectedAt = lastConfirmedProtectedAt
    }

    /// Whether a manual retry can help. A build without iCloud cannot sync.
    public var offersRetry: Bool {
        switch reason {
        case .iCloudUnavailable, .uploadFailed, .needsAttention,
             .unprotectedLocalDrafts, .connectionSlow, .uploadStalled:
            return true
        case .allUploaded, .connecting, .uploading, .iCloudNotUsed, .offline,
             .entryNotSaved:
            return false
        }
    }
}

/// The open entry's own save, as the editor sees it.
public enum JournalOpenEntrySaveState: Equatable, Sendable {
    /// Nothing unsaved (or no entry open).
    case settled
    /// Newer edits are being saved; they are not in iCloud yet.
    case saving
    /// The latest edit could not be saved.
    case failed
}

/// Everything the evaluator needs, gathered by the app from its live state.
public struct JournalSafetyInputs: Equatable, Sendable {
    public var usesICloud: Bool
    /// An iCloud account with iCloud Drive is available (ubiquity token).
    public var hasICloudAccount: Bool
    public var isICloudJournalAttached: Bool
    public var isConnecting: Bool
    /// Connecting has lasted far longer than a normal launch, so risk
    /// signals must no longer hide behind it.
    public var isConnectingStalled: Bool
    public var isOffline: Bool
    /// Entries with no iCloud copy of any version.
    public var unprotectedLocalDraftCount: Int
    /// Entries whose earlier version has an iCloud copy and whose newer
    /// edits are still on the way.
    public var pendingLocalDraftCount: Int
    public var attentionMessage: String?
    public var uploadScan: JournalICloudUploadScan?
    /// The journal was written after `uploadScan` started, so the scan cannot
    /// vouch for the newest files.
    public var hasUnscannedLocalWrites: Bool
    /// Uploads have stayed pending, while online, past the stall limit.
    public var isUploadStalled: Bool
    public var openEntrySave: JournalOpenEntrySaveState
    public var lastConfirmedProtectedAt: Date?

    public init(
        usesICloud: Bool,
        hasICloudAccount: Bool = true,
        isICloudJournalAttached: Bool,
        isConnecting: Bool,
        isConnectingStalled: Bool = false,
        isOffline: Bool = false,
        unprotectedLocalDraftCount: Int,
        pendingLocalDraftCount: Int = 0,
        attentionMessage: String?,
        uploadScan: JournalICloudUploadScan?,
        hasUnscannedLocalWrites: Bool = false,
        isUploadStalled: Bool = false,
        openEntrySave: JournalOpenEntrySaveState = .settled,
        lastConfirmedProtectedAt: Date?
    ) {
        self.usesICloud = usesICloud
        self.hasICloudAccount = hasICloudAccount
        self.isICloudJournalAttached = isICloudJournalAttached
        self.isConnecting = isConnecting
        self.isConnectingStalled = isConnectingStalled
        self.isOffline = isOffline
        self.unprotectedLocalDraftCount = unprotectedLocalDraftCount
        self.pendingLocalDraftCount = pendingLocalDraftCount
        self.attentionMessage = attentionMessage
        self.uploadScan = uploadScan
        self.hasUnscannedLocalWrites = hasUnscannedLocalWrites
        self.isUploadStalled = isUploadStalled
        self.openEntrySave = openEntrySave
        self.lastConfirmedProtectedAt = lastConfirmedProtectedAt
    }
}

public enum JournalSafetyEvaluator {
    /// Risk wins over reassurance: any writing that only exists on this device
    /// makes the whole journal `localOnly`, and anything still in flight keeps
    /// it at `syncing`. `protected` needs positive evidence (an iCloud
    /// account, files iCloud tracks, a scan newer than the last write) and is
    /// never assumed.
    public static func evaluate(_ inputs: JournalSafetyInputs) -> JournalSafetyStatus {
        let confirmed = inputs.lastConfirmedProtectedAt
        func status(_ level: JournalSafetyLevel, _ reason: JournalSafetyReason) -> JournalSafetyStatus {
            JournalSafetyStatus(level: level, reason: reason, lastConfirmedProtectedAt: confirmed)
        }

        // The open entry's own failed save is the most specific answer the
        // editor can give, whatever the journal-wide state.
        if inputs.openEntrySave == .failed {
            return status(.localOnly, .entryNotSaved)
        }
        guard inputs.usesICloud else {
            return status(.localOnly, .iCloudNotUsed)
        }
        // Signed out or iCloud Drive off: name it, ahead of "connecting",
        // which would otherwise promise an upload that cannot happen.
        guard inputs.hasICloudAccount else {
            return status(.localOnly, .iCloudUnavailable)
        }
        let scan = inputs.uploadScan
        let attention = inputs.attentionMessage?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).nonEmpty
        let pendingEntries = (scan?.pendingEntryCount ?? 0)
            + inputs.pendingLocalDraftCount
            + (inputs.openEntrySave == .saving ? 1 : 0)
        let hasPending = pendingEntries > 0
            || (scan?.pendingFileCount ?? 0) > 0
            || inputs.hasUnscannedLocalWrites
        // Offline explains every unfinished upload, upload error and writer
        // wait at once. With nothing unfinished the journal is still safe.
        if inputs.isOffline,
           hasPending || inputs.unprotectedLocalDraftCount > 0
            || attention != nil || inputs.isConnecting || scan == nil {
            return status(.localOnly, .offline)
        }
        if let message = scan?.firstUploadError {
            return status(.localOnly, .uploadFailed(message: message))
        }
        // While iCloud is still attaching (every launch starts this way), the
        // app cannot know yet what has reached iCloud; saying "only on this
        // iPhone" then reads as data loss. Report the connection instead, but
        // only for a normal launch's length: after that, risks surface.
        if inputs.isConnecting && !inputs.isConnectingStalled {
            return status(.syncing, .connecting)
        }
        if inputs.unprotectedLocalDraftCount > 0 {
            return status(
                .localOnly,
                .unprotectedLocalDrafts(count: inputs.unprotectedLocalDraftCount)
            )
        }
        if let attention {
            return status(.localOnly, .needsAttention(message: attention))
        }
        if inputs.isConnecting {
            return status(.syncing, .connectionSlow)
        }
        guard inputs.isICloudJournalAttached else {
            return status(.localOnly, .iCloudUnavailable)
        }
        guard let scan else {
            return status(.syncing, .connecting)
        }
        // Journal files iCloud does not track are not in iCloud, even though
        // none of them reports a pending upload.
        if scan.ubiquitousFileCount == 0, scan.localFileCount > 0 {
            return status(.localOnly, .iCloudUnavailable)
        }
        if hasPending {
            return inputs.isUploadStalled
                ? status(.localOnly, .uploadStalled(pendingEntryCount: pendingEntries))
                : status(.syncing, .uploading(pendingEntryCount: pendingEntries))
        }
        return status(.protected, .allUploaded)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Hysteresis for the journal writer's part of the safety answer. A
/// refresh or a draft promotion swaps the writer for a moment, and writing
/// preparation runs in passes; neither alone may flash "Not backed up".
/// Pure bookkeeping: the app feeds it its clock's time and wakes itself at
/// `deadlines`.
public struct JournalWriterSafetyHold: Equatable, Sendable {
    /// How long a revoked working writer, or a gap between preparation
    /// passes, keeps the previous answer.
    public static let settleSeconds: TimeInterval = 8
    /// No hold reaches past this much time without a writer.
    public static let limitSeconds: TimeInterval = 60
    /// Launch starts without a writer and its first preparation (registry,
    /// approval, live writer) can take a while on a phone; until that first
    /// pass ends, the missing writer is connecting, not a problem.
    public static let launchLimitSeconds: TimeInterval = 120

    /// The start of the current spell without a writer.
    public private(set) var unavailableSince: Date?
    /// Set only for a spell that began by revoking a working writer.
    public private(set) var settleDeadline: Date?
    public private(set) var preparationHoldDeadline: Date?
    public private(set) var hasFinishedFirstPreparation = false

    public init() {}

    /// The writer became writable, or a writable one was taken away.
    public mutating func writerAvailabilityChanged(
        isWritable: Bool,
        wasWritable: Bool,
        isPreparing: Bool,
        now: Date
    ) {
        if isWritable {
            self = JournalWriterSafetyHold()
            hasFinishedFirstPreparation = true
        } else if wasWritable {
            unavailableSince = now
            settleDeadline = now.addingTimeInterval(
                isPreparing ? Self.limitSeconds : Self.settleSeconds
            )
            preparationHoldDeadline = nil
        }
    }

    /// Writing preparation started or ended. A preparation running stretches
    /// a revoked writer's hold up to the limit; its end leaves a short hold.
    /// Once a hold has run out only a writer that works again starts a new
    /// one, so a failed retry never flashes a false "Backed up".
    public mutating func preparationChanged(
        isPreparing: Bool,
        isWritable: Bool,
        isLoading: Bool,
        now: Date
    ) {
        observe(isWritable: isWritable, isLoading: isLoading, now: now)
        if !isPreparing { hasFinishedFirstPreparation = true }
        guard !isWritable else { return }
        if !isPreparing, settleDeadline == nil {
            preparationHoldDeadline = now.addingTimeInterval(Self.settleSeconds)
        }
        if let since = unavailableSince, let deadline = settleDeadline, now < deadline {
            let limit = since.addingTimeInterval(Self.limitSeconds)
            settleDeadline = isPreparing
                ? limit
                : min(now.addingTimeInterval(Self.settleSeconds), limit)
        }
    }

    /// Notes the writer's state. A spell without a writer starts the first
    /// time one is seen missing (launch starts without one); its clock does
    /// not run while the journal is still loading, which has its own limit.
    public mutating func observe(isWritable: Bool, isLoading: Bool, now: Date) {
        if isWritable {
            unavailableSince = nil
            settleDeadline = nil
            preparationHoldDeadline = nil
            return
        }
        guard settleDeadline == nil else { return }
        if unavailableSince == nil || isLoading {
            unavailableSince = now
        }
    }

    /// The person asked to retry: answer from what the retry found.
    public mutating func endPreparationHold() {
        preparationHoldDeadline = nil
    }

    /// A revoked working writer still counts as working until its hold ends.
    public func isSettling(isWritable: Bool, now: Date) -> Bool {
        guard !isWritable, let settleDeadline else { return false }
        return now < settleDeadline
    }

    /// Whether a missing writer still reads as "connecting": while it is
    /// being prepared, or in a short gap between passes, for at most the
    /// limit. A revoked writer is judged by its settle hold alone.
    public func isPreparing(isWriterAvailable: Bool, isUpdating: Bool, now: Date) -> Bool {
        guard !isWriterAvailable, settleDeadline == nil else { return false }
        if !hasFinishedFirstPreparation {
            return unavailableSince.map {
                now.timeIntervalSince($0) < Self.launchLimitSeconds
            } ?? true
        }
        if let unavailableSince,
           now.timeIntervalSince(unavailableSince) >= Self.limitSeconds {
            return false
        }
        if isUpdating { return true }
        return preparationHoldDeadline.map { now < $0 } ?? false
    }

    /// When the answer may change on its own.
    public var deadlines: [Date] {
        [
            settleDeadline,
            preparationHoldDeadline,
            unavailableSince?.addingTimeInterval(
                hasFinishedFirstPreparation ? Self.limitSeconds : Self.launchLimitSeconds
            ),
        ].compactMap { $0 }
    }
}

/// A point-in-time view of how much of the journal folder iCloud has.
public struct JournalICloudUploadScan: Equatable, Sendable {
    public var scannedAt: Date
    public var ubiquitousFileCount: Int
    /// Journal files iCloud does not track at all (signed out, iCloud Drive
    /// off, or a plain local folder).
    public var localFileCount: Int
    public var pendingFileCount: Int
    public var firstUploadError: String?
    /// Pending entry files by entry storage ID (the file basename).
    public var pendingFilesByEntryStorageID: [String: Int]
    /// Upload errors by entry storage ID.
    public var uploadErrorsByEntryStorageID: [String: String]
    /// Pending files that belong to the whole journal (indexes, journals.json).
    public var pendingSharedFileCount: Int
    public var sharedUploadError: String?
    /// Names of the pending shared files (journal-level JSON, no entry data).
    public var pendingSharedFileNames: [String]

    public init(
        scannedAt: Date,
        ubiquitousFileCount: Int,
        localFileCount: Int = 0,
        pendingFileCount: Int,
        firstUploadError: String?,
        pendingFilesByEntryStorageID: [String: Int] = [:],
        uploadErrorsByEntryStorageID: [String: String] = [:],
        pendingSharedFileCount: Int = 0,
        sharedUploadError: String? = nil,
        pendingSharedFileNames: [String] = []
    ) {
        self.pendingSharedFileNames = pendingSharedFileNames
        self.scannedAt = scannedAt
        self.ubiquitousFileCount = ubiquitousFileCount
        self.localFileCount = localFileCount
        self.pendingFileCount = pendingFileCount
        self.firstUploadError = firstUploadError
        self.pendingFilesByEntryStorageID = pendingFilesByEntryStorageID
        self.uploadErrorsByEntryStorageID = uploadErrorsByEntryStorageID
        self.pendingSharedFileCount = pendingSharedFileCount
        self.sharedUploadError = sharedUploadError
    }

    /// Entries with at least one file still uploading. People think in
    /// entries, not in the .md/.json pairs and indexes behind them.
    public var pendingEntryCount: Int {
        pendingFilesByEntryStorageID.count
    }

    /// Equal upload facts, ignoring when the scan ran; avoids republishing
    /// (and re-rendering) an unchanged answer on every tick.
    public func hasSameUploadState(as other: JournalICloudUploadScan?) -> Bool {
        guard let other else { return false }
        var mine = self
        mine.scannedAt = other.scannedAt
        return mine == other
    }

    /// The same scan seen from one journal: its own entry files plus the
    /// shared files every journal depends on. One open entry passes
    /// `includingSharedFiles: false`, so an index catching up elsewhere does
    /// not make that entry look unsafe.
    public func restricted(
        toEntryStorageIDs storageIDs: Set<String>,
        includingSharedFiles: Bool = true
    ) -> JournalICloudUploadScan {
        let pending = pendingFilesByEntryStorageID.filter { storageIDs.contains($0.key) }
        let errors = uploadErrorsByEntryStorageID.filter { storageIDs.contains($0.key) }
        let sharedPending = includingSharedFiles ? pendingSharedFileCount : 0
        let sharedError = includingSharedFiles ? sharedUploadError : nil
        return JournalICloudUploadScan(
            scannedAt: scannedAt,
            ubiquitousFileCount: ubiquitousFileCount,
            localFileCount: localFileCount,
            pendingFileCount: sharedPending + pending.values.reduce(0, +),
            firstUploadError: sharedError ?? errors.sorted { $0.key < $1.key }.first?.value,
            pendingFilesByEntryStorageID: pending,
            uploadErrorsByEntryStorageID: errors,
            pendingSharedFileCount: sharedPending,
            sharedUploadError: sharedError,
            pendingSharedFileNames: includingSharedFiles ? pendingSharedFileNames : []
        )
    }
}

public enum JournalICloudUploadScanner {
    /// The per-file upload facts the scanner reads. Separated from
    /// `URLResourceValues` so tests can describe iCloud states directly.
    public struct FileUploadState: Equatable, Sendable {
        public var isUbiquitous: Bool
        public var isUploaded: Bool
        public var uploadError: String?
        /// The entry this file stores, or nil for a shared journal file.
        public var entryStorageID: String?
        public var fileName: String?

        public init(
            isUbiquitous: Bool,
            isUploaded: Bool,
            uploadError: String?,
            entryStorageID: String? = nil,
            fileName: String? = nil
        ) {
            self.isUbiquitous = isUbiquitous
            self.isUploaded = isUploaded
            self.uploadError = uploadError
            self.entryStorageID = entryStorageID
            self.fileName = fileName
        }
    }

    public static let resourceKeys: Set<URLResourceKey> = [
        .isUbiquitousItemKey,
        .ubiquitousItemIsUploadedKey,
        .ubiquitousItemUploadingErrorKey,
        .isRegularFileKey
    ]

    /// Root files rebuilt from the journal's history on every write. Their
    /// upload says nothing about whether writing is safe, and they are
    /// rewritten constantly (the timeline catalog reaches tens of MB), so
    /// counting them kept the header on "Syncing" while every entry was green.
    static let derivedCacheFilenames: Set<String> = [
        "entries-index.json",
        "trashed-entries-index.json",
        "timeline-catalog-v1.json"
    ]

    /// Scans the entries folder and the root-level journal files under `root`.
    /// Hidden bookkeeping (`.localjournal`) is skipped: it is not writing.
    public static func scan(
        root: URL,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> JournalICloudUploadScan {
        var states: [FileUploadState] = []
        let rootLevel = (try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        )) ?? []
        for url in rootLevel where url.pathExtension == "json"
            && !derivedCacheFilenames.contains(url.lastPathComponent) {
            if let state = uploadState(of: url, entryStorageID: nil) {
                states.append(state)
            }
        }
        let entries = root.appendingPathComponent("entries", isDirectory: true)
        if let enumerator = fileManager.enumerator(
            at: entries,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                let storageID = url.deletingPathExtension().lastPathComponent
                if let state = uploadState(of: url, entryStorageID: storageID) {
                    states.append(state)
                }
            }
        }
        return summarize(states, scannedAt: now)
    }

    public static func summarize(
        _ states: [FileUploadState],
        scannedAt: Date
    ) -> JournalICloudUploadScan {
        let ubiquitous = states.filter(\.isUbiquitous)
        var pendingByEntry: [String: Int] = [:]
        var errorsByEntry: [String: String] = [:]
        var pendingShared = 0
        var pendingSharedNames: [String] = []
        var sharedError: String?
        for state in ubiquitous {
            if let storageID = state.entryStorageID {
                if !state.isUploaded { pendingByEntry[storageID, default: 0] += 1 }
                if let error = state.uploadError, errorsByEntry[storageID] == nil {
                    errorsByEntry[storageID] = error
                }
            } else {
                if !state.isUploaded {
                    pendingShared += 1
                    if let name = state.fileName { pendingSharedNames.append(name) }
                }
                if sharedError == nil { sharedError = state.uploadError }
            }
        }
        return JournalICloudUploadScan(
            scannedAt: scannedAt,
            ubiquitousFileCount: ubiquitous.count,
            localFileCount: states.count - ubiquitous.count,
            pendingFileCount: ubiquitous.filter { !$0.isUploaded }.count,
            firstUploadError: ubiquitous.lazy.compactMap(\.uploadError).first,
            pendingFilesByEntryStorageID: pendingByEntry,
            uploadErrorsByEntryStorageID: errorsByEntry,
            pendingSharedFileCount: pendingShared,
            sharedUploadError: sharedError,
            pendingSharedFileNames: pendingSharedNames.sorted()
        )
    }

    /// The iCloud upload facts for one file, or nil when it cannot be read.
    public static func fileUploadState(of url: URL) -> FileUploadState? {
        uploadState(of: url, entryStorageID: nil)
    }

    /// Whether iCloud reports every file as uploaded. This answer may allow
    /// deleting the last other copy of some writing, so a missing,
    /// non-ubiquitous, failed or unreadable file never counts as uploaded.
    public static func filesAreUploaded(
        _ urls: [URL],
        stateReader: (URL) -> FileUploadState? = { fileUploadState(of: $0) }
    ) -> Bool {
        guard !urls.isEmpty else { return false }
        return urls.allSatisfy { url in
            guard let state = stateReader(url) else { return false }
            return state.isUbiquitous && state.isUploaded && state.uploadError == nil
        }
    }

    private static func uploadState(of url: URL, entryStorageID: String?) -> FileUploadState? {
        guard let values = try? url.resourceValues(forKeys: resourceKeys),
              values.isRegularFile == true
        else { return nil }
        let isUbiquitous = values.isUbiquitousItem ?? false
        return FileUploadState(
            isUbiquitous: isUbiquitous,
            isUploaded: values.ubiquitousItemIsUploaded ?? !isUbiquitous,
            uploadError: values.ubiquitousItemUploadingError?.localizedDescription,
            entryStorageID: entryStorageID,
            fileName: entryStorageID == nil ? url.lastPathComponent : nil
        )
    }
}

/// One entry's upload answer from the iCloud scan, in the header's icon
/// language. Pure so the per-entry badge can be tested against the same
/// scan the safety status reads.
public enum JournalEntryUploadState: Equatable, Sendable {
    case inICloud
    case uploading
    case onlyOnThisDevice

    public static func resolve(
        storageID: String,
        isJournalInICloud: Bool,
        scan: JournalICloudUploadScan?,
        hasLocalWriteSinceScan: Bool,
        isNetworkOffline: Bool
    ) -> JournalEntryUploadState {
        // The header already says orange for an unreachable journal; a row
        // with no badge would read as "fine".
        guard isJournalInICloud else { return .onlyOnThisDevice }
        guard let scan else { return .uploading }
        if scan.uploadErrorsByEntryStorageID[storageID] != nil
            || (scan.ubiquitousFileCount == 0 && scan.localFileCount > 0) {
            return .onlyOnThisDevice
        }
        if scan.pendingFilesByEntryStorageID[storageID] != nil
            || hasLocalWriteSinceScan {
            return isNetworkOffline ? .onlyOnThisDevice : .uploading
        }
        return .inICloud
    }
}
