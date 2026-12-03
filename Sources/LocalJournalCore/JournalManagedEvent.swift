import CryptoKit
import Foundation

public enum JournalManagedEventError: Error, Equatable, Sendable {
    case unsupportedSchema
    case invalidCanonicalEncoding
    case oversizedPayload
    case invalidDigest
    case invalidNamespace
    case invalidParents
    case invalidOperationMembership
    case invalidWriterEvidence
    case invalidMigrationEvidence
    case invalidPayload
    case selfHashMismatch
    case eventHashCollision
    case operationPayloadMismatch
    case missingParent
    case crossEntryParent
    case cycle
}

public enum JournalManagedMigrationRole: String, Codable, Sendable {
    case visibleRoot
    case draftBaseAnchor
}

public struct JournalManagedWriterV1: Codable, Equatable, Sendable {
    public let managedLineageID: String
    public let managedLineageGeneration: UInt64
    public let installationIdentityDigest: String
    public let appBuild: Int
    public let managedProtocolVersion: Int

    public init(
        managedLineageID: String,
        managedLineageGeneration: UInt64,
        installationIdentityDigest: String,
        appBuild: Int,
        managedProtocolVersion: Int
    ) {
        self.managedLineageID = managedLineageID.lowercased()
        self.managedLineageGeneration = managedLineageGeneration
        self.installationIdentityDigest = installationIdentityDigest.lowercased()
        self.appBuild = appBuild
        self.managedProtocolVersion = managedProtocolVersion
    }

    fileprivate func validate() throws {
        guard JournalManagedCanonicalCodec.isDigest(managedLineageID),
              managedLineageGeneration > 0,
              JournalManagedCanonicalCodec.isDigest(
                installationIdentityDigest
              ),
              appBuild > 0,
              managedProtocolVersion > 0 else {
            throw JournalManagedEventError.invalidWriterEvidence
        }
    }
}

public struct JournalManagedMigrationWriterV1: Codable, Equatable, Sendable {
    public let managedLineageID: String
    public let migrationEpochDigest: String
    public let migrationManifestDigest: String
    public let sourceProtocolVersion: Int

    public init(
        managedLineageID: String,
        migrationEpochDigest: String,
        migrationManifestDigest: String,
        sourceProtocolVersion: Int
    ) {
        self.managedLineageID = managedLineageID.lowercased()
        self.migrationEpochDigest = migrationEpochDigest.lowercased()
        self.migrationManifestDigest = migrationManifestDigest.lowercased()
        self.sourceProtocolVersion = sourceProtocolVersion
    }

    fileprivate func validate() throws {
        guard JournalManagedCanonicalCodec.isDigest(managedLineageID),
              JournalManagedCanonicalCodec.isDigest(migrationEpochDigest),
              JournalManagedCanonicalCodec.isDigest(migrationManifestDigest),
              sourceProtocolVersion > 0 else {
            throw JournalManagedEventError.invalidWriterEvidence
        }
    }
}

public enum JournalManagedWriterEvidence: Equatable, Sendable {
    case managedWriter(JournalManagedWriterV1)
    case deterministicMigration(JournalManagedMigrationWriterV1)

    fileprivate enum Kind: String, Codable {
        case managedWriter
        case deterministicMigration
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case managedWriter
        case deterministicMigration
    }

    fileprivate func validate() throws {
        switch self {
        case .managedWriter(let evidence):
            try evidence.validate()
        case .deterministicMigration(let evidence):
            try evidence.validate()
        }
    }
}

extension JournalManagedWriterEvidence: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .managedWriter:
            guard !container.contains(.deterministicMigration) else {
                throw JournalManagedEventError.invalidWriterEvidence
            }
            self = .managedWriter(
                try container.decode(
                    JournalManagedWriterV1.self,
                    forKey: .managedWriter
                )
            )
        case .deterministicMigration:
            guard !container.contains(.managedWriter) else {
                throw JournalManagedEventError.invalidWriterEvidence
            }
            self = .deterministicMigration(
                try container.decode(
                    JournalManagedMigrationWriterV1.self,
                    forKey: .deterministicMigration
                )
            )
        }
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .managedWriter(let evidence):
            try container.encode(Kind.managedWriter, forKey: .kind)
            try container.encode(evidence, forKey: .managedWriter)
        case .deterministicMigration(let evidence):
            try container.encode(
                Kind.deterministicMigration,
                forKey: .kind
            )
            try container.encode(evidence, forKey: .deterministicMigration)
        }
    }
}

public enum JournalManagedCreatedAtProvenance: String, Codable, Sendable {
    case nativeManagedCreate
    case protectedDraftOrigin
    case verifiedLegacyRootCreate
    case unknown
}

public struct JournalManagedSnapshotV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumTitleBytes = 64 * 1024
    public static let maximumBodyBytes = 2 * 1024 * 1024
    public static let maximumMediaReferenceCount = 20_000

    public let schemaVersion: Int
    public let journalDay: String
    public let title: String
    public let body: String
    public let isStarred: Bool
    public let isTrashed: Bool
    public let createdAtMilliseconds: Int64?
    public let createdAtProvenance: JournalManagedCreatedAtProvenance
    public let updatedAtMilliseconds: Int64
    public let portableMediaReferences: [JournalPortableMediaReference]
    public let pinnedPortableMediaIDs: [JournalPortableMediaID]
    public let hiddenPortableMediaIDs: [JournalPortableMediaID]

    public init(
        journalDay: String,
        title: String,
        body: String,
        isStarred: Bool,
        isTrashed: Bool,
        createdAtMilliseconds: Int64?,
        createdAtProvenance: JournalManagedCreatedAtProvenance,
        updatedAtMilliseconds: Int64,
        portableMediaReferences: [JournalPortableMediaReference],
        pinnedPortableMediaIDs: [JournalPortableMediaID],
        hiddenPortableMediaIDs: [JournalPortableMediaID]
    ) throws {
        let references = portableMediaReferences.sorted {
            $0.portableMediaID < $1.portableMediaID
        }
        let pinned = Array(Set(pinnedPortableMediaIDs)).sorted()
        let hidden = Array(Set(hiddenPortableMediaIDs)).sorted()
        guard Set(references.map(\.portableMediaID)).count
                == references.count else {
            throw JournalManagedEventError.invalidPayload
        }
        self.schemaVersion = Self.currentSchemaVersion
        self.journalDay = journalDay
        self.title = title
        self.body = body
        self.isStarred = isStarred
        self.isTrashed = isTrashed
        self.createdAtMilliseconds = createdAtMilliseconds
        self.createdAtProvenance = createdAtProvenance
        self.updatedAtMilliseconds = updatedAtMilliseconds
        self.portableMediaReferences = references
        self.pinnedPortableMediaIDs = pinned
        self.hiddenPortableMediaIDs = hidden
        try validate()
    }

    public func validate() throws {
        let allIDs = Set(portableMediaReferences.map(\.portableMediaID))
        let pinnedIDs = Set(pinnedPortableMediaIDs)
        let hiddenIDs = Set(hiddenPortableMediaIDs)
        guard schemaVersion == Self.currentSchemaVersion,
              Self.isCanonicalDay(journalDay),
              title.utf8.count <= Self.maximumTitleBytes,
              body.utf8.count <= Self.maximumBodyBytes,
              updatedAtMilliseconds >= 0,
              portableMediaReferences.count
                <= Self.maximumMediaReferenceCount,
              portableMediaReferences == portableMediaReferences.sorted(by: {
                $0.portableMediaID < $1.portableMediaID
              }),
              allIDs.count == portableMediaReferences.count,
              pinnedPortableMediaIDs == pinnedPortableMediaIDs.sorted(),
              hiddenPortableMediaIDs == hiddenPortableMediaIDs.sorted(),
              pinnedIDs.count == pinnedPortableMediaIDs.count,
              hiddenIDs.count == hiddenPortableMediaIDs.count,
              pinnedIDs.isSubset(of: allIDs),
              hiddenIDs.isSubset(of: allIDs),
              pinnedIDs.isDisjoint(with: hiddenIDs),
              portableMediaReferences.allSatisfy({
                (try? $0.validate()) != nil
              }) else {
            throw JournalManagedEventError.invalidPayload
        }
        switch createdAtProvenance {
        case .unknown:
            guard createdAtMilliseconds == nil else {
                throw JournalManagedEventError.invalidPayload
            }
        case .nativeManagedCreate,
             .protectedDraftOrigin,
             .verifiedLegacyRootCreate:
            guard let createdAtMilliseconds,
                  createdAtMilliseconds >= 0 else {
                throw JournalManagedEventError.invalidPayload
            }
        }
    }

    private static func isCanonicalDay(_ value: String) -> Bool {
        guard value.utf8.count == 10 else { return false }
        let scalars = Array(value.unicodeScalars)
        guard scalars.count == 10, scalars[4] == "-", scalars[7] == "-",
              scalars.enumerated().allSatisfy({ index, scalar in
                index == 4 || index == 7
                    || CharacterSet.decimalDigits.contains(scalar)
              }),
              let date = DateFormatting.day(from: value) else { return false }
        return DateFormatting.dayString(from: date) == value
    }
}

public enum JournalManagedDeletionSemantic: String, Codable, Sendable {
    case trash
    case permanent
}

public struct JournalManagedTombstoneV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let entryID: EntryID
    public let deletionSemantic: JournalManagedDeletionSemantic

    public init(
        entryID: EntryID,
        deletionSemantic: JournalManagedDeletionSemantic
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.entryID = entryID
        self.deletionSemantic = deletionSemantic
    }

    fileprivate func validate(for expectedEntryID: EntryID) throws {
        guard schemaVersion == Self.currentSchemaVersion,
              entryID == expectedEntryID else {
            throw JournalManagedEventError.invalidPayload
        }
    }
}

public enum JournalManagedPayloadV1: Equatable, Sendable {
    case snapshot(JournalManagedSnapshotV1)
    case tombstone(JournalManagedTombstoneV1)

    fileprivate enum Kind: String, Codable {
        case snapshot
        case tombstone
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case snapshot
        case tombstone
    }
}

extension JournalManagedPayloadV1: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .snapshot:
            guard !container.contains(.tombstone) else {
                throw JournalManagedEventError.invalidPayload
            }
            self = .snapshot(
                try container.decode(
                    JournalManagedSnapshotV1.self,
                    forKey: .snapshot
                )
            )
        case .tombstone:
            guard !container.contains(.snapshot) else {
                throw JournalManagedEventError.invalidPayload
            }
            self = .tombstone(
                try container.decode(
                    JournalManagedTombstoneV1.self,
                    forKey: .tombstone
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .snapshot(let snapshot):
            try container.encode(Kind.snapshot, forKey: .kind)
            try container.encode(snapshot, forKey: .snapshot)
        case .tombstone(let tombstone):
            try container.encode(Kind.tombstone, forKey: .kind)
            try container.encode(tombstone, forKey: .tombstone)
        }
    }
}

/// Canonical, portable event for Managed Journal Mode. It deliberately has no
/// StorageLocator, file-pair Revision, device media binding, or CloudKit type.
public struct JournalManagedEventV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumCanonicalBytes = 4 * 1024 * 1024
    public static let maximumParentCount = 4_096
    public static let maximumOperationMemberCount = 10_000

    public let schemaVersion: Int
    public let selfHash: String
    public let journalNamespaceID: String
    public let entryID: EntryID
    public let operationID: UUID
    public let semanticCommandDigest: String
    public let parentEventHashes: [String]
    public let operationEntryIDs: [EntryID]?
    public let writerEvidence: JournalManagedWriterEvidence
    public let legacySourceDigest: String?
    public let migrationRole: JournalManagedMigrationRole?
    public let payload: JournalManagedPayloadV1

    public static func snapshot(
        journalNamespaceID: String,
        entryID: EntryID,
        operationID: UUID,
        semanticCommandDigest: String,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]? = nil,
        writerEvidence: JournalManagedWriterEvidence,
        legacySourceDigest: String? = nil,
        migrationRole: JournalManagedMigrationRole? = nil,
        snapshot: JournalManagedSnapshotV1
    ) throws -> Self {
        try make(
            journalNamespaceID: journalNamespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            parentEventHashes: parentEventHashes,
            operationEntryIDs: operationEntryIDs,
            writerEvidence: writerEvidence,
            legacySourceDigest: legacySourceDigest,
            migrationRole: migrationRole,
            payload: .snapshot(snapshot)
        )
    }

    public static func tombstone(
        journalNamespaceID: String,
        entryID: EntryID,
        operationID: UUID,
        semanticCommandDigest: String,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]? = nil,
        writerEvidence: JournalManagedWriterEvidence,
        legacySourceDigest: String? = nil,
        migrationRole: JournalManagedMigrationRole? = nil,
        deletionSemantic: JournalManagedDeletionSemantic
    ) throws -> Self {
        try make(
            journalNamespaceID: journalNamespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            parentEventHashes: parentEventHashes,
            operationEntryIDs: operationEntryIDs,
            writerEvidence: writerEvidence,
            legacySourceDigest: legacySourceDigest,
            migrationRole: migrationRole,
            payload: .tombstone(
                JournalManagedTombstoneV1(
                    entryID: entryID,
                    deletionSemantic: deletionSemantic
                )
            )
        )
    }

    public func canonicalJSONData() throws -> Data {
        try validate()
        let data = try JournalManagedCanonicalCodec.encode(self)
        guard data.count <= Self.maximumCanonicalBytes else {
            throw JournalManagedEventError.oversizedPayload
        }
        return data
    }

    public static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= maximumCanonicalBytes else {
            throw JournalManagedEventError.oversizedPayload
        }
        let decoded: Self
        do {
            decoded = try JSONDecoder().decode(Self.self, from: data)
        } catch let error as JournalManagedEventError {
            throw error
        } catch {
            throw JournalManagedEventError.invalidCanonicalEncoding
        }
        try decoded.validate()
        guard try JournalManagedCanonicalCodec.encode(decoded) == data else {
            throw JournalManagedEventError.invalidCanonicalEncoding
        }
        return decoded
    }

    public func recomputedSelfHash() throws -> String {
        JournalManagedCanonicalCodec.digest(
            domain: "LocalJournal.ManagedEvent.v1",
            data: try JournalManagedCanonicalCodec.encode(HashMaterial(self))
        )
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalManagedEventError.unsupportedSchema
        }
        guard JournalManagedCanonicalCodec.isDigest(journalNamespaceID) else {
            throw JournalManagedEventError.invalidNamespace
        }
        guard JournalManagedCanonicalCodec.isDigest(semanticCommandDigest),
              JournalManagedCanonicalCodec.isDigest(selfHash) else {
            throw JournalManagedEventError.invalidDigest
        }
        guard parentEventHashes.count <= Self.maximumParentCount,
              parentEventHashes == parentEventHashes.sorted(),
              Set(parentEventHashes).count == parentEventHashes.count,
              parentEventHashes.allSatisfy(
                JournalManagedCanonicalCodec.isDigest
              ),
              !parentEventHashes.contains(selfHash) else {
            throw JournalManagedEventError.invalidParents
        }
        if let operationEntryIDs {
            guard operationEntryIDs.count > 1,
                  operationEntryIDs.count <= Self.maximumOperationMemberCount,
                  operationEntryIDs == operationEntryIDs.sorted(by: {
                    $0.description < $1.description
                  }),
                  Set(operationEntryIDs).count == operationEntryIDs.count,
                  operationEntryIDs.contains(entryID) else {
                throw JournalManagedEventError.invalidOperationMembership
            }
        }
        try writerEvidence.validate()
        switch writerEvidence {
        case .managedWriter:
            guard legacySourceDigest == nil, migrationRole == nil else {
                throw JournalManagedEventError.invalidMigrationEvidence
            }
        case .deterministicMigration:
            guard let legacySourceDigest,
                  JournalManagedCanonicalCodec.isDigest(legacySourceDigest),
                  migrationRole != nil,
                  parentEventHashes.isEmpty else {
                throw JournalManagedEventError.invalidMigrationEvidence
            }
        }
        switch payload {
        case .snapshot(let snapshot):
            try snapshot.validate()
        case .tombstone(let tombstone):
            try tombstone.validate(for: entryID)
            if migrationRole == .draftBaseAnchor {
                throw JournalManagedEventError.invalidMigrationEvidence
            }
        }
        guard try recomputedSelfHash() == selfHash else {
            throw JournalManagedEventError.selfHashMismatch
        }
    }

    private static func make(
        journalNamespaceID: String,
        entryID: EntryID,
        operationID: UUID,
        semanticCommandDigest: String,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]?,
        writerEvidence: JournalManagedWriterEvidence,
        legacySourceDigest: String?,
        migrationRole: JournalManagedMigrationRole?,
        payload: JournalManagedPayloadV1
    ) throws -> Self {
        let parents = Array(Set(parentEventHashes.map { $0.lowercased() }))
            .sorted()
        let normalizedMembers: [EntryID]? = try operationEntryIDs.map {
            let values = Array(Set($0)).sorted {
                $0.description < $1.description
            }
            guard values.count > 1, values.contains(entryID) else {
                throw JournalManagedEventError.invalidOperationMembership
            }
            return values
        }
        var event = Self(
            schemaVersion: currentSchemaVersion,
            selfHash: String(repeating: "0", count: 64),
            journalNamespaceID: journalNamespaceID.lowercased(),
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest.lowercased(),
            parentEventHashes: parents,
            operationEntryIDs: normalizedMembers,
            writerEvidence: writerEvidence,
            legacySourceDigest: legacySourceDigest?.lowercased(),
            migrationRole: migrationRole,
            payload: payload
        )
        event = Self(
            schemaVersion: event.schemaVersion,
            selfHash: try event.recomputedSelfHash(),
            journalNamespaceID: event.journalNamespaceID,
            entryID: event.entryID,
            operationID: event.operationID,
            semanticCommandDigest: event.semanticCommandDigest,
            parentEventHashes: event.parentEventHashes,
            operationEntryIDs: event.operationEntryIDs,
            writerEvidence: event.writerEvidence,
            legacySourceDigest: event.legacySourceDigest,
            migrationRole: event.migrationRole,
            payload: event.payload
        )
        try event.validate()
        return event
    }

    private init(
        schemaVersion: Int,
        selfHash: String,
        journalNamespaceID: String,
        entryID: EntryID,
        operationID: UUID,
        semanticCommandDigest: String,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]?,
        writerEvidence: JournalManagedWriterEvidence,
        legacySourceDigest: String?,
        migrationRole: JournalManagedMigrationRole?,
        payload: JournalManagedPayloadV1
    ) {
        self.schemaVersion = schemaVersion
        self.selfHash = selfHash
        self.journalNamespaceID = journalNamespaceID
        self.entryID = entryID
        self.operationID = operationID
        self.semanticCommandDigest = semanticCommandDigest
        self.parentEventHashes = parentEventHashes
        self.operationEntryIDs = operationEntryIDs
        self.writerEvidence = writerEvidence
        self.legacySourceDigest = legacySourceDigest
        self.migrationRole = migrationRole
        self.payload = payload
    }

    private struct HashMaterial: Codable {
        let schemaVersion: Int
        let journalNamespaceID: String
        let entryID: EntryID
        let operationID: UUID
        let semanticCommandDigest: String
        let parentEventHashes: [String]
        let operationEntryIDs: [EntryID]?
        let writerEvidence: JournalManagedWriterEvidence
        let legacySourceDigest: String?
        let migrationRole: JournalManagedMigrationRole?
        let payload: JournalManagedPayloadV1

        init(_ event: JournalManagedEventV1) {
            schemaVersion = event.schemaVersion
            journalNamespaceID = event.journalNamespaceID
            entryID = event.entryID
            operationID = event.operationID
            semanticCommandDigest = event.semanticCommandDigest
            parentEventHashes = event.parentEventHashes
            operationEntryIDs = event.operationEntryIDs
            writerEvidence = event.writerEvidence
            legacySourceDigest = event.legacySourceDigest
            migrationRole = event.migrationRole
            payload = event.payload
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case selfHash
        case journalNamespaceID
        case entryID
        case operationID
        case semanticCommandDigest
        case parentEventHashes
        case operationEntryIDs
        case writerEvidence
        case legacySourceDigest
        case migrationRole
        case payload
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            schemaVersion: try container.decode(Int.self, forKey: .schemaVersion),
            selfHash: try container.decode(String.self, forKey: .selfHash).lowercased(),
            journalNamespaceID: try container.decode(
                String.self,
                forKey: .journalNamespaceID
            ).lowercased(),
            entryID: try container.decode(EntryID.self, forKey: .entryID),
            operationID: try container.decode(UUID.self, forKey: .operationID),
            semanticCommandDigest: try container.decode(
                String.self,
                forKey: .semanticCommandDigest
            ).lowercased(),
            parentEventHashes: try container.decode(
                [String].self,
                forKey: .parentEventHashes
            ).map { $0.lowercased() },
            operationEntryIDs: try container.decodeIfPresent(
                [EntryID].self,
                forKey: .operationEntryIDs
            ),
            writerEvidence: try container.decode(
                JournalManagedWriterEvidence.self,
                forKey: .writerEvidence
            ),
            legacySourceDigest: try container.decodeIfPresent(
                String.self,
                forKey: .legacySourceDigest
            )?.lowercased(),
            migrationRole: try container.decodeIfPresent(
                JournalManagedMigrationRole.self,
                forKey: .migrationRole
            ),
            payload: try container.decode(
                JournalManagedPayloadV1.self,
                forKey: .payload
            )
        )
        try validate()
    }
}

public struct JournalManagedHead: Equatable, Sendable {
    public let entryID: EntryID
    public let eventHash: String
    public let event: JournalManagedEventV1
}

public struct JournalManagedConflict: Equatable, Sendable {
    public let entryID: EntryID
    public let headEventHashes: [String]
}

public struct JournalManagedGraphSnapshot: Equatable, Sendable {
    public let events: [JournalManagedEventV1]
    public let heads: [JournalManagedHead]
    public let conflicts: [JournalManagedConflict]
    public let incompleteOperationIDs: [UUID]
}

/// Pure reducer over a complete supplied event set. Input order never affects
/// output order, visible heads, conflicts, or incomplete-operation suppression.
public enum JournalManagedEventGraph {
    public static func reduce(
        _ input: [JournalManagedEventV1]
    ) throws -> JournalManagedGraphSnapshot {
        var eventsByHash: [String: JournalManagedEventV1] = [:]
        var hashByOperationEntry: [UUID: [EntryID: String]] = [:]
        for event in input {
            try event.validate()
            if let existing = eventsByHash[event.selfHash], existing != event {
                throw JournalManagedEventError.eventHashCollision
            }
            if let existing = hashByOperationEntry[event.operationID]?[event.entryID],
               existing != event.selfHash {
                throw JournalManagedEventError.operationPayloadMismatch
            }
            eventsByHash[event.selfHash] = event
            hashByOperationEntry[event.operationID, default: [:]][event.entryID]
                = event.selfHash
        }
        guard Set(eventsByHash.values.map(\.journalNamespaceID)).count <= 1 else {
            throw JournalManagedEventError.invalidNamespace
        }

        var childrenByHash: [String: [String]] = [:]
        var indegree: [String: Int] = [:]
        for event in eventsByHash.values {
            indegree[event.selfHash] = event.parentEventHashes.count
            for parentHash in event.parentEventHashes {
                guard let parent = eventsByHash[parentHash] else {
                    throw JournalManagedEventError.missingParent
                }
                guard parent.entryID == event.entryID else {
                    throw JournalManagedEventError.crossEntryParent
                }
                childrenByHash[parentHash, default: []].append(event.selfHash)
            }
        }
        try validateAcyclic(
            eventsByHash: eventsByHash,
            childrenByHash: childrenByHash,
            indegree: indegree
        )

        let byOperation = Dictionary(
            grouping: eventsByHash.values,
            by: \.operationID
        )
        var incomplete = Set<UUID>()
        for (operationID, operationEvents) in byOperation {
            let memberships = operationEvents.map {
                $0.operationEntryIDs ?? [$0.entryID]
            }
            guard let declared = memberships.first,
                  memberships.allSatisfy({ $0 == declared }),
                  Set(operationEvents.map(\.semanticCommandDigest)).count == 1,
                  Set(operationEvents.map(\.journalNamespaceID)).count == 1 else {
                throw JournalManagedEventError.operationPayloadMismatch
            }
            let expected = Set(declared)
            let actual = Set(operationEvents.map(\.entryID))
            guard actual.isSubset(of: expected) else {
                throw JournalManagedEventError.operationPayloadMismatch
            }
            if actual != expected {
                incomplete.insert(operationID)
            }
        }

        var changed = true
        while changed {
            changed = false
            for (operationID, operationEvents) in byOperation
                where !incomplete.contains(operationID) {
                let dependsOnIncomplete = operationEvents.contains { event in
                    event.parentEventHashes.contains { parentHash in
                        guard let parent = eventsByHash[parentHash] else {
                            return false
                        }
                        return incomplete.contains(parent.operationID)
                    }
                }
                if dependsOnIncomplete {
                    incomplete.insert(operationID)
                    changed = true
                }
            }
        }

        let eligible = eventsByHash.values.filter {
            !incomplete.contains($0.operationID)
        }
        let referencedHashes = Set(eligible.flatMap(\.parentEventHashes))
        let headEvents = eligible.filter { event in
            !referencedHashes.contains(event.selfHash)
                && event.migrationRole != .draftBaseAnchor
        }.sorted(by: eventSort)
        let heads = headEvents.map {
            JournalManagedHead(
                entryID: $0.entryID,
                eventHash: $0.selfHash,
                event: $0
            )
        }
        let conflicts = Dictionary(grouping: heads, by: \.entryID)
            .filter { $0.value.count > 1 }
            .map { entryID, values in
                JournalManagedConflict(
                    entryID: entryID,
                    headEventHashes: values.map(\.eventHash).sorted()
                )
            }
            .sorted { $0.entryID.description < $1.entryID.description }
        return JournalManagedGraphSnapshot(
            events: eventsByHash.values.sorted(by: eventSort),
            heads: heads,
            conflicts: conflicts,
            incompleteOperationIDs: incomplete.sorted {
                $0.uuidString < $1.uuidString
            }
        )
    }

    private static func validateAcyclic(
        eventsByHash: [String: JournalManagedEventV1],
        childrenByHash: [String: [String]],
        indegree initialIndegree: [String: Int]
    ) throws {
        var indegree = initialIndegree
        var queue = indegree.filter { $0.value == 0 }.map(\.key).sorted()
        var cursor = 0
        var visited = 0
        while cursor < queue.count {
            let hash = queue[cursor]
            cursor += 1
            visited += 1
            for childHash in childrenByHash[hash, default: []].sorted() {
                guard let value = indegree[childHash], value > 0 else {
                    throw JournalManagedEventError.cycle
                }
                indegree[childHash] = value - 1
                if value == 1 { queue.append(childHash) }
            }
        }
        guard visited == eventsByHash.count else {
            throw JournalManagedEventError.cycle
        }
    }

    private static func eventSort(
        _ lhs: JournalManagedEventV1,
        _ rhs: JournalManagedEventV1
    ) -> Bool {
        if lhs.entryID.description != rhs.entryID.description {
            return lhs.entryID.description < rhs.entryID.description
        }
        if lhs.operationID.uuidString != rhs.operationID.uuidString {
            return lhs.operationID.uuidString < rhs.operationID.uuidString
        }
        return lhs.selfHash < rhs.selfHash
    }
}

private enum JournalManagedCanonicalCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func digest(domain: String, data: Data) -> String {
        var scoped = Data(domain.utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func isDigest(_ value: String) -> Bool {
        JournalPortableMediaCodec.isDigest(value)
    }
}
