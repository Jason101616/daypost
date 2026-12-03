import Foundation

public enum JournalFirstInstallDraftError: Error, LocalizedError, Equatable, Sendable {
    case invalidRecord
    case unsupportedSchema
    case capacityExceeded
    case corruptStorage
    case unsafeStorage
    case ioFailure

    public var errorDescription: String? {
        switch self {
        case .invalidRecord:
            return "The offline draft is invalid."
        case .unsupportedSchema:
            return "The offline draft format is unsupported."
        case .capacityExceeded:
            return "Offline draft storage has reached its safe capacity."
        case .corruptStorage:
            return "Offline draft storage is corrupt."
        case .unsafeStorage:
            return "Offline draft storage is unsafe."
        case .ioFailure:
            return "The offline draft could not be saved."
        }
    }
}

public enum JournalFirstInstallDraftCanonicalDisposition: Equatable, Sendable {
    case alreadySynchronized
    case mergeMissingMedia
    case updateExactCommittedBase
    case preserveAsConflictCopy
    /// The draft is unchanged since it was committed, and the canonical entry
    /// has since moved on (an edit, star, media refresh or Trash change on any
    /// device). The canonical revision descends from the draft's commit, so it
    /// is the authority: re-promoting the draft would duplicate or revert it.
    case supersededByCanonical
}

/// Durable evidence that a local entry was committed to the canonical journal.
/// A commit is deliberately not treated as cloud confirmation: the app-local
/// record remains available until the canonical pair is observed through the
/// current iCloud inventory and iCloud reports both files uploaded.
public struct JournalFirstInstallDraftCanonicalCommit: Codable, Equatable, Sendable {
    public var storageID: String
    public var revision: Revision
    /// The draft generation that carried this receipt when it was recorded.
    /// While the record still has this generation its content is exactly the
    /// committed content. Receipts written before this field existed decode
    /// as nil and keep the older, conservative conflict-copy behavior.
    public var recordGeneration: UInt64?

    public init(
        storageID: String,
        revision: Revision,
        recordGeneration: UInt64? = nil
    ) {
        self.storageID = storageID
        self.revision = revision
        self.recordGeneration = recordGeneration
    }
}

/// A durable, app-local entry used only before the signed iCloud journal is
/// available. It is never treated as a canonical journal revision. Promotion
/// must go through `JournalRepositoryMutationService` after production write
/// capability is verified.
public struct JournalFirstInstallDraftRecord: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case entryID
        case generation
        case dateReferenceBits
        case title
        case body
        case pinnedMedia
        case hiddenMedia
        case mediaRefs
        case isTrashed
        case iCloudIdentityFingerprint
        case canonicalCommit
        case createdAtReferenceBits
        case updatedAtReferenceBits
    }

    public var entryID: EntryID
    public var generation: UInt64
    public var date: Date
    public var title: String
    public var body: String
    public var pinnedMedia: [MediaRef]
    public var hiddenMedia: [MediaRef]
    public var mediaRefs: [MediaRef]
    public var isTrashed: Bool
    public var iCloudIdentityFingerprint: String?
    public var canonicalCommit: JournalFirstInstallDraftCanonicalCommit?
    public var createdAt: Date?
    public var updatedAt: Date

    public init(
        entryID: EntryID = EntryID(),
        generation: UInt64,
        date: Date,
        title: String,
        body: String,
        pinnedMedia: [MediaRef] = [],
        hiddenMedia: [MediaRef] = [],
        mediaRefs: [MediaRef] = [],
        isTrashed: Bool = false,
        iCloudIdentityFingerprint: String? = nil,
        canonicalCommit: JournalFirstInstallDraftCanonicalCommit? = nil,
        createdAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.entryID = entryID
        self.generation = generation
        self.date = date
        self.title = title
        self.body = body
        self.pinnedMedia = pinnedMedia
        self.hiddenMedia = hiddenMedia
        self.mediaRefs = mediaRefs
        self.isTrashed = isTrashed
        self.iCloudIdentityFingerprint = iCloudIdentityFingerprint
        self.canonicalCommit = canonicalCommit
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entryID = try container.decode(EntryID.self, forKey: .entryID)
        generation = try container.decode(UInt64.self, forKey: .generation)
        let dateBits = try container.decode(
            UInt64.self,
            forKey: .dateReferenceBits
        )
        date = Date(
            timeIntervalSinceReferenceDate: Double(bitPattern: dateBits)
        )
        title = try container.decode(String.self, forKey: .title)
        body = try container.decode(String.self, forKey: .body)
        // Schema 1 text-only drafts shipped before media-capable offline
        // entries. Missing arrays intentionally decode as empty so those
        // durable drafts remain recoverable after an app update.
        pinnedMedia = try container.decodeIfPresent(
            [MediaRef].self,
            forKey: .pinnedMedia
        ) ?? []
        hiddenMedia = try container.decodeIfPresent(
            [MediaRef].self,
            forKey: .hiddenMedia
        ) ?? []
        mediaRefs = try container.decodeIfPresent(
            [MediaRef].self,
            forKey: .mediaRefs
        ) ?? []
        isTrashed = try container.decodeIfPresent(
            Bool.self,
            forKey: .isTrashed
        ) ?? false
        iCloudIdentityFingerprint = try container.decodeIfPresent(
            String.self,
            forKey: .iCloudIdentityFingerprint
        )
        canonicalCommit = try container.decodeIfPresent(
            JournalFirstInstallDraftCanonicalCommit.self,
            forKey: .canonicalCommit
        )
        if let createdAtBits = try container.decodeIfPresent(
            UInt64.self,
            forKey: .createdAtReferenceBits
        ) {
            createdAt = Date(
                timeIntervalSinceReferenceDate: Double(bitPattern: createdAtBits)
            )
        } else {
            createdAt = nil
        }
        let updatedAtBits = try container.decode(
            UInt64.self,
            forKey: .updatedAtReferenceBits
        )
        updatedAt = Date(
            timeIntervalSinceReferenceDate: Double(bitPattern: updatedAtBits)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entryID, forKey: .entryID)
        try container.encode(generation, forKey: .generation)
        try container.encode(
            date.timeIntervalSinceReferenceDate.bitPattern,
            forKey: .dateReferenceBits
        )
        try container.encode(title, forKey: .title)
        try container.encode(body, forKey: .body)
        try container.encode(pinnedMedia, forKey: .pinnedMedia)
        try container.encode(hiddenMedia, forKey: .hiddenMedia)
        try container.encode(mediaRefs, forKey: .mediaRefs)
        try container.encode(isTrashed, forKey: .isTrashed)
        try container.encodeIfPresent(
            iCloudIdentityFingerprint,
            forKey: .iCloudIdentityFingerprint
        )
        try container.encodeIfPresent(canonicalCommit, forKey: .canonicalCommit)
        try container.encodeIfPresent(
            createdAt?.timeIntervalSinceReferenceDate.bitPattern,
            forKey: .createdAtReferenceBits
        )
        try container.encode(
            updatedAt.timeIntervalSinceReferenceDate.bitPattern,
            forKey: .updatedAtReferenceBits
        )
    }

    public var hasUserVisibleContent: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !mediaRefs.isEmpty
            || !pinnedMedia.isEmpty
    }

    /// True while nothing about this draft changed after its canonical
    /// commit was recorded, so the canonical entry owns every later change.
    public var isUnchangedSinceCanonicalCommit: Bool {
        guard let recordGeneration = canonicalCommit?.recordGeneration else {
            return false
        }
        return recordGeneration == generation
    }

    /// An abandoned + tap: no writing, no media and never committed. Removing
    /// it loses nothing, so it must not hold one of the store's slots.
    public var isAbandonedEmptyDraft: Bool {
        !hasUserVisibleContent && canonicalCommit == nil
    }

    /// Decides how an app-local draft may interact with an existing canonical
    /// entry carrying the same logical ID. A date match is deliberately absent:
    /// different IDs on one day are independent entries and must coexist.
    public func canonicalDisposition(
        against entry: JournalEntry
    ) -> JournalFirstInstallDraftCanonicalDisposition {
        let canonicalTitle = entry.sidecar.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
            from: entry.body,
            title: canonicalTitle
        )
        guard canonicalTitle == title.trimmingCharacters(in: .whitespacesAndNewlines),
              canonicalBody == body else {
            return .preserveAsConflictCopy
        }
        if let createdAt {
            guard let canonicalCreatedAt = entry.sidecar.createdAt,
                  Self.sameCanonicalSecond(createdAt, canonicalCreatedAt)
            else {
                return .preserveAsConflictCopy
            }
        }

        func contains(_ ref: MediaRef, in values: [MediaRef]) -> Bool {
            values.contains {
                $0.stableKey == ref.stableKey
                    || $0.representsSameMedia(as: ref)
            }
        }
        let mediaComplete = mediaRefs.allSatisfy {
            contains($0, in: entry.sidecar.mediaRefs)
        } && pinnedMedia.allSatisfy {
            contains($0, in: entry.sidecar.pinnedMedia)
        } && hiddenMedia.allSatisfy {
            contains($0, in: entry.sidecar.hiddenMedia)
        }
        return mediaComplete ? .alreadySynchronized : .mergeMissingMedia
    }

    /// Whether this draft's writing exists only on this device: it has
    /// content, is not trashed, has no confirmed iCloud recovery copy, and is
    /// not already committed to the iCloud journal with the same content. A
    /// record can outlive its commit until the receive path confirms the
    /// iCloud pair, so the record's existence alone is not a risk signal.
    public func isOnlyOnThisDevice(
        committedCanonical canonical: VersionedEntry?,
        hasCurrentCloudRecoveryCopy: Bool
    ) -> Bool {
        guard hasUserVisibleContent, !isTrashed, !hasCurrentCloudRecoveryCopy else {
            return false
        }
        if canonicalCommit != nil, let canonical {
            switch canonicalDispositionAgainstCommittedVersion(canonical) {
            case .alreadySynchronized, .supersededByCanonical:
                return false
            case .mergeMissingMedia, .updateExactCommittedBase,
                 .preserveAsConflictCopy:
                break
            }
        }
        return true
    }

    /// Reconciles an exact durable promotion receipt with the legacy file
    /// projection, which intentionally does not persist `createdAt` in its
    /// canonical sidecar bytes. The exception is narrowly fenced to the exact
    /// storage locator and revision recorded after the canonical commit. Text,
    /// date, or media divergence is still evaluated normally and can never be
    /// collapsed into the committed entry.
    public func canonicalDispositionAgainstCommittedVersion(
        _ version: VersionedEntry
    ) -> JournalFirstInstallDraftCanonicalDisposition {
        let direct = canonicalDisposition(against: version.entry)
        guard direct != .alreadySynchronized,
              canonicalCommit?.storageID == version.locator.storageBasename
        else {
            return direct
        }
        guard canonicalCommit?.revision == version.revision else {
            // The canonical entry changed after this exact commit. If the
            // draft did not change too, that newer revision descends from
            // the draft's own commit and must win; pushing the old text or
            // media back would duplicate or silently revert it.
            return isUnchangedSinceCanonicalCommit
                ? .supersededByCanonical
                : direct
        }
        guard direct == .preserveAsConflictCopy else { return direct }

        let canonicalTitle = version.entry.sidecar.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
            from: version.entry.body,
            title: canonicalTitle
        )
        guard canonicalTitle
                == title.trimmingCharacters(in: .whitespacesAndNewlines),
              canonicalBody == body else {
            // The durable receipt is an exact CAS base. A newer local draft
            // generation descended from that base is a sequential edit, not
            // an independent branch. The repository must still CAS the update
            // against this exact revision; any intervening canonical change
            // therefore falls back to an explicit conflict copy.
            return .updateExactCommittedBase
        }

        guard createdAt != nil,
              version.entry.sidecar.createdAt == nil else {
            return direct
        }

        var legacyProjection = version.entry
        legacyProjection.sidecar.createdAt = createdAt
        return canonicalDisposition(against: legacyProjection)
    }

    private static func sameCanonicalSecond(_ lhs: Date, _ rhs: Date) -> Bool {
        floor(lhs.timeIntervalSinceReferenceDate)
            == floor(rhs.timeIntervalSinceReferenceDate)
    }
}

public enum JournalFirstInstallDraftSaveDisposition: Equatable, Sendable {
    case saved
    case unchanged
    case ignoredStale(latestGeneration: UInt64)
}

public enum JournalFirstInstallDraftRemovalDisposition: Equatable, Sendable {
    case removed
    case missing
    case retainedNewer(latestGeneration: UInt64)
}

/// Small crash-safe store for complete pre-iCloud entry drafts. The file is private to
/// the app sandbox, excluded from device backups, bounded, and atomically
/// replaced. Generation-aware removal prevents a promotion of generation N
/// from deleting text the user typed into generation N+1 concurrently.
public final class JournalFirstInstallDraftStore: @unchecked Sendable {
    private struct Payload: Codable {
        static let currentSchemaVersion = 1

        var schemaVersion: Int
        var records: [JournalFirstInstallDraftRecord]
    }

    /// Shared with the per-install iCloud publisher. A full store blocks new
    /// iPhone entries and silently drops imported recovery copies, and drafts
    /// accumulate whenever canonical writing or upload confirmation is slow
    /// (a trip, a blocked writer), so the bound is generous; the encoded-byte
    /// limit below remains the real size guard.
    public static let maximumRecordCount = 256
    private static let maximumTitleBytes = 64 * 1024
    private static let maximumBodyBytes = 1024 * 1024
    private static let maximumMediaRefsPerRecord = 10_000
    private static let maximumEncodedBytes = 36 * 1024 * 1024

    private let url: URL
    private let lock = NSLock()

    public init(url: URL) {
        self.url = url.standardizedFileURL
    }

    public static func defaultURL(
        fileManager: FileManager = .default
    ) -> URL {
        let base = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("LocalJournal", isDirectory: true)
            .appendingPathComponent("first-install-drafts-v1.json")
    }

    public func loadAll() throws -> [JournalFirstInstallDraftRecord] {
        try lock.withLock {
            try loadUnlocked()
        }
    }

    @discardableResult
    public func save(
        _ record: JournalFirstInstallDraftRecord
    ) throws -> JournalFirstInstallDraftSaveDisposition {
        try lock.withLock {
            try Self.validate(record)
            var records = try loadUnlocked()
            if let index = records.firstIndex(where: { $0.entryID == record.entryID }) {
                let current = records[index]
                if current.generation > record.generation {
                    return .ignoredStale(latestGeneration: current.generation)
                }
                if current.generation == record.generation {
                    guard current == record else {
                        throw JournalFirstInstallDraftError.invalidRecord
                    }
                    return .unchanged
                }
                var next = record
                if let currentCreatedAt = current.createdAt {
                    guard next.createdAt == nil
                            || next.createdAt == currentCreatedAt else {
                        throw JournalFirstInstallDraftError.invalidRecord
                    }
                    next.createdAt = currentCreatedAt
                }
                try Self.validate(next)
                records[index] = next
            } else {
                guard records.count < Self.maximumRecordCount else {
                    throw JournalFirstInstallDraftError.capacityExceeded
                }
                records.append(record)
            }
            try writeUnlocked(records)
            return .saved
        }
    }

    /// Atomically applies a partial draft update and assigns the next
    /// generation while holding the store lock. Text autosave and media
    /// discovery can race on first launch; rebasing both against the latest
    /// stored record prevents either path from restoring stale fields.
    @discardableResult
    public func update(
        entryID: EntryID,
        date: Date,
        title: String? = nil,
        body: String? = nil,
        pinnedMedia: [MediaRef]? = nil,
        hiddenMedia: [MediaRef]? = nil,
        mediaRefs: [MediaRef]? = nil,
        isTrashed: Bool? = nil,
        iCloudIdentityFingerprint: String? = nil,
        preservingCanonicalCommit: JournalFirstInstallDraftCanonicalCommit? = nil,
        updatedAt: Date = Date()
    ) throws -> JournalFirstInstallDraftRecord {
        try lock.withLock {
            var records = try loadUnlocked()
            let index = records.firstIndex { $0.entryID == entryID }
            let current = index.map { records[$0] }
            guard current?.generation != UInt64.max else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
            if current == nil,
               records.count >= Self.maximumRecordCount {
                throw JournalFirstInstallDraftError.capacityExceeded
            }
            let record = JournalFirstInstallDraftRecord(
                entryID: entryID,
                generation: (current?.generation ?? 0) + 1,
                date: date,
                title: title ?? current?.title ?? "",
                body: body ?? current?.body ?? "",
                pinnedMedia: pinnedMedia ?? current?.pinnedMedia ?? [],
                hiddenMedia: hiddenMedia ?? current?.hiddenMedia ?? [],
                mediaRefs: mediaRefs ?? current?.mediaRefs ?? [],
                isTrashed: isTrashed ?? current?.isTrashed ?? false,
                iCloudIdentityFingerprint: current?.iCloudIdentityFingerprint
                    ?? iCloudIdentityFingerprint,
                canonicalCommit: current?.canonicalCommit
                    == preservingCanonicalCommit
                    ? preservingCanonicalCommit
                    : nil,
                createdAt: current == nil ? updatedAt : current?.createdAt,
                updatedAt: updatedAt
            )
            try Self.validate(record)
            if let index {
                records[index] = record
            } else {
                records.append(record)
            }
            try writeUnlocked(records)
            return record
        }
    }

    /// Applies media organization changes to the latest stored generation.
    /// This is intentionally a store transaction rather than an app-side
    /// read/modify/write so rapid media taps and concurrent text autosaves
    /// cannot lose one another.
    @discardableResult
    public func updateMedia(
        entryID: EntryID,
        date: Date,
        mutations: [MediaMutation],
        preservingCanonicalCommit: JournalFirstInstallDraftCanonicalCommit? = nil,
        updatedAt: Date = Date()
    ) throws -> JournalFirstInstallDraftRecord {
        try lock.withLock {
            var records = try loadUnlocked()
            guard let index = records.firstIndex(where: {
                $0.entryID == entryID
            }) else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
            let current = records[index]
            guard current.generation < UInt64.max else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
            var mediaRefs = current.mediaRefs
            var pinnedMedia = current.pinnedMedia
            var hiddenMedia = current.hiddenMedia
            Self.applyMediaMutations(
                mutations,
                mediaRefs: &mediaRefs,
                pinnedMedia: &pinnedMedia,
                hiddenMedia: &hiddenMedia
            )
            let record = JournalFirstInstallDraftRecord(
                entryID: current.entryID,
                generation: current.generation + 1,
                date: date,
                title: current.title,
                body: current.body,
                pinnedMedia: pinnedMedia,
                hiddenMedia: hiddenMedia,
                mediaRefs: mediaRefs,
                isTrashed: current.isTrashed,
                iCloudIdentityFingerprint: current.iCloudIdentityFingerprint,
                canonicalCommit: current.canonicalCommit
                    == preservingCanonicalCommit
                    ? preservingCanonicalCommit
                    : nil,
                createdAt: current.createdAt,
                updatedAt: updatedAt
            )
            try Self.validate(record)
            records[index] = record
            try writeUnlocked(records)
            return record
        }
    }

    @discardableResult
    public func remove(
        entryID: EntryID,
        throughGeneration: UInt64
    ) throws -> JournalFirstInstallDraftRemovalDisposition {
        try lock.withLock {
            var records = try loadUnlocked()
            guard let index = records.firstIndex(where: { $0.entryID == entryID }) else {
                return .missing
            }
            let current = records[index]
            guard current.generation <= throughGeneration else {
                return .retainedNewer(latestGeneration: current.generation)
            }
            records.remove(at: index)
            try writeUnlocked(records)
            return .removed
        }
    }

    /// Folds a `loadAll()` result into an in-memory projection. The disk read
    /// can be older than an editor save that finished while it was in flight,
    /// so a loaded record never replaces a newer generation, and a record the
    /// read did not see yet is kept. Removal is never inferred from a read:
    /// removers update the projection themselves.
    public static func merging(
        _ loaded: [JournalFirstInstallDraftRecord],
        into current: [JournalFirstInstallDraftRecord]
    ) -> [JournalFirstInstallDraftRecord] {
        var byEntryID: [EntryID: JournalFirstInstallDraftRecord] = [:]
        for record in current {
            byEntryID[record.entryID] = record
        }
        for record in loaded {
            if let existing = byEntryID[record.entryID],
               existing.generation >= record.generation {
                continue
            }
            byEntryID[record.entryID] = record
        }
        return byEntryID.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.entryID.description < rhs.entryID.description
        }
    }

    /// Binds an unbound draft to the current iCloud identity without ever
    /// replacing newer text. If the editor saved another generation while the
    /// binding request was in flight, that newer record is returned unchanged.
    public func bindICloudIdentityFingerprint(
        entryID: EntryID,
        expectedGeneration: UInt64,
        fingerprint: String
    ) throws -> JournalFirstInstallDraftRecord? {
        try lock.withLock {
            guard fingerprint.count == 64,
                  fingerprint.unicodeScalars.allSatisfy({
                      CharacterSet(charactersIn: "0123456789abcdef")
                          .contains($0)
                  }) else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
            var records = try loadUnlocked()
            guard let index = records.firstIndex(where: {
                $0.entryID == entryID
            }) else { return nil }
            let current = records[index]
            guard current.generation == expectedGeneration,
                  current.iCloudIdentityFingerprint == nil else {
                return current
            }
            guard current.generation < UInt64.max else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
            var bound = current
            bound.generation += 1
            bound.iCloudIdentityFingerprint = fingerprint
            records[index] = bound
            try writeUnlocked(records)
            return bound
        }
    }

    /// Records a successful canonical mutation without removing the local
    /// payload. A newer editor generation wins and is returned unchanged.
    public func markCanonicalCommit(
        entryID: EntryID,
        expectedGeneration: UInt64,
        storageID: String,
        revision: Revision
    ) throws -> JournalFirstInstallDraftRecord? {
        try lock.withLock {
            guard (try? StorageLocator(legacyStorageBasename: storageID)) != nil
            else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
            var records = try loadUnlocked()
            guard let index = records.firstIndex(where: {
                $0.entryID == entryID
            }) else { return nil }
            let current = records[index]
            guard current.generation == expectedGeneration else {
                return current
            }
            // A receipt from an older build has no record generation. The
            // caller has just matched this exact generation against the same
            // revision, so it is safe to complete that lineage evidence.
            if let existing = current.canonicalCommit,
               existing.storageID == storageID,
               existing.revision == revision,
               existing.recordGeneration != nil {
                return current
            }
            guard current.generation < UInt64.max else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
            var committed = current
            committed.generation += 1
            committed.canonicalCommit = JournalFirstInstallDraftCanonicalCommit(
                storageID: storageID,
                revision: revision,
                recordGeneration: committed.generation
            )
            records[index] = committed
            try writeUnlocked(records)
            return committed
        }
    }

    private func loadUnlocked() throws -> [JournalFirstInstallDraftRecord] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let fileSize = values.fileSize,
              fileSize >= 0,
              fileSize <= Self.maximumEncodedBytes else {
            throw JournalFirstInstallDraftError.unsafeStorage
        }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw JournalFirstInstallDraftError.ioFailure
        }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw JournalFirstInstallDraftError.corruptStorage
        }
        guard payload.schemaVersion == Payload.currentSchemaVersion else {
            throw JournalFirstInstallDraftError.unsupportedSchema
        }
        guard payload.records.count <= Self.maximumRecordCount,
              Set(payload.records.map(\.entryID)).count == payload.records.count else {
            throw JournalFirstInstallDraftError.corruptStorage
        }
        try payload.records.forEach(Self.validate)
        return payload.records.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.entryID.description < rhs.entryID.description
        }
    }

    private func writeUnlocked(
        _ records: [JournalFirstInstallDraftRecord]
    ) throws {
        guard records.count <= Self.maximumRecordCount else {
            throw JournalFirstInstallDraftError.capacityExceeded
        }
        try records.forEach(Self.validate)
        let directory = url.deletingLastPathComponent()
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let directoryValues = try directory.resourceValues(forKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
            ])
            guard directoryValues.isDirectory == true,
                  directoryValues.isSymbolicLink != true else {
                throw JournalFirstInstallDraftError.unsafeStorage
            }
            try fileManager.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
            var excludedDirectory = directory
            var directoryResourceValues = URLResourceValues()
            directoryResourceValues.isExcludedFromBackup = true
            try excludedDirectory.setResourceValues(directoryResourceValues)

            let payload = Payload(
                schemaVersion: Payload.currentSchemaVersion,
                records: records.sorted {
                    $0.entryID.description < $1.entryID.description
                }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(payload)
            guard data.count <= Self.maximumEncodedBytes else {
                throw JournalFirstInstallDraftError.capacityExceeded
            }
            if fileManager.fileExists(atPath: url.path) {
                let values = try url.resourceValues(forKeys: [
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                ])
                guard values.isRegularFile == true,
                      values.isSymbolicLink != true else {
                    throw JournalFirstInstallDraftError.unsafeStorage
                }
            }
            try data.write(to: url, options: [.atomic])
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
            var excludedFile = url
            var fileResourceValues = URLResourceValues()
            fileResourceValues.isExcludedFromBackup = true
            try excludedFile.setResourceValues(fileResourceValues)
        } catch let error as JournalFirstInstallDraftError {
            throw error
        } catch {
            throw JournalFirstInstallDraftError.ioFailure
        }
    }

    static func validate(
        _ record: JournalFirstInstallDraftRecord
    ) throws {
        let hasValidCreatedAt = record.createdAt?
            .timeIntervalSinceReferenceDate.isFinite ?? true
        guard record.generation > 0,
              record.date.timeIntervalSinceReferenceDate.isFinite,
              hasValidCreatedAt,
              record.updatedAt.timeIntervalSinceReferenceDate.isFinite,
              record.title.utf8.count <= maximumTitleBytes,
              record.body.utf8.count <= maximumBodyBytes,
              record.mediaRefs.count <= maximumMediaRefsPerRecord,
              record.pinnedMedia.count <= maximumMediaRefsPerRecord,
              record.hiddenMedia.count <= maximumMediaRefsPerRecord else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        let mediaKeys = record.mediaRefs.map(\.stableKey)
        let pinnedKeys = record.pinnedMedia.map(\.stableKey)
        let hiddenKeys = record.hiddenMedia.map(\.stableKey)
        let mediaSet = Set(mediaKeys)
        let pinnedSet = Set(pinnedKeys)
        let hiddenSet = Set(hiddenKeys)
        guard mediaSet.count == mediaKeys.count,
              pinnedSet.count == pinnedKeys.count,
              hiddenSet.count == hiddenKeys.count,
              pinnedSet.isSubset(of: mediaSet),
              hiddenSet.isSubset(of: mediaSet),
              pinnedSet.isDisjoint(with: hiddenSet) else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        if let fingerprint = record.iCloudIdentityFingerprint {
            guard fingerprint.count == 64,
                  fingerprint.unicodeScalars.allSatisfy({
                      CharacterSet(charactersIn: "0123456789abcdef")
                          .contains($0)
                  }) else {
                throw JournalFirstInstallDraftError.invalidRecord
            }
        }
    }

    private static func applyMediaMutations(
        _ mutations: [MediaMutation],
        mediaRefs: inout [MediaRef],
        pinnedMedia: inout [MediaRef],
        hiddenMedia: inout [MediaRef]
    ) {
        func matches(_ lhs: MediaRef, _ rhs: MediaRef) -> Bool {
            lhs.stableKey == rhs.stableKey || lhs.representsSameMedia(as: rhs)
        }
        func refreshed(
            _ organized: [MediaRef],
            from all: [MediaRef]
        ) -> [MediaRef] {
            JournalMediaRefMerge.merge(organized.compactMap { organizedRef in
                all.first(where: { matches($0, organizedRef) })
            })
        }
        func merge(_ incoming: [MediaRef]) {
            mediaRefs = JournalMediaRefMerge.merge(mediaRefs + incoming)
            pinnedMedia = refreshed(pinnedMedia, from: mediaRefs)
            hiddenMedia = refreshed(hiddenMedia, from: mediaRefs)
        }
        func canonical(_ ref: MediaRef) -> MediaRef {
            mediaRefs.first(where: { matches($0, ref) }) ?? ref
        }
        func updateAvailability(
            _ values: [MediaRef],
            matching ref: MediaRef,
            result: MediaAvailabilityResult
        ) -> [MediaRef] {
            values.map { value in
                guard matches(value, ref) else { return value }
                return value.withAvailability(result)
            }
        }

        for mutation in mutations {
            switch mutation {
            case .add(let refs):
                merge(refs)
                for ref in refs {
                    let value = canonical(ref)
                    if !pinnedMedia.contains(where: { matches($0, value) }) {
                        pinnedMedia.append(value)
                    }
                }
                hiddenMedia.removeAll { hidden in
                    refs.contains(where: { matches(hidden, $0) })
                }
            case .refreshMetadata(let refs):
                merge(refs)
            case .remove(let refs):
                for ref in refs {
                    let value = canonical(ref)
                    if !hiddenMedia.contains(where: { matches($0, value) }) {
                        hiddenMedia.append(value)
                    }
                }
                pinnedMedia.removeAll { pinned in
                    refs.contains(where: { matches(pinned, $0) })
                }
            case .restore(let refs):
                merge(refs)
                hiddenMedia.removeAll { hidden in
                    refs.contains(where: { matches(hidden, $0) })
                }
            case let .setPinned(ref, isPinned):
                merge([ref])
                let value = canonical(ref)
                if isPinned {
                    if !pinnedMedia.contains(where: { matches($0, value) }) {
                        pinnedMedia.append(value)
                    }
                    hiddenMedia.removeAll { matches($0, value) }
                } else {
                    pinnedMedia.removeAll { matches($0, value) }
                }
            case let .setHidden(ref, isHidden):
                merge([ref])
                let value = canonical(ref)
                if isHidden {
                    if !hiddenMedia.contains(where: { matches($0, value) }) {
                        hiddenMedia.append(value)
                    }
                    pinnedMedia.removeAll { matches($0, value) }
                } else {
                    hiddenMedia.removeAll { matches($0, value) }
                }
            case let .updateAvailability(ref, result):
                mediaRefs = updateAvailability(
                    mediaRefs,
                    matching: ref,
                    result: result
                )
                pinnedMedia = updateAvailability(
                    pinnedMedia,
                    matching: ref,
                    result: result
                )
                hiddenMedia = updateAvailability(
                    hiddenMedia,
                    matching: ref,
                    result: result
                )
            }
        }
        pinnedMedia = JournalMediaRefMerge.merge(pinnedMedia)
        hiddenMedia = JournalMediaRefMerge.merge(hiddenMedia)
    }
}
