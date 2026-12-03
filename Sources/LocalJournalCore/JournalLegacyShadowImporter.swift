import CryptoKit
import Foundation

public enum JournalLegacyShadowImportError: Error, Equatable, Sendable {
    case missingHandoff
    case invalidHandoff
    case invalidBatchLimit
    case duplicateSourceArtifact
    case sourceManifestMismatch
    case canonicalEvidenceMismatch
    case invalidLegacyEvent
    case incompletePair
    case incompleteOperation
    case unmaterializedSource
    case missingSidecar
    case corruptSidecar
    case unsupportedSidecarVersion(Int)
    case invalidMigrationRole
    case invalidLedger
    case transcodeFailed
}

public enum JournalLegacySidecarClassification: Equatable, Sendable {
    case supportedV1
    case supportedV2
    case supportedV3
    case unsupportedFuture(version: Int)
    case corrupt
}

public enum JournalLegacyImportSourceKind: String, Codable, Sendable {
    case branchHead
    case conflictHead
    case exactPair
    case draftBaseAnchor
}

public enum JournalLegacyImportPairState: String, Codable, Sendable {
    case complete
    case notApplicable
    case missingMarkdown
    case missingSidecar
}

public enum JournalLegacyImportOperationState: String, Codable, Sendable {
    case complete
    case incomplete
}

public enum JournalLegacyImportMaterializationState: String, Codable, Sendable {
    case materialized
    case placeholder
    case incompleteMetadata
}

/// One exact, already-inventoried legacy root. The importer never opens or
/// mutates a legacy journal path; its caller must supply bytes from a stable,
/// validated, read-only snapshot.
public struct JournalLegacyShadowImportArtifact: Equatable, Sendable {
    public let sourceKind: JournalLegacyImportSourceKind
    public let event: JournalEntryBranchEvent
    public let canonicalLegacyEventBytes: Data
    public let canonicalSidecarBytes: Data?
    public let migrationRole: JournalManagedMigrationRole
    public let pairState: JournalLegacyImportPairState
    public let operationState: JournalLegacyImportOperationState
    public let materializationState: JournalLegacyImportMaterializationState
    public let validatedInventoryBinding: JournalLegacyValidatedImportBinding?

    public init(
        sourceKind: JournalLegacyImportSourceKind,
        event: JournalEntryBranchEvent,
        canonicalLegacyEventBytes: Data,
        canonicalSidecarBytes: Data?,
        migrationRole: JournalManagedMigrationRole,
        pairState: JournalLegacyImportPairState,
        operationState: JournalLegacyImportOperationState,
        materializationState: JournalLegacyImportMaterializationState,
        validatedInventoryBinding: JournalLegacyValidatedImportBinding? = nil
    ) {
        self.sourceKind = sourceKind
        self.event = event
        self.canonicalLegacyEventBytes = canonicalLegacyEventBytes
        self.canonicalSidecarBytes = canonicalSidecarBytes
        self.migrationRole = migrationRole
        self.pairState = pairState
        self.operationState = operationState
        self.materializationState = materializationState
        self.validatedInventoryBinding = validatedInventoryBinding
    }

    public func with(
        canonicalLegacyEventBytes: Data? = nil,
        canonicalSidecarBytes: Data? = nil,
        pairState: JournalLegacyImportPairState? = nil,
        operationState: JournalLegacyImportOperationState? = nil,
        materializationState: JournalLegacyImportMaterializationState? = nil
    ) -> Self {
        Self(
            sourceKind: sourceKind,
            event: event,
            canonicalLegacyEventBytes:
                canonicalLegacyEventBytes ?? self.canonicalLegacyEventBytes,
            canonicalSidecarBytes:
                canonicalSidecarBytes ?? self.canonicalSidecarBytes,
            migrationRole: migrationRole,
            pairState: pairState ?? self.pairState,
            operationState: operationState ?? self.operationState,
            materializationState:
                materializationState ?? self.materializationState,
            validatedInventoryBinding: validatedInventoryBinding
        )
    }

    /// Test/fixture helper for representing a legacy event whose source graph
    /// has already proven the named multi-entry operation complete. Import
    /// deliberately removes that historical membership from each migration
    /// root while retaining these exact canonical bytes as source evidence.
    public func declaringLegacyOperation(
        operationID: UUID,
        semanticCommandDigest: String,
        members: [EntryID]
    ) throws -> Self {
        var declared = event
        declared.operationID = operationID
        declared.semanticCommandDigest = semanticCommandDigest.lowercased()
        declared.operationEntryIDs = members.sorted {
            $0.description < $1.description
        }
        do {
            if declared.projection == nil {
                declared.projection = try JournalEntryBranchProjection(
                    mutations: [
                        JournalEntryBranchProjectionMutation(
                            relativePath: "migration-fixture/\(operationID.uuidString.lowercased()).marker",
                            newData: nil
                        ),
                    ]
                )
            }
            declared.writerAcknowledgement.protocolVersion = .branchSnapshotV4
            declared.selfHash = try declared.recomputedSelfHash()
            let bytes = try declared.canonicalJSONData()
            return Self(
                sourceKind: sourceKind,
                event: declared,
                canonicalLegacyEventBytes: bytes,
                canonicalSidecarBytes: canonicalSidecarBytes,
                migrationRole: migrationRole,
                pairState: pairState,
                operationState: operationState,
                materializationState: materializationState,
                validatedInventoryBinding: validatedInventoryBinding
            )
        } catch {
            throw JournalLegacyShadowImportError.invalidLegacyEvent
        }
    }

    fileprivate var descriptor: JournalLegacyShadowImportDescriptor {
        JournalLegacyShadowImportDescriptor(
            sourceKind: sourceKind,
            sourceDigest: JournalLegacyShadowImportCodec.digest(
                domain: "LocalJournal.LegacyManaged.Source.v1",
                data: canonicalLegacyEventBytes
            ),
            sidecarDigest: canonicalSidecarBytes.map {
                JournalLegacyShadowImportCodec.digest(
                    domain: "LocalJournal.LegacyManaged.SidecarEvidence.v1",
                    data: $0
                )
            },
            migrationRole: migrationRole,
            pairState: pairState,
            operationState: operationState,
            materializationState: materializationState,
            validatedInventoryBinding: validatedInventoryBinding
        )
    }
}

public struct JournalLegacyShadowImportDescriptor: Codable, Equatable, Sendable {
    public let sourceKind: JournalLegacyImportSourceKind
    public let sourceDigest: String
    public let sidecarDigest: String?
    public let migrationRole: JournalManagedMigrationRole
    public let pairState: JournalLegacyImportPairState
    public let operationState: JournalLegacyImportOperationState
    public let materializationState: JournalLegacyImportMaterializationState
    public let validatedInventoryBinding: JournalLegacyValidatedImportBinding?

    fileprivate var sortKey: String {
        [
            sourceKind.rawValue,
            sourceDigest,
            sidecarDigest ?? "",
            migrationRole.rawValue,
        ].joined(separator: "\u{0}")
    }
}

/// Content-free, portable handoff owned by the designated migration
/// coordinator. It binds the exact source manifest to the random namespace,
/// epoch, and seed used by deterministic transcode.
public struct JournalLegacyShadowImportHandoff: Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let sourceFingerprint: String
    public let artifactDescriptors: [JournalLegacyShadowImportDescriptor]
    public let context: JournalLegacyManagedTranscodeContext

    public static func freeze(
        artifacts: [JournalLegacyShadowImportArtifact],
        journalNamespaceID: String,
        migrationEpochDigest: String,
        migrationSeedDigest: String,
        sourceProtocolVersion: Int
    ) throws -> Self {
        try JournalLegacyShadowImporter.preflightArtifacts(artifacts)
        let descriptors = try JournalLegacyShadowImporter.sortedDescriptors(
            for: artifacts
        )
        let fingerprint = JournalLegacyShadowImportCodec.digest(
            domain: "LocalJournal.LegacyShadow.SourceFingerprint.v1",
            data: try JournalLegacyShadowImportCodec.encode(descriptors)
        )
        let material = ManifestMaterial(
            schemaVersion: currentSchemaVersion,
            journalNamespaceID: journalNamespaceID.lowercased(),
            migrationEpochDigest: migrationEpochDigest.lowercased(),
            migrationSeedDigest: migrationSeedDigest.lowercased(),
            sourceProtocolVersion: sourceProtocolVersion,
            sourceFingerprint: fingerprint,
            artifactDescriptors: descriptors
        )
        let manifestDigest = JournalLegacyShadowImportCodec.digest(
            domain: "LocalJournal.LegacyShadow.Manifest.v1",
            data: try JournalLegacyShadowImportCodec.encode(material)
        )
        let context: JournalLegacyManagedTranscodeContext
        do {
            context = try .frozen(
                journalNamespaceID: journalNamespaceID,
                migrationEpochDigest: migrationEpochDigest,
                migrationSeedDigest: migrationSeedDigest,
                migrationManifestDigest: manifestDigest,
                sourceProtocolVersion: sourceProtocolVersion
            )
        } catch {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        return Self(
            schemaVersion: currentSchemaVersion,
            sourceFingerprint: fingerprint,
            artifactDescriptors: descriptors,
            context: context
        )
    }

    fileprivate init(
        schemaVersion: Int,
        sourceFingerprint: String,
        artifactDescriptors: [JournalLegacyShadowImportDescriptor],
        context: JournalLegacyManagedTranscodeContext
    ) {
        self.schemaVersion = schemaVersion
        self.sourceFingerprint = sourceFingerprint
        self.artifactDescriptors = artifactDescriptors
        self.context = context
    }

    public func canonicalJSONData() throws -> Data {
        try validate()
        return try JournalLegacyShadowImportCodec.encode(
            PortableEnvelope(handoff: self)
        )
    }

    public static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        let envelope: PortableEnvelope
        do {
            envelope = try JSONDecoder().decode(
                PortableEnvelope.self,
                from: data
            )
        } catch {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        let context: JournalLegacyManagedTranscodeContext
        do {
            context = try .frozen(
                journalNamespaceID: envelope.journalNamespaceID,
                migrationEpochDigest: envelope.migrationEpochDigest,
                migrationSeedDigest: envelope.migrationSeedDigest,
                migrationManifestDigest: envelope.migrationManifestDigest,
                sourceProtocolVersion: envelope.sourceProtocolVersion
            )
        } catch {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        guard context.managedLineageID == envelope.managedLineageID else {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        let handoff = Self(
            schemaVersion: envelope.schemaVersion,
            sourceFingerprint: envelope.sourceFingerprint,
            artifactDescriptors: envelope.artifactDescriptors,
            context: context
        )
        try handoff.validate()
        guard try handoff.canonicalJSONData() == data else {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        return handoff
    }

    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion,
              JournalLegacyShadowImportCodec.isDigest(sourceFingerprint),
              artifactDescriptors == artifactDescriptors.sorted(by: {
                  $0.sortKey < $1.sortKey
              }),
              Set(artifactDescriptors.map(\.sortKey)).count
                == artifactDescriptors.count else {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        let expectedFingerprint = JournalLegacyShadowImportCodec.digest(
            domain: "LocalJournal.LegacyShadow.SourceFingerprint.v1",
            data: try JournalLegacyShadowImportCodec.encode(artifactDescriptors)
        )
        guard sourceFingerprint == expectedFingerprint else {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        let material = ManifestMaterial(
            schemaVersion: schemaVersion,
            journalNamespaceID: context.journalNamespaceID,
            migrationEpochDigest: context.migrationEpochDigest,
            migrationSeedDigest: context.migrationSeedDigest,
            sourceProtocolVersion: context.sourceProtocolVersion,
            sourceFingerprint: sourceFingerprint,
            artifactDescriptors: artifactDescriptors
        )
        let expectedManifest = JournalLegacyShadowImportCodec.digest(
            domain: "LocalJournal.LegacyShadow.Manifest.v1",
            data: try JournalLegacyShadowImportCodec.encode(material)
        )
        guard expectedManifest == context.migrationManifestDigest else {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
        do {
            let reconstructed = try JournalLegacyManagedTranscodeContext.frozen(
                journalNamespaceID: context.journalNamespaceID,
                migrationEpochDigest: context.migrationEpochDigest,
                migrationSeedDigest: context.migrationSeedDigest,
                migrationManifestDigest: context.migrationManifestDigest,
                sourceProtocolVersion: context.sourceProtocolVersion
            )
            guard reconstructed == context else {
                throw JournalLegacyShadowImportError.invalidHandoff
            }
        } catch let error as JournalLegacyShadowImportError {
            throw error
        } catch {
            throw JournalLegacyShadowImportError.invalidHandoff
        }
    }

    private struct ManifestMaterial: Codable {
        let schemaVersion: Int
        let journalNamespaceID: String
        let migrationEpochDigest: String
        let migrationSeedDigest: String
        let sourceProtocolVersion: Int
        let sourceFingerprint: String
        let artifactDescriptors: [JournalLegacyShadowImportDescriptor]
    }

    private struct PortableEnvelope: Codable {
        let schemaVersion: Int
        let sourceFingerprint: String
        let artifactDescriptors: [JournalLegacyShadowImportDescriptor]
        let journalNamespaceID: String
        let migrationEpochDigest: String
        let migrationSeedDigest: String
        let migrationManifestDigest: String
        let managedLineageID: String
        let sourceProtocolVersion: Int

        init(handoff: JournalLegacyShadowImportHandoff) {
            schemaVersion = handoff.schemaVersion
            sourceFingerprint = handoff.sourceFingerprint
            artifactDescriptors = handoff.artifactDescriptors
            journalNamespaceID = handoff.context.journalNamespaceID
            migrationEpochDigest = handoff.context.migrationEpochDigest
            migrationSeedDigest = handoff.context.migrationSeedDigest
            migrationManifestDigest = handoff.context.migrationManifestDigest
            managedLineageID = handoff.context.managedLineageID
            sourceProtocolVersion = handoff.context.sourceProtocolVersion
        }
    }
}

public struct JournalLegacyShadowImportMapping: Codable, Equatable, Sendable {
    public let sourceKind: JournalLegacyImportSourceKind
    public let sourceDigest: String
    public let managedEventHash: String

    fileprivate init(
        sourceKind: JournalLegacyImportSourceKind,
        sourceDigest: String,
        managedEventHash: String
    ) {
        self.sourceKind = sourceKind
        self.sourceDigest = sourceDigest
        self.managedEventHash = managedEventHash
    }
}

/// Restart token suitable for persistence by the managed-store transaction
/// layer. It contains only digests, counts, and a bounded cursor; no title,
/// body, path, account, or device identity is retained.
public struct JournalLegacyShadowImportLedger: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let migrationManifestDigest: String
    public let sourceFingerprint: String
    public let totalArtifactCount: Int
    public let nextCursor: Int
    public let mappings: [JournalLegacyShadowImportMapping]

    public var importedArtifactCount: Int { mappings.count }
    public var isComplete: Bool { nextCursor == totalArtifactCount }

    public func canonicalJSONData() -> Data {
        // Every field is a closed Codable scalar or enum; encoding cannot
        // fail without a programming defect.
        try! JournalLegacyShadowImportCodec.encode(self)
    }

    public static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        let decoded: Self
        do {
            decoded = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw JournalLegacyShadowImportError.invalidLedger
        }
        guard decoded.canonicalJSONData() == data else {
            throw JournalLegacyShadowImportError.invalidLedger
        }
        return decoded
    }

    fileprivate init(
        migrationManifestDigest: String,
        sourceFingerprint: String,
        totalArtifactCount: Int,
        nextCursor: Int,
        mappings: [JournalLegacyShadowImportMapping]
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.migrationManifestDigest = migrationManifestDigest
        self.sourceFingerprint = sourceFingerprint
        self.totalArtifactCount = totalArtifactCount
        self.nextCursor = nextCursor
        self.mappings = mappings
    }
}

public struct JournalLegacyShadowImportParityReport: Equatable, Sendable {
    public let sourceFingerprint: String
    public let totalArtifactCount: Int
    public let mappedArtifactCount: Int
    public let unmappedArtifactCount: Int
    public let mappingDigest: String

    public var isComplete: Bool {
        mappedArtifactCount == totalArtifactCount
            && unmappedArtifactCount == 0
    }
}

public struct JournalLegacyShadowImportBatchResult: Equatable, Sendable {
    public let importedEvents: [JournalManagedEventV1]
    public let ledger: JournalLegacyShadowImportLedger
    public let parityReport: JournalLegacyShadowImportParityReport
    public let importHandoff: JournalLegacyShadowImportHandoff
}

/// Deterministic, restartable shadow-import planner. The local device label is
/// accepted only so callers can keep diagnostics outside this value; it is
/// intentionally never included in a handoff, event, ledger, or report.
public struct JournalLegacyShadowImporter: Sendable {
    public static let maximumArtifactsPerBatch = 10_000

    private let localDeviceIdentity: String

    public init(localDeviceIdentity: String) {
        self.localDeviceIdentity = localDeviceIdentity
    }

    public static func classifySidecar(
        _ bytes: Data
    ) -> JournalLegacySidecarClassification {
        guard !bytes.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: bytes),
              let dictionary = object as? [String: Any] else {
            return .corrupt
        }
        let rawVersion: Int
        if let value = dictionary["schemaVersion"] {
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else {
                return .corrupt
            }
            let double = number.doubleValue
            guard double.isFinite,
                  double.rounded(.towardZero) == double,
                  double >= Double(Int.min),
                  double <= Double(Int.max) else {
                return .corrupt
            }
            rawVersion = Int(double)
        } else {
            rawVersion = 1
        }
        if rawVersion > JournalSidecar.latestSupportedSchemaVersion {
            return .unsupportedFuture(version: rawVersion)
        }
        guard (1...JournalSidecar.latestSupportedSchemaVersion)
                .contains(rawVersion),
              decodeSidecar(bytes) != nil else {
            return .corrupt
        }
        switch rawVersion {
        case 1: return .supportedV1
        case 2: return .supportedV2
        case 3: return .supportedV3
        default: return .corrupt
        }
    }

    public func importBatch(
        handoff: JournalLegacyShadowImportHandoff?,
        artifacts: [JournalLegacyShadowImportArtifact],
        ledger: JournalLegacyShadowImportLedger?,
        maximumArtifactCount: Int
    ) throws -> JournalLegacyShadowImportBatchResult {
        guard let handoff else {
            throw JournalLegacyShadowImportError.missingHandoff
        }
        guard (1...Self.maximumArtifactsPerBatch)
                .contains(maximumArtifactCount) else {
            throw JournalLegacyShadowImportError.invalidBatchLimit
        }
        try handoff.validate()

        // Compare exact content-free descriptors before decoding. A changed
        // source is a manifest failure, never a new item silently appended to
        // an already-running migration.
        let suppliedDescriptors = try Self.sortedDescriptors(for: artifacts)
        guard suppliedDescriptors == handoff.artifactDescriptors else {
            throw JournalLegacyShadowImportError.sourceManifestMismatch
        }
        try Self.preflightArtifacts(artifacts)

        let ordered = artifacts.sorted {
            $0.descriptor.sortKey < $1.descriptor.sortKey
        }
        let planned = try ordered.map { artifact in
            (artifact, try transcode(artifact, context: handoff.context))
        }
        let expectedMappings = planned.map { artifact, event in
            JournalLegacyShadowImportMapping(
                sourceKind: artifact.sourceKind,
                sourceDigest: artifact.descriptor.sourceDigest,
                managedEventHash: event.selfHash
            )
        }

        let current = ledger ?? JournalLegacyShadowImportLedger(
            migrationManifestDigest: handoff.context.migrationManifestDigest,
            sourceFingerprint: handoff.sourceFingerprint,
            totalArtifactCount: planned.count,
            nextCursor: 0,
            mappings: []
        )
        try validate(
            ledger: current,
            handoff: handoff,
            expectedMappings: expectedMappings
        )

        let end = min(
            current.nextCursor + maximumArtifactCount,
            planned.count
        )
        let importedEvents = Array(
            planned[current.nextCursor..<end].map(\.1)
        )
        let mappings = Array(expectedMappings.prefix(end))
        let updated = JournalLegacyShadowImportLedger(
            migrationManifestDigest: handoff.context.migrationManifestDigest,
            sourceFingerprint: handoff.sourceFingerprint,
            totalArtifactCount: planned.count,
            nextCursor: end,
            mappings: mappings
        )
        let mappingDigest = JournalLegacyShadowImportCodec.digest(
            domain: "LocalJournal.LegacyShadow.Mapping.v1",
            data: try JournalLegacyShadowImportCodec.encode(mappings)
        )
        let report = JournalLegacyShadowImportParityReport(
            sourceFingerprint: handoff.sourceFingerprint,
            totalArtifactCount: planned.count,
            mappedArtifactCount: mappings.count,
            unmappedArtifactCount: planned.count - mappings.count,
            mappingDigest: mappingDigest
        )
        _ = localDeviceIdentity
        return JournalLegacyShadowImportBatchResult(
            importedEvents: importedEvents,
            ledger: updated,
            parityReport: report,
            importHandoff: handoff
        )
    }

    fileprivate static func sortedDescriptors(
        for artifacts: [JournalLegacyShadowImportArtifact]
    ) throws -> [JournalLegacyShadowImportDescriptor] {
        let descriptors = artifacts.map(\.descriptor).sorted {
            $0.sortKey < $1.sortKey
        }
        guard Set(descriptors.map(\.sortKey)).count == descriptors.count else {
            throw JournalLegacyShadowImportError.duplicateSourceArtifact
        }
        return descriptors
    }

    fileprivate static func preflightArtifacts(
        _ artifacts: [JournalLegacyShadowImportArtifact]
    ) throws {
        _ = try sortedDescriptors(for: artifacts)
        for artifact in artifacts {
            guard artifact.materializationState == .materialized else {
                throw JournalLegacyShadowImportError.unmaterializedSource
            }
            guard artifact.operationState == .complete else {
                throw JournalLegacyShadowImportError.incompleteOperation
            }
            do {
                try artifact.event.validate()
            } catch {
                throw JournalLegacyShadowImportError.invalidLegacyEvent
            }
            let canonical: Data
            do {
                canonical = try artifact.event.canonicalJSONData()
            } catch {
                throw JournalLegacyShadowImportError.invalidLegacyEvent
            }
            guard canonical == artifact.canonicalLegacyEventBytes else {
                throw JournalLegacyShadowImportError.canonicalEvidenceMismatch
            }
            switch artifact.event.payload {
            case .snapshot(let content):
                guard artifact.pairState == .complete else {
                    throw JournalLegacyShadowImportError.incompletePair
                }
                guard let sidecar = artifact.canonicalSidecarBytes else {
                    throw JournalLegacyShadowImportError.missingSidecar
                }
                switch classifySidecar(sidecar) {
                case .supportedV1, .supportedV2, .supportedV3:
                    break
                case .unsupportedFuture(let version):
                    throw JournalLegacyShadowImportError
                        .unsupportedSidecarVersion(version)
                case .corrupt:
                    throw JournalLegacyShadowImportError.corruptSidecar
                }
                guard sidecar == content.canonicalSidecarJSON else {
                    throw JournalLegacyShadowImportError.canonicalEvidenceMismatch
                }
            case .tombstone:
                guard artifact.pairState == .notApplicable,
                      artifact.canonicalSidecarBytes == nil else {
                    throw JournalLegacyShadowImportError.incompletePair
                }
            }
            switch (artifact.sourceKind, artifact.migrationRole) {
            case (.draftBaseAnchor, .draftBaseAnchor):
                break
            case (.draftBaseAnchor, .visibleRoot):
                throw JournalLegacyShadowImportError.invalidMigrationRole
            case (_, .visibleRoot):
                break
            case (_, .draftBaseAnchor):
                throw JournalLegacyShadowImportError.invalidMigrationRole
            }
        }
    }

    private func validate(
        ledger: JournalLegacyShadowImportLedger,
        handoff: JournalLegacyShadowImportHandoff,
        expectedMappings: [JournalLegacyShadowImportMapping]
    ) throws {
        guard ledger.schemaVersion
                == JournalLegacyShadowImportLedger.currentSchemaVersion,
              ledger.migrationManifestDigest
                == handoff.context.migrationManifestDigest,
              ledger.sourceFingerprint == handoff.sourceFingerprint,
              ledger.totalArtifactCount == expectedMappings.count,
              (0...expectedMappings.count).contains(ledger.nextCursor),
              ledger.mappings.count == ledger.nextCursor,
              ledger.mappings
                == Array(expectedMappings.prefix(ledger.nextCursor)) else {
            throw JournalLegacyShadowImportError.invalidLedger
        }
    }

    private func transcode(
        _ artifact: JournalLegacyShadowImportArtifact,
        context: JournalLegacyManagedTranscodeContext
    ) throws -> JournalManagedEventV1 {
        let transcoder = JournalLegacyManagedTranscoder()
        if artifact.event.operationEntryIDs == nil {
            do {
                return try transcoder.transcode(
                    event: artifact.event,
                    canonicalLegacyEventBytes:
                        artifact.canonicalLegacyEventBytes,
                    context: context,
                    migrationRole: artifact.migrationRole,
                    validatedInventoryBinding:
                        artifact.validatedInventoryBinding
                ).managedEvent
            } catch {
                throw JournalLegacyShadowImportError.transcodeFailed
            }
        }

        // Use a single-member copy only to reuse the tested semantic payload
        // transform. The final IDs and legacySourceDigest below are derived
        // from the exact original multi-entry event bytes, never this copy.
        var singleMember = artifact.event
        singleMember.operationEntryIDs = nil
        let staged: JournalManagedEventV1
        do {
            singleMember.selfHash = try singleMember.recomputedSelfHash()
            staged = try transcoder.transcodeValidatedImport(
                event: singleMember,
                canonicalLegacyEventBytes:
                    try singleMember.canonicalJSONData(),
                context: context,
                migrationRole: artifact.migrationRole,
                validatedInventoryBinding:
                    artifact.validatedInventoryBinding,
                validatedBindingSourceDigest: artifact.descriptor.sourceDigest,
                validatedBindingEventHash: artifact.event.selfHash
            ).managedEvent
        } catch {
            throw JournalLegacyShadowImportError.transcodeFailed
        }

        let sourceDigest = artifact.descriptor.sourceDigest
        let semanticDigest = migrationSemanticDigest(
            sourceDigest: sourceDigest,
            entryID: artifact.event.entryID,
            context: context,
            role: artifact.migrationRole
        )
        let operationID = JournalLegacyShadowImportCodec.deterministicUUID(
            from: JournalLegacyShadowImportCodec.digestData(
                domain: "LocalJournal.LegacyManaged.Operation.v1",
                data: Data(semanticDigest.utf8)
            )
        )
        do {
            switch staged.payload {
            case .snapshot(let snapshot):
                return try JournalManagedEventV1.snapshot(
                    journalNamespaceID: context.journalNamespaceID,
                    entryID: artifact.event.entryID,
                    operationID: operationID,
                    semanticCommandDigest: semanticDigest,
                    parentEventHashes: [],
                    operationEntryIDs: nil,
                    writerEvidence: staged.writerEvidence,
                    legacySourceDigest: sourceDigest,
                    migrationRole: artifact.migrationRole,
                    snapshot: snapshot
                )
            case .tombstone(let tombstone):
                return try JournalManagedEventV1.tombstone(
                    journalNamespaceID: context.journalNamespaceID,
                    entryID: artifact.event.entryID,
                    operationID: operationID,
                    semanticCommandDigest: semanticDigest,
                    parentEventHashes: [],
                    operationEntryIDs: nil,
                    writerEvidence: staged.writerEvidence,
                    legacySourceDigest: sourceDigest,
                    migrationRole: artifact.migrationRole,
                    deletionSemantic: tombstone.deletionSemantic
                )
            }
        } catch {
            throw JournalLegacyShadowImportError.transcodeFailed
        }
    }

    private func migrationSemanticDigest(
        sourceDigest: String,
        entryID: EntryID,
        context: JournalLegacyManagedTranscodeContext,
        role: JournalManagedMigrationRole
    ) -> String {
        var material = Data()
        for value in [
            context.journalNamespaceID,
            context.migrationEpochDigest,
            context.migrationSeedDigest,
            context.migrationManifestDigest,
            context.managedLineageID,
            entryID.description,
            sourceDigest,
            role.rawValue,
        ] {
            JournalLegacyShadowImportCodec.append(value, to: &material)
        }
        return JournalLegacyShadowImportCodec.digest(
            domain: "LocalJournal.LegacyManaged.Semantic.v1",
            data: material
        )
    }

    private static func decodeSidecar(_ bytes: Data) -> JournalSidecar? {
        let persisted = JSONDecoder()
        persisted.dateDecodingStrategy = .iso8601
        if let decoded = try? persisted.decode(JournalSidecar.self, from: bytes) {
            return decoded
        }
        let legacy = JSONDecoder()
        legacy.dateDecodingStrategy = .deferredToDate
        return try? legacy.decode(JournalSidecar.self, from: bytes)
    }
}

private enum JournalLegacyShadowImportCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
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
