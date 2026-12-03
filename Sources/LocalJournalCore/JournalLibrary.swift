import Foundation

/// One journal ("notebook") inside the journal folder (issue #8). Journals are
/// containers for entries; they live in `journals.json` beside the entry files
/// so entry Markdown/JSON bytes never change and older builds keep working.
public struct JournalBook: Codable, Hashable, Identifiable, Sendable {
    public static let defaultID = "default"

    public var id: String
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    /// Set when the journal is deleted. Kept as a tombstone so a stale copy
    /// from another device cannot bring the journal back during a merge.
    public var deletedAt: Date?

    public init(
        id: String,
        name: String,
        createdAt: Date,
        updatedAt: Date,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    public var isDefault: Bool { id == Self.defaultID }
    public var isDeleted: Bool { deletedAt != nil }
}

/// Which journal an entry belongs to, keyed by the entry's logical identity.
public struct JournalMembership: Codable, Hashable, Sendable {
    public var journalID: String
    public var updatedAt: Date

    public init(journalID: String, updatedAt: Date) {
        self.journalID = journalID
        self.updatedAt = updatedAt
    }
}

/// What the list, calendar, media, map, search, and On This Day show.
public enum JournalScope: Hashable, Sendable {
    case all
    case journal(String)

    public var storageValue: String {
        switch self {
        case .all: return "all"
        case let .journal(id): return "journal:\(id)"
        }
    }

    public init(storageValue: String?) {
        guard let storageValue, storageValue.hasPrefix("journal:") else {
            self = .all
            return
        }
        self = .journal(String(storageValue.dropFirst("journal:".count)))
    }
}

/// A journal choice this device made while the journal folder could not be
/// written, kept on this device until it reaches journals.json.
public struct JournalPendingAssignment: Codable, Hashable, Sendable {
    public var membershipKey: String
    public var journalID: String
    /// When the user chose; `.distantPast` for a choice saved before times
    /// were recorded, so it only fills a membership nobody has set.
    public var chosenAt: Date
    /// The journal folder the choice was made in (nil when unknown).
    public var rootScope: String?

    public init(
        membershipKey: String,
        journalID: String,
        chosenAt: Date,
        rootScope: String?
    ) {
        self.membershipKey = membershipKey
        self.journalID = journalID
        self.chosenAt = chosenAt
        self.rootScope = rootScope
    }

    /// A choice made in one journal folder never applies to another.
    public func applies(toRootScope scope: String) -> Bool {
        rootScope == nil || rootScope == scope
    }
}

public enum JournalLibraryError: Error, Equatable, Sendable {
    case emptyName
    case unknownJournal
    case cannotDeleteDefaultJournal
    case unsupportedSchema(Int)
}

public struct JournalLibrary: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let defaultJournalName = "Journal"

    public var schemaVersion: Int
    /// Every journal ever created here, including tombstones. The default
    /// journal is implicit until it is renamed.
    public var journals: [JournalBook]
    public var memberships: [String: JournalMembership]

    public init(
        schemaVersion: Int = JournalLibrary.currentSchemaVersion,
        journals: [JournalBook] = [],
        memberships: [String: JournalMembership] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.journals = journals
        self.memberships = memberships
    }

    public static let empty = JournalLibrary()

    /// The default journal, then the rest in creation order.
    public var activeJournals: [JournalBook] {
        let stored = journals.filter { !$0.isDeleted }
        let defaultJournal = stored.first(where: \.isDefault) ?? JournalBook(
            id: JournalBook.defaultID,
            name: Self.defaultJournalName,
            createdAt: .distantPast,
            updatedAt: .distantPast
        )
        let others = stored
            .filter { !$0.isDefault }
            .sorted { lhs, rhs in
                lhs.createdAt == rhs.createdAt
                    ? lhs.id < rhs.id
                    : lhs.createdAt < rhs.createdAt
            }
        return [defaultJournal] + others
    }

    public var hasMultipleJournals: Bool { activeJournals.count > 1 }

    public func journal(id: String) -> JournalBook? {
        activeJournals.first { $0.id == id }
    }

    /// The journal an entry is shown in. Entries without a membership, or
    /// whose journal was deleted, belong to the default journal.
    public func journalID(forMembershipKey key: String) -> String {
        guard let journalID = memberships[key]?.journalID,
              journal(id: journalID) != nil
        else { return JournalBook.defaultID }
        return journalID
    }

    public func includes(membershipKey key: String, in scope: JournalScope) -> Bool {
        switch scope {
        case .all:
            return true
        case let .journal(id):
            return journalID(forMembershipKey: key) == id
        }
    }

    /// The key an entry is filed under. Build 81 filed a schema-v2 entry
    /// under its storage basename, but every writer upgrades that entry to
    /// v3 under `EntryID.legacyCompatible(storageBasename:)`, so a basename
    /// key maps to that logical ID and the entry keeps its journal across
    /// the upgrade. Logical IDs are returned unchanged.
    public static func normalizedMembershipKey(_ key: String) -> String {
        guard let logicalID = try? EntryID.legacyCompatible(storageBasename: key)
        else { return key }
        return logicalID.description
    }

    /// Re-files basename-keyed memberships under their logical ID (the newer
    /// membership wins when both exist). The basename key stays so builds
    /// that still look it up keep working.
    public func normalizingLegacyMembershipKeys() -> JournalLibrary {
        var normalized = self
        for (key, membership) in memberships {
            let logicalKey = Self.normalizedMembershipKey(key)
            guard logicalKey != key else { continue }
            if let existing = normalized.memberships[logicalKey],
               existing.updatedAt >= membership.updatedAt {
                continue
            }
            normalized.memberships[logicalKey] = membership
        }
        return normalized
    }

    /// A scope that no longer names a live journal falls back to all journals.
    public func validated(_ scope: JournalScope) -> JournalScope {
        if case let .journal(id) = scope, journal(id: id) == nil {
            return .all
        }
        return scope
    }

    // MARK: Mutations

    @discardableResult
    public mutating func createJournal(
        named name: String,
        id: String = UUID().uuidString.lowercased(),
        now: Date = Date()
    ) throws -> JournalBook {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JournalLibraryError.emptyName }
        let journal = JournalBook(id: id, name: trimmed, createdAt: now, updatedAt: now)
        journals.append(journal)
        return journal
    }

    public mutating func renameJournal(id: String, to name: String, now: Date = Date()) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JournalLibraryError.emptyName }
        guard let current = journal(id: id) else { throw JournalLibraryError.unknownJournal }
        var renamed = current
        renamed.name = trimmed
        renamed.updatedAt = now
        if let index = journals.firstIndex(where: { $0.id == id }) {
            journals[index] = renamed
        } else {
            // The implicit default journal becomes explicit on its first rename.
            renamed.createdAt = now
            journals.append(renamed)
        }
    }

    /// Tombstones the journal and returns the membership keys of the entries
    /// that were in it, so the caller can move those entries to Trash.
    @discardableResult
    public mutating func deleteJournal(id: String, now: Date = Date()) throws -> [String] {
        guard id != JournalBook.defaultID else {
            throw JournalLibraryError.cannotDeleteDefaultJournal
        }
        guard let index = journals.firstIndex(where: { $0.id == id && !$0.isDeleted }) else {
            throw JournalLibraryError.unknownJournal
        }
        journals[index].deletedAt = now
        journals[index].updatedAt = now
        return memberships
            .filter { $0.value.journalID == id }
            .map(\.key)
            .sorted()
    }

    public mutating func assign(
        membershipKey key: String,
        toJournal journalID: String,
        now: Date = Date()
    ) throws {
        guard journal(id: journalID) != nil else { throw JournalLibraryError.unknownJournal }
        memberships[Self.normalizedMembershipKey(key)] = JournalMembership(
            journalID: journalID,
            updatedAt: now
        )
    }

    /// Applies a choice made while the journal could not be written, stamped
    /// with when it was made. A membership updated later, on any device,
    /// wins: re-stamping the old choice with the flush time would undo it.
    public mutating func applyPendingAssignment(
        _ pending: JournalPendingAssignment
    ) throws {
        guard journal(id: pending.journalID) != nil else {
            throw JournalLibraryError.unknownJournal
        }
        let key = Self.normalizedMembershipKey(pending.membershipKey)
        if let existing = memberships[key], existing.updatedAt >= pending.chosenAt {
            return
        }
        memberships[key] = JournalMembership(
            journalID: pending.journalID,
            updatedAt: pending.chosenAt
        )
    }

    // MARK: Merge

    /// Combines two copies of the library (for example this device's copy and
    /// one iCloud just delivered). Each journal and each membership keeps its
    /// most recently updated version; a deletion wins over an older edit.
    public func merged(with other: JournalLibrary) -> JournalLibrary {
        var journalsByID: [String: JournalBook] = [:]
        for journal in journals + other.journals {
            guard let existing = journalsByID[journal.id] else {
                journalsByID[journal.id] = journal
                continue
            }
            if journal.updatedAt > existing.updatedAt
                || (journal.updatedAt == existing.updatedAt && journal.isDeleted) {
                journalsByID[journal.id] = journal
            }
        }
        var mergedMemberships = memberships
        for (key, membership) in other.memberships {
            if let existing = mergedMemberships[key], existing.updatedAt >= membership.updatedAt {
                continue
            }
            mergedMemberships[key] = membership
        }
        return JournalLibrary(
            schemaVersion: max(schemaVersion, other.schemaVersion),
            journals: journalsByID.values.sorted { $0.id < $1.id },
            memberships: mergedMemberships
        )
    }
}

extension JournalEntry {
    /// The stable key for journal membership: the logical entry ID survives
    /// date moves and draft promotion. A schema-v2 entry has no stored
    /// logical ID, so it uses the one its first v3 rewrite will store;
    /// keying it by storage ID made it leave its journal on that rewrite.
    public var journalMembershipKey: String {
        sidecar.logicalEntryID?.description
            ?? JournalLibrary.normalizedMembershipKey(id)
    }
}
