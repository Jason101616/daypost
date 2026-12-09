import CryptoKit
import Foundation

/// Errors from the immutable entry branch log deliberately identify only
/// logical artifacts. Callers may still receive a `JournalFileSystemError`
/// when the descriptor-bound filesystem rejects an unsafe namespace.
public enum JournalEntryBranchLogError: Error, Equatable, Sendable {
    case invalidEvent(String)
    case malformedStorage(String)
    case missingParent(String)
    case operationPayloadMismatch(UUID)
    case conflictingHeads(EntryID)
    case reconstructionFailed(String)
}

/// Exact canonical projection bytes associated with an authoritative branch
/// operation. These bytes are derived state: the branch payload remains the
/// source of truth, while this plan lets a revoked or relaunched writer finish
/// projection without reconstructing the original command or authorization.
public struct JournalEntryBranchProjectionMutation: Codable, Equatable, Sendable {
    public var relativePath: String
    public var newData: Data?

    public init(relativePath: String, newData: Data?) {
        self.relativePath = relativePath
        self.newData = newData
    }
}

public struct JournalEntryBranchProjection: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var mutations: [JournalEntryBranchProjectionMutation]

    public init(mutations: [JournalEntryBranchProjectionMutation]) throws {
        let sorted = mutations.sorted { $0.relativePath < $1.relativePath }
        guard !sorted.isEmpty,
              Set(sorted.map(\.relativePath)).count == sorted.count,
              sorted.allSatisfy({ Self.isCanonicalProjectionPath($0.relativePath) })
        else {
            throw JournalEntryBranchLogError.invalidEvent(
                "invalid or duplicate projection mutation"
            )
        }
        self.schemaVersion = Self.currentSchemaVersion
        self.mutations = sorted
    }

    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion,
              !mutations.isEmpty,
              mutations == mutations.sorted(by: { $0.relativePath < $1.relativePath }),
              Set(mutations.map(\.relativePath)).count == mutations.count,
              mutations.allSatisfy({ Self.isCanonicalProjectionPath($0.relativePath) })
        else {
            throw JournalEntryBranchLogError.invalidEvent(
                "projection plan is malformed"
            )
        }
    }

    private static func isCanonicalProjectionPath(_ value: String) -> Bool {
        guard !value.isEmpty,
              !value.hasPrefix("/"),
              !value.hasSuffix("/"),
              !value.contains("\\"),
              !value.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              })
        else { return false }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              components.first != ".localjournal"
        else { return false }
        return true
    }
}

/// Immutable evidence that one complete branch operation was observed at its
/// exact canonical projection. A later mismatch is therefore an external
/// divergence, not a delayed File Provider delivery or an unfinished outbox.
public struct JournalEntryBranchProjectionReceipt: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var operationID: UUID
    public var eventHashes: [String]
    public var projectionDigest: String
    public var selfHash: String

    fileprivate static func make(
        events: [JournalEntryBranchEvent]
    ) throws -> JournalEntryBranchProjectionReceipt {
        guard let first = events.first,
              let projection = first.projection,
              events.allSatisfy({
                  $0.operationID == first.operationID
                    && $0.semanticCommandDigest == first.semanticCommandDigest
                    && $0.projection == projection
              }) else {
            throw JournalEntryBranchLogError.invalidEvent(
                "projection receipt operation is incomplete"
            )
        }
        let hashes = events.map(\.selfHash).sorted()
        var receipt = JournalEntryBranchProjectionReceipt(
            schemaVersion: currentSchemaVersion,
            operationID: first.operationID,
            eventHashes: hashes,
            projectionDigest: JournalEntryBranchCanonicalCodec.digest(
                domain: "LocalJournal.EntryBranch.Projection.v1",
                data: try JournalEntryBranchCanonicalCodec.encode(projection)
            ),
            selfHash: String(repeating: "0", count: 64)
        )
        receipt.selfHash = try receipt.recomputedSelfHash()
        try receipt.validate(events: events)
        return receipt
    }

    fileprivate func canonicalJSONData() throws -> Data {
        try JournalEntryBranchCanonicalCodec.encode(self)
    }

    fileprivate func recomputedSelfHash() throws -> String {
        JournalEntryBranchCanonicalCodec.digest(
            domain: "LocalJournal.EntryBranch.ProjectionReceipt.v1",
            data: try JournalEntryBranchCanonicalCodec.encode(
                HashMaterial(receipt: self)
            )
        )
    }

    fileprivate func validate(events: [JournalEntryBranchEvent]) throws {
        guard schemaVersion == Self.currentSchemaVersion,
              JournalEntryBranchCanonicalCodec.isCanonicalDigest(selfHash),
              JournalEntryBranchCanonicalCodec.isCanonicalDigest(projectionDigest),
              !eventHashes.isEmpty,
              eventHashes == eventHashes.sorted(),
              Set(eventHashes).count == eventHashes.count,
              eventHashes.allSatisfy(
                  JournalEntryBranchCanonicalCodec.isCanonicalDigest
              ),
              events.allSatisfy({ $0.operationID == operationID }),
              events.map(\.selfHash).sorted() == eventHashes,
              let projection = events.first?.projection,
              events.allSatisfy({ $0.projection == projection }),
              projectionDigest == JournalEntryBranchCanonicalCodec.digest(
                  domain: "LocalJournal.EntryBranch.Projection.v1",
                  data: try JournalEntryBranchCanonicalCodec.encode(projection)
              ),
              try recomputedSelfHash() == selfHash
        else {
            throw JournalEntryBranchLogError.malformedStorage(
                "projection receipt is malformed"
            )
        }
    }

    private struct HashMaterial: Codable {
        var schemaVersion: Int
        var operationID: UUID
        var eventHashes: [String]
        var projectionDigest: String

        init(receipt: JournalEntryBranchProjectionReceipt) {
            schemaVersion = receipt.schemaVersion
            operationID = receipt.operationID
            eventHashes = receipt.eventHashes
            projectionDigest = receipt.projectionDigest
        }
    }
}

public enum JournalCanonicalProjectionArtifact: String, Codable, Sendable {
    case markdown
    case sidecar
}

public enum JournalCanonicalProjectionExpectation: String, Codable, Sendable {
    case active
    case trash
    case absent
}

public enum JournalCanonicalDivergenceKind: String, Codable, Sendable {
    case expectedFileMissing
    case unexpectedFile
    case contentMismatch
    case unsafeItem
}

/// Typed, content-free-at-the-error-boundary evidence for Conflict Inbox and
/// activation-controller consumers. The record carries logical coordinates;
/// no journal body or raw filesystem path is retained.
public struct JournalEntryCanonicalDivergence: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var entryID: EntryID
    public var authoritativeEventHash: String
    public var locator: StorageLocator
    public var artifact: JournalCanonicalProjectionArtifact
    public var expectation: JournalCanonicalProjectionExpectation
    public var kind: JournalCanonicalDivergenceKind

    public init(
        entryID: EntryID,
        authoritativeEventHash: String,
        locator: StorageLocator,
        artifact: JournalCanonicalProjectionArtifact,
        expectation: JournalCanonicalProjectionExpectation,
        kind: JournalCanonicalDivergenceKind
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.entryID = entryID
        self.authoritativeEventHash = authoritativeEventHash
        self.locator = locator
        self.artifact = artifact
        self.expectation = expectation
        self.kind = kind
    }
}

/// A complete entry snapshot. The sidecar remains opaque canonical bytes in
/// the event envelope: decoding `MediaRef` intentionally performs a
/// device-local projection, which must not be allowed to change event hashes.
public struct JournalEntryBranchContent: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var locator: StorageLocator
    public var revision: Revision
    public var markdownBody: String
    public var canonicalSidecarJSON: Data

    public init(versionedEntry: VersionedEntry) throws {
        let canonicalSidecarJSON = try JournalEntryBranchCanonicalCodec.encodeSidecar(
            versionedEntry.entry.sidecar
        )
        try self.init(
            versionedEntry: versionedEntry,
            canonicalSidecarJSON: canonicalSidecarJSON
        )
    }

    /// Migration baselines must bind the exact already-persisted sidecar
    /// bytes. Decoding and re-encoding a legacy MediaRef can otherwise project
    /// device-local compatibility fields and make the baseline depend on which
    /// device imported the same iCloud file first.
    public init(
        versionedEntry: VersionedEntry,
        canonicalSidecarJSON: Data
    ) throws {
        guard versionedEntry.id == versionedEntry.revision.entryID,
              versionedEntry.id == (try versionedEntry.entry.sidecar.resolvedLogicalEntryID(
                for: versionedEntry.locator
              )),
              versionedEntry.locator == versionedEntry.revision.locator,
              versionedEntry.entry.entryID == versionedEntry.locator.storageBasename,
              versionedEntry.entry.dateString == versionedEntry.locator.dateString,
              versionedEntry.entry.sidecar.entryID == versionedEntry.locator.storageBasename,
              versionedEntry.entry.sidecar.date == versionedEntry.locator.dateString
        else {
            throw JournalEntryBranchLogError.invalidEvent(
                "snapshot identity or locator mismatch"
            )
        }
        let persistedSidecar = try JournalEntryBranchCanonicalCodec.decodeSidecar(
            canonicalSidecarJSON
        )
        // ISO-8601 is the journal's persisted date format and intentionally
        // drops subsecond precision. Compare the supplied bytes with the
        // versioned entry after that same persistence round trip; comparing
        // directly with the in-memory Date would reject an otherwise exact
        // sidecar solely because it still carries fractional seconds.
        let projectedSidecar = try JournalEntryBranchCanonicalCodec.decodeSidecar(
            JournalEntryBranchCanonicalCodec.encodeSidecar(
                versionedEntry.entry.sidecar
            )
        )
        guard persistedSidecar == projectedSidecar else {
            throw JournalEntryBranchLogError.invalidEvent(
                "persisted snapshot sidecar mismatch"
            )
        }

        self.schemaVersion = Self.currentSchemaVersion
        self.locator = versionedEntry.locator
        self.revision = versionedEntry.revision
        self.markdownBody = versionedEntry.entry.body
        self.canonicalSidecarJSON = canonicalSidecarJSON
    }

    public func reconstructedVersionedEntry(entryID: EntryID) throws -> VersionedEntry {
        try validate(for: entryID)
        let sidecar: JournalSidecar
        do {
            sidecar = try JournalEntryBranchCanonicalCodec.decodeSidecar(
                canonicalSidecarJSON
            )
        } catch {
            throw JournalEntryBranchLogError.reconstructionFailed(
                "snapshot sidecar cannot be decoded"
            )
        }
        guard let date = DateFormatting.day(from: locator.dateString) else {
            throw JournalEntryBranchLogError.reconstructionFailed(
                "snapshot date cannot be decoded"
            )
        }
        let entry = JournalEntry(
            date: date,
            body: markdownBody,
            sidecar: sidecar,
            entryID: locator.storageBasename
        )
        return VersionedEntry(
            id: entryID,
            entry: entry,
            revision: revision,
            locator: locator
        )
    }

    var isTrashed: Bool {
        get throws {
            try JournalEntryBranchCanonicalCodec.decodeSidecar(
                canonicalSidecarJSON
            ).isTrashed
        }
    }

    fileprivate func validate(for entryID: EntryID) throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalEntryBranchLogError.invalidEvent(
                "unsupported snapshot schema"
            )
        }
        guard revision.entryID == entryID, revision.locator == locator else {
            throw JournalEntryBranchLogError.invalidEvent(
                "snapshot revision identity mismatch"
            )
        }

        let sidecar: JournalSidecar
        do {
            sidecar = try JournalEntryBranchCanonicalCodec.decodeSidecar(
                canonicalSidecarJSON
            )
        } catch {
            throw JournalEntryBranchLogError.invalidEvent(
                "snapshot sidecar is malformed"
            )
        }
        guard sidecar.entryID == locator.storageBasename,
              sidecar.date == locator.dateString,
              (try sidecar.resolvedLogicalEntryID(for: locator)) == entryID
        else {
            throw JournalEntryBranchLogError.invalidEvent(
                "snapshot sidecar identity mismatch"
            )
        }
        if revision.isVersioned {
            guard sidecar.revision.isVersioned,
                  sidecar.revision.sequence == revision.sequence,
                  sidecar.revision.writerID == revision.writerID,
                  sidecar.revision.operationID == revision.operationID
            else {
                throw JournalEntryBranchLogError.invalidEvent(
                    "snapshot sidecar revision mismatch"
                )
            }
        } else {
            guard sidecar.revision.isLegacy else {
                throw JournalEntryBranchLogError.invalidEvent(
                    "legacy snapshot carries a versioned sidecar"
                )
            }
        }
    }
}

private enum JournalLegacyBaselineCompatibility {
    static func normalizedSidecarData(_ sidecar: JournalSidecar) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(sidecar)

        func normalized(_ value: Any) -> Any {
            if let array = value as? [Any] {
                return array.map(normalized)
            }
            guard var dictionary = value as? [String: Any] else {
                return value
            }
            if dictionary["mediaType"] != nil {
                let candidateMappings = [
                    ("legacyLocalIdentifierCandidate", "localIdentifier"),
                    ("legacyAvailabilityStatusCandidate", "availabilityStatus"),
                    ("legacyAvailabilityProgressCandidate", "availabilityProgress"),
                    ("legacyAvailabilityUpdatedAtCandidate", "availabilityUpdatedAt"),
                    ("legacyAvailabilityDetailCandidate", "availabilityDetail"),
                ]
                for (candidateKey, legacyKey) in candidateMappings {
                    if let candidate = dictionary[candidateKey],
                       !(candidate is NSNull) {
                        dictionary[legacyKey] = candidate
                    }
                    dictionary.removeValue(forKey: candidateKey)
                }
                dictionary.removeValue(forKey: "originDeviceID")
                dictionary.removeValue(forKey: "schemaVersion")
            }
            return dictionary.mapValues(normalized)
        }

        return try JSONSerialization.data(
            withJSONObject: normalized(
                try JSONSerialization.jsonObject(with: data)
            ),
            options: [.sortedKeys]
        )
    }
}

extension VersionedEntry {
    /// Compatibility for baselines emitted by development builds that
    /// re-encoded schema-v2 MediaRefs through one device's schema-v3
    /// projection. The original pair digest, body, identity, locator, and all
    /// sidecar fields remain exact; only the explicitly enumerated legacy
    /// MediaRef representation may differ.
    func isLegacyBaselineEquivalent(to authoritative: VersionedEntry) throws -> Bool {
        if self == authoritative { return true }
        guard id == authoritative.id,
              locator == authoritative.locator,
              revision == authoritative.revision,
              entry.entryID == authoritative.entry.entryID,
              entry.dateString == authoritative.entry.dateString,
              entry.body == authoritative.entry.body else {
            return false
        }
        return try JournalLegacyBaselineCompatibility.normalizedSidecarData(
            entry.sidecar
        ) == JournalLegacyBaselineCompatibility.normalizedSidecarData(
            authoritative.entry.sidecar
        )
    }
}

public struct JournalEntryBranchTombstone: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var deletedLocators: [StorageLocator]

    public init(deletedLocators: [StorageLocator]) throws {
        let sorted = deletedLocators.sorted {
            if $0.dateString != $1.dateString { return $0.dateString < $1.dateString }
            return $0.storageBasename < $1.storageBasename
        }
        guard !sorted.isEmpty, Set(sorted).count == sorted.count else {
            throw JournalEntryBranchLogError.invalidEvent(
                "tombstone must name unique deleted locators"
            )
        }
        self.schemaVersion = Self.currentSchemaVersion
        self.deletedLocators = sorted
    }

    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion,
              !deletedLocators.isEmpty,
              Set(deletedLocators).count == deletedLocators.count,
              deletedLocators == deletedLocators.sorted(by: {
                  if $0.dateString != $1.dateString {
                      return $0.dateString < $1.dateString
                  }
                  return $0.storageBasename < $1.storageBasename
              })
        else {
            throw JournalEntryBranchLogError.invalidEvent("tombstone is malformed")
        }
    }
}

public enum JournalEntryBranchPayload: Equatable, Sendable {
    case snapshot(JournalEntryBranchContent)
    case tombstone(JournalEntryBranchTombstone)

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

extension JournalEntryBranchPayload: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .snapshot:
            self = .snapshot(
                try container.decode(JournalEntryBranchContent.self, forKey: .snapshot)
            )
        case .tombstone:
            guard !container.contains(.snapshot) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .snapshot,
                    in: container,
                    debugDescription: "A tombstone cannot contain a snapshot"
                )
            }
            self = .tombstone(
                try container.decode(JournalEntryBranchTombstone.self, forKey: .tombstone)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .snapshot(let content):
            try container.encode(Kind.snapshot, forKey: .kind)
            try container.encode(content, forKey: .snapshot)
        case .tombstone(let tombstone):
            try container.encode(Kind.tombstone, forKey: .kind)
            try container.encode(tombstone, forKey: .tombstone)
        }
    }
}

/// One immutable full-snapshot branch event. `selfHash` authenticates every
/// other persisted field, including authorization evidence and all parents.
public struct JournalEntryBranchEvent: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var selfHash: String
    public var operationID: UUID
    public var semanticCommandDigest: String
    public var entryID: EntryID
    public var parentEventHashes: [String]
    /// Nil is the canonical representation of a single-entry operation.
    /// Multi-entry operations name their complete sorted membership in every
    /// event so a crash-partial batch is never exposed as a committed head.
    public var operationEntryIDs: [EntryID]?
    public var authorizationLineage: JournalWriterCapabilityLineage
    public var writerAcknowledgement: JournalWriterDeviceAcknowledgement
    public var projection: JournalEntryBranchProjection?
    public var payload: JournalEntryBranchPayload

    public static func snapshot(
        operationID: UUID,
        semanticCommandDigest: String,
        entryID: EntryID,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]? = nil,
        authorizationLineage: JournalWriterCapabilityLineage,
        writerAcknowledgement: JournalWriterDeviceAcknowledgement,
        projection: JournalEntryBranchProjection? = nil,
        content: JournalEntryBranchContent
    ) throws -> JournalEntryBranchEvent {
        try make(
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            entryID: entryID,
            parentEventHashes: parentEventHashes,
            operationEntryIDs: operationEntryIDs,
            authorizationLineage: authorizationLineage,
            writerAcknowledgement: writerAcknowledgement,
            projection: projection,
            payload: .snapshot(content)
        )
    }

    public static func tombstone(
        operationID: UUID,
        semanticCommandDigest: String,
        entryID: EntryID,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]? = nil,
        authorizationLineage: JournalWriterCapabilityLineage,
        writerAcknowledgement: JournalWriterDeviceAcknowledgement,
        projection: JournalEntryBranchProjection? = nil,
        deletedLocators: [StorageLocator]
    ) throws -> JournalEntryBranchEvent {
        try make(
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            entryID: entryID,
            parentEventHashes: parentEventHashes,
            operationEntryIDs: operationEntryIDs,
            authorizationLineage: authorizationLineage,
            writerAcknowledgement: writerAcknowledgement,
            projection: projection,
            payload: .tombstone(
                try JournalEntryBranchTombstone(deletedLocators: deletedLocators)
            )
        )
    }

    /// A migration baseline has no real writer mutation. Its synthetic,
    /// domain-separated authorization witness and operation UUID are derived
    /// only from the complete snapshot, so independently importing the same
    /// `VersionedEntry` on two devices produces the same event hash.
    public static func deterministicBaseline(
        for versionedEntry: VersionedEntry,
        canonicalSidecarJSON: Data? = nil
    ) throws -> JournalEntryBranchEvent {
        let content: JournalEntryBranchContent
        if let canonicalSidecarJSON {
            content = try JournalEntryBranchContent(
                versionedEntry: versionedEntry,
                canonicalSidecarJSON: canonicalSidecarJSON
            )
        } else {
            content = try JournalEntryBranchContent(versionedEntry: versionedEntry)
        }
        let contentData = try JournalEntryBranchCanonicalCodec.encode(content)
        let semanticDigest = JournalEntryBranchCanonicalCodec.digest(
            domain: "LocalJournal.EntryBranch.Baseline.Semantic.v1",
            data: contentData
        )
        let operationDigest = JournalEntryBranchCanonicalCodec.digestData(
            domain: "LocalJournal.EntryBranch.Baseline.Operation.v1",
            data: contentData
        )
        let operationID = JournalEntryBranchCanonicalCodec.deterministicUUID(
            from: operationDigest
        )
        let entryMaterial = Data(versionedEntry.id.description.utf8)
        let lineage = JournalWriterCapabilityLineage(
            lineageID: JournalEntryBranchCanonicalCodec.digest(
                domain: "LocalJournal.EntryBranch.Baseline.Lineage.v1",
                data: entryMaterial
            ),
            headEventHash: JournalEntryBranchCanonicalCodec.digest(
                domain: "LocalJournal.EntryBranch.Baseline.AuthorizationHead.v1",
                data: entryMaterial
            ),
            generation: 1
        )
        let acknowledgement = JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: JournalEntryBranchCanonicalCodec.digest(
                domain: "LocalJournal.EntryBranch.Baseline.Writer.v1",
                data: entryMaterial
            ),
            appBuild: 1,
            protocolVersion: .revisionedPairV3
        )
        return try snapshot(
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            entryID: versionedEntry.id,
            parentEventHashes: [],
            authorizationLineage: lineage,
            writerAcknowledgement: acknowledgement,
            content: content
        )
    }

    public func canonicalJSONData() throws -> Data {
        try validate()
        return try JournalEntryBranchCanonicalCodec.encode(self)
    }

    public func recomputedSelfHash() throws -> String {
        let material = HashMaterial(event: self)
        return JournalEntryBranchCanonicalCodec.digest(
            domain: "LocalJournal.EntryBranch.Event.v1",
            data: try JournalEntryBranchCanonicalCodec.encode(material)
        )
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalEntryBranchLogError.invalidEvent("unsupported event schema")
        }
        guard JournalEntryBranchCanonicalCodec.isCanonicalDigest(selfHash),
              JournalEntryBranchCanonicalCodec.isCanonicalDigest(semanticCommandDigest),
              JournalEntryBranchCanonicalCodec.isCanonicalDigest(
                authorizationLineage.lineageID
              ),
              JournalEntryBranchCanonicalCodec.isCanonicalDigest(
                authorizationLineage.headEventHash
              ),
              JournalEntryBranchCanonicalCodec.isCanonicalDigest(
                writerAcknowledgement.deviceIdentityDigest
              ),
              authorizationLineage.generation > 0,
              writerAcknowledgement.appBuild > 0,
              writerAcknowledgement.protocolVersion >= .revisionedPairV3
        else {
            throw JournalEntryBranchLogError.invalidEvent(
                "invalid digest or authorization evidence"
            )
        }
        guard parentEventHashes == parentEventHashes.sorted(),
              Set(parentEventHashes).count == parentEventHashes.count,
              parentEventHashes.allSatisfy(
                JournalEntryBranchCanonicalCodec.isCanonicalDigest
              ),
              !parentEventHashes.contains(selfHash)
        else {
            throw JournalEntryBranchLogError.invalidEvent(
                "parents must be sorted unique canonical hashes"
            )
        }
        if let operationEntryIDs {
            guard operationEntryIDs.count > 1,
                  operationEntryIDs == operationEntryIDs.sorted(by: {
                      $0.description < $1.description
                  }),
                  Set(operationEntryIDs).count == operationEntryIDs.count,
                  operationEntryIDs.contains(entryID)
            else {
                throw JournalEntryBranchLogError.invalidEvent(
                    "operation entry membership is malformed"
                )
            }
        }
        try projection?.validate()
        switch payload {
        case .snapshot(let content):
            try content.validate(for: entryID)
        case .tombstone(let tombstone):
            try tombstone.validate()
        }
        if projection == nil {
            guard try isDeterministicBaseline else {
                throw JournalEntryBranchLogError.invalidEvent(
                    "only a deterministic baseline may omit projection"
                )
            }
        } else {
            guard writerAcknowledgement.protocolVersion >= .branchSnapshotV4 else {
                throw JournalEntryBranchLogError.invalidEvent(
                    "mutation witness predates authoritative branches"
                )
            }
        }
        guard try recomputedSelfHash() == selfHash else {
            throw JournalEntryBranchLogError.invalidEvent("event self hash mismatch")
        }
    }

    private var isDeterministicBaseline: Bool {
        get throws {
            guard case .snapshot(let content) = payload,
                  parentEventHashes.isEmpty,
                  operationEntryIDs == nil,
                  authorizationLineage.generation == 1,
                  writerAcknowledgement.appBuild == 1,
                  writerAcknowledgement.protocolVersion == .revisionedPairV3
            else { return false }
            let contentData = try JournalEntryBranchCanonicalCodec.encode(content)
            let expectedSemantic = JournalEntryBranchCanonicalCodec.digest(
                domain: "LocalJournal.EntryBranch.Baseline.Semantic.v1",
                data: contentData
            )
            let operationDigest = JournalEntryBranchCanonicalCodec.digestData(
                domain: "LocalJournal.EntryBranch.Baseline.Operation.v1",
                data: contentData
            )
            let entryMaterial = Data(entryID.description.utf8)
            return operationID == JournalEntryBranchCanonicalCodec.deterministicUUID(
                from: operationDigest
            )
                && semanticCommandDigest == expectedSemantic
                && authorizationLineage.lineageID
                    == JournalEntryBranchCanonicalCodec.digest(
                        domain: "LocalJournal.EntryBranch.Baseline.Lineage.v1",
                        data: entryMaterial
                    )
                && authorizationLineage.headEventHash
                    == JournalEntryBranchCanonicalCodec.digest(
                        domain: "LocalJournal.EntryBranch.Baseline.AuthorizationHead.v1",
                        data: entryMaterial
                    )
                && writerAcknowledgement.deviceIdentityDigest
                    == JournalEntryBranchCanonicalCodec.digest(
                        domain: "LocalJournal.EntryBranch.Baseline.Writer.v1",
                        data: entryMaterial
                    )
        }
    }

    private static func make(
        operationID: UUID,
        semanticCommandDigest: String,
        entryID: EntryID,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]?,
        authorizationLineage: JournalWriterCapabilityLineage,
        writerAcknowledgement: JournalWriterDeviceAcknowledgement,
        projection: JournalEntryBranchProjection?,
        payload: JournalEntryBranchPayload
    ) throws -> JournalEntryBranchEvent {
        let normalizedParents = parentEventHashes.map { $0.lowercased() }.sorted()
        guard Set(normalizedParents).count == normalizedParents.count else {
            throw JournalEntryBranchLogError.invalidEvent("duplicate parent hash")
        }
        let normalizedOperationEntryIDs = operationEntryIDs.map {
            $0.sorted { $0.description < $1.description }
        }
        var event = JournalEntryBranchEvent(
            schemaVersion: currentSchemaVersion,
            selfHash: String(repeating: "0", count: 64),
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest.lowercased(),
            entryID: entryID,
            parentEventHashes: normalizedParents,
            operationEntryIDs: normalizedOperationEntryIDs,
            authorizationLineage: authorizationLineage,
            writerAcknowledgement: writerAcknowledgement,
            projection: projection,
            payload: payload
        )
        event.selfHash = try event.recomputedSelfHash()
        try event.validate()
        return event
    }

    private struct HashMaterial: Codable {
        var schemaVersion: Int
        var operationID: UUID
        var semanticCommandDigest: String
        var entryID: EntryID
        var parentEventHashes: [String]
        var operationEntryIDs: [EntryID]?
        var authorizationLineage: JournalWriterCapabilityLineage
        var writerAcknowledgement: JournalWriterDeviceAcknowledgement
        var projection: JournalEntryBranchProjection?
        var payload: JournalEntryBranchPayload

        init(event: JournalEntryBranchEvent) {
            schemaVersion = event.schemaVersion
            operationID = event.operationID
            semanticCommandDigest = event.semanticCommandDigest
            entryID = event.entryID
            parentEventHashes = event.parentEventHashes
            operationEntryIDs = event.operationEntryIDs
            authorizationLineage = event.authorizationLineage
            writerAcknowledgement = event.writerAcknowledgement
            projection = event.projection
            payload = event.payload
        }
    }
}

public struct JournalEntryBranchHead: Codable, Equatable, Sendable {
    public var entryID: EntryID
    public var eventHash: String
    public var event: JournalEntryBranchEvent

    public init(event: JournalEntryBranchEvent) {
        self.entryID = event.entryID
        self.eventHash = event.selfHash
        self.event = event
    }

    public var content: JournalEntryBranchContent? {
        guard case .snapshot(let content) = event.payload else { return nil }
        return content
    }

    public var isTombstone: Bool {
        guard case .tombstone = event.payload else { return false }
        return true
    }
}

/// App-local durable intent written before a multi-entry branch append. It
/// contains every immutable event required to finish a crash-partial batch
/// without asking the UI to reconstruct or resend the command.
struct JournalEntryBranchOutboxRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var operationID: UUID
    var events: [JournalEntryBranchEvent]
    var selfHash: String

    static func make(
        events input: [JournalEntryBranchEvent]
    ) throws -> JournalEntryBranchOutboxRecord {
        let events = input.sorted {
            if $0.entryID.description != $1.entryID.description {
                return $0.entryID.description < $1.entryID.description
            }
            return $0.selfHash < $1.selfHash
        }
        guard let first = events.first else {
            throw JournalEntryBranchLogError.invalidEvent("empty branch outbox")
        }
        var record = JournalEntryBranchOutboxRecord(
            schemaVersion: currentSchemaVersion,
            operationID: first.operationID,
            events: events,
            selfHash: String(repeating: "0", count: 64)
        )
        record.selfHash = try record.recomputedSelfHash()
        try record.validate()
        return record
    }

    func canonicalJSONData() throws -> Data {
        try validate()
        return try JournalEntryBranchCanonicalCodec.encode(self)
    }

    static func decodeCanonical(_ data: Data) throws -> JournalEntryBranchOutboxRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let record = try decoder.decode(Self.self, from: data)
        try record.validate()
        guard try record.canonicalJSONData() == data else {
            throw JournalEntryBranchLogError.malformedStorage(
                "branch outbox encoding is noncanonical"
            )
        }
        return record
    }

    func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion,
              events.count > 1,
              events.allSatisfy({ $0.operationID == operationID }),
              events == events.sorted(by: {
                  if $0.entryID.description != $1.entryID.description {
                      return $0.entryID.description < $1.entryID.description
                  }
                  return $0.selfHash < $1.selfHash
              }),
              Set(events.map(\.entryID)).count == events.count,
              let first = events.first,
              let declared = first.operationEntryIDs,
              Set(events.map(\.entryID)) == Set(declared),
              events.allSatisfy({
                  $0.operationEntryIDs == declared
                    && $0.semanticCommandDigest == first.semanticCommandDigest
                    && $0.projection == first.projection
              }),
              JournalEntryBranchCanonicalCodec.isCanonicalDigest(selfHash),
              try recomputedSelfHash() == selfHash
        else {
            throw JournalEntryBranchLogError.malformedStorage(
                "branch outbox record is malformed"
            )
        }
        for event in events { try event.validate() }
        // Projection binding among the complete operation is revalidated when
        // the record is appended against the live graph and its real parents.
    }

    private func recomputedSelfHash() throws -> String {
        JournalEntryBranchCanonicalCodec.digest(
            domain: "LocalJournal.EntryBranch.Outbox.v1",
            data: try JournalEntryBranchCanonicalCodec.encode(
                HashMaterial(record: self)
            )
        )
    }

    private struct HashMaterial: Codable {
        var schemaVersion: Int
        var operationID: UUID
        var events: [JournalEntryBranchEvent]

        init(record: JournalEntryBranchOutboxRecord) {
            schemaVersion = record.schemaVersion
            operationID = record.operationID
            events = record.events
        }
    }
}

public struct JournalEntryBranchConflict: Codable, Equatable, Sendable {
    public var entryID: EntryID
    public var heads: [JournalEntryBranchHead]

    public init(entryID: EntryID, heads: [JournalEntryBranchHead]) {
        self.entryID = entryID
        self.heads = heads.sorted { $0.eventHash < $1.eventHash }
    }
}

public struct JournalEntryBranchSnapshot: Equatable, Sendable {
    public var events: [JournalEntryBranchEvent]
    public var heads: [JournalEntryBranchHead]
    public var conflicts: [JournalEntryBranchConflict]
    public var incompleteOperationIDs: [UUID]
    public var projectionReceipts: [JournalEntryBranchProjectionReceipt]
    public var canonicalDivergences: [JournalEntryCanonicalDivergence]
    /// Entries whose history has not fully arrived: an event file that
    /// cannot be read yet (empty, cut short, still downloading) or an event
    /// whose parent has not arrived. Those events are left out of the graph
    /// and the entry stays held until they settle; no other entry is
    /// affected.
    public var pendingDeliveryEntryIDs: [EntryID]

    public init(
        events: [JournalEntryBranchEvent],
        heads: [JournalEntryBranchHead],
        conflicts: [JournalEntryBranchConflict],
        incompleteOperationIDs: [UUID] = [],
        projectionReceipts: [JournalEntryBranchProjectionReceipt] = [],
        canonicalDivergences: [JournalEntryCanonicalDivergence] = [],
        pendingDeliveryEntryIDs: [EntryID] = []
    ) {
        self.events = events
        self.heads = heads
        self.conflicts = conflicts
        self.incompleteOperationIDs = incompleteOperationIDs
        self.projectionReceipts = projectionReceipts
        self.canonicalDivergences = canonicalDivergences
        self.pendingDeliveryEntryIDs = pendingDeliveryEntryIDs
    }

    public func heads(for entryID: EntryID) -> [JournalEntryBranchHead] {
        heads.filter { $0.entryID == entryID }
    }

    /// Reconstructs solely from the immutable branch event. The live Markdown,
    /// sidecar, search index, and current repository projection are not read.
    public func reconstructedVersionedEntry(
        for entryID: EntryID
    ) throws -> VersionedEntry? {
        let candidates = heads(for: entryID)
        guard candidates.count <= 1 else {
            throw JournalEntryBranchLogError.conflictingHeads(entryID)
        }
        guard let head = candidates.first else { return nil }
        switch head.event.payload {
        case .tombstone:
            return nil
        case .snapshot(let content):
            return try content.reconstructedVersionedEntry(entryID: entryID)
        }
    }

    public func projectionReceipt(
        for operationID: UUID
    ) -> JournalEntryBranchProjectionReceipt? {
        projectionReceipts.first { $0.operationID == operationID }
    }

    /// Returns a creation instant only when authoritative history proves that
    /// this logical entry began with one completed branch-managed create.
    /// Deterministic migration baselines have no projection and are excluded:
    /// their `updatedAt` is not trustworthy evidence of original creation.
    public func verifiedCreationDate(for entryID: EntryID) -> Date? {
        verifiedCreationDates()[entryID]
    }

    /// Builds the complete projection in one pass so a 10,000-entry Timeline
    /// never rescans the full branch graph once per row.
    ///
    /// Decodes one sidecar per entry, so it must not run on the main actor for
    /// a journal of any size; pass a `cache` to decode each event only once.
    public func verifiedCreationDates(
        cache: JournalCreationDateCache? = nil
    ) -> [EntryID: Date] {
        let incomplete = Set(incompleteOperationIDs)
        let divergentEntryIDs = Set(canonicalDivergences.map(\.entryID))
        var rootsByEntryID: [EntryID: [JournalEntryBranchEvent]] = [:]
        for event in events where event.parentEventHashes.isEmpty
            && event.projection != nil
            && !incomplete.contains(event.operationID)
            && !divergentEntryIDs.contains(event.entryID) {
            rootsByEntryID[event.entryID, default: []].append(event)
        }
        var result: [EntryID: Date] = [:]
        result.reserveCapacity(rootsByEntryID.count)
        for (entryID, candidates) in rootsByEntryID where candidates.count == 1 {
            let root = candidates[0]
            func decode() -> Date? {
                guard case .snapshot(let content) = root.payload,
                      let entry = try? content.reconstructedVersionedEntry(
                        entryID: entryID
                      )
                else { return nil }
                let value = entry.entry.sidecar.updatedAt
                guard value.timeIntervalSinceReferenceDate.isFinite,
                      value > .distantPast else { return nil }
                return value
            }
            if let value = cache.map({ $0.date(for: root.selfHash, decode: decode) })
                ?? decode() {
                result[entryID] = value
            }
        }
        return result
    }

    /// The same projection worked out on a background thread.
    public func verifiedCreationDatesOffMain(
        cache: JournalCreationDateCache
    ) async -> [EntryID: Date] {
        await Task.detached(priority: .userInitiated) {
            verifiedCreationDates(cache: cache)
        }.value
    }

    /// Every canonical locator ever named by this logical entry. Conflict
    /// resolution callers must coordinate this complete set so a historical
    /// move cannot leave an older pair behind when multiple offline heads are
    /// joined.
    public func historicalLocators(for entryID: EntryID) -> [StorageLocator] {
        var locators: Set<StorageLocator> = []
        for event in events where event.entryID == entryID {
            switch event.payload {
            case .snapshot(let content):
                locators.insert(content.locator)
            case .tombstone(let tombstone):
                locators.formUnion(tombstone.deletedLocators)
            }
        }
        return locators.sorted {
            if $0.dateString != $1.dateString {
                return $0.dateString < $1.dateString
            }
            return $0.storageBasename < $1.storageBasename
        }
    }
}

private enum JournalEntryBranchProjectionBinding {
    private enum BoundData: Equatable {
        case delete
        case write(Data)

        init(_ data: Data?) {
            self = data.map(Self.write) ?? .delete
        }
    }

    static func validate(
        operationEvents: [JournalEntryBranchEvent],
        eventsByHash: [String: JournalEntryBranchEvent]
    ) throws {
        guard let projection = operationEvents.first?.projection else { return }
        var expectedEntryMutations: [String: BoundData] = [:]

        func bind(_ path: String, _ data: Data?) throws {
            let bound = BoundData(data)
            if let existing = expectedEntryMutations[path] {
                guard existing == bound else {
                    throw JournalEntryBranchLogError.invalidEvent(
                        "operation projection has contradictory entry mutations"
                    )
                }
            } else {
                expectedEntryMutations[path] = bound
            }
        }

        for event in operationEvents {
            switch event.payload {
            case .snapshot(let content):
                let sidecar = try JournalEntryBranchCanonicalCodec.decodeSidecar(
                    content.canonicalSidecarJSON
                )
                let markdown = try JournalMarkdownCodec.encode(
                    body: content.markdownBody,
                    entryID: event.entryID,
                    revision: sidecar.revision
                )
                // Bind the exact sidecar bytes the writer persisted. Decoding a
                // MediaRef normalizes device-local fields for the *reading*
                // device, so a re-encode is byte-stable only on the device
                // that wrote the event: every other device rejected a valid
                // media edit and failed the whole branch log closed. The
                // re-encoded form stays a fallback for V4 development events
                // whose snapshot used numeric dates but projected ISO-8601.
                func bindsRevision(_ sidecarData: Data) -> Bool {
                    pairDigest(markdown: markdown, sidecarData: sidecarData)
                        == content.revision.observedDigest
                }
                var sidecarData = content.canonicalSidecarJSON
                if !bindsRevision(sidecarData) {
                    let sidecarEncoder = JSONEncoder()
                    sidecarEncoder.dateEncodingStrategy = .iso8601
                    sidecarEncoder.outputFormatting = [.sortedKeys]
                    sidecarData = try sidecarEncoder.encode(sidecar)
                    guard bindsRevision(sidecarData) else {
                        throw JournalEntryBranchLogError.invalidEvent(
                            "snapshot revision does not bind projection bytes"
                        )
                    }
                }
                try bind(relativePath(content.locator, "md"), markdown)
                try bind(relativePath(content.locator, "json"), sidecarData)

                for parentHash in event.parentEventHashes {
                    guard let parent = eventsByHash[parentHash] else { continue }
                    for locator in locators(in: parent.payload)
                        where locator != content.locator {
                        try bind(relativePath(locator, "md"), nil)
                        try bind(relativePath(locator, "json"), nil)
                    }
                }

            case .tombstone(let tombstone):
                for locator in tombstone.deletedLocators {
                    try bind(relativePath(locator, "md"), nil)
                    try bind(relativePath(locator, "json"), nil)
                }
            }
        }

        var observedEntryMutations: [String: BoundData] = [:]
        for mutation in projection.mutations {
            guard mutation.relativePath.hasPrefix("entries/") else {
                throw JournalEntryBranchLogError.invalidEvent(
                    "projection mutates an unbound canonical artifact"
                )
            }
            observedEntryMutations[mutation.relativePath] = BoundData(
                mutation.newData
            )
        }
        guard observedEntryMutations.count == expectedEntryMutations.count,
              observedEntryMutations.allSatisfy({ path, data in
                  expectedEntryMutations[path] == data
              }) else {
            throw JournalEntryBranchLogError.invalidEvent(
                "projection entry bytes are not payload-bound"
            )
        }
    }

    private static func locators(
        in payload: JournalEntryBranchPayload
    ) -> [StorageLocator] {
        switch payload {
        case .snapshot(let content): [content.locator]
        case .tombstone(let tombstone): tombstone.deletedLocators
        }
    }

    private static func relativePath(
        _ locator: StorageLocator,
        _ pathExtension: String
    ) -> String {
        let parts = locator.dateString.split(separator: "-")
        return "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename).\(pathExtension)"
    }

    private static func pairDigest(markdown: Data, sidecarData: Data) -> String {
        var combined = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdown.count, to: &combined)
        combined.append(markdown)
        appendLength(sidecarData.count, to: &combined)
        combined.append(sidecarData)
        return JournalMarkdownCodec.bodyDigest(for: combined)
    }

    private static func appendLength(_ count: Int, to data: inout Data) {
        var value = UInt64(count).bigEndian
        Swift.withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
}

/// Pure, order-independent graph validation shared by the store and tests.
public enum JournalEntryBranchGraph {
    public static func validate(
        events input: [JournalEntryBranchEvent]
    ) throws -> JournalEntryBranchSnapshot {
        var byHash: [String: JournalEntryBranchEvent] = [:]
        var byOperation: [EntryID: [UUID: String]] = [:]
        for event in input {
            try event.validate()
            if let existing = byHash[event.selfHash], existing != event {
                throw JournalEntryBranchLogError.invalidEvent("event hash collision")
            }
            if let existingHash = byOperation[event.entryID]?[event.operationID],
               existingHash != event.selfHash {
                throw JournalEntryBranchLogError.operationPayloadMismatch(
                    event.operationID
                )
            }
            byHash[event.selfHash] = event
            byOperation[event.entryID, default: [:]][event.operationID] = event.selfHash
        }

        for event in byHash.values {
            for parentHash in event.parentEventHashes {
                guard let parent = byHash[parentHash] else {
                    throw JournalEntryBranchLogError.missingParent(parentHash)
                }
                guard parent.entryID == event.entryID else {
                    throw JournalEntryBranchLogError.invalidEvent(
                        "parent belongs to a different entry"
                    )
                }
            }
        }
        try validateAcyclic(eventsByHash: byHash)

        var incompleteOperationIDs: Set<UUID> = []
        for (operationID, operationEvents) in Dictionary(
            grouping: byHash.values,
            by: \.operationID
        ) {
            let declaredMemberships = operationEvents.map { event in
                event.operationEntryIDs ?? [event.entryID]
            }
            let firstProjection = operationEvents.first?.projection
            guard let declared = declaredMemberships.first,
                  declaredMemberships.allSatisfy({ $0 == declared }),
                  Set(operationEvents.map(\.semanticCommandDigest)).count == 1,
                  operationEvents.allSatisfy({ $0.projection == firstProjection })
            else {
                throw JournalEntryBranchLogError.operationPayloadMismatch(operationID)
            }
            let actual = Set(operationEvents.map(\.entryID))
            let expected = Set(declared)
            guard actual.isSubset(of: expected) else {
                throw JournalEntryBranchLogError.operationPayloadMismatch(operationID)
            }
            if actual != expected {
                incompleteOperationIDs.insert(operationID)
            } else if firstProjection != nil {
                try JournalEntryBranchProjectionBinding.validate(
                    operationEvents: operationEvents,
                    eventsByHash: byHash
                )
            }
        }

        // Eligibility is ancestor-closed. A complete descendant cannot become
        // authoritative while any parent operation is crash-partial; otherwise
        // a forged or reordered child could bypass the missing batch member.
        var ineligibleHashes = Set(
            byHash.values.lazy
                .filter { incompleteOperationIDs.contains($0.operationID) }
                .map(\.selfHash)
        )
        var changed = true
        while changed {
            changed = false
            for event in byHash.values where !ineligibleHashes.contains(event.selfHash) {
                if event.parentEventHashes.contains(where: ineligibleHashes.contains) {
                    ineligibleHashes.insert(event.selfHash)
                    incompleteOperationIDs.insert(event.operationID)
                    changed = true
                }
            }
        }
        let eligibleEvents = byHash.values.filter {
            !ineligibleHashes.contains($0.selfHash)
        }
        let referenced = Set(eligibleEvents.flatMap(\.parentEventHashes))
        let headEvents = eligibleEvents
            .filter { !referenced.contains($0.selfHash) }
            .sorted {
                if $0.entryID.description != $1.entryID.description {
                    return $0.entryID.description < $1.entryID.description
                }
                return $0.selfHash < $1.selfHash
            }
        let heads = headEvents.map(JournalEntryBranchHead.init)
        let grouped = Dictionary(grouping: heads, by: \.entryID)
        let conflicts = grouped
            .filter { $0.value.count > 1 }
            .map { JournalEntryBranchConflict(entryID: $0.key, heads: $0.value) }
            .sorted { $0.entryID.description < $1.entryID.description }
        let events = byHash.values.sorted {
            if $0.entryID.description != $1.entryID.description {
                return $0.entryID.description < $1.entryID.description
            }
            if $0.operationID.uuidString != $1.operationID.uuidString {
                return $0.operationID.uuidString < $1.operationID.uuidString
            }
            return $0.selfHash < $1.selfHash
        }
        return JournalEntryBranchSnapshot(
            events: events,
            heads: heads,
            conflicts: conflicts,
            incompleteOperationIDs: incompleteOperationIDs.sorted {
                $0.uuidString < $1.uuidString
            }
        )
    }

    private static func validateAcyclic(
        eventsByHash: [String: JournalEntryBranchEvent]
    ) throws {
        enum VisitState { case visiting, visited }
        var states: [String: VisitState] = [:]

        func visit(_ hash: String) throws {
            if states[hash] == .visiting {
                throw JournalEntryBranchLogError.invalidEvent("parent graph cycle")
            }
            if states[hash] == .visited { return }
            states[hash] = .visiting
            guard let event = eventsByHash[hash] else { return }
            for parent in event.parentEventHashes {
                try visit(parent)
            }
            states[hash] = .visited
        }

        for hash in eventsByHash.keys {
            try visit(hash)
        }
    }
}

public enum JournalEntryBranchAppendResult: Equatable, Sendable {
    case appended
    case alreadyPresent
}

enum JournalEntryBranchLogFaultPoint: Equatable, Sendable {
    case afterEventFileSync
    case afterParentDirectorySync
}

/// Descriptor-rooted append-only store at
/// `.localjournal/entry-branches/v1/events/<EntryID>/<OperationID>.json`.
public struct JournalEntryBranchLog: Sendable {
    public let rootURL: URL

    static let maximumEventBytes = 8 * 1_024 * 1_024
    static let maximumEventCount = 50_000
    static let maximumReceiptBytes = 1 * 1_024 * 1_024
    static let maximumReceiptCount = 50_000

    /// An event file that is still unreadable after this long is treated as
    /// the leftover of an interrupted write that will never complete, so it
    /// stops holding its entry. Before that it may still be arriving.
    static let abandonedUnreadableEventAge: TimeInterval = 10 * 60

    private let fileSystem: POSIXJournalFileSystem
    private let faultInjector: (@Sendable (JournalEntryBranchLogFaultPoint) throws -> Void)?
    private let now: @Sendable () -> Date

    public init(rootURL: URL) throws {
        let standardized = rootURL.standardizedFileURL
        self.rootURL = standardized
        self.fileSystem = try POSIXJournalFileSystem(rootURL: standardized)
        self.faultInjector = nil
        self.now = { Date() }
    }

    init(
        testingRootURL rootURL: URL,
        faultInjector: (@Sendable (JournalEntryBranchLogFaultPoint) throws -> Void)?,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        let standardized = rootURL.standardizedFileURL
        self.rootURL = standardized
        self.fileSystem = try POSIXJournalFileSystem(rootURL: standardized)
        self.faultInjector = faultInjector
        self.now = now
    }

    public func append(
        _ event: JournalEntryBranchEvent
    ) throws -> JournalEntryBranchAppendResult {
        let current = try load()
        let wasPresent = current.events.contains { $0.selfHash == event.selfHash }
        _ = try appendBatch([event], validatedAgainst: current)
        return wasPresent ? .alreadyPresent : .appended
    }

    /// Appends one already-authorized logical operation without rescanning the
    /// full history for every member. The caller must hold the repository's
    /// root lock and canonical-access grant from the moment `current` was
    /// loaded until this method returns. The final graph is validated in memory
    /// before any event file is created; an error after one durable member may
    /// still leave a crash-partial operation, which declared membership keeps
    /// out of the authoritative head set until an exact retry completes it.
    func appendBatch(
        _ events: [JournalEntryBranchEvent],
        validatedAgainst current: JournalEntryBranchSnapshot
    ) throws -> JournalEntryBranchSnapshot {
        guard !events.isEmpty else {
            throw JournalEntryBranchLogError.invalidEvent("empty append batch")
        }
        guard events.count <= Self.maximumEventCount,
              current.events.count <= Self.maximumEventCount else {
            throw JournalEntryBranchLogError.malformedStorage(
                "branch event count exceeds safety budget"
            )
        }
        for event in events {
            try event.validate()
        }
        let existingHashes = Set(current.events.map(\.selfHash))
        let newEventCount = Set(
            events.lazy.filter { !existingHashes.contains($0.selfHash) }
                .map(\.selfHash)
        ).count
        guard current.events.count + newEventCount <= Self.maximumEventCount else {
            throw JournalEntryBranchLogError.malformedStorage(
                "branch event count exceeds safety budget"
            )
        }
        var final = try JournalEntryBranchGraph.validate(
            events: current.events + events
        )
        final.projectionReceipts = current.projectionReceipts
        final.pendingDeliveryEntryIDs = current.pendingDeliveryEntryIDs
        for event in events.sorted(by: {
            if $0.entryID.description != $1.entryID.description {
                return $0.entryID.description < $1.entryID.description
            }
            return $0.selfHash < $1.selfHash
        }) {
            try appendPrepared(event)
        }
        return final
    }

    /// Records immutable completion evidence only after the caller has compared
    /// every projection artifact byte-for-byte while holding canonical access
    /// and the root lock. Exact repeats are idempotent; mismatches fail closed.
    func recordProjectionComplete(
        events: [JournalEntryBranchEvent]
    ) throws -> JournalEntryBranchProjectionReceipt {
        let receipt = try JournalEntryBranchProjectionReceipt.make(events: events)
        let bytes = try receipt.canonicalJSONData()
        guard bytes.count <= Self.maximumReceiptBytes else {
            throw JournalEntryBranchLogError.malformedStorage(
                "projection receipt exceeds size budget"
            )
        }
        try prepareProjectionReceiptNamespace()
        let destination = projectionReceiptURL(for: receipt.operationID)
        switch try fileSystem.itemType(at: destination) {
        case .missing:
            do {
                try fileSystem.writeNewRegularFile(bytes, to: destination)
            } catch {
                guard try fileSystem.itemType(at: destination) == .regularFile,
                      try fileSystem.readRegularFile(
                        at: destination,
                        maximumBytes: Self.maximumReceiptBytes
                      ) == bytes else {
                    throw error
                }
            }
            try fileSystem.synchronizeRegularFile(at: destination)
            try fileSystem.synchronizeDirectory(at: projectionReceiptsRootURL)
        case .regularFile:
            let existing = try fileSystem.readRegularFile(
                at: destination,
                maximumBytes: Self.maximumReceiptBytes
            )
            if existing != bytes {
                // Receipt bytes are deterministic, so an empty file or a
                // strict prefix is an interrupted write of this same receipt.
                // Without finishing it the operation could never be marked
                // projected and its entry would stay held. If File Provider
                // misses this rename, other devices still record the same
                // receipt themselves once they see the exact projection.
                guard Self.isInterruptedWrite(existing, of: bytes) else {
                    throw JournalEntryBranchLogError.operationPayloadMismatch(
                        receipt.operationID
                    )
                }
                try replaceAtomically(bytes, at: destination)
            }
            try fileSystem.synchronizeRegularFile(at: destination)
            try fileSystem.synchronizeDirectory(at: projectionReceiptsRootURL)
        default:
            throw JournalEntryBranchLogError.malformedStorage(
                "projection receipt destination is unsafe"
            )
        }
        return receipt
    }

    private func appendPrepared(_ event: JournalEntryBranchEvent) throws {
        let bytes = try event.canonicalJSONData()
        guard bytes.count <= Self.maximumEventBytes else {
            throw JournalEntryBranchLogError.malformedStorage(
                "branch event exceeds size budget"
            )
        }
        try prepareNamespace(for: event.entryID)
        let destination = eventURL(for: event)

        switch try fileSystem.itemType(at: destination) {
        case .missing:
            // Created in place on purpose: File Provider reliably discovers
            // a new file at its final name, not a hidden temporary renamed
            // into place. Readers treat an interrupted write here as an
            // unreadable event that holds only its entry.
            do {
                try fileSystem.writeNewRegularFile(bytes, to: destination)
            } catch {
                if try existingEvent(at: destination, equals: bytes) {
                    try makeExistingEventDurable(at: destination)
                    return
                }
                if try fileSystem.itemType(at: destination) == .regularFile {
                    throw JournalEntryBranchLogError.operationPayloadMismatch(
                        event.operationID
                    )
                }
                throw error
            }
            // `writeNewRegularFile` already uses F_FULLFSYNC/fsync on the
            // retained descriptor. Re-open through the root anchor as an
            // additional identity check before committing the directory name.
            try fileSystem.synchronizeRegularFile(at: destination)
            try faultInjector?(.afterEventFileSync)
            try fileSystem.synchronizeDirectory(
                at: destination.deletingLastPathComponent()
            )
            try faultInjector?(.afterParentDirectorySync)
            return

        case .regularFile:
            guard try existingEvent(at: destination, equals: bytes) else {
                throw JournalEntryBranchLogError.operationPayloadMismatch(
                    event.operationID
                )
            }
            try makeExistingEventDurable(at: destination)
            return

        default:
            throw JournalEntryBranchLogError.malformedStorage(
                "event destination is not a regular file"
            )
        }
    }

    public func load() throws -> JournalEntryBranchSnapshot {
        guard try requireDirectoryOrMissing(hiddenRootURL, label: "hidden root") else {
            return try JournalEntryBranchGraph.validate(events: [])
        }
        guard try requireDirectoryOrMissing(branchRootURL, label: "branch root") else {
            return try JournalEntryBranchGraph.validate(events: [])
        }
        guard try requireDirectoryOrMissing(versionRootURL, label: "version root") else {
            return try JournalEntryBranchGraph.validate(events: [])
        }
        guard try requireDirectoryOrMissing(eventsRootURL, label: "events root") else {
            return try JournalEntryBranchGraph.validate(events: [])
        }

        var events: [JournalEntryBranchEvent] = []
        var pendingDeliveryEntryIDs: Set<EntryID> = []
        let entryDirectories = try fileSystem.contentsOfDirectory(at: eventsRootURL)
            .filter { !Self.isHidden($0) }
        for entryDirectory in entryDirectories
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let directoryName = entryDirectory.lastPathComponent
            let entryID: EntryID
            do {
                entryID = try EntryID(directoryName)
            } catch {
                throw JournalEntryBranchLogError.malformedStorage(
                    "noncanonical entry directory"
                )
            }
            guard entryID.description == directoryName,
                  try fileSystem.itemType(at: entryDirectory) == .directory
            else {
                throw JournalEntryBranchLogError.malformedStorage(
                    "entry directory is unsafe or noncanonical"
                )
            }

            let eventFiles = try fileSystem.contentsOfDirectory(at: entryDirectory)
                .filter { !Self.isHidden($0) }
            guard events.count + eventFiles.count <= Self.maximumEventCount else {
                throw JournalEntryBranchLogError.malformedStorage(
                    "branch event count exceeds safety budget"
                )
            }
            for eventFile in eventFiles
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let filename = eventFile.lastPathComponent
                // Events are named by their operation ID. Anything else in
                // the folder (an iCloud conflict copy such as "<id> 2.json",
                // a stray file) is not an event: skip it instead of failing
                // history for every entry on every device. Real events are
                // still hash-chained and validated below.
                guard filename.hasSuffix(".json") else { continue }
                let stem = String(filename.dropLast(5))
                guard let operationID = UUID(uuidString: stem),
                      operationID.uuidString.lowercased() == stem
                else { continue }
                guard try fileSystem.itemType(at: eventFile) == .regularFile else {
                    throw JournalEntryBranchLogError.malformedStorage(
                        "event filename or type is invalid"
                    )
                }
                // Event files are immutable and named by operation ID. One
                // already read, decoded and validated at the same modification
                // time needs none of that again; re-verifying hundreds of
                // events on every inspection and write took seconds on a phone.
                let cacheKey = (try? fileSystem.modificationDate(at: eventFile)).flatMap { $0 }
                    .map { "\(eventFile.path)|\($0.timeIntervalSince1970)" }
                if let cacheKey,
                   let cached = Self.verifiedEvents.event(for: cacheKey),
                   cached.entryID == entryID,
                   cached.operationID == operationID {
                    events.append(cached)
                    continue
                }
                // An empty, cut-short or not-yet-downloaded event is what an
                // interrupted or still-arriving write looks like. It is left
                // out of the graph and holds only its own entry, instead of
                // failing history for every entry on every device. Events
                // that decode but do not validate still fail closed below.
                let bytes: Data
                do {
                    bytes = try fileSystem.readRegularFile(
                        at: eventFile,
                        maximumBytes: Self.maximumEventBytes
                    )
                } catch let error as JournalFileSystemError
                    where Self.isTransientReadFailure(error) {
                    noteUnreadable(eventFile, entryID, &pendingDeliveryEntryIDs)
                    continue
                }
                let event: JournalEntryBranchEvent
                do {
                    guard !bytes.isEmpty else {
                        throw JournalEntryBranchLogError.malformedStorage(
                            "branch event is empty"
                        )
                    }
                    event = try JournalEntryBranchCanonicalCodec.decodeEvent(bytes)
                } catch {
                    noteUnreadable(eventFile, entryID, &pendingDeliveryEntryIDs)
                    continue
                }
                do {
                    try event.validate()
                } catch let error as JournalEntryBranchLogError {
                    throw error
                } catch {
                    throw JournalEntryBranchLogError.malformedStorage(
                        "event payload cannot be decoded"
                    )
                }
                guard event.entryID == entryID,
                      event.operationID == operationID,
                      try event.canonicalJSONData() == bytes
                else {
                    throw JournalEntryBranchLogError.malformedStorage(
                        "filename, payload, or canonical encoding mismatch"
                    )
                }
                if let cacheKey { Self.verifiedEvents.store(event, for: cacheKey) }
                events.append(event)
            }
        }
        // iCloud may deliver a child before its parent. Such an event cannot
        // be validated or used yet, so it waits outside the graph and holds
        // its own entry instead of failing history for every entry.
        var presentHashes = Set(events.map(\.selfHash))
        var removedOrphan = true
        while removedOrphan {
            removedOrphan = false
            events.removeAll { event in
                guard event.parentEventHashes.contains(where: {
                    !presentHashes.contains($0)
                }) else { return false }
                presentHashes.remove(event.selfHash)
                noteUnreadable(
                    eventURL(for: event),
                    event.entryID,
                    &pendingDeliveryEntryIDs
                )
                removedOrphan = true
                return true
            }
        }
        var snapshot = try JournalEntryBranchGraph.validate(events: events)
        snapshot.projectionReceipts = try loadProjectionReceipts(
            events: snapshot.events
        )
        snapshot.pendingDeliveryEntryIDs = pendingDeliveryEntryIDs.sorted {
            $0.description < $1.description
        }
        return snapshot
    }

    private static let verifiedEvents = VerifiedEventCache()

    private final class VerifiedEventCache: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String: JournalEntryBranchEvent] = [:]
        private let capacity = 8192

        func event(for key: String) -> JournalEntryBranchEvent? {
            lock.lock()
            defer { lock.unlock() }
            return events[key]
        }

        func store(_ event: JournalEntryBranchEvent, for key: String) {
            lock.lock()
            defer { lock.unlock() }
            if events.count >= capacity { events.removeAll(keepingCapacity: true) }
            events[key] = event
        }
    }

    /// Records an unreadable event's entry as held unless the file has sat
    /// unreadable long enough to be an abandoned interrupted write.
    private func noteUnreadable(
        _ eventFile: URL,
        _ entryID: EntryID,
        _ unreadable: inout Set<EntryID>
    ) {
        if let written = try? fileSystem.modificationDate(at: eventFile),
           now().timeIntervalSince(written) >= Self.abandonedUnreadableEventAge {
            return
        }
        unreadable.insert(entryID)
    }

    /// Read failures File Provider reports while a file is still being
    /// downloaded or replaced. Anything else (identity, permission, unsafe
    /// ancestors) is not a delivery state and still fails closed.
    private static func isTransientReadFailure(
        _ error: JournalFileSystemError
    ) -> Bool {
        guard case .posix(_, _, let code) = error else { return false }
        return [EAGAIN, EBUSY, EINTR, ENODATA, ETIMEDOUT, EDEADLK, ENOENT]
            .contains(code)
    }

    /// When the event file was last written, as an age signal only. Nil when
    /// the file is unavailable.
    func modificationDate(of event: JournalEntryBranchEvent) -> Date? {
        try? fileSystem.modificationDate(at: eventURL(for: event))
    }

    private var hiddenRootURL: URL {
        rootURL.appendingPathComponent(".localjournal", isDirectory: true)
    }

    private var branchRootURL: URL {
        hiddenRootURL.appendingPathComponent("entry-branches", isDirectory: true)
    }

    private var versionRootURL: URL {
        branchRootURL.appendingPathComponent("v1", isDirectory: true)
    }

    private var eventsRootURL: URL {
        versionRootURL.appendingPathComponent("events", isDirectory: true)
    }

    private var projectionReceiptsRootURL: URL {
        versionRootURL.appendingPathComponent(
            "projection-receipts",
            isDirectory: true
        )
    }

    private func entryDirectoryURL(for entryID: EntryID) -> URL {
        eventsRootURL.appendingPathComponent(entryID.description, isDirectory: true)
    }

    private func eventURL(for event: JournalEntryBranchEvent) -> URL {
        entryDirectoryURL(for: event.entryID).appendingPathComponent(
            "\(event.operationID.uuidString.lowercased()).json",
            isDirectory: false
        )
    }

    private func projectionReceiptURL(for operationID: UUID) -> URL {
        projectionReceiptsRootURL.appendingPathComponent(
            "\(operationID.uuidString.lowercased()).json",
            isDirectory: false
        )
    }

    private func prepareNamespace(for entryID: EntryID) throws {
        try ensurePrivateDirectory(hiddenRootURL, parent: rootURL)
        try ensurePrivateDirectory(branchRootURL, parent: hiddenRootURL)
        try ensurePrivateDirectory(versionRootURL, parent: branchRootURL)
        try ensurePrivateDirectory(eventsRootURL, parent: versionRootURL)
        try ensurePrivateDirectory(
            entryDirectoryURL(for: entryID),
            parent: eventsRootURL
        )
    }

    private func prepareProjectionReceiptNamespace() throws {
        try ensurePrivateDirectory(hiddenRootURL, parent: rootURL)
        try ensurePrivateDirectory(branchRootURL, parent: hiddenRootURL)
        try ensurePrivateDirectory(versionRootURL, parent: branchRootURL)
        try ensurePrivateDirectory(
            projectionReceiptsRootURL,
            parent: versionRootURL
        )
    }

    private func loadProjectionReceipts(
        events: [JournalEntryBranchEvent]
    ) throws -> [JournalEntryBranchProjectionReceipt] {
        guard try requireDirectoryOrMissing(
            projectionReceiptsRootURL,
            label: "projection receipts root"
        ) else { return [] }
        let files = try fileSystem.contentsOfDirectory(at: projectionReceiptsRootURL)
        guard files.count <= Self.maximumReceiptCount else {
            throw JournalEntryBranchLogError.malformedStorage(
                "projection receipt count exceeds safety budget"
            )
        }
        let byOperation = Dictionary(grouping: events, by: \.operationID)
        // A receipt is only evidence that a projection was once exact. One
        // that is hidden, misnamed (an iCloud conflict copy of identical
        // bytes), not readable yet, or whose events have not all arrived is
        // simply not evidence yet; the operation then counts as unfinished.
        // A readable receipt that contradicts its arrived events still
        // fails closed.
        var receipts: [JournalEntryBranchProjectionReceipt] = []
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where !Self.isHidden(url) {
            let filename = url.lastPathComponent
            guard filename.hasSuffix(".json"),
                  let operationID = UUID(
                      uuidString: String(filename.dropLast(5))
                  ),
                  operationID.uuidString.lowercased()
                    == String(filename.dropLast(5)) else { continue }
            guard try fileSystem.itemType(at: url) == .regularFile else {
                throw JournalEntryBranchLogError.malformedStorage(
                    "projection receipt filename or operation is invalid"
                )
            }
            guard let operationEvents = byOperation[operationID] else {
                continue
            }
            let bytes: Data
            do {
                bytes = try fileSystem.readRegularFile(
                    at: url,
                    maximumBytes: Self.maximumReceiptBytes
                )
            } catch let error as JournalFileSystemError
                where Self.isTransientReadFailure(error) {
                continue
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .deferredToDate
            guard !bytes.isEmpty,
                  let receipt = try? decoder.decode(
                    JournalEntryBranchProjectionReceipt.self,
                    from: bytes
                  ) else { continue }
            if Set(receipt.eventHashes).isStrictSuperset(
                of: Set(operationEvents.map(\.selfHash))
            ) {
                continue
            }
            try receipt.validate(events: operationEvents)
            guard try receipt.canonicalJSONData() == bytes else {
                throw JournalEntryBranchLogError.malformedStorage(
                    "projection receipt encoding is noncanonical"
                )
            }
            receipts.append(receipt)
        }
        return receipts
    }

    private func ensurePrivateDirectory(_ url: URL, parent: URL) throws {
        let prior = try fileSystem.itemType(at: url)
        guard prior == .missing || prior == .directory else {
            throw JournalEntryBranchLogError.malformedStorage(
                "branch namespace component is not a directory"
            )
        }
        try fileSystem.createDirectory(at: url)
        if prior == .missing {
            try fileSystem.synchronizeDirectory(at: url)
            try fileSystem.synchronizeDirectory(at: parent)
        }
    }

    private func requireDirectoryOrMissing(_ url: URL, label: String) throws -> Bool {
        switch try fileSystem.itemType(at: url) {
        case .missing:
            return false
        case .directory:
            return true
        default:
            throw JournalEntryBranchLogError.malformedStorage(
                "\(label) is not a directory"
            )
        }
    }

    /// Writes `bytes` to a hidden sibling, makes it durable, then renames it
    /// over `destination`. A crash leaves only a hidden temporary, which
    /// every reader skips.
    private func replaceAtomically(_ bytes: Data, at destination: URL) throws {
        let directory = destination.deletingLastPathComponent()
        let prefix = ".\(destination.lastPathComponent)."
        // Leftovers of this same name's earlier interrupted attempt.
        for leftover in (try? fileSystem.contentsOfDirectory(at: directory)) ?? []
            where leftover.lastPathComponent.hasPrefix(prefix)
                && leftover.lastPathComponent.hasSuffix(".tmp") {
            try? fileSystem.removeRegularFile(at: leftover)
        }
        let temporary = directory.appendingPathComponent(
            "\(prefix)\(UUID().uuidString.lowercased()).tmp",
            isDirectory: false
        )
        try fileSystem.writeNewRegularFile(bytes, to: temporary)
        do {
            try fileSystem.moveReplacingRegularFile(
                at: temporary,
                to: destination
            )
        } catch {
            try? fileSystem.removeRegularFile(at: temporary)
            throw error
        }
    }

    /// An empty file or a strict prefix of the expected bytes is what an
    /// interrupted in-place write of those exact bytes leaves behind.
    private static func isInterruptedWrite(
        _ existing: Data,
        of expected: Data
    ) -> Bool {
        existing.count < expected.count && expected.starts(with: existing)
    }

    /// Hidden names are filesystem accessories (`.DS_Store`, iCloud
    /// placeholders, this log's own temporaries); they are never history.
    private static func isHidden(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix(".")
    }

    private func existingEvent(at url: URL, equals expected: Data) throws -> Bool {
        guard try fileSystem.itemType(at: url) == .regularFile else { return false }
        return try fileSystem.readRegularFile(
            at: url,
            maximumBytes: Self.maximumEventBytes
        ) == expected
    }

    private func makeExistingEventDurable(at url: URL) throws {
        try fileSystem.synchronizeRegularFile(at: url)
        try fileSystem.synchronizeDirectory(at: url.deletingLastPathComponent())
    }
}

private enum JournalEntryBranchCanonicalCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .deferredToDate
        return try encoder.encode(value)
    }

    static func encodeSidecar(_ sidecar: JournalSidecar) throws -> Data {
        // The canonical entry sidecar is persisted with ISO-8601 dates. Keep
        // the immutable branch snapshot byte/semantic representation identical
        // to that projection; deferred Date coding would retain subsecond
        // precision which the canonical JSON intentionally truncates.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(sidecar)
    }

    static func decodeSidecar(_ data: Data) throws -> JournalSidecar {
        let persistedDecoder = JSONDecoder()
        persistedDecoder.dateDecodingStrategy = .iso8601
        if let sidecar = try? persistedDecoder.decode(
            JournalSidecar.self,
            from: data
        ) {
            return sidecar
        }

        // V4 development builds before canonical projection parity encoded the
        // opaque sidecar Date with JSONEncoder's numeric deferred strategy.
        // Keep those immutable events readable, but never emit that format for
        // new events: current branch bytes must match persisted sidecar bytes.
        let legacyDecoder = JSONDecoder()
        legacyDecoder.dateDecodingStrategy = .deferredToDate
        return try legacyDecoder.decode(JournalSidecar.self, from: data)
    }

    static func decodeEvent(_ data: Data) throws -> JournalEntryBranchEvent {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        return try decoder.decode(JournalEntryBranchEvent.self, from: data)
    }

    static func digest(domain: String, data: Data) -> String {
        digestData(domain: domain, data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func digestData(domain: String, data: Data) -> Data {
        var scoped = Data(domain.utf8)
        scoped.append(0)
        scoped.append(data)
        return Data(SHA256.hash(data: scoped))
    }

    static func isCanonicalDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    static func deterministicUUID(from digest: Data) -> UUID {
        precondition(digest.count >= 16)
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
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
