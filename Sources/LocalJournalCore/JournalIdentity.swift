import CryptoKit
import Foundation

public enum JournalIdentityError: Error, Equatable, Sendable {
    case invalidEntryID
    case invalidDateString
    case invalidStorageBasename
    case dateAndBasenameMismatch
    case invalidRevisionDigest
    case invalidRevision
    case revisionExhausted
}

/// Logical identity for an entry. Unlike the legacy `JournalEntry.entryID`
/// string, this value is not a date or a filesystem locator and must survive a
/// move between days and collections.
public struct EntryID: Hashable, Codable, Sendable, Identifiable, CustomStringConvertible {
    public let rawValue: UUID

    public var id: UUID { rawValue }
    public var description: String { rawValue.uuidString.lowercased() }

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public init(_ string: String) throws {
        guard let value = UUID(uuidString: string) else {
            throw JournalIdentityError.invalidEntryID
        }
        self.rawValue = value
    }

    /// Produces the same logical identifier for the same legacy storage
    /// basename on every device. The entire basename participates in UUIDv5,
    /// so multiple entries on one day remain distinct.
    public static func deterministicLegacy(storageBasename: String) throws -> EntryID {
        _ = try StorageLocator(legacyStorageBasename: storageBasename)
        let normalized = storageBasename.precomposedStringWithCanonicalMapping
        var namespace = legacyNamespace.uuid
        var input = withUnsafeBytes(of: &namespace) { Data($0) }
        input.append(contentsOf: normalized.utf8)
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return EntryID(rawValue: uuid(from: bytes))
    }

    /// Resolves the identity that can be represented without v3 sidecar
    /// fields. New legacy-compatible files carry their UUID in the canonical
    /// `date-lj-UUID` basename; all historical basenames retain the stable
    /// UUIDv5 mapping above.
    public static func legacyCompatible(storageBasename: String) throws -> EntryID {
        let locator = try StorageLocator(legacyStorageBasename: storageBasename)
        let prefix = "\(locator.dateString)-lj-"
        if storageBasename.hasPrefix(prefix) {
            let suffix = String(storageBasename.dropFirst(prefix.count))
            if suffix.count == 36,
               let uuid = UUID(uuidString: suffix),
               uuid.uuidString.lowercased() == suffix.lowercased() {
                return EntryID(rawValue: uuid)
            }
        }
        return try deterministicLegacy(storageBasename: storageBasename)
    }

    /// Stable logical identity for the conflict copy owned by one durable
    /// editor recovery record. The separate UUIDv5 namespace prevents this
    /// derived identity from aliasing legacy basename identities.
    public static func recoveryConflictCopy(editorInstanceID: UUID) -> EntryID {
        let normalized = editorInstanceID.uuidString.lowercased()
        var namespace = recoveryConflictCopyNamespace.uuid
        var input = withUnsafeBytes(of: &namespace) { Data($0) }
        input.append(contentsOf: normalized.utf8)
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return EntryID(rawValue: uuid(from: bytes))
    }

    /// Stable destination for a pre-iCloud draft that encountered a text
    /// conflict after an earlier promotion generation had already committed.
    public static func firstInstallDraftConflictCopy(
        draftEntryID: EntryID
    ) -> EntryID {
        let normalized = draftEntryID.description
        var namespace = firstInstallDraftConflictCopyNamespace.uuid
        var input = withUnsafeBytes(of: &namespace) { Data($0) }
        input.append(contentsOf: normalized.utf8)
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return EntryID(rawValue: uuid(from: bytes))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    private static let legacyNamespace = UUID(
        uuidString: "1d377956-67a0-5ef3-9dbf-9f97cb6d8af4"
    )!

    private static let recoveryConflictCopyNamespace = UUID(
        uuidString: "924f6b9c-7cf4-5c62-809a-25fc1ddf1e29"
    )!

    private static let firstInstallDraftConflictCopyNamespace = UUID(
        uuidString: "b961e3d6-6b27-5fca-a877-f6527f7cbab4"
    )!

    private static func uuid(from bytes: [UInt8]) -> UUID {
        precondition(bytes.count == 16)
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            )
        )
    }
}

/// Filesystem placement for an entry. It deliberately does not determine the
/// entry's logical identity.
public struct StorageLocator: Hashable, Codable, Sendable {
    public var dateString: String
    public var storageBasename: String

    public init(dateString: String, storageBasename: String) throws {
        guard Self.isCanonicalDate(dateString) else {
            throw JournalIdentityError.invalidDateString
        }
        guard Self.isCanonicalStorageBasename(storageBasename) else {
            throw JournalIdentityError.invalidStorageBasename
        }
        guard storageBasename == dateString || storageBasename.hasPrefix("\(dateString)-") else {
            throw JournalIdentityError.dateAndBasenameMismatch
        }
        self.dateString = dateString
        self.storageBasename = storageBasename
    }

    public init(legacyStorageBasename: String) throws {
        guard legacyStorageBasename.count >= 10 else {
            throw JournalIdentityError.invalidStorageBasename
        }
        try self.init(
            dateString: String(legacyStorageBasename.prefix(10)),
            storageBasename: legacyStorageBasename
        )
    }

    public static func current(entryID: EntryID, dateString: String) throws -> StorageLocator {
        try StorageLocator(
            dateString: dateString,
            storageBasename: "\(dateString)-lj-\(entryID.description)"
        )
    }

    private enum CodingKeys: String, CodingKey {
        case dateString
        case storageBasename
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            dateString: container.decode(String.self, forKey: .dateString),
            storageBasename: container.decode(String.self, forKey: .storageBasename)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(dateString, forKey: .dateString)
        try container.encode(storageBasename, forKey: .storageBasename)
    }

    private static func isCanonicalDate(_ value: String) -> Bool {
        guard value.count == 10 else { return false }
        let characters = Array(value)
        guard characters[4] == "-", characters[7] == "-" else { return false }
        guard characters.enumerated().allSatisfy({ index, character in
            index == 4 || index == 7 || character.isNumber
        }) else { return false }
        guard let parsed = DateFormatting.day(from: value) else { return false }
        return DateFormatting.dayString(from: parsed) == value
    }

    private static func isCanonicalStorageBasename(_ value: String) -> Bool {
        guard value.count >= 10,
              !value.contains("-conflict-"),
              !value.contains("/"),
              !value.contains(":"),
              !value.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              })
        else { return false }

        if value.count == 10 { return true }
        guard value[value.index(value.startIndex, offsetBy: 10)] == "-" else {
            return false
        }
        return value.dropFirst(11).allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "-"
        }
    }
}

/// Revision persisted in both the Markdown marker and JSON sidecar.
///
/// `observedDigest` is always the digest of the user-visible Markdown body. It
/// is deliberately a different type from `Revision`, whose digest covers the
/// complete raw Markdown/sidecar pair used for compare-and-save.
public struct PersistedRevision: Hashable, Codable, Sendable {
    public var sequence: UInt64
    public var writerID: String
    public var operationID: UUID?
    public var observedDigest: String

    public init(
        sequence: UInt64,
        writerID: String,
        operationID: UUID?,
        observedDigest: String
    ) {
        self.sequence = sequence
        self.writerID = writerID
        self.operationID = operationID
        self.observedDigest = observedDigest.lowercased()
    }

    public static let legacy = PersistedRevision(
        sequence: 0,
        writerID: "legacy",
        operationID: nil,
        observedDigest: ""
    )

    public static func legacy(observedDigest: String) throws -> PersistedRevision {
        let normalizedDigest = observedDigest.lowercased()
        guard isValidDigest(normalizedDigest) else {
            throw JournalIdentityError.invalidRevisionDigest
        }
        return PersistedRevision(
            sequence: 0,
            writerID: "legacy",
            operationID: nil,
            observedDigest: normalizedDigest
        )
    }

    public var isLegacy: Bool {
        sequence == 0
            && writerID == "legacy"
            && operationID == nil
            && (observedDigest.isEmpty || Self.isValidDigest(observedDigest))
    }

    public var isVersioned: Bool {
        sequence > 0
            && !writerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && operationID != nil
            && Self.isValidDigest(observedDigest)
    }

    public func successor(
        writerID: String,
        operationID: UUID,
        observedDigest: String
    ) throws -> PersistedRevision {
        guard sequence < UInt64.max else {
            throw JournalIdentityError.revisionExhausted
        }
        let successor = PersistedRevision(
            sequence: sequence + 1,
            writerID: writerID,
            operationID: operationID,
            observedDigest: observedDigest
        )
        guard successor.isVersioned else {
            throw JournalIdentityError.invalidRevision
        }
        return successor
    }

    private enum CodingKeys: String, CodingKey {
        case sequence
        case writerID
        case operationID
        case observedDigest
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sequence: try container.decode(UInt64.self, forKey: .sequence),
            writerID: try container.decode(String.self, forKey: .writerID),
            operationID: try container.decodeIfPresent(UUID.self, forKey: .operationID),
            observedDigest: try container.decode(String.self, forKey: .observedDigest)
        )
        guard isLegacy || isVersioned else {
            throw JournalIdentityError.invalidRevision
        }
    }

    public func encode(to encoder: Encoder) throws {
        guard isLegacy || isVersioned else {
            throw JournalIdentityError.invalidRevision
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sequence, forKey: .sequence)
        try container.encode(writerID, forKey: .writerID)
        try container.encodeIfPresent(operationID, forKey: .operationID)
        try container.encode(observedDigest, forKey: .observedDigest)
    }

    private static func isValidDigest(_ value: String) -> Bool {
        value.count == 64
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}

/// Entry-scoped compare-and-save token returned by repository reads.
///
/// Its digest authenticates the complete raw Markdown/sidecar pair, not the
/// Markdown body. Requiring the logical ID and physical locator in the token
/// prevents a valid token from being replayed against another entry or an old
/// location after a move.
public struct Revision: Hashable, Codable, Sendable {
    public var entryID: EntryID
    public var locator: StorageLocator
    public var sequence: UInt64
    public var writerID: String
    public var operationID: UUID?
    public var observedDigest: String

    public init(
        entryID: EntryID,
        locator: StorageLocator,
        persistedRevision: PersistedRevision,
        observedDigest: String
    ) throws {
        let normalizedDigest = observedDigest.lowercased()
        guard Self.isValidDigest(normalizedDigest) else {
            throw JournalIdentityError.invalidRevisionDigest
        }
        self.entryID = entryID
        self.locator = locator
        self.sequence = persistedRevision.sequence
        self.writerID = persistedRevision.writerID
        self.operationID = persistedRevision.operationID
        self.observedDigest = normalizedDigest
        guard isLegacy || isVersioned else {
            throw JournalIdentityError.invalidRevision
        }
    }

    public static func legacy(
        entryID: EntryID,
        locator: StorageLocator,
        observedDigest: String
    ) throws -> Revision {
        try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: .legacy,
            observedDigest: observedDigest
        )
    }

    public var isLegacy: Bool {
        sequence == 0 && writerID == "legacy" && operationID == nil
    }

    public var isVersioned: Bool {
        sequence > 0
            && !writerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && operationID != nil
    }

    private enum CodingKeys: String, CodingKey {
        case entryID
        case locator
        case sequence
        case writerID
        case operationID
        case observedDigest
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.entryID = try container.decode(EntryID.self, forKey: .entryID)
        self.locator = try container.decode(StorageLocator.self, forKey: .locator)
        self.sequence = try container.decode(UInt64.self, forKey: .sequence)
        self.writerID = try container.decode(String.self, forKey: .writerID)
        self.operationID = try container.decodeIfPresent(UUID.self, forKey: .operationID)
        self.observedDigest = try container
            .decode(String.self, forKey: .observedDigest)
            .lowercased()
        guard Self.isValidDigest(observedDigest), isLegacy || isVersioned else {
            throw JournalIdentityError.invalidRevision
        }
    }

    public func encode(to encoder: Encoder) throws {
        guard Self.isValidDigest(observedDigest), isLegacy || isVersioned else {
            throw JournalIdentityError.invalidRevision
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entryID, forKey: .entryID)
        try container.encode(locator, forKey: .locator)
        try container.encode(sequence, forKey: .sequence)
        try container.encode(writerID, forKey: .writerID)
        try container.encodeIfPresent(operationID, forKey: .operationID)
        try container.encode(observedDigest, forKey: .observedDigest)
    }

    private static func isValidDigest(_ value: String) -> Bool {
        value.count == 64
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}

public struct VersionedEntry: Equatable, Sendable, Identifiable {
    public var id: EntryID
    public var entry: JournalEntry
    public var versionToken: JournalVersionToken
    public var locator: StorageLocator

    /// Compatibility accessor for the file-authority lane. Managed entries
    /// deliberately return nil instead of manufacturing a file-pair revision.
    public var legacyRevision: Revision? {
        versionToken.legacyRevision
    }

    /// Existing FileJournalRepository call sites remain source-compatible
    /// during the staged API transition. Managed call sites must use
    /// `versionToken`; asking a managed entry for a file revision is a
    /// programmer error rather than a digest reinterpretation.
    public var revision: Revision {
        get {
            guard let revision = versionToken.legacyRevision else {
                preconditionFailure(
                    "Managed journal entries do not carry a legacy file revision."
                )
            }
            return revision
        }
        set {
            precondition(id == newValue.entryID)
            versionToken = .legacyPair(newValue)
        }
    }

    public init(
        id: EntryID,
        entry: JournalEntry,
        revision: Revision,
        locator: StorageLocator
    ) {
        precondition(id == revision.entryID)
        self.id = id
        self.entry = entry
        self.versionToken = .legacyPair(revision)
        self.locator = locator
    }

    public init(
        id: EntryID,
        entry: JournalEntry,
        versionToken: JournalVersionToken,
        locator: StorageLocator
    ) {
        precondition(id == versionToken.entryID)
        self.id = id
        self.entry = entry
        self.versionToken = versionToken
        self.locator = locator
    }
}

public extension JournalSidecar {
    func resolvedLogicalEntryID(for locator: StorageLocator) throws -> EntryID {
        if let logicalEntryID {
            return logicalEntryID
        }
        return try EntryID.legacyCompatible(storageBasename: locator.storageBasename)
    }
}
