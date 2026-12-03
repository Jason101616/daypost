import CryptoKit
import Foundation

public enum JournalLegacyManagedTranscodeError: Error, Equatable, Sendable {
    case missingEvidence
    case oversizedEvidence
    case invalidFrozenContext
    case invalidLegacyEvent
    case canonicalEvidenceMismatch
    case unsupportedLegacyOperation
    case invalidLegacySidecar
    case invalidPortableMediaEvidence
    case invalidMigrationRole
    case invalidValidatedInventoryBinding
}

/// Frozen migration handoff values. These are content-free digests and the
/// opaque random namespace chosen by the migration coordinator; no account,
/// device, filesystem, or journal-content field is accepted here.
public struct JournalLegacyManagedTranscodeContext: Equatable, Sendable {
    public let journalNamespaceID: String
    public let migrationEpochDigest: String
    public let migrationSeedDigest: String
    public let migrationManifestDigest: String
    public let managedLineageID: String
    public let sourceProtocolVersion: Int

    public init(
        journalNamespaceID: String,
        migrationEpochDigest: String,
        migrationSeedDigest: String,
        migrationManifestDigest: String,
        managedLineageID: String,
        sourceProtocolVersion: Int
    ) {
        self.journalNamespaceID = journalNamespaceID.lowercased()
        self.migrationEpochDigest = migrationEpochDigest.lowercased()
        self.migrationSeedDigest = migrationSeedDigest.lowercased()
        self.migrationManifestDigest = migrationManifestDigest.lowercased()
        self.managedLineageID = managedLineageID.lowercased()
        self.sourceProtocolVersion = sourceProtocolVersion
    }

    public static func frozen(
        journalNamespaceID: String,
        migrationEpochDigest: String,
        migrationSeedDigest: String,
        migrationManifestDigest: String,
        sourceProtocolVersion: Int
    ) throws -> Self {
        let namespace = journalNamespaceID.lowercased()
        let epoch = migrationEpochDigest.lowercased()
        let seed = migrationSeedDigest.lowercased()
        let manifest = migrationManifestDigest.lowercased()
        guard JournalLegacyManagedTranscodeCodec.isDigest(namespace),
              JournalLegacyManagedTranscodeCodec.isDigest(epoch),
              JournalLegacyManagedTranscodeCodec.isDigest(seed),
              JournalLegacyManagedTranscodeCodec.isDigest(manifest),
              sourceProtocolVersion > 0 else {
            throw JournalLegacyManagedTranscodeError.invalidFrozenContext
        }
        let context = Self(
            journalNamespaceID: namespace,
            migrationEpochDigest: epoch,
            migrationSeedDigest: seed,
            migrationManifestDigest: manifest,
            managedLineageID:
                JournalLegacyManagedTranscodeCodec.managedLineageID(
                    journalNamespaceID: namespace,
                    migrationEpochDigest: epoch,
                    migrationSeedDigest: seed
                ),
            sourceProtocolVersion: sourceProtocolVersion
        )
        try context.validate()
        return context
    }

    fileprivate func validate() throws {
        guard JournalLegacyManagedTranscodeCodec.isDigest(journalNamespaceID),
              JournalLegacyManagedTranscodeCodec.isDigest(
                migrationEpochDigest
              ),
              JournalLegacyManagedTranscodeCodec.isDigest(
                migrationSeedDigest
              ),
              JournalLegacyManagedTranscodeCodec.isDigest(
                migrationManifestDigest
              ),
              JournalLegacyManagedTranscodeCodec.isDigest(managedLineageID),
              managedLineageID
                == JournalLegacyManagedTranscodeCodec.managedLineageID(
                    journalNamespaceID: journalNamespaceID,
                    migrationEpochDigest: migrationEpochDigest,
                    migrationSeedDigest: migrationSeedDigest
                ),
              sourceProtocolVersion > 0 else {
            throw JournalLegacyManagedTranscodeError.invalidFrozenContext
        }
    }
}

public struct JournalLegacyManagedTranscodeResult: Equatable, Sendable {
    public let managedEvent: JournalManagedEventV1
    public let legacySourceDigest: String

    public init(
        managedEvent: JournalManagedEventV1,
        legacySourceDigest: String
    ) {
        self.managedEvent = managedEvent
        self.legacySourceDigest = legacySourceDigest
    }
}

/// Stateless deterministic bridge from one exact, already-validated legacy
/// branch event into one managed migration root. It never writes, moves,
/// repairs, or deletes the source evidence.
public struct JournalLegacyManagedTranscoder: Sendable {
    public static let maximumLegacyEvidenceBytes = 16 * 1024 * 1024

    public init() {}

    public func transcode(
        event: JournalEntryBranchEvent,
        canonicalLegacyEventBytes: Data,
        context: JournalLegacyManagedTranscodeContext,
        migrationRole: JournalManagedMigrationRole,
        validatedInventoryBinding: JournalLegacyValidatedImportBinding? = nil
    ) throws -> JournalLegacyManagedTranscodeResult {
        try transcode(
            event: event,
            canonicalLegacyEventBytes: canonicalLegacyEventBytes,
            context: context,
            migrationRole: migrationRole,
            validatedInventoryBinding: validatedInventoryBinding,
            validatedBindingSourceDigest: nil,
            validatedBindingEventHash: nil
        )
    }

    func transcodeValidatedImport(
        event: JournalEntryBranchEvent,
        canonicalLegacyEventBytes: Data,
        context: JournalLegacyManagedTranscodeContext,
        migrationRole: JournalManagedMigrationRole,
        validatedInventoryBinding: JournalLegacyValidatedImportBinding?,
        validatedBindingSourceDigest: String,
        validatedBindingEventHash: String
    ) throws -> JournalLegacyManagedTranscodeResult {
        try transcode(
            event: event,
            canonicalLegacyEventBytes: canonicalLegacyEventBytes,
            context: context,
            migrationRole: migrationRole,
            validatedInventoryBinding: validatedInventoryBinding,
            validatedBindingSourceDigest: validatedBindingSourceDigest,
            validatedBindingEventHash: validatedBindingEventHash
        )
    }

    private func transcode(
        event: JournalEntryBranchEvent,
        canonicalLegacyEventBytes: Data,
        context: JournalLegacyManagedTranscodeContext,
        migrationRole: JournalManagedMigrationRole,
        validatedInventoryBinding: JournalLegacyValidatedImportBinding?,
        validatedBindingSourceDigest: String?,
        validatedBindingEventHash: String?
    ) throws -> JournalLegacyManagedTranscodeResult {
        guard !canonicalLegacyEventBytes.isEmpty else {
            throw JournalLegacyManagedTranscodeError.missingEvidence
        }
        guard canonicalLegacyEventBytes.count
                <= Self.maximumLegacyEvidenceBytes else {
            throw JournalLegacyManagedTranscodeError.oversizedEvidence
        }
        try context.validate()

        let verifiedCanonicalBytes: Data
        do {
            try event.validate()
            verifiedCanonicalBytes = try event.canonicalJSONData()
        } catch {
            throw JournalLegacyManagedTranscodeError.invalidLegacyEvent
        }
        guard verifiedCanonicalBytes == canonicalLegacyEventBytes else {
            throw JournalLegacyManagedTranscodeError.canonicalEvidenceMismatch
        }
        // A single-event transcode must never make one member of a legacy
        // multi-entry operation visible. The Phase 3 importer must validate
        // and transcode those operations as one complete batch.
        guard event.operationEntryIDs == nil else {
            throw JournalLegacyManagedTranscodeError.unsupportedLegacyOperation
        }

        let legacySourceDigest = JournalLegacyManagedTranscodeCodec.digest(
            domain: "LocalJournal.LegacyManaged.Source.v1",
            data: canonicalLegacyEventBytes
        )
        let verifiedCreatedAtMilliseconds = try validatedCreatedAtMilliseconds(
            binding: validatedInventoryBinding,
            expectedSourceDigest:
                validatedBindingSourceDigest ?? legacySourceDigest,
            expectedEventHash: validatedBindingEventHash ?? event.selfHash,
            event: event,
            migrationRole: migrationRole
        )
        let semanticDigest = try semanticDigest(
            legacySourceDigest: legacySourceDigest,
            entryID: event.entryID,
            context: context,
            migrationRole: migrationRole
        )
        let operationID = JournalLegacyManagedTranscodeCodec.deterministicUUID(
            from: JournalLegacyManagedTranscodeCodec.digestData(
                domain: "LocalJournal.LegacyManaged.Operation.v1",
                data: Data(semanticDigest.utf8)
            )
        )
        let writer = JournalManagedWriterEvidence.deterministicMigration(
            JournalManagedMigrationWriterV1(
                managedLineageID: context.managedLineageID,
                migrationEpochDigest: context.migrationEpochDigest,
                migrationManifestDigest: context.migrationManifestDigest,
                sourceProtocolVersion: context.sourceProtocolVersion
            )
        )

        let managedEvent: JournalManagedEventV1
        switch event.payload {
        case .snapshot(let content):
            let snapshot = try managedSnapshot(
                from: content,
                legacyEvent: event,
                context: context,
                verifiedCreatedAtMilliseconds:
                    verifiedCreatedAtMilliseconds
            )
            managedEvent = try JournalManagedEventV1.snapshot(
                journalNamespaceID: context.journalNamespaceID,
                entryID: event.entryID,
                operationID: operationID,
                semanticCommandDigest: semanticDigest,
                parentEventHashes: [],
                writerEvidence: writer,
                legacySourceDigest: legacySourceDigest,
                migrationRole: migrationRole,
                snapshot: snapshot
            )

        case .tombstone:
            guard migrationRole == .visibleRoot else {
                throw JournalLegacyManagedTranscodeError.invalidMigrationRole
            }
            managedEvent = try JournalManagedEventV1.tombstone(
                journalNamespaceID: context.journalNamespaceID,
                entryID: event.entryID,
                operationID: operationID,
                semanticCommandDigest: semanticDigest,
                parentEventHashes: [],
                writerEvidence: writer,
                legacySourceDigest: legacySourceDigest,
                migrationRole: migrationRole,
                deletionSemantic: .permanent
            )
        }
        return JournalLegacyManagedTranscodeResult(
            managedEvent: managedEvent,
            legacySourceDigest: legacySourceDigest
        )
    }

    private func validatedCreatedAtMilliseconds(
        binding: JournalLegacyValidatedImportBinding?,
        expectedSourceDigest: String,
        expectedEventHash: String,
        event: JournalEntryBranchEvent,
        migrationRole: JournalManagedMigrationRole
    ) throws -> Int64? {
        guard let binding else { return nil }
        guard binding.sourceDigest == expectedSourceDigest,
              binding.entryID == event.entryID,
              binding.sourceEventHash.map({ $0 == expectedEventHash }) ?? true,
              binding.verifiedCreatedAtMilliseconds.map({ $0 >= 0 }) ?? true else {
            throw JournalLegacyManagedTranscodeError
                .invalidValidatedInventoryBinding
        }
        switch (binding.sourceKind, binding.rootKind, migrationRole) {
        case (.draftBaseAnchor, .draftBaseAnchor, .draftBaseAnchor):
            break
        case (.draftBaseAnchor, _, _),
             (_, .draftBaseAnchor, _),
             (_, _, .draftBaseAnchor):
            throw JournalLegacyManagedTranscodeError
                .invalidValidatedInventoryBinding
        default:
            break
        }
        return binding.verifiedCreatedAtMilliseconds
    }

    private func semanticDigest(
        legacySourceDigest: String,
        entryID: EntryID,
        context: JournalLegacyManagedTranscodeContext,
        migrationRole: JournalManagedMigrationRole
    ) throws -> String {
        var material = Data()
        JournalLegacyManagedTranscodeCodec.append(
            context.journalNamespaceID,
            to: &material
        )
        JournalLegacyManagedTranscodeCodec.append(
            context.migrationEpochDigest,
            to: &material
        )
        JournalLegacyManagedTranscodeCodec.append(
            context.migrationSeedDigest,
            to: &material
        )
        JournalLegacyManagedTranscodeCodec.append(
            context.migrationManifestDigest,
            to: &material
        )
        JournalLegacyManagedTranscodeCodec.append(
            context.managedLineageID,
            to: &material
        )
        JournalLegacyManagedTranscodeCodec.append(
            entryID.description,
            to: &material
        )
        JournalLegacyManagedTranscodeCodec.append(
            legacySourceDigest,
            to: &material
        )
        JournalLegacyManagedTranscodeCodec.append(
            migrationRole.rawValue,
            to: &material
        )
        return JournalLegacyManagedTranscodeCodec.digest(
            domain: "LocalJournal.LegacyManaged.Semantic.v1",
            data: material
        )
    }

    private func managedSnapshot(
        from content: JournalEntryBranchContent,
        legacyEvent: JournalEntryBranchEvent,
        context: JournalLegacyManagedTranscodeContext,
        verifiedCreatedAtMilliseconds: Int64?
    ) throws -> JournalManagedSnapshotV1 {
        let sidecar = try decodeLegacySidecar(content.canonicalSidecarJSON)
        let rawMedia = try rawMediaEvidence(content.canonicalSidecarJSON)
        guard rawMedia.media.count == sidecar.mediaRefs.count else {
            throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
        }

        var portableReferences: [JournalPortableMediaReference] = []
        portableReferences.reserveCapacity(sidecar.mediaRefs.count)
        var portableIDByCanonicalItem: [Data: JournalPortableMediaID] = [:]
        for (index, legacyReference) in sidecar.mediaRefs.enumerated() {
            let canonicalItem = rawMedia.media[index]
            let portableID = try JournalPortableMediaID.deterministicLegacy(
                journalNamespaceID: context.journalNamespaceID,
                entryID: legacyEvent.entryID,
                canonicalLegacyMediaItemBytes: canonicalItem
            )
            guard portableIDByCanonicalItem[canonicalItem] == nil else {
                throw JournalLegacyManagedTranscodeError.invalidPortableMediaEvidence
            }
            portableIDByCanonicalItem[canonicalItem] = portableID
            portableReferences.append(
                try portableReference(
                    id: portableID,
                    legacyReference: legacyReference
                )
            )
        }
        let pinnedIDs = try mappedIDs(
            rawMedia.pinned,
            using: portableIDByCanonicalItem
        )
        let hiddenIDs = try mappedIDs(
            rawMedia.hidden,
            using: portableIDByCanonicalItem
        )

        let updatedAtMilliseconds = try milliseconds(sidecar.updatedAt)
        do {
            return try JournalManagedSnapshotV1(
                journalDay: content.locator.dateString,
                title: sidecar.title,
                body: content.markdownBody,
                isStarred: sidecar.isStarred,
                isTrashed: sidecar.isTrashed,
                createdAtMilliseconds: verifiedCreatedAtMilliseconds,
                createdAtProvenance: verifiedCreatedAtMilliseconds == nil
                    ? .unknown : .verifiedLegacyRootCreate,
                updatedAtMilliseconds: updatedAtMilliseconds,
                portableMediaReferences: portableReferences,
                pinnedPortableMediaIDs: pinnedIDs,
                hiddenPortableMediaIDs: hiddenIDs
            )
        } catch let error as JournalManagedEventError {
            throw error
        } catch {
            throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
        }
    }

    private func decodeLegacySidecar(_ data: Data) throws -> JournalSidecar {
        let persisted = JSONDecoder()
        persisted.dateDecodingStrategy = .iso8601
        if let sidecar = try? persisted.decode(JournalSidecar.self, from: data) {
            return sidecar
        }
        let legacy = JSONDecoder()
        legacy.dateDecodingStrategy = .deferredToDate
        do {
            return try legacy.decode(JournalSidecar.self, from: data)
        } catch {
            throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
        }
    }

    private func rawMediaEvidence(_ data: Data) throws -> RawMediaEvidence {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
        }
        guard let dictionary = object as? [String: Any] else {
            throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
        }
        return try RawMediaEvidence(
            media: canonicalItems(dictionary["mediaRefs"]),
            pinned: canonicalItems(dictionary["pinnedMedia"]),
            hidden: canonicalItems(dictionary["hiddenMedia"])
        )
    }

    private func canonicalItems(_ value: Any?) throws -> [Data] {
        guard let value else { return [] }
        guard let items = value as? [Any] else {
            throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
        }
        return try items.map { item in
            guard JSONSerialization.isValidJSONObject(item) else {
                throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
            }
            do {
                return try JSONSerialization.data(
                    withJSONObject: item,
                    options: [.sortedKeys, .withoutEscapingSlashes]
                )
            } catch {
                throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
            }
        }
    }

    private func mappedIDs(
        _ canonicalItems: [Data],
        using mapping: [Data: JournalPortableMediaID]
    ) throws -> [JournalPortableMediaID] {
        try canonicalItems.map { item in
            guard let id = mapping[item] else {
                throw JournalLegacyManagedTranscodeError.invalidPortableMediaEvidence
            }
            return id
        }
    }

    private func portableReference(
        id: JournalPortableMediaID,
        legacyReference: MediaRef
    ) throws -> JournalPortableMediaReference {
        let kind: JournalPortableMediaKind
        switch legacyReference.mediaType {
        case .photo:
            kind = .image
        case .video:
            kind = .video
        case .unknown:
            kind = .unknown
        }

        let captureDate = try legacyReference.creationDate.map(milliseconds)
        let duration: Int64?
        if let seconds = legacyReference.duration {
            duration = try milliseconds(seconds: seconds)
        } else {
            duration = nil
        }
        let location: JournalPortableMediaLocation?
        switch (legacyReference.latitude, legacyReference.longitude) {
        case (nil, nil):
            location = nil
        case let (latitude?, longitude?):
            location = JournalPortableMediaLocation(
                latitude: latitude,
                longitude: longitude
            )
        default:
            throw JournalLegacyManagedTranscodeError.invalidPortableMediaEvidence
        }
        let contentHash: String?
        if let candidate = legacyReference.externalContentHash {
            let normalized = candidate.lowercased()
            guard JournalLegacyManagedTranscodeCodec.isDigest(normalized) else {
                throw JournalLegacyManagedTranscodeError.invalidPortableMediaEvidence
            }
            contentHash = normalized
        } else {
            contentHash = nil
        }
        do {
            return try JournalPortableMediaReference(
                id: id,
                kind: kind,
                captureDateMilliseconds: captureDate,
                durationMilliseconds: duration,
                pixelWidth: legacyReference.pixelWidth,
                pixelHeight: legacyReference.pixelHeight,
                location: location,
                managedBlobContentHash: contentHash
            )
        } catch {
            throw JournalLegacyManagedTranscodeError.invalidPortableMediaEvidence
        }
    }

    private func milliseconds(_ date: Date) throws -> Int64 {
        try milliseconds(seconds: date.timeIntervalSince1970)
    }

    private func milliseconds(seconds: TimeInterval) throws -> Int64 {
        let value = seconds * 1_000
        guard seconds.isFinite,
              seconds >= 0,
              value.isFinite,
              value <= Double(Int64.max) else {
            throw JournalLegacyManagedTranscodeError.invalidLegacySidecar
        }
        return Int64(value.rounded(.toNearestOrAwayFromZero))
    }
}

private struct RawMediaEvidence {
    let media: [Data]
    let pinned: [Data]
    let hidden: [Data]
}

private enum JournalLegacyManagedTranscodeCodec {
    static func managedLineageID(
        journalNamespaceID: String,
        migrationEpochDigest: String,
        migrationSeedDigest: String
    ) -> String {
        var material = Data()
        append(journalNamespaceID, to: &material)
        append(migrationEpochDigest, to: &material)
        append(migrationSeedDigest, to: &material)
        return digest(
            domain: "LocalJournal.ManagedLineage.v1",
            data: material
        )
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

    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    static func append(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        var count = UInt64(bytes.count).bigEndian
        Swift.withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        data.append(bytes)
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
