import CryptoKit
import Foundation
import LocalJournalCore

enum JournalMigrationManifestError: Error, Equatable, Sendable {
    case invalidDigest
    case invalidVersion
    case invalidLocalStoreID
    case invalidCount
    case duplicateSourceArtifact
    case unboundedSourceInventory
    case invalidCanonicalEncoding
    case unsupportedSchemaVersion
    case fsyncNotProven
    case evidenceMismatch
}

enum JournalMigrationSourceArtifactKindV1:
    String, Codable, Equatable, Sendable {
    case validatedInventory
    case branchHead
    case conflictHead
    case exactPair
    case draftBaseAnchor
    case protectedDraft
    case quarantineEvidence
    case supplementalDeviceBinding
    case supplementalDraftGeneration
}

struct JournalMigrationSourceArtifactV1: Codable, Equatable, Sendable {
    let kind: JournalMigrationSourceArtifactKindV1
    let digest: String

    init(
        kind: JournalMigrationSourceArtifactKindV1,
        digest: String
    ) throws {
        guard JournalMigrationManifestCodec.isDigest(digest) else {
            throw JournalMigrationManifestError.invalidDigest
        }
        self.kind = kind
        self.digest = digest
    }

    init(
        importSourceKind: JournalLegacyImportSourceKind,
        digest: String
    ) throws {
        guard let kind = JournalMigrationSourceArtifactKindV1(
            rawValue: importSourceKind.rawValue
        ) else {
            throw JournalMigrationManifestError.evidenceMismatch
        }
        try self.init(kind: kind, digest: digest)
    }

    fileprivate var sortKey: String {
        "\(kind.rawValue)\u{0}\(digest)"
    }

    private enum CodingKeys: String, CodingKey {
        case kind = "k"
        case digest = "d"
    }
}

struct JournalMigrationSourceArtifactKindCountV1:
    Codable, Equatable, Sendable {
    let kind: JournalMigrationSourceArtifactKindV1
    let count: Int

    init(
        kind: JournalMigrationSourceArtifactKindV1,
        count: Int
    ) throws {
        guard count > 0,
              count <= JournalMigrationManifestV1.maximumSourceArtifactCount
        else {
            throw JournalMigrationManifestError.invalidCount
        }
        self.kind = kind
        self.count = count
    }

    private enum CodingKeys: String, CodingKey {
        case kind = "k"
        case count = "c"
    }
}

struct JournalMigrationTargetManagedVersionV1:
    Codable, Equatable, Sendable {
    let schemaVersion: Int
    let protocolVersion: Int

    init(schemaVersion: Int, protocolVersion: Int) {
        self.schemaVersion = schemaVersion
        self.protocolVersion = protocolVersion
    }

    fileprivate var isValid: Bool {
        JournalMigrationManifestCodec.isVersion(schemaVersion)
            && JournalMigrationManifestCodec.isVersion(protocolVersion)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "s"
        case protocolVersion = "p"
    }
}

struct JournalMigrationVersionFloorV1:
    Codable, Equatable, Sendable {
    let build: Int
    let protocolVersion: Int

    init(build: Int, protocolVersion: Int) {
        self.build = build
        self.protocolVersion = protocolVersion
    }

    fileprivate var isValid: Bool {
        JournalMigrationManifestCodec.isVersion(build)
            && JournalMigrationManifestCodec.isVersion(protocolVersion)
    }

    private enum CodingKeys: String, CodingKey {
        case build = "b"
        case protocolVersion = "p"
    }
}

/// Canonical, content-free V1 migration handoff. The final parity receipt and
/// fsync result deliberately live in post-manifest bindings below so neither
/// can form a circular input to this manifest or its managed lineage.
struct JournalMigrationManifestV1: Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maximumSourceArtifactCount = 25_000
    static let maximumCanonicalByteCount = 8 * 1024 * 1024

    let schemaVersion: Int
    let journalNamespaceID: String
    let localStoreID: String
    let journalScopeDigest: String
    let legacyRootFingerprint: String
    let sourceSnapshotDigest: String
    let sourceArtifacts: [JournalMigrationSourceArtifactV1]
    let sourceArtifactKindCounts:
        [JournalMigrationSourceArtifactKindCountV1]
    let sourceArtifactCount: Int
    let migrationProtocolVersion: Int
    let targetManagedVersion: JournalMigrationTargetManagedVersionV1
    let minimumReader: JournalMigrationVersionFloorV1
    let minimumWriter: JournalMigrationVersionFloorV1
    let parityContractVersion: Int
    let migrationEpochDigest: String
    let migrationSeedDigest: String
    let managedLineageID: String
    let migrationManifestDigest: String

    static func freeze(
        journalNamespaceID: String,
        localStoreID: String,
        legacyRootFingerprint: String,
        sourceSnapshotDigest: String,
        sourceArtifacts: [JournalMigrationSourceArtifactV1],
        migrationProtocolVersion: Int,
        targetManagedVersion: JournalMigrationTargetManagedVersionV1,
        minimumReader: JournalMigrationVersionFloorV1,
        minimumWriter: JournalMigrationVersionFloorV1,
        parityContractVersion: Int
    ) throws -> Self {
        guard JournalMigrationManifestCodec.isDigest(journalNamespaceID),
              JournalMigrationManifestCodec.isDigest(
                legacyRootFingerprint
              ),
              JournalMigrationManifestCodec.isDigest(sourceSnapshotDigest)
        else {
            throw JournalMigrationManifestError.invalidDigest
        }
        guard JournalMigrationManifestCodec.isLocalStoreID(localStoreID) else {
            throw JournalMigrationManifestError.invalidLocalStoreID
        }
        guard JournalMigrationManifestCodec.isVersion(
                migrationProtocolVersion
              ),
              targetManagedVersion.isValid,
              minimumReader.isValid,
              minimumWriter.isValid,
              JournalMigrationManifestCodec.isVersion(parityContractVersion),
              minimumReader.protocolVersion
                <= targetManagedVersion.protocolVersion,
              minimumWriter.protocolVersion
                <= targetManagedVersion.protocolVersion else {
            throw JournalMigrationManifestError.invalidVersion
        }
        guard sourceArtifacts.count <= maximumSourceArtifactCount else {
            throw JournalMigrationManifestError.unboundedSourceInventory
        }
        guard sourceArtifacts.allSatisfy({
            JournalMigrationManifestCodec.isDigest($0.digest)
        }) else {
            throw JournalMigrationManifestError.invalidDigest
        }

        let artifacts = sourceArtifacts.sorted {
            $0.sortKey < $1.sortKey
        }
        guard Set(artifacts.map(\.sortKey)).count == artifacts.count else {
            throw JournalMigrationManifestError.duplicateSourceArtifact
        }
        let counts = try artifactKindCounts(for: artifacts)
        let scopeDigest = try JournalMigrationManifestCodec.digest(
            domain: "LocalJournal.MigrationJournalScope.v1",
            value: ScopeMaterial(
                localStoreID: localStoreID,
                journalNamespaceID: journalNamespaceID,
                legacyRootFingerprint: legacyRootFingerprint
            )
        )
        let epoch = try JournalMigrationManifestCodec.digest(
            domain: "LocalJournal.MigrationEpoch.v1",
            value: EpochMaterial(
                migrationProtocolVersion: migrationProtocolVersion,
                sourceSnapshotDigest: sourceSnapshotDigest
            )
        )
        let seedMaterial = SeedMaterial(
            schemaVersion: currentSchemaVersion,
            sourceArtifacts: artifacts,
            sourceArtifactKindCounts: counts,
            sourceArtifactCount: artifacts.count,
            journalNamespaceID: journalNamespaceID,
            localStoreID: localStoreID,
            legacyRootFingerprint: legacyRootFingerprint,
            sourceSnapshotDigest: sourceSnapshotDigest,
            migrationProtocolVersion: migrationProtocolVersion,
            targetManagedVersion: targetManagedVersion,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: parityContractVersion
        )
        let seed = try JournalMigrationManifestCodec.digest(
            domain: "LocalJournal.MigrationSeed.v1",
            value: seedMaterial
        )
        let lineage = JournalMigrationManifestCodec.managedLineageID(
            journalNamespaceID: journalNamespaceID,
            migrationEpochDigest: epoch,
            migrationSeedDigest: seed
        )
        let material = ManifestMaterial(
            schemaVersion: currentSchemaVersion,
            sourceArtifacts: artifacts,
            sourceArtifactKindCounts: counts,
            sourceArtifactCount: artifacts.count,
            journalNamespaceID: journalNamespaceID,
            localStoreID: localStoreID,
            journalScopeDigest: scopeDigest,
            legacyRootFingerprint: legacyRootFingerprint,
            sourceSnapshotDigest: sourceSnapshotDigest,
            migrationProtocolVersion: migrationProtocolVersion,
            targetManagedVersion: targetManagedVersion,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: parityContractVersion,
            migrationEpochDigest: epoch,
            migrationSeedDigest: seed,
            managedLineageID: lineage
        )
        let manifestDigest = JournalMigrationManifestCodec.plainDigest(
            try JournalMigrationManifestCodec.encode(material)
        )
        return Self(
            schemaVersion: currentSchemaVersion,
            journalNamespaceID: journalNamespaceID,
            localStoreID: localStoreID,
            journalScopeDigest: scopeDigest,
            legacyRootFingerprint: legacyRootFingerprint,
            sourceSnapshotDigest: sourceSnapshotDigest,
            sourceArtifacts: artifacts,
            sourceArtifactKindCounts: counts,
            sourceArtifactCount: artifacts.count,
            migrationProtocolVersion: migrationProtocolVersion,
            targetManagedVersion: targetManagedVersion,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: parityContractVersion,
            migrationEpochDigest: epoch,
            migrationSeedDigest: seed,
            managedLineageID: lineage,
            migrationManifestDigest: manifestDigest
        )
    }

    func transcodeContext() throws -> JournalLegacyManagedTranscodeContext {
        throw JournalMigrationManifestError.evidenceMismatch
    }

    fileprivate func verifiedTranscodeContext() throws
        -> JournalLegacyManagedTranscodeContext
    {
        let context = try JournalLegacyManagedTranscodeContext.frozen(
            journalNamespaceID: journalNamespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: migrationSeedDigest,
            migrationManifestDigest: migrationManifestDigest,
            sourceProtocolVersion: migrationProtocolVersion
        )
        guard context.managedLineageID == managedLineageID else {
            throw JournalMigrationManifestError.evidenceMismatch
        }
        return context
    }

    func canonicalJSONData() throws -> Data {
        let reconstructed = try Self.freeze(
            journalNamespaceID: journalNamespaceID,
            localStoreID: localStoreID,
            legacyRootFingerprint: legacyRootFingerprint,
            sourceSnapshotDigest: sourceSnapshotDigest,
            sourceArtifacts: sourceArtifacts,
            migrationProtocolVersion: migrationProtocolVersion,
            targetManagedVersion: targetManagedVersion,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: parityContractVersion
        )
        guard reconstructed == self else {
            throw JournalMigrationManifestError.evidenceMismatch
        }
        let data = try JournalMigrationManifestCodec.encode(
            PortableEnvelope(manifest: self)
        )
        guard data.count <= Self.maximumCanonicalByteCount else {
            throw JournalMigrationManifestError.unboundedSourceInventory
        }
        return data
    }

    static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        guard data.count <= maximumCanonicalByteCount else {
            throw JournalMigrationManifestError.unboundedSourceInventory
        }
        let envelope: PortableEnvelope
        do {
            envelope = try JSONDecoder().decode(PortableEnvelope.self, from: data)
        } catch {
            throw JournalMigrationManifestError.invalidCanonicalEncoding
        }
        guard envelope.schemaVersion == currentSchemaVersion else {
            throw JournalMigrationManifestError.unsupportedSchemaVersion
        }
        let manifest = try Self.freeze(
            journalNamespaceID: envelope.journalNamespaceID,
            localStoreID: envelope.localStoreID,
            legacyRootFingerprint: envelope.legacyRootFingerprint,
            sourceSnapshotDigest: envelope.sourceSnapshotDigest,
            sourceArtifacts: envelope.sourceArtifacts,
            migrationProtocolVersion: envelope.migrationProtocolVersion,
            targetManagedVersion: envelope.targetManagedVersion,
            minimumReader: envelope.minimumReader,
            minimumWriter: envelope.minimumWriter,
            parityContractVersion: envelope.parityContractVersion
        )
        guard PortableEnvelope(manifest: manifest) == envelope,
              try manifest.canonicalJSONData() == data else {
            throw JournalMigrationManifestError.invalidCanonicalEncoding
        }
        return manifest
    }

    private init(
        schemaVersion: Int,
        journalNamespaceID: String,
        localStoreID: String,
        journalScopeDigest: String,
        legacyRootFingerprint: String,
        sourceSnapshotDigest: String,
        sourceArtifacts: [JournalMigrationSourceArtifactV1],
        sourceArtifactKindCounts:
            [JournalMigrationSourceArtifactKindCountV1],
        sourceArtifactCount: Int,
        migrationProtocolVersion: Int,
        targetManagedVersion: JournalMigrationTargetManagedVersionV1,
        minimumReader: JournalMigrationVersionFloorV1,
        minimumWriter: JournalMigrationVersionFloorV1,
        parityContractVersion: Int,
        migrationEpochDigest: String,
        migrationSeedDigest: String,
        managedLineageID: String,
        migrationManifestDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.journalNamespaceID = journalNamespaceID
        self.localStoreID = localStoreID
        self.journalScopeDigest = journalScopeDigest
        self.legacyRootFingerprint = legacyRootFingerprint
        self.sourceSnapshotDigest = sourceSnapshotDigest
        self.sourceArtifacts = sourceArtifacts
        self.sourceArtifactKindCounts = sourceArtifactKindCounts
        self.sourceArtifactCount = sourceArtifactCount
        self.migrationProtocolVersion = migrationProtocolVersion
        self.targetManagedVersion = targetManagedVersion
        self.minimumReader = minimumReader
        self.minimumWriter = minimumWriter
        self.parityContractVersion = parityContractVersion
        self.migrationEpochDigest = migrationEpochDigest
        self.migrationSeedDigest = migrationSeedDigest
        self.managedLineageID = managedLineageID
        self.migrationManifestDigest = migrationManifestDigest
    }

    private static func artifactKindCounts(
        for artifacts: [JournalMigrationSourceArtifactV1]
    ) throws -> [JournalMigrationSourceArtifactKindCountV1] {
        let grouped = Dictionary(grouping: artifacts, by: {
            $0.kind.rawValue
        })
        return try grouped.keys.sorted().map { rawValue in
            guard let values = grouped[rawValue],
                  let kind = values.first?.kind else {
                throw JournalMigrationManifestError.invalidCount
            }
            return try JournalMigrationSourceArtifactKindCountV1(
                kind: kind,
                count: values.count
            )
        }
    }

    fileprivate static func authoritativeArtifacts(
        from inventory: JournalLegacyValidatedInventory
    ) throws -> [JournalMigrationSourceArtifactV1] {
        var artifacts = [
            try JournalMigrationSourceArtifactV1(
                kind: .validatedInventory,
                digest: inventory.sourceFingerprint
            ),
        ]
        artifacts.append(
            contentsOf: try inventory.bindings.map {
                try JournalMigrationSourceArtifactV1(
                    importSourceKind: $0.sourceKind,
                    digest: $0.sourceDigest
                )
            }
        )
        artifacts.append(
            contentsOf: try inventory.drafts.map {
                try JournalMigrationSourceArtifactV1(
                    kind: .protectedDraft,
                    digest: try JournalMigrationManifestCodec.digest(
                        domain: "LocalJournal.MigrationValidatedDraft.v1",
                        value: $0
                    )
                )
            }
        )
        artifacts.append(
            contentsOf: try inventory.quarantines.map {
                try JournalMigrationSourceArtifactV1(
                    kind: .quarantineEvidence,
                    digest: try JournalMigrationManifestCodec.digest(
                        domain: "LocalJournal.MigrationQuarantine.v1",
                        value: $0
                    )
                )
            }
        )
        return artifacts
    }

    private struct ScopeMaterial: Codable {
        let localStoreID: String
        let journalNamespaceID: String
        let legacyRootFingerprint: String

        private enum CodingKeys: String, CodingKey {
            case localStoreID = "l"
            case journalNamespaceID = "n"
            case legacyRootFingerprint = "r"
        }
    }

    private struct EpochMaterial: Codable {
        let migrationProtocolVersion: Int
        let sourceSnapshotDigest: String

        private enum CodingKeys: String, CodingKey {
            case migrationProtocolVersion = "p"
            case sourceSnapshotDigest = "s"
        }
    }

    private struct SeedMaterial: Codable {
        let schemaVersion: Int
        let sourceArtifacts: [JournalMigrationSourceArtifactV1]
        let sourceArtifactKindCounts:
            [JournalMigrationSourceArtifactKindCountV1]
        let sourceArtifactCount: Int
        let journalNamespaceID: String
        let localStoreID: String
        let legacyRootFingerprint: String
        let sourceSnapshotDigest: String
        let migrationProtocolVersion: Int
        let targetManagedVersion: JournalMigrationTargetManagedVersionV1
        let minimumReader: JournalMigrationVersionFloorV1
        let minimumWriter: JournalMigrationVersionFloorV1
        let parityContractVersion: Int

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case sourceArtifacts = "a"
            case sourceArtifactKindCounts = "ac"
            case sourceArtifactCount = "sc"
            case journalNamespaceID = "n"
            case localStoreID = "ls"
            case legacyRootFingerprint = "rd"
            case sourceSnapshotDigest = "sd"
            case migrationProtocolVersion = "mp"
            case targetManagedVersion = "tg"
            case minimumReader = "mr"
            case minimumWriter = "mw"
            case parityContractVersion = "pc"
        }
    }

    private struct ManifestMaterial: Codable {
        let schemaVersion: Int
        let sourceArtifacts: [JournalMigrationSourceArtifactV1]
        let sourceArtifactKindCounts:
            [JournalMigrationSourceArtifactKindCountV1]
        let sourceArtifactCount: Int
        let journalNamespaceID: String
        let localStoreID: String
        let journalScopeDigest: String
        let legacyRootFingerprint: String
        let sourceSnapshotDigest: String
        let migrationProtocolVersion: Int
        let targetManagedVersion: JournalMigrationTargetManagedVersionV1
        let minimumReader: JournalMigrationVersionFloorV1
        let minimumWriter: JournalMigrationVersionFloorV1
        let parityContractVersion: Int
        let migrationEpochDigest: String
        let migrationSeedDigest: String
        let managedLineageID: String

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case sourceArtifacts = "a"
            case sourceArtifactKindCounts = "ac"
            case sourceArtifactCount = "sc"
            case journalNamespaceID = "n"
            case localStoreID = "ls"
            case journalScopeDigest = "js"
            case legacyRootFingerprint = "rd"
            case sourceSnapshotDigest = "sd"
            case migrationProtocolVersion = "mp"
            case targetManagedVersion = "tg"
            case minimumReader = "mr"
            case minimumWriter = "mw"
            case parityContractVersion = "pc"
            case migrationEpochDigest = "e"
            case migrationSeedDigest = "ms"
            case managedLineageID = "ld"
        }
    }

    private struct PortableEnvelope: Codable, Equatable {
        let schemaVersion: Int
        let sourceArtifacts: [JournalMigrationSourceArtifactV1]
        let sourceArtifactKindCounts:
            [JournalMigrationSourceArtifactKindCountV1]
        let sourceArtifactCount: Int
        let journalNamespaceID: String
        let localStoreID: String
        let journalScopeDigest: String
        let legacyRootFingerprint: String
        let sourceSnapshotDigest: String
        let migrationProtocolVersion: Int
        let targetManagedVersion: JournalMigrationTargetManagedVersionV1
        let minimumReader: JournalMigrationVersionFloorV1
        let minimumWriter: JournalMigrationVersionFloorV1
        let parityContractVersion: Int
        let migrationEpochDigest: String
        let migrationSeedDigest: String
        let managedLineageID: String
        let migrationManifestDigest: String

        init(manifest: JournalMigrationManifestV1) {
            schemaVersion = manifest.schemaVersion
            sourceArtifacts = manifest.sourceArtifacts
            sourceArtifactKindCounts = manifest.sourceArtifactKindCounts
            sourceArtifactCount = manifest.sourceArtifactCount
            journalNamespaceID = manifest.journalNamespaceID
            localStoreID = manifest.localStoreID
            journalScopeDigest = manifest.journalScopeDigest
            legacyRootFingerprint = manifest.legacyRootFingerprint
            sourceSnapshotDigest = manifest.sourceSnapshotDigest
            migrationProtocolVersion = manifest.migrationProtocolVersion
            targetManagedVersion = manifest.targetManagedVersion
            minimumReader = manifest.minimumReader
            minimumWriter = manifest.minimumWriter
            parityContractVersion = manifest.parityContractVersion
            migrationEpochDigest = manifest.migrationEpochDigest
            migrationSeedDigest = manifest.migrationSeedDigest
            managedLineageID = manifest.managedLineageID
            migrationManifestDigest = manifest.migrationManifestDigest
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case sourceArtifacts = "a"
            case sourceArtifactKindCounts = "ac"
            case sourceArtifactCount = "sc"
            case journalNamespaceID = "n"
            case localStoreID = "ls"
            case journalScopeDigest = "js"
            case legacyRootFingerprint = "rd"
            case sourceSnapshotDigest = "sd"
            case migrationProtocolVersion = "mp"
            case targetManagedVersion = "tg"
            case minimumReader = "mr"
            case minimumWriter = "mw"
            case parityContractVersion = "pc"
            case migrationEpochDigest = "e"
            case migrationSeedDigest = "ms"
            case managedLineageID = "ld"
            case migrationManifestDigest = "xd"
        }
    }
}

/// Process-retained coordinator material for one task-owned rehearsal. The
/// namespace and local-store ID are generated here with the system CSPRNG, not
/// accepted from a caller. This type deliberately has no Codable conformance:
/// durable write/fsync/restart recovery remains a separate no-go gate.
struct JournalMigrationCoordinatorHandoffV1: @unchecked Sendable {
    let journalNamespaceID: String
    let localStoreID: String

    private init(journalNamespaceID: String, localStoreID: String) {
        self.journalNamespaceID = journalNamespaceID
        self.localStoreID = localStoreID
    }

    static func issue() -> Self {
        Self(
            journalNamespaceID:
                JournalMigrationManifestCodec.randomHex(byteCount: 32),
            localStoreID:
                "store-"
                    + JournalMigrationManifestCodec.randomHex(byteCount: 32)
        )
    }

    func prepareStructuralCandidate(
        observedFixtureAuthorityDigest: String,
        observedSourceFingerprintDigest: String,
        validatedInventory: JournalLegacyValidatedInventory,
        migrationProtocolVersion: Int,
        targetManagedVersion: JournalMigrationTargetManagedVersionV1,
        minimumReader: JournalMigrationVersionFloorV1,
        minimumWriter: JournalMigrationVersionFloorV1,
        parityContractVersion: Int
    ) throws -> JournalMigrationManifestV1 {
        try JournalMigrationManifestV1.freeze(
            journalNamespaceID: journalNamespaceID,
            localStoreID: localStoreID,
            legacyRootFingerprint: observedFixtureAuthorityDigest,
            sourceSnapshotDigest: observedSourceFingerprintDigest,
            sourceArtifacts:
                JournalMigrationManifestV1.authoritativeArtifacts(
                    from: validatedInventory
                ),
            migrationProtocolVersion: migrationProtocolVersion,
            targetManagedVersion: targetManagedVersion,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: parityContractVersion
        )
    }
}

/// The only authority-bearing manifest wrapper in this file. It can be issued
/// only from the opaque fixed-point proof and retains that proof for boundary
/// revalidation. The portable manifest alone remains structural data.
struct JournalMigrationVerifiedManifestV1: @unchecked Sendable {
    let manifest: JournalMigrationManifestV1
    let sourceFingerprintDigest: String
    let finalReceiptDigest: String
    let contextDigest: String
    let managedTargetIntegrityGeneration: Int64

    private let proof: JournalManagedAuthorityFinalFixedPointProof

    fileprivate init(
        manifest: JournalMigrationManifestV1,
        proof: JournalManagedAuthorityFinalFixedPointProof
    ) {
        self.manifest = manifest
        sourceFingerprintDigest = proof.sourceFingerprintDigest
        finalReceiptDigest = proof.finalReceiptDigest
        contextDigest = proof.contextDigest
        managedTargetIntegrityGeneration =
            proof.managedTargetIntegrityGeneration
        self.proof = proof
    }

    func revalidateHeldBoundary() throws {
        try proof.revalidateHeldBoundary()
    }

    func transcodeContext() throws -> JournalLegacyManagedTranscodeContext {
        try proof.revalidateHeldBoundary()
        let context = try manifest.verifiedTranscodeContext()
        try proof.revalidateHeldBoundary()
        return context
    }

    fileprivate func accepts(
        _ candidate: JournalManagedAuthorityFinalFixedPointProof
    ) -> Bool {
        candidate.runID == proof.runID
            && candidate.fixtureRunAuthorityDigest
                == proof.fixtureRunAuthorityDigest
            && candidate.sourceFingerprintDigest
                == sourceFingerprintDigest
            && candidate.finalReceiptDigest == finalReceiptDigest
            && candidate.contextDigest == contextDigest
            && candidate.managedTargetIntegrityGeneration
                == managedTargetIntegrityGeneration
    }
}

extension JournalMigrationManifestV1 {
    static func freezeAuthoritative(
        coordinatorHandoff: JournalMigrationCoordinatorHandoffV1,
        finalProof: JournalManagedAuthorityFinalFixedPointProof,
        validatedInventory: JournalLegacyValidatedInventory,
        migrationProtocolVersion: Int,
        targetManagedVersion: JournalMigrationTargetManagedVersionV1,
        minimumReader: JournalMigrationVersionFloorV1,
        minimumWriter: JournalMigrationVersionFloorV1,
        parityContractVersion: Int
    ) throws -> JournalMigrationVerifiedManifestV1 {
        try finalProof.revalidateHeldBoundary()
        let manifest = try coordinatorHandoff.prepareStructuralCandidate(
            observedFixtureAuthorityDigest:
                finalProof.fixtureRunAuthorityDigest,
            observedSourceFingerprintDigest:
                finalProof.sourceFingerprintDigest,
            validatedInventory: validatedInventory,
            migrationProtocolVersion: migrationProtocolVersion,
            targetManagedVersion: targetManagedVersion,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: parityContractVersion
        )
        let expectedContext = try JournalLegacyParityScanContext(
            namespaceID: manifest.journalNamespaceID,
            migrationEpochDigest: manifest.migrationEpochDigest,
            frozenManifestDigest: manifest.migrationManifestDigest,
            managedTargetIntegrityGeneration:
                finalProof.managedTargetIntegrityGeneration
        )
        guard expectedContext.contextDigest == finalProof.contextDigest else {
            throw JournalMigrationManifestError.evidenceMismatch
        }
        try finalProof.revalidateHeldBoundary()
        return JournalMigrationVerifiedManifestV1(
            manifest: manifest,
            proof: finalProof
        )
    }
}

/// Exact post-manifest parity evidence bound to the same opaque fixed-point
/// proof. It is intentionally non-Codable and not cutover-eligible: durable
/// manifest write/fsync/restart recovery is still unproven in this file.
struct JournalMigrationVerifiedParityBindingV1: @unchecked Sendable {
    let migrationManifestDigest: String
    let sourceFingerprintDigest: String
    let finalReceiptDigest: String
    let contextDigest: String
    let managedTargetIntegrityGeneration: Int64
    let parityReportDigest: String
    let bindingDigest: String
    let isCutoverEligible = false

    private let verifiedManifest: JournalMigrationVerifiedManifestV1
    private let proof: JournalManagedAuthorityFinalFixedPointProof

    static func bind(
        verifiedManifest: JournalMigrationVerifiedManifestV1,
        finalProof: JournalManagedAuthorityFinalFixedPointProof,
        parityReport: JournalLegacyParityReport,
        parityReceipt: JournalLegacyParityScanReceipt
    ) throws -> Self {
        try finalProof.revalidateHeldBoundary()
        guard verifiedManifest.accepts(finalProof),
              parityReport.unexplainedMismatchCount == 0,
              parityReceipt.namespaceID
                == verifiedManifest.manifest.journalNamespaceID,
              parityReceipt.migrationEpochDigest
                == verifiedManifest.manifest.migrationEpochDigest,
              parityReceipt.frozenManifestDigest
                == verifiedManifest.manifest.migrationManifestDigest,
              parityReceipt.managedTargetIntegrityGeneration
                == finalProof.managedTargetIntegrityGeneration,
              parityReceipt.contextDigest == finalProof.contextDigest,
              parityReceipt.sourceFingerprintDigest
                == finalProof.sourceFingerprintDigest,
              parityReceipt.reportDigest == parityReport.reportDigest,
              parityReceipt.receiptDigest == finalProof.finalReceiptDigest
        else {
            throw JournalMigrationManifestError.evidenceMismatch
        }
        let digest = try JournalMigrationManifestCodec.digest(
            domain: "LocalJournal.MigrationVerifiedParityBinding.v1",
            value: DigestMaterial(
                migrationManifestDigest:
                    verifiedManifest.manifest.migrationManifestDigest,
                sourceFingerprintDigest:
                    finalProof.sourceFingerprintDigest,
                finalReceiptDigest: finalProof.finalReceiptDigest,
                contextDigest: finalProof.contextDigest,
                managedTargetIntegrityGeneration:
                    finalProof.managedTargetIntegrityGeneration,
                parityReportDigest: parityReport.reportDigest
            )
        )
        try finalProof.revalidateHeldBoundary()
        return Self(
            migrationManifestDigest:
                verifiedManifest.manifest.migrationManifestDigest,
            sourceFingerprintDigest: finalProof.sourceFingerprintDigest,
            finalReceiptDigest: finalProof.finalReceiptDigest,
            contextDigest: finalProof.contextDigest,
            managedTargetIntegrityGeneration:
                finalProof.managedTargetIntegrityGeneration,
            parityReportDigest: parityReport.reportDigest,
            bindingDigest: digest,
            verifiedManifest: verifiedManifest,
            proof: finalProof
        )
    }

    func revalidateHeldBoundary() throws {
        try verifiedManifest.revalidateHeldBoundary()
        try proof.revalidateHeldBoundary()
    }

    private struct DigestMaterial: Codable {
        let migrationManifestDigest: String
        let sourceFingerprintDigest: String
        let finalReceiptDigest: String
        let contextDigest: String
        let managedTargetIntegrityGeneration: Int64
        let parityReportDigest: String
    }
}

/// A legacy structural shape retained only so old evidence bytes fail closed.
/// Neither this type nor its digest can prove that any fsync occurred.
struct JournalMigrationManifestFsyncProvenanceV1:
    Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let migrationManifestDigest: String
    let canonicalManifestByteCount: Int
    let verifiedBackupDigest: String
    let coordinatorIdentityDigest: String
    let manifestFileIdentityDigest: String
    let parentDirectoryIdentityDigest: String
    let persistenceGeneration: UInt64
    let manifestFileFsyncSucceeded: Bool
    let parentDirectoryFsyncSucceeded: Bool
    let provenanceDigest: String

    static func record(
        manifest: JournalMigrationManifestV1,
        verifiedBackupDigest: String,
        coordinatorIdentityDigest: String,
        manifestFileIdentityDigest: String,
        parentDirectoryIdentityDigest: String,
        persistenceGeneration: UInt64,
        manifestFileFsyncSucceeded: Bool,
        parentDirectoryFsyncSucceeded: Bool
    ) throws -> Self {
        _ = (
            manifest,
            verifiedBackupDigest,
            coordinatorIdentityDigest,
            manifestFileIdentityDigest,
            parentDirectoryIdentityDigest,
            persistenceGeneration,
            manifestFileFsyncSucceeded,
            parentDirectoryFsyncSucceeded
        )
        throw JournalMigrationManifestError.fsyncNotProven
    }

    static func untrustedClaimForCanonicalValidation(
        manifest: JournalMigrationManifestV1,
        verifiedBackupDigest: String,
        coordinatorIdentityDigest: String,
        manifestFileIdentityDigest: String,
        parentDirectoryIdentityDigest: String,
        persistenceGeneration: UInt64,
        manifestFileFsyncSucceeded: Bool,
        parentDirectoryFsyncSucceeded: Bool
    ) throws -> Self {
        let bytes = try manifest.canonicalJSONData()
        return try validated(
            migrationManifestDigest: manifest.migrationManifestDigest,
            canonicalManifestByteCount: bytes.count,
            verifiedBackupDigest: verifiedBackupDigest,
            coordinatorIdentityDigest: coordinatorIdentityDigest,
            manifestFileIdentityDigest: manifestFileIdentityDigest,
            parentDirectoryIdentityDigest: parentDirectoryIdentityDigest,
            persistenceGeneration: persistenceGeneration,
            manifestFileFsyncSucceeded: manifestFileFsyncSucceeded,
            parentDirectoryFsyncSucceeded: parentDirectoryFsyncSucceeded,
            suppliedDigest: nil
        )
    }

    func canonicalJSONData() -> Data {
        // Construction and canonical decoding validate every field.
        try! JournalMigrationManifestCodec.encode(PortableEnvelope(value: self))
    }

    static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        _ = data
        throw JournalMigrationManifestError.fsyncNotProven
    }

    private static func validated(
        migrationManifestDigest: String,
        canonicalManifestByteCount: Int,
        verifiedBackupDigest: String,
        coordinatorIdentityDigest: String,
        manifestFileIdentityDigest: String,
        parentDirectoryIdentityDigest: String,
        persistenceGeneration: UInt64,
        manifestFileFsyncSucceeded: Bool,
        parentDirectoryFsyncSucceeded: Bool,
        suppliedDigest: String?
    ) throws -> Self {
        guard JournalMigrationManifestCodec.isDigest(
                migrationManifestDigest
              ),
              JournalMigrationManifestCodec.isDigest(verifiedBackupDigest),
              JournalMigrationManifestCodec.isDigest(
                coordinatorIdentityDigest
              ),
              JournalMigrationManifestCodec.isDigest(
                manifestFileIdentityDigest
              ),
              JournalMigrationManifestCodec.isDigest(
                parentDirectoryIdentityDigest
              ) else {
            throw JournalMigrationManifestError.invalidDigest
        }
        guard canonicalManifestByteCount > 0,
              canonicalManifestByteCount
                <= JournalMigrationManifestV1.maximumCanonicalByteCount,
              persistenceGeneration > 0 else {
            throw JournalMigrationManifestError.invalidCount
        }
        guard manifestFileFsyncSucceeded,
              parentDirectoryFsyncSucceeded else {
            throw JournalMigrationManifestError.fsyncNotProven
        }
        let material = DigestMaterial(
            schemaVersion: currentSchemaVersion,
            migrationManifestDigest: migrationManifestDigest,
            canonicalManifestByteCount: canonicalManifestByteCount,
            verifiedBackupDigest: verifiedBackupDigest,
            coordinatorIdentityDigest: coordinatorIdentityDigest,
            manifestFileIdentityDigest: manifestFileIdentityDigest,
            parentDirectoryIdentityDigest: parentDirectoryIdentityDigest,
            persistenceGeneration: persistenceGeneration,
            manifestFileFsyncSucceeded: manifestFileFsyncSucceeded,
            parentDirectoryFsyncSucceeded: parentDirectoryFsyncSucceeded
        )
        let digest = try JournalMigrationManifestCodec.digest(
            domain: "LocalJournal.MigrationManifestFsyncProvenance.v1",
            value: material
        )
        if let suppliedDigest, suppliedDigest != digest {
            throw JournalMigrationManifestError.evidenceMismatch
        }
        return Self(
            schemaVersion: currentSchemaVersion,
            migrationManifestDigest: migrationManifestDigest,
            canonicalManifestByteCount: canonicalManifestByteCount,
            verifiedBackupDigest: verifiedBackupDigest,
            coordinatorIdentityDigest: coordinatorIdentityDigest,
            manifestFileIdentityDigest: manifestFileIdentityDigest,
            parentDirectoryIdentityDigest: parentDirectoryIdentityDigest,
            persistenceGeneration: persistenceGeneration,
            manifestFileFsyncSucceeded: manifestFileFsyncSucceeded,
            parentDirectoryFsyncSucceeded: parentDirectoryFsyncSucceeded,
            provenanceDigest: digest
        )
    }

    private struct DigestMaterial: Codable {
        let schemaVersion: Int
        let migrationManifestDigest: String
        let canonicalManifestByteCount: Int
        let verifiedBackupDigest: String
        let coordinatorIdentityDigest: String
        let manifestFileIdentityDigest: String
        let parentDirectoryIdentityDigest: String
        let persistenceGeneration: UInt64
        let manifestFileFsyncSucceeded: Bool
        let parentDirectoryFsyncSucceeded: Bool

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case migrationManifestDigest = "md"
            case canonicalManifestByteCount = "bc"
            case verifiedBackupDigest = "bd"
            case coordinatorIdentityDigest = "cd"
            case manifestFileIdentityDigest = "fd"
            case parentDirectoryIdentityDigest = "pd"
            case persistenceGeneration = "g"
            case manifestFileFsyncSucceeded = "ff"
            case parentDirectoryFsyncSucceeded = "df"
        }
    }

    private struct PortableEnvelope: Codable {
        let schemaVersion: Int
        let migrationManifestDigest: String
        let canonicalManifestByteCount: Int
        let verifiedBackupDigest: String
        let coordinatorIdentityDigest: String
        let manifestFileIdentityDigest: String
        let parentDirectoryIdentityDigest: String
        let persistenceGeneration: UInt64
        let manifestFileFsyncSucceeded: Bool
        let parentDirectoryFsyncSucceeded: Bool
        let provenanceDigest: String

        init(value: JournalMigrationManifestFsyncProvenanceV1) {
            schemaVersion = value.schemaVersion
            migrationManifestDigest = value.migrationManifestDigest
            canonicalManifestByteCount = value.canonicalManifestByteCount
            verifiedBackupDigest = value.verifiedBackupDigest
            coordinatorIdentityDigest = value.coordinatorIdentityDigest
            manifestFileIdentityDigest = value.manifestFileIdentityDigest
            parentDirectoryIdentityDigest =
                value.parentDirectoryIdentityDigest
            persistenceGeneration = value.persistenceGeneration
            manifestFileFsyncSucceeded = value.manifestFileFsyncSucceeded
            parentDirectoryFsyncSucceeded =
                value.parentDirectoryFsyncSucceeded
            provenanceDigest = value.provenanceDigest
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case migrationManifestDigest = "md"
            case canonicalManifestByteCount = "bc"
            case verifiedBackupDigest = "bd"
            case coordinatorIdentityDigest = "cd"
            case manifestFileIdentityDigest = "fd"
            case parentDirectoryIdentityDigest = "pd"
            case persistenceGeneration = "g"
            case manifestFileFsyncSucceeded = "ff"
            case parentDirectoryFsyncSucceeded = "df"
            case provenanceDigest = "xd"
        }
    }
}

/// Legacy serialized cutover-evidence shape. All public construction and
/// decoding paths fail closed until an actual manifest file/parent-directory
/// fsync and restart-recovery verifier exists.
struct JournalMigrationCutoverEvidenceBindingV1:
    Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let migrationManifestDigest: String
    let sourceFixedPointReceiptDigest: String
    let fsyncProvenanceDigest: String
    let verifiedBackupDigest: String
    let coordinatorIdentityDigest: String
    let parityContractVersion: Int
    let parityReportDigest: String
    let parityReceiptDigest: String
    let bindingDigest: String

    static func bind(
        manifest: JournalMigrationManifestV1,
        fsyncProvenance: JournalMigrationManifestFsyncProvenanceV1,
        parityContractVersion: Int,
        parityReportDigest: String,
        parityReceiptDigest: String
    ) throws -> Self {
        _ = (
            manifest,
            fsyncProvenance,
            parityContractVersion,
            parityReportDigest,
            parityReceiptDigest
        )
        throw JournalMigrationManifestError.evidenceMismatch
    }

    static func bind(
        manifest: JournalMigrationManifestV1,
        fsyncProvenance: JournalMigrationManifestFsyncProvenanceV1,
        parityContractVersion: Int,
        parityReport: JournalLegacyParityReport,
        parityReceipt: JournalLegacyParityScanReceipt
    ) throws -> Self {
        _ = (
            manifest,
            fsyncProvenance,
            parityContractVersion,
            parityReport,
            parityReceipt
        )
        throw JournalMigrationManifestError.evidenceMismatch
    }

    func canonicalJSONData() -> Data {
        try! JournalMigrationManifestCodec.encode(PortableEnvelope(value: self))
    }

    static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        _ = data
        throw JournalMigrationManifestError.evidenceMismatch
    }

    private static func validated(
        migrationManifestDigest: String,
        sourceFixedPointReceiptDigest: String,
        fsyncProvenanceDigest: String,
        verifiedBackupDigest: String,
        coordinatorIdentityDigest: String,
        parityContractVersion: Int,
        parityReportDigest: String,
        parityReceiptDigest: String,
        suppliedDigest: String?
    ) throws -> Self {
        guard [
            migrationManifestDigest,
            sourceFixedPointReceiptDigest,
            fsyncProvenanceDigest,
            verifiedBackupDigest,
            coordinatorIdentityDigest,
            parityReportDigest,
            parityReceiptDigest,
        ].allSatisfy(JournalMigrationManifestCodec.isDigest) else {
            throw JournalMigrationManifestError.invalidDigest
        }
        guard JournalMigrationManifestCodec.isVersion(parityContractVersion)
        else {
            throw JournalMigrationManifestError.invalidVersion
        }
        let material = DigestMaterial(
            schemaVersion: currentSchemaVersion,
            migrationManifestDigest: migrationManifestDigest,
            sourceFixedPointReceiptDigest: sourceFixedPointReceiptDigest,
            fsyncProvenanceDigest: fsyncProvenanceDigest,
            verifiedBackupDigest: verifiedBackupDigest,
            coordinatorIdentityDigest: coordinatorIdentityDigest,
            parityContractVersion: parityContractVersion,
            parityReportDigest: parityReportDigest,
            parityReceiptDigest: parityReceiptDigest
        )
        let digest = try JournalMigrationManifestCodec.digest(
            domain: "LocalJournal.MigrationCutoverEvidenceBinding.v1",
            value: material
        )
        if let suppliedDigest, suppliedDigest != digest {
            throw JournalMigrationManifestError.evidenceMismatch
        }
        return Self(
            schemaVersion: currentSchemaVersion,
            migrationManifestDigest: migrationManifestDigest,
            sourceFixedPointReceiptDigest: sourceFixedPointReceiptDigest,
            fsyncProvenanceDigest: fsyncProvenanceDigest,
            verifiedBackupDigest: verifiedBackupDigest,
            coordinatorIdentityDigest: coordinatorIdentityDigest,
            parityContractVersion: parityContractVersion,
            parityReportDigest: parityReportDigest,
            parityReceiptDigest: parityReceiptDigest,
            bindingDigest: digest
        )
    }

    private struct DigestMaterial: Codable {
        let schemaVersion: Int
        let migrationManifestDigest: String
        let sourceFixedPointReceiptDigest: String
        let fsyncProvenanceDigest: String
        let verifiedBackupDigest: String
        let coordinatorIdentityDigest: String
        let parityContractVersion: Int
        let parityReportDigest: String
        let parityReceiptDigest: String

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case migrationManifestDigest = "md"
            case sourceFixedPointReceiptDigest = "fp"
            case fsyncProvenanceDigest = "fs"
            case verifiedBackupDigest = "bd"
            case coordinatorIdentityDigest = "cd"
            case parityContractVersion = "pc"
            case parityReportDigest = "rd"
            case parityReceiptDigest = "rc"
        }
    }

    private struct PortableEnvelope: Codable {
        let schemaVersion: Int
        let migrationManifestDigest: String
        let sourceFixedPointReceiptDigest: String
        let fsyncProvenanceDigest: String
        let verifiedBackupDigest: String
        let coordinatorIdentityDigest: String
        let parityContractVersion: Int
        let parityReportDigest: String
        let parityReceiptDigest: String
        let bindingDigest: String

        init(value: JournalMigrationCutoverEvidenceBindingV1) {
            schemaVersion = value.schemaVersion
            migrationManifestDigest = value.migrationManifestDigest
            sourceFixedPointReceiptDigest =
                value.sourceFixedPointReceiptDigest
            fsyncProvenanceDigest = value.fsyncProvenanceDigest
            verifiedBackupDigest = value.verifiedBackupDigest
            coordinatorIdentityDigest = value.coordinatorIdentityDigest
            parityContractVersion = value.parityContractVersion
            parityReportDigest = value.parityReportDigest
            parityReceiptDigest = value.parityReceiptDigest
            bindingDigest = value.bindingDigest
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case migrationManifestDigest = "md"
            case sourceFixedPointReceiptDigest = "fp"
            case fsyncProvenanceDigest = "fs"
            case verifiedBackupDigest = "bd"
            case coordinatorIdentityDigest = "cd"
            case parityContractVersion = "pc"
            case parityReportDigest = "rd"
            case parityReceiptDigest = "rc"
            case bindingDigest = "xd"
        }
    }
}

private enum JournalMigrationManifestCodec {
    static let maximumVersion = 1_000_000

    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    static func isVersion(_ value: Int) -> Bool {
        value > 0 && value <= maximumVersion
    }

    static func isLocalStoreID(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= 256
            && value.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7e }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func digest<T: Encodable>(
        domain: String,
        value: T
    ) throws -> String {
        digest(domain: domain, data: try encode(value))
    }

    static func digest(domain: String, data: Data) -> String {
        var material = Data(domain.utf8)
        material.append(0)
        material.append(data)
        return plainDigest(material)
    }

    static func plainDigest(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func randomHex(byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0 ..< byteCount)
            .map { _ in
                String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
            }
            .joined()
    }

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

    private static func append(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        var count = UInt64(bytes.count).bigEndian
        Swift.withUnsafeBytes(of: &count) {
            data.append(contentsOf: $0)
        }
        data.append(bytes)
    }
}
