import Foundation

/// Transport-neutral scheduling class. This is a local durable cost/fairness
/// hint only; it conveys no CloudKit or shipping authority.
public enum JournalManagedRemoteDeliveryClass: Int, Equatable, Sendable {
    case text = 0
    case media = 1
}

public struct JournalManagedRemoteDeliveryLimits: Equatable, Sendable {
    public let maximumRecordCount: Int
    public let maximumEncodedBytes: Int64
    public let maximumMediaBytes: Int64
    public let maximumConsecutiveTextRecords: Int

    public init(
        maximumRecordCount: Int,
        maximumEncodedBytes: Int64,
        maximumMediaBytes: Int64,
        maximumConsecutiveTextRecords: Int
    ) {
        self.maximumRecordCount = maximumRecordCount
        self.maximumEncodedBytes = maximumEncodedBytes
        self.maximumMediaBytes = maximumMediaBytes
        self.maximumConsecutiveTextRecords = maximumConsecutiveTextRecords
    }
}

public struct JournalManagedRemoteDeliveryBlocker: Equatable, Sendable {
    public let changeID: String
    public let logicalDigest: String
    public let recordType: String
    public let recordName: String
    public let deliveryClass: JournalManagedRemoteDeliveryClass
    public let encodedByteCount: Int64
    public let mediaByteCount: Int64

    public init(
        changeID: String,
        logicalDigest: String,
        recordType: String,
        recordName: String,
        deliveryClass: JournalManagedRemoteDeliveryClass,
        encodedByteCount: Int64,
        mediaByteCount: Int64
    ) {
        self.changeID = changeID
        self.logicalDigest = logicalDigest
        self.recordType = recordType
        self.recordName = recordName
        self.deliveryClass = deliveryClass
        self.encodedByteCount = encodedByteCount
        self.mediaByteCount = mediaByteCount
    }
}

public struct JournalManagedRemoteDeliverySnapshot: Equatable, Sendable {
    public let pendingRecordCount: Int
    public let leasedRecordCount: Int
    public let acknowledgedRecordCount: Int
    public let terminalRecordCount: Int
    public let pendingEncodedBytes: Int64
    public let pendingMediaBytes: Int64
    /// Exact claim transitions observed for rows whose history is known, plus
    /// exact post-migration transitions for rows with older unknown history.
    /// This is not a lifetime total while
    /// `unknownAttemptHistoryRecordCount` is nonzero.
    public let totalClaimAttempts: Int64
    /// Exact retry transitions under the same provenance rule as
    /// `totalClaimAttempts`.
    public let retryAttemptCount: Int64
    public let acknowledgedEncodedBytes: Int64
    public let acknowledgedMediaBytes: Int64
    /// Component rows whose pre-v8 claim/retry history cannot be reconstructed
    /// exactly from the v7 operation aggregate.
    public let unknownAttemptHistoryRecordCount: Int

    public init(
        pendingRecordCount: Int,
        leasedRecordCount: Int,
        acknowledgedRecordCount: Int,
        terminalRecordCount: Int,
        pendingEncodedBytes: Int64,
        pendingMediaBytes: Int64,
        totalClaimAttempts: Int64,
        retryAttemptCount: Int64,
        acknowledgedEncodedBytes: Int64,
        acknowledgedMediaBytes: Int64,
        unknownAttemptHistoryRecordCount: Int = 0
    ) {
        self.pendingRecordCount = pendingRecordCount
        self.leasedRecordCount = leasedRecordCount
        self.acknowledgedRecordCount = acknowledgedRecordCount
        self.terminalRecordCount = terminalRecordCount
        self.pendingEncodedBytes = pendingEncodedBytes
        self.pendingMediaBytes = pendingMediaBytes
        self.totalClaimAttempts = totalClaimAttempts
        self.retryAttemptCount = retryAttemptCount
        self.acknowledgedEncodedBytes = acknowledgedEncodedBytes
        self.acknowledgedMediaBytes = acknowledgedMediaBytes
        self.unknownAttemptHistoryRecordCount = unknownAttemptHistoryRecordCount
    }
}

public struct JournalManagedRemoteDeliveryBatch: Equatable, Sendable {
    public let changes: [JournalManagedPendingRemoteChange]
    public let blocker: JournalManagedRemoteDeliveryBlocker?
    public let snapshot: JournalManagedRemoteDeliverySnapshot

    public init(
        changes: [JournalManagedPendingRemoteChange],
        blocker: JournalManagedRemoteDeliveryBlocker?,
        snapshot: JournalManagedRemoteDeliverySnapshot
    ) {
        self.changes = changes
        self.blocker = blocker
        self.snapshot = snapshot
    }
}
