import Foundation

public enum JournalCommandValidationError: Error, Equatable, Sendable {
    case entryIdentityMismatch
    case locatorIdentityMismatch
    case emptyBatch
    case duplicateBatchEntry
    case emptyMediaMutation
    case duplicateMediaKey
    case invalidCreationMetadata
    case invalidBranchHeadSet
    case invalidBranchResolution
}

/// Complete user-selected state for resolving one authoritative V4 branch
/// conflict. Revision and authorization fields are deliberately absent: the
/// repository derives a new revision above every expected head and binds the
/// resulting event to the live writer capability.
public struct JournalBranchResolutionContent: Codable, Equatable, Sendable {
    public var locator: StorageLocator
    public var title: String
    public var body: String
    public var isStarred: Bool
    public var pinnedMedia: [MediaRef]
    public var hiddenMedia: [MediaRef]
    public var mediaRefs: [MediaRef]
    public var isTrashed: Bool

    public init(
        locator: StorageLocator,
        title: String,
        body: String,
        isStarred: Bool,
        pinnedMedia: [MediaRef],
        hiddenMedia: [MediaRef],
        mediaRefs: [MediaRef],
        isTrashed: Bool
    ) {
        self.locator = locator
        self.title = title
        self.body = body
        self.isStarred = isStarred
        self.pinnedMedia = pinnedMedia
        self.hiddenMedia = hiddenMedia
        self.mediaRefs = mediaRefs
        self.isTrashed = isTrashed
    }

    public init(versionedEntry: VersionedEntry) {
        let sidecar = versionedEntry.entry.sidecar
        self.init(
            locator: versionedEntry.locator,
            title: sidecar.title,
            body: versionedEntry.entry.body,
            isStarred: sidecar.isStarred,
            pinnedMedia: sidecar.pinnedMedia,
            hiddenMedia: sidecar.hiddenMedia,
            mediaRefs: sidecar.mediaRefs,
            isTrashed: sidecar.isTrashed
        )
    }

    fileprivate func validate() throws {
        let allKeys = mediaRefs.map(\.stableKey)
        let pinnedKeys = pinnedMedia.map(\.stableKey)
        let hiddenKeys = hiddenMedia.map(\.stableKey)
        guard Set(allKeys).count == allKeys.count,
              Set(pinnedKeys).count == pinnedKeys.count,
              Set(hiddenKeys).count == hiddenKeys.count,
              Set(pinnedKeys).isSubset(of: Set(allKeys)),
              Set(hiddenKeys).isSubset(of: Set(allKeys)),
              Set(pinnedKeys).isDisjoint(with: Set(hiddenKeys)) else {
            throw JournalCommandValidationError.invalidBranchResolution
        }
    }
}

public enum JournalBranchResolution: Codable, Equatable, Sendable {
    case snapshot(JournalBranchResolutionContent)
    case tombstone
}

/// "Keep both" text for an entry edited on two devices. The newest version
/// is kept whole and in order; every paragraph only an older version has is
/// added after it. Shared text therefore appears once, and no paragraph of
/// any version is dropped.
public enum JournalBranchTextMerge {
    /// `bodies` are ordered oldest to newest.
    public static func merge(_ bodies: [String]) -> String {
        guard let newest = bodies.last else { return "" }
        if bodies.allSatisfy({ $0 == newest }) { return newest }
        var merged = paragraphs(of: newest)
        var seen = Set(merged.map(key))
        for body in bodies.dropLast().reversed() {
            for paragraph in paragraphs(of: body)
                where seen.insert(key(paragraph)).inserted {
                merged.append(paragraph)
            }
        }
        return merged.joined(separator: "\n\n")
    }

    private static func paragraphs(of body: String) -> [String] {
        body.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func key(_ paragraph: String) -> String {
        paragraph.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Explicitly joins every current head for one entry. `expectedLocators` is
/// the complete historical locator set observed with those heads, allowing
/// the file-coordination plan to cover every pair that the merge may replace
/// or delete before the branch graph is re-read under the repository lock.
public struct ResolveBranchConflictCommand: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var entryID: EntryID
    public var expectedHeadHashes: [String]
    public var expectedLocators: [StorageLocator]
    public var resolution: JournalBranchResolution

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedHeadHashes: [String],
        expectedLocators: [StorageLocator],
        resolution: JournalBranchResolution
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedHeadHashes = expectedHeadHashes
        self.expectedLocators = expectedLocators
        self.resolution = resolution
    }

    public func validate() throws {
        let hashes = expectedHeadHashes
        guard hashes.count >= 2,
              hashes == hashes.sorted(),
              Set(hashes).count == hashes.count,
              hashes.allSatisfy(Self.isCanonicalDigest),
              !expectedLocators.isEmpty,
              expectedLocators == expectedLocators.sorted(by: Self.locatorSort),
              Set(expectedLocators).count == expectedLocators.count else {
            throw JournalCommandValidationError.invalidBranchHeadSet
        }
        if case .snapshot(let content) = resolution {
            try content.validate()
            guard expectedLocators.contains(content.locator) else {
                throw JournalCommandValidationError.invalidBranchResolution
            }
        }
    }

    private static func isCanonicalDigest(_ value: String) -> Bool {
        value.count == 64
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }

    private static func locatorSort(
        _ lhs: StorageLocator,
        _ rhs: StorageLocator
    ) -> Bool {
        if lhs.dateString != rhs.dateString {
            return lhs.dateString < rhs.dateString
        }
        return lhs.storageBasename < rhs.storageBasename
    }
}

public struct JournalEntryCreationMetadata: Codable, Equatable, Sendable {
    public var isStarred: Bool
    public var pinnedMedia: [MediaRef]
    public var hiddenMedia: [MediaRef]
    public var createdAt: Date?

    public init(
        isStarred: Bool = false,
        pinnedMedia: [MediaRef] = [],
        hiddenMedia: [MediaRef] = [],
        createdAt: Date? = nil
    ) {
        self.isStarred = isStarred
        self.pinnedMedia = pinnedMedia
        self.hiddenMedia = hiddenMedia
        self.createdAt = createdAt
    }
}

public struct CreateEntryCommand: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var entryID: EntryID
    public var locator: StorageLocator
    public var title: String
    public var body: String
    public var mediaRefs: [MediaRef]
    /// Nil preserves ordinary create behavior. Conflict-copy import uses this
    /// single-command seed so star/pin/hide state is committed atomically with
    /// the new logical identity.
    public var creationMetadata: JournalEntryCreationMetadata?

    public init(
        operationID: UUID,
        entryID: EntryID,
        locator: StorageLocator,
        title: String,
        body: String,
        mediaRefs: [MediaRef] = [],
        creationMetadata: JournalEntryCreationMetadata? = nil
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.locator = locator
        self.title = title
        self.body = body
        self.mediaRefs = mediaRefs
        self.creationMetadata = creationMetadata
    }

    public func validate() throws {
        guard locator == (try StorageLocator.current(
            entryID: entryID,
            dateString: locator.dateString
        )) else {
            throw JournalCommandValidationError.locatorIdentityMismatch
        }
        try Self.validateUniqueMedia(mediaRefs)
        if let creationMetadata {
            if let createdAt = creationMetadata.createdAt,
               !createdAt.timeIntervalSinceReferenceDate.isFinite {
                throw JournalCommandValidationError.invalidCreationMetadata
            }
            try Self.validateUniqueMedia(creationMetadata.pinnedMedia)
            try Self.validateUniqueMedia(creationMetadata.hiddenMedia)
            let all = Set(mediaRefs.map(\.stableKey))
            let pinned = Set(creationMetadata.pinnedMedia.map(\.stableKey))
            let hidden = Set(creationMetadata.hiddenMedia.map(\.stableKey))
            guard pinned.isSubset(of: all), hidden.isSubset(of: all),
                  pinned.isDisjoint(with: hidden) else {
                throw JournalCommandValidationError.invalidCreationMetadata
            }
        }
    }

    private static func validateUniqueMedia(_ refs: [MediaRef]) throws {
        let keys = refs.map(\.stableKey)
        guard Set(keys).count == keys.count else {
            throw JournalCommandValidationError.duplicateMediaKey
        }
    }
}

public struct SaveEntryCommand: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var entryID: EntryID
    public var expectedVersionToken: JournalVersionToken
    public var title: String
    public var body: String

    public var expectedRevision: Revision {
        guard let revision = expectedVersionToken.legacyRevision else {
            preconditionFailure("Managed commands do not carry a legacy revision.")
        }
        return revision
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedRevision: Revision,
        title: String,
        body: String
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = .legacyPair(expectedRevision)
        self.title = title
        self.body = body
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedVersionToken: JournalVersionToken,
        title: String,
        body: String
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = expectedVersionToken
        self.title = title
        self.body = body
    }

    public func validate() throws {
        guard entryID == expectedVersionToken.entryID else {
            throw JournalCommandValidationError.entryIdentityMismatch
        }
    }
}

public struct SetStarredCommand: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var entryID: EntryID
    public var expectedVersionToken: JournalVersionToken
    public var isStarred: Bool

    public var expectedRevision: Revision {
        guard let revision = expectedVersionToken.legacyRevision else {
            preconditionFailure("Managed commands do not carry a legacy revision.")
        }
        return revision
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedRevision: Revision,
        isStarred: Bool
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = .legacyPair(expectedRevision)
        self.isStarred = isStarred
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedVersionToken: JournalVersionToken,
        isStarred: Bool
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = expectedVersionToken
        self.isStarred = isStarred
    }

    public func validate() throws {
        guard entryID == expectedVersionToken.entryID else {
            throw JournalCommandValidationError.entryIdentityMismatch
        }
    }
}

public enum MediaMutation: Codable, Equatable, Sendable {
    case add(refs: [MediaRef])
    /// Refresh discovery/availability metadata without changing whether media
    /// is pinned, hidden, or merely known to the entry.
    case refreshMetadata(refs: [MediaRef])
    case remove(refs: [MediaRef])
    case restore(refs: [MediaRef])
    case setPinned(ref: MediaRef, isPinned: Bool)
    case setHidden(ref: MediaRef, isHidden: Bool)
    case updateAvailability(ref: MediaRef, result: MediaAvailabilityResult)
}

public struct MediaMutationCommand: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var entryID: EntryID
    public var expectedVersionToken: JournalVersionToken
    public var mutation: MediaMutation

    public var expectedRevision: Revision {
        guard let revision = expectedVersionToken.legacyRevision else {
            preconditionFailure("Managed commands do not carry a legacy revision.")
        }
        return revision
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedRevision: Revision,
        mutation: MediaMutation
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = .legacyPair(expectedRevision)
        self.mutation = mutation
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedVersionToken: JournalVersionToken,
        mutation: MediaMutation
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = expectedVersionToken
        self.mutation = mutation
    }

    public func validate() throws {
        guard entryID == expectedVersionToken.entryID else {
            throw JournalCommandValidationError.entryIdentityMismatch
        }
        let refs: [MediaRef]
        switch mutation {
        case .add(let values),
             .refreshMetadata(let values),
             .remove(let values),
             .restore(let values):
            guard !values.isEmpty else {
                throw JournalCommandValidationError.emptyMediaMutation
            }
            refs = values
        case .setPinned(let ref, _),
             .setHidden(let ref, _),
             .updateAvailability(let ref, _):
            refs = [ref]
        }
        let keys = refs.map(\.stableKey)
        guard Set(keys).count == keys.count else {
            throw JournalCommandValidationError.duplicateMediaKey
        }
    }
}

public enum EntryLifecycleAction: Codable, Equatable, Sendable {
    case move(to: StorageLocator)
    case moveToTrash
    case restoreFromTrash
    case deletePermanently
}

public struct LifecycleCommand: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var entryID: EntryID
    public var expectedVersionToken: JournalVersionToken
    public var action: EntryLifecycleAction

    public var expectedRevision: Revision {
        guard let revision = expectedVersionToken.legacyRevision else {
            preconditionFailure("Managed commands do not carry a legacy revision.")
        }
        return revision
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedRevision: Revision,
        action: EntryLifecycleAction
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = .legacyPair(expectedRevision)
        self.action = action
    }

    public init(
        operationID: UUID,
        entryID: EntryID,
        expectedVersionToken: JournalVersionToken,
        action: EntryLifecycleAction
    ) {
        self.operationID = operationID
        self.entryID = entryID
        self.expectedVersionToken = expectedVersionToken
        self.action = action
    }

    public func validate() throws {
        guard entryID == expectedVersionToken.entryID else {
            throw JournalCommandValidationError.entryIdentityMismatch
        }
        if case .move(let target) = action {
            guard target == (try StorageLocator.current(
                entryID: entryID,
                dateString: target.dateString
            )) else {
                throw JournalCommandValidationError.locatorIdentityMismatch
            }
        }
    }
}

public struct LifecycleTarget: Codable, Equatable, Sendable {
    public var entryID: EntryID
    public var expectedVersionToken: JournalVersionToken

    public var expectedRevision: Revision {
        guard let revision = expectedVersionToken.legacyRevision else {
            preconditionFailure("Managed commands do not carry a legacy revision.")
        }
        return revision
    }

    public init(entryID: EntryID, expectedRevision: Revision) {
        self.entryID = entryID
        self.expectedVersionToken = .legacyPair(expectedRevision)
    }

    public init(entryID: EntryID, expectedVersionToken: JournalVersionToken) {
        self.entryID = entryID
        self.expectedVersionToken = expectedVersionToken
    }

}

public enum BatchLifecycleAction: String, Codable, Equatable, Sendable {
    case moveToTrash
    case restoreFromTrash
    case deletePermanently
}

public struct BatchLifecycleCommand: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var targets: [LifecycleTarget]
    public var action: BatchLifecycleAction

    public init(
        operationID: UUID,
        targets: [LifecycleTarget],
        action: BatchLifecycleAction
    ) {
        self.operationID = operationID
        self.targets = targets
        self.action = action
    }

    public func validate() throws {
        guard !targets.isEmpty else {
            throw JournalCommandValidationError.emptyBatch
        }
        let ids = targets.map(\.entryID)
        guard Set(ids).count == ids.count else {
            throw JournalCommandValidationError.duplicateBatchEntry
        }
        guard targets.allSatisfy({ $0.entryID == $0.expectedVersionToken.entryID }) else {
            throw JournalCommandValidationError.entryIdentityMismatch
        }
    }
}

public struct PendingRepositoryOperation: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var entryIDs: [EntryID]

    public init(operationID: UUID, entryIDs: [EntryID]) {
        self.operationID = operationID
        self.entryIDs = entryIDs
    }
}

public struct RepositoryRejection: Error, Codable, Equatable, Sendable {
    public enum Code: String, Codable, Sendable {
        case invalidCommand
        case entryNotFound
        case operationIDPayloadMismatch
        case unsupportedSchema
        case recoveryRequired
        case temporarilyUnavailable
        case permissionDenied
        case rootIdentityChanged
        case writerCapabilityChanged
        case branchConflict
        case canonicalDivergence
        case cancelled
    }

    public var code: Code

    public init(code: Code) {
        self.code = code
    }
}

public enum RepositoryResult<Value: Sendable>: Sendable {
    case applied(operationID: UUID, value: Value)
    case alreadyApplied(operationID: UUID, value: Value)
    case conflict(operationID: UUID, current: VersionedEntry)
    case pending(PendingRepositoryOperation)
    case rejected(operationID: UUID, error: RepositoryRejection)

    public var operationID: UUID {
        switch self {
        case let .applied(operationID, _),
             let .alreadyApplied(operationID, _),
             let .conflict(operationID, _),
             let .rejected(operationID, _):
            return operationID
        case let .pending(operation):
            return operation.operationID
        }
    }
}

extension RepositoryResult: Equatable where Value: Equatable {}

public enum RepositoryOperationStatus<Value: Sendable>: Sendable {
    case unknown(operationID: UUID)
    case pending(PendingRepositoryOperation)
    case completed(operationID: UUID, value: Value)
    case rejected(operationID: UUID, error: RepositoryRejection)
}

extension RepositoryOperationStatus: Equatable where Value: Equatable {}
