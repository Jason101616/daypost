import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationMigrationManifestTests: XCTestCase {
    func testRawCallerDigestManifestCannotMintAuthoritativeTranscodeHandoff()
        throws
    {
        let manifest = try makeManifest()

        XCTAssertThrowsError(try manifest.transcodeContext()) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .evidenceMismatch
            )
        }
    }

    func testCallerBooleanFsyncAndDigestOnlyParityClaimsAreRefused() throws {
        let manifest = try makeManifest()
        XCTAssertThrowsError(
            try JournalMigrationManifestFsyncProvenanceV1.record(
                manifest: manifest,
                verifiedBackupDigest: digest("b"),
                coordinatorIdentityDigest: digest("c"),
                manifestFileIdentityDigest: digest("d"),
                parentDirectoryIdentityDigest: digest("e"),
                persistenceGeneration: 1,
                manifestFileFsyncSucceeded: true,
                parentDirectoryFsyncSucceeded: true
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .fsyncNotProven
            )
        }
        let fsync = try makeUntrustedFsyncClaim(manifest: manifest)

        XCTAssertThrowsError(
            try JournalMigrationCutoverEvidenceBindingV1.bind(
                manifest: manifest,
                fsyncProvenance: fsync,
                parityContractVersion: manifest.parityContractVersion,
                parityReportDigest: digest("9"),
                parityReceiptDigest: digest("a")
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .evidenceMismatch
            )
        }
    }

    func testTypedParityMustBindExactFinalProofSourceReceiptAndGeneration()
        throws
    {
        let fixture = try MigrationManifestAuthorityFixture(label: "typed-proof")
        defer { fixture.remove() }
        let lease = try fixture.acquireWriterLease()
        defer { try? lease.releaseAfterPreflightFailure() }
        let inventory = try fixture.emptyInventory()
        let report = try exactParityReport(seed: "proof")
        let result = try makeVerifiedManifest(
            fixture: fixture,
            lease: lease,
            inventory: inventory,
            report: report,
            generation: 11
        )
        let context = result.context
        let proof = result.proof
        let wrongFingerprint = try JournalLegacySourceFingerprint(
            regularFileCount: 0,
            directoryCount: 0,
            totalByteCount: 0,
            canonicalListingDigest: digest("5"),
            sourcePairSetDigest: digest("6"),
            metadataDigest: digest("7")
        )
        let wrongReceipt = try JournalLegacyParityScanReceipt(
            context: context,
            sourceFingerprint: wrongFingerprint,
            report: report
        )
        XCTAssertNotEqual(
            wrongReceipt.sourceFingerprintDigest,
            proof.sourceFingerprintDigest
        )
        XCTAssertNotEqual(wrongReceipt.receiptDigest, proof.finalReceiptDigest)
        XCTAssertThrowsError(
            try JournalMigrationVerifiedParityBindingV1.bind(
                verifiedManifest: result.verifiedManifest,
                finalProof: proof,
                parityReport: report,
                parityReceipt: wrongReceipt
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .evidenceMismatch
            )
        }

        let wrongGenerationContext = try JournalLegacyParityScanContext(
            namespaceID: result.verifiedManifest.manifest.journalNamespaceID,
            migrationEpochDigest:
                result.verifiedManifest.manifest.migrationEpochDigest,
            frozenManifestDigest:
                result.verifiedManifest.manifest.migrationManifestDigest,
            managedTargetIntegrityGeneration: 12
        )
        let wrongGenerationObservation =
            try JournalManagedAuthorityFinalFixedPointVerifier().observe(
                runVerification: fixture.runVerification,
                writerLease: lease,
                inventory: inventory,
                context: wrongGenerationContext,
                report: report
            )
        XCTAssertEqual(
            wrongGenerationObservation.receipt.sourceFingerprintDigest,
            proof.sourceFingerprintDigest
        )
        XCTAssertThrowsError(
            try JournalMigrationVerifiedParityBindingV1.bind(
                verifiedManifest: result.verifiedManifest,
                finalProof: proof,
                parityReport: report,
                parityReceipt: wrongGenerationObservation.receipt
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .evidenceMismatch
            )
        }

        let binding = try JournalMigrationVerifiedParityBindingV1.bind(
            verifiedManifest: result.verifiedManifest,
            finalProof: proof,
            parityReport: report,
            parityReceipt: result.receipt
        )
        XCTAssertEqual(
            binding.sourceFingerprintDigest,
            proof.sourceFingerprintDigest
        )
        XCTAssertEqual(binding.finalReceiptDigest, proof.finalReceiptDigest)
        XCTAssertEqual(binding.contextDigest, proof.contextDigest)
        XCTAssertEqual(
            binding.managedTargetIntegrityGeneration,
            proof.managedTargetIntegrityGeneration
        )
        XCTAssertFalse(binding.isCutoverEligible)
        XCTAssertNoThrow(try binding.revalidateHeldBoundary())
    }

    func testLiteralPlanSeedAndManifestDigestFormulasExcludeDerivedScopeAndFraming()
        throws
    {
        let manifest = try makeManifest()
        var object = try jsonObject(manifest.canonicalJSONData())

        object.removeValue(forKey: "e")
        object.removeValue(forKey: "js")
        object.removeValue(forKey: "ld")
        object.removeValue(forKey: "ms")
        object.removeValue(forKey: "xd")
        let seedInput = try jsonData(object)
        var seedMaterial = Data("LocalJournal.MigrationSeed.v1".utf8)
        seedMaterial.append(0)
        seedMaterial.append(seedInput)
        let literalSeed = sha256(seedMaterial)

        XCTAssertEqual(manifest.migrationSeedDigest, literalSeed)

        var manifestObject = try jsonObject(manifest.canonicalJSONData())
        manifestObject.removeValue(forKey: "xd")
        let literalManifestDigest = sha256(try jsonData(manifestObject))
        XCTAssertEqual(
            manifest.migrationManifestDigest,
            literalManifestDigest
        )
    }

    func testFreezeProducesGoldenCanonicalManifestInRequiredDigestOrder() throws {
        let manifest = try makeManifest()

        XCTAssertEqual(
            manifest.journalScopeDigest,
            "c74eb773e54e40504b2ab28b11fa3649d21cdb96e2fcb47367c6bd4d94d058b0"
        )
        XCTAssertEqual(
            manifest.migrationEpochDigest,
            "2d77ddba3546d2188b52a2ae076e527d4c091ead1d5577185dd2ad4fa3f1e174"
        )
        XCTAssertEqual(
            manifest.migrationSeedDigest,
            "e6a18153b1bced977a50ebec70ad1471b8278ac14162d8179725a656d95fbb48"
        )
        XCTAssertEqual(
            manifest.managedLineageID,
            "023d8161a340d2cca6a5dc735a241eb8c8a59e38129a856f6b4931fbee756f24"
        )
        XCTAssertEqual(
            manifest.migrationManifestDigest,
            "7f82f258280f335332efb41672c3790ee9d5e7817aa9788a9c4ce568a1ca1c18"
        )
        XCTAssertEqual(
            String(decoding: try manifest.canonicalJSONData(), as: UTF8.self),
            goldenCanonicalManifest
        )
    }

    func testFreezeSortsCompleteInventoryAndDerivesKindAndTotalCounts() throws {
        let manifest = try makeManifest()

        XCTAssertEqual(
            manifest.sourceArtifacts.map { "\($0.kind.rawValue):\($0.digest)" },
            [
                "branchHead:\(digest("b"))",
                "exactPair:\(digest("a"))",
                "exactPair:\(digest("c"))",
            ]
        )
        XCTAssertEqual(manifest.sourceArtifactCount, 3)
        XCTAssertEqual(
            manifest.sourceArtifactKindCounts,
            [
                try JournalMigrationSourceArtifactKindCountV1(
                    kind: .branchHead,
                    count: 1
                ),
                try JournalMigrationSourceArtifactKindCountV1(
                    kind: .exactPair,
                    count: 2
                ),
            ]
        )
    }

    func testManifestBindsNamespaceRootSnapshotScopeAndVersions() throws {
        let baseline = try makeManifest()
        let variants = try [
            makeManifest(namespaceID: digest("5")),
            makeManifest(localStoreID: "task-store-beta"),
            makeManifest(legacyRootFingerprint: digest("6")),
            makeManifest(sourceSnapshotDigest: digest("7")),
            makeManifest(migrationProtocolVersion: 6),
            makeManifest(targetSchemaVersion: 8),
            makeManifest(targetProtocolVersion: 5),
            makeManifest(minimumReaderBuild: 77),
            makeManifest(minimumWriterBuild: 77),
            makeManifest(parityContractVersion: 3),
        ]

        XCTAssertTrue(variants.allSatisfy {
            $0.migrationManifestDigest != baseline.migrationManifestDigest
        })
        XCTAssertNotEqual(
            variants[3].migrationEpochDigest,
            baseline.migrationEpochDigest,
            "A changed source fixed point must produce a new epoch"
        )
        XCTAssertNotEqual(
            variants[4].migrationEpochDigest,
            baseline.migrationEpochDigest,
            "The migration protocol is part of the deterministic epoch"
        )
    }

    func testCoordinatorHandoffGeneratesOpaqueCSPRNGNamespaceAndStore()
        throws
    {
        let first = JournalMigrationCoordinatorHandoffV1.issue()
        let second = JournalMigrationCoordinatorHandoffV1.issue()

        XCTAssertEqual(first.journalNamespaceID.count, 64)
        XCTAssertTrue(first.journalNamespaceID.allSatisfy {
            $0.isHexDigit && !$0.isUppercase
        })
        XCTAssertTrue(first.localStoreID.hasPrefix("store-"))
        XCTAssertEqual(first.localStoreID.utf8.count, 70)
        XCTAssertNotEqual(
            first.journalNamespaceID,
            second.journalNamespaceID
        )
        XCTAssertNotEqual(first.localStoreID, second.localStoreID)
        XCTAssertFalse((first as Any) is any Encodable)
        XCTAssertFalse((first as Any) is any Decodable)
    }

    func testCanonicalRoundTripRejectsMissingFutureUnknownAndNoncanonicalFields() throws {
        let canonical = try makeManifest().canonicalJSONData()

        try assertManifestDecodeRejected(removing: "sd", from: canonical)
        try assertManifestDecodeRejected(replacing: "v", with: 2, in: canonical)
        try assertManifestDecodeRejected(adding: "future", value: 1, to: canonical)

        var object = try jsonObject(canonical)
        object["rd"] = digest("a").uppercased()
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(
                try jsonData(object)
            )
        )

        let whitespace = Data((" " + String(decoding: canonical, as: UTF8.self)).utf8)
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(whitespace)
        )
    }

    func testCanonicalDecodeRejectsDuplicateKeysAndNoncanonicalInventoryOrder() throws {
        let canonicalText = String(
            decoding: try makeManifest().canonicalJSONData(),
            as: UTF8.self
        )
        let duplicate = canonicalText.replacingOccurrences(
            of: "{\"a\":",
            with: "{\"v\":1,\"a\":"
        )
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(
                Data(duplicate.utf8)
            )
        )

        var object = try jsonObject(Data(canonicalText.utf8))
        var artifacts = try XCTUnwrap(object["a"] as? [[String: Any]])
        artifacts.swapAt(0, 1)
        object["a"] = artifacts
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(
                try jsonData(object)
            )
        )
    }

    func testDuplicateAndUnboundedSourceInventoryAreRejected() throws {
        let artifact = try JournalMigrationSourceArtifactV1(
            kind: .exactPair,
            digest: digest("a")
        )
        XCTAssertThrowsError(
            try makeManifest(sourceArtifacts: [artifact, artifact])
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .duplicateSourceArtifact
            )
        }

        var object = try jsonObject(try makeManifest().canonicalJSONData())
        object["sc"] = JournalMigrationManifestV1.maximumSourceArtifactCount + 1
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(
                try jsonData(object)
            )
        )
    }

    func testUnboundedOrInvisibleScopeAndInvalidVersionFloorsAreRejected() throws {
        XCTAssertThrowsError(
            try makeManifest(localStoreID: String(repeating: "x", count: 257))
        )
        XCTAssertThrowsError(try makeManifest(localStoreID: "task\nstore"))
        XCTAssertThrowsError(try makeManifest(migrationProtocolVersion: 0))
        XCTAssertThrowsError(try makeManifest(targetSchemaVersion: 0))
        XCTAssertThrowsError(try makeManifest(minimumReaderBuild: 0))
        XCTAssertThrowsError(
            try JournalMigrationSourceArtifactV1(
                kind: .branchHead,
                digest: digest("A")
            )
        )
    }

    func testFinalParityAndFsyncEvidenceArePostManifestBindingsNotManifestInputs() throws {
        let manifest = try makeManifest()
        let canonicalText = String(
            decoding: try manifest.canonicalJSONData(),
            as: UTF8.self
        )
        let parityReportDigest = digest("5")
        let parityReceiptDigest = digest("6")
        let backupDigest = digest("7")
        let coordinatorDigest = digest("8")

        XCTAssertFalse(canonicalText.contains(parityReportDigest))
        XCTAssertFalse(canonicalText.contains(parityReceiptDigest))
        XCTAssertFalse(canonicalText.contains(backupDigest))
        XCTAssertFalse(canonicalText.contains(coordinatorDigest))

        XCTAssertThrowsError(
            try JournalMigrationManifestFsyncProvenanceV1.record(
                manifest: manifest,
                verifiedBackupDigest: backupDigest,
                coordinatorIdentityDigest: coordinatorDigest,
                manifestFileIdentityDigest: digest("d"),
                parentDirectoryIdentityDigest: digest("e"),
                persistenceGeneration: 1,
                manifestFileFsyncSucceeded: true,
                parentDirectoryFsyncSucceeded: true
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .fsyncNotProven
            )
        }
    }

    func testFsyncProvenanceCannotBeMintedFromAnyCallerBooleans() throws {
        let manifest = try makeManifest()
        for outcomes in [
            (false, true),
            (true, false),
            (false, false),
            (true, true),
        ] {
            XCTAssertThrowsError(
                try JournalMigrationManifestFsyncProvenanceV1.record(
                    manifest: manifest,
                    verifiedBackupDigest: digest("b"),
                    coordinatorIdentityDigest: digest("c"),
                    manifestFileIdentityDigest: digest("d"),
                    parentDirectoryIdentityDigest: digest("e"),
                    persistenceGeneration: 1,
                    manifestFileFsyncSucceeded: outcomes.0,
                    parentDirectoryFsyncSucceeded: outcomes.1
                )
            ) { error in
                XCTAssertEqual(
                    error as? JournalMigrationManifestError,
                    .fsyncNotProven
                )
            }
        }
    }

    func testPostManifestBindingsRejectMismatchedManifestContractAndProvenance() throws {
        let manifest = try makeManifest()
        let otherManifest = try makeManifest(namespaceID: digest("5"))
        let fsync = try makeUntrustedFsyncClaim(manifest: manifest)

        XCTAssertThrowsError(
            try JournalMigrationCutoverEvidenceBindingV1.bind(
                manifest: otherManifest,
                fsyncProvenance: fsync,
                parityContractVersion: 2,
                parityReportDigest: digest("9"),
                parityReceiptDigest: digest("a")
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .evidenceMismatch
            )
        }
        XCTAssertThrowsError(
            try JournalMigrationCutoverEvidenceBindingV1.bind(
                manifest: manifest,
                fsyncProvenance: fsync,
                parityContractVersion: 3,
                parityReportDigest: digest("9"),
                parityReceiptDigest: digest("a")
            )
        )
    }

    func testTypedParityReceiptMustMatchFrozenManifestContextAndExactReport() throws {
        let manifest = try makeManifest()
        let fsync = try makeUntrustedFsyncClaim(manifest: manifest)
        let report = try exactParityReport(seed: "typed")
        let fingerprint = try JournalLegacySourceFingerprint(
            regularFileCount: 3,
            directoryCount: 1,
            totalByteCount: 512,
            canonicalListingDigest: manifest.sourceSnapshotDigest,
            sourcePairSetDigest: digest("6"),
            metadataDigest: digest("7")
        )
        let context = try JournalLegacyParityScanContext(
            namespaceID: manifest.journalNamespaceID,
            migrationEpochDigest: manifest.migrationEpochDigest,
            frozenManifestDigest: manifest.migrationManifestDigest,
            managedTargetIntegrityGeneration: 1
        )
        let receipt = try JournalLegacyParityScanReceipt(
            context: context,
            sourceFingerprint: fingerprint,
            report: report
        )

        XCTAssertThrowsError(
            try JournalMigrationCutoverEvidenceBindingV1.bind(
                manifest: manifest,
                fsyncProvenance: fsync,
                parityContractVersion: 2,
                parityReport: report,
                parityReceipt: receipt
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalMigrationManifestError,
                .evidenceMismatch
            )
        }
    }

    func testPostManifestEvidenceDecodersRejectTamperFutureAndNoncanonicalBytes() throws {
        let manifest = try makeManifest()
        let fsync = try makeUntrustedFsyncClaim(manifest: manifest)

        XCTAssertThrowsError(
            try JournalMigrationManifestFsyncProvenanceV1
                .decodeCanonicalJSONData(fsync.canonicalJSONData())
        )

        var fsyncObject = try jsonObject(fsync.canonicalJSONData())
        fsyncObject["v"] = 2
        XCTAssertThrowsError(
            try JournalMigrationManifestFsyncProvenanceV1
                .decodeCanonicalJSONData(try jsonData(fsyncObject))
        )

        XCTAssertThrowsError(
            try JournalMigrationCutoverEvidenceBindingV1
                .decodeCanonicalJSONData(Data("{}".utf8))
        )

        XCTAssertThrowsError(
            try JournalMigrationCutoverEvidenceBindingV1
                .decodeCanonicalJSONData(Data(repeating: 0, count: 1024))
        )
    }

    private func makeVerifiedManifest(
        fixture: MigrationManifestAuthorityFixture,
        lease: JournalRepositoryLock.CutoverLease,
        inventory: JournalLegacyValidatedInventory,
        report: JournalLegacyParityReport,
        generation: Int64
    ) throws -> (
        verifiedManifest: JournalMigrationVerifiedManifestV1,
        proof: JournalManagedAuthorityFinalFixedPointProof,
        context: JournalLegacyParityScanContext,
        receipt: JournalLegacyParityScanReceipt
    ) {
        let verifier = JournalManagedAuthorityFinalFixedPointVerifier()
        let provisionalContext = try JournalLegacyParityScanContext(
            namespaceID: digest("8"),
            migrationEpochDigest: digest("9"),
            frozenManifestDigest: digest("a"),
            managedTargetIntegrityGeneration: generation
        )
        let provisional = try verifier.observe(
            runVerification: fixture.runVerification,
            writerLease: lease,
            inventory: inventory,
            context: provisionalContext,
            report: report
        )
        let coordinator = JournalMigrationCoordinatorHandoffV1.issue()
        let target = JournalMigrationTargetManagedVersionV1(
            schemaVersion: 7,
            protocolVersion: 4
        )
        let minimumReader = JournalMigrationVersionFloorV1(
            build: 76,
            protocolVersion: 3
        )
        let minimumWriter = JournalMigrationVersionFloorV1(
            build: 76,
            protocolVersion: 4
        )
        let candidate = try coordinator.prepareStructuralCandidate(
            observedFixtureAuthorityDigest:
                fixture.fixtureAuthorityDigest,
            observedSourceFingerprintDigest:
                provisional.receipt.sourceFingerprintDigest,
            validatedInventory: inventory,
            migrationProtocolVersion: 5,
            targetManagedVersion: target,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: 2
        )
        let context = try JournalLegacyParityScanContext(
            namespaceID: candidate.journalNamespaceID,
            migrationEpochDigest: candidate.migrationEpochDigest,
            frozenManifestDigest: candidate.migrationManifestDigest,
            managedTargetIntegrityGeneration: generation
        )
        let first = try verifier.observe(
            runVerification: fixture.runVerification,
            writerLease: lease,
            inventory: inventory,
            context: context,
            report: report
        )
        let second = try verifier.observe(
            runVerification: fixture.runVerification,
            writerLease: lease,
            inventory: inventory,
            context: context,
            report: report
        )
        let proof = try verifier.verify(
            runVerification: fixture.runVerification,
            writerLease: lease,
            inventory: inventory,
            firstObservation: first,
            secondObservation: second
        )
        let verified = try JournalMigrationManifestV1.freezeAuthoritative(
            coordinatorHandoff: coordinator,
            finalProof: proof,
            validatedInventory: inventory,
            migrationProtocolVersion: 5,
            targetManagedVersion: target,
            minimumReader: minimumReader,
            minimumWriter: minimumWriter,
            parityContractVersion: 2
        )
        XCTAssertEqual(verified.manifest, candidate)
        return (verified, proof, context, second.receipt)
    }

    private func makeManifest(
        namespaceID: String? = nil,
        localStoreID: String = "task-store-alpha",
        legacyRootFingerprint: String? = nil,
        sourceSnapshotDigest: String? = nil,
        sourceArtifacts: [JournalMigrationSourceArtifactV1]? = nil,
        migrationProtocolVersion: Int = 5,
        targetSchemaVersion: Int = 7,
        targetProtocolVersion: Int = 4,
        minimumReaderBuild: Int = 76,
        minimumReaderProtocolVersion: Int = 3,
        minimumWriterBuild: Int = 76,
        minimumWriterProtocolVersion: Int = 4,
        parityContractVersion: Int = 2
    ) throws -> JournalMigrationManifestV1 {
        let defaultArtifacts = try [
            JournalMigrationSourceArtifactV1(
                kind: .exactPair,
                digest: digest("c")
            ),
            JournalMigrationSourceArtifactV1(
                kind: .branchHead,
                digest: digest("b")
            ),
            JournalMigrationSourceArtifactV1(
                kind: .exactPair,
                digest: digest("a")
            ),
        ]
        return try JournalMigrationManifestV1.freeze(
            journalNamespaceID: namespaceID ?? digest("1"),
            localStoreID: localStoreID,
            legacyRootFingerprint: legacyRootFingerprint ?? digest("2"),
            sourceSnapshotDigest: sourceSnapshotDigest ?? digest("3"),
            sourceArtifacts: sourceArtifacts ?? defaultArtifacts,
            migrationProtocolVersion: migrationProtocolVersion,
            targetManagedVersion: JournalMigrationTargetManagedVersionV1(
                schemaVersion: targetSchemaVersion,
                protocolVersion: targetProtocolVersion
            ),
            minimumReader: JournalMigrationVersionFloorV1(
                build: minimumReaderBuild,
                protocolVersion: minimumReaderProtocolVersion
            ),
            minimumWriter: JournalMigrationVersionFloorV1(
                build: minimumWriterBuild,
                protocolVersion: minimumWriterProtocolVersion
            ),
            parityContractVersion: parityContractVersion
        )
    }

    private func makeUntrustedFsyncClaim(
        manifest: JournalMigrationManifestV1
    ) throws -> JournalMigrationManifestFsyncProvenanceV1 {
        try JournalMigrationManifestFsyncProvenanceV1
            .untrustedClaimForCanonicalValidation(
            manifest: manifest,
            verifiedBackupDigest: digest("b"),
            coordinatorIdentityDigest: digest("c"),
            manifestFileIdentityDigest: digest("d"),
            parentDirectoryIdentityDigest: digest("e"),
            persistenceGeneration: 1,
            manifestFileFsyncSucceeded: true,
            parentDirectoryFsyncSucceeded: true
        )
    }

    private func exactParityReport(
        seed: String
    ) throws -> JournalLegacyParityReport {
        try JournalLegacyParityReport(
            measurements: JournalLegacyParityDimension.allCases.map { dimension in
                let value = CanonicalDigestForManifestTests.digest(
                    "\(seed)-\(dimension.rawValue)"
                )
                return try JournalLegacyParityMeasurement(
                    dimension: dimension,
                    sourceCount: 1,
                    targetCount: 1,
                    sourceDigest: value,
                    targetDigest: value,
                    status: .exact
                )
            }
        )
    }

    private func assertManifestDecodeRejected(
        removing key: String,
        from data: Data
    ) throws {
        var object = try jsonObject(data)
        object.removeValue(forKey: key)
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(
                try jsonData(object)
            )
        )
    }

    private func assertManifestDecodeRejected(
        replacing key: String,
        with value: Any,
        in data: Data
    ) throws {
        var object = try jsonObject(data)
        object[key] = value
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(
                try jsonData(object)
            )
        )
    }

    private func assertManifestDecodeRejected(
        adding key: String,
        value: Any,
        to data: Data
    ) throws {
        var object = try jsonObject(data)
        object[key] = value
        XCTAssertThrowsError(
            try JournalMigrationManifestV1.decodeCanonicalJSONData(
                try jsonData(object)
            )
        )
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
    }

    private func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    private func digest(_ scalar: Character) -> String {
        String(repeating: scalar, count: 64)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private var goldenCanonicalManifest: String {
        """
        {"a":[{"d":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","k":"branchHead"},{"d":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","k":"exactPair"},{"d":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","k":"exactPair"}],"ac":[{"c":1,"k":"branchHead"},{"c":2,"k":"exactPair"}],"e":"2d77ddba3546d2188b52a2ae076e527d4c091ead1d5577185dd2ad4fa3f1e174","js":"c74eb773e54e40504b2ab28b11fa3649d21cdb96e2fcb47367c6bd4d94d058b0","ld":"023d8161a340d2cca6a5dc735a241eb8c8a59e38129a856f6b4931fbee756f24","ls":"task-store-alpha","mp":5,"mr":{"b":76,"p":3},"ms":"e6a18153b1bced977a50ebec70ad1471b8278ac14162d8179725a656d95fbb48","mw":{"b":76,"p":4},"n":"1111111111111111111111111111111111111111111111111111111111111111","pc":2,"rd":"2222222222222222222222222222222222222222222222222222222222222222","sc":3,"sd":"3333333333333333333333333333333333333333333333333333333333333333","tg":{"p":4,"s":7},"v":1,"xd":"7f82f258280f335332efb41672c3790ee9d5e7817aa9788a9c4ce568a1ca1c18"}
        """
    }
}

private final class MigrationManifestAuthorityFixture {
    let issuer: JournalTaskOwnedFixtureRunFactory
    let layout: JournalTaskOwnedFixtureRunLayout
    let runVerification: JournalTaskOwnedFixtureRunVerification
    let rootID: JournalRootID
    let repositoryLock: JournalRepositoryLock
    let fixtureAuthorityDigest: String

    private let protectedMirror = MigrationManifestAuthorityMirror()
    private let keychainMirror = MigrationManifestAuthorityMirror()

    init(label: String) throws {
        issuer = try JournalTaskOwnedFixtureRunFactory.makeFreshTaskOwnedIssuer()
        let token = try issuer.allocateSyntheticRun()
        layout = token.layout
        runVerification = try token.consumeForPreflight()
        fixtureAuthorityDigest = try runVerification.fixtureRunAuthorityDigest()
        rootID = JournalRootID(
            identityMaterial:
                "task-owned-migration-manifest-\(label)-\(layout.runID)"
        )
        let ledger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protectedMirror,
            keychainMirror: keychainMirror
        )
        _ = try ledger.confirmLegacyAuthority(
            JournalLegacyAuthorityVerification(
                rootID: rootID,
                writerRegistryGenerationDigest: Self.digest("writer"),
                accountScopeDigest: Self.digest("account"),
                rootFingerprint: Self.digest("legacy-root"),
                minimumWriterBuild: 76,
                writerProtocolVersion: .branchSnapshotV4
            )
        )
        repositoryLock = try JournalRepositoryLock(
            rootURL: layout.legacyRootURL,
            recoveryRootURL: layout.recoveryRootURL,
            authorityHighWaterLedger: ledger
        )
    }

    func acquireWriterLease() throws -> JournalRepositoryLock.CutoverLease {
        try repositoryLock.acquireCutoverLease(authorityRootID: rootID)
    }

    func emptyInventory() throws -> JournalLegacyValidatedInventory {
        try JournalLegacyValidatedInventory.freeze(
            branchEvents: [],
            exactPairCandidates: [],
            quarantineEvidence: [],
            drafts: [],
            canonicalDivergences: []
        )
    }

    func remove() {
        issuer.removeTaskOwnedIssuer()
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private final class MigrationManifestAuthorityMirror:
    JournalManagedAuthorityMirror,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storage: Data?

    func load() throws -> Data? {
        lock.withLock { storage }
    }

    func persist(_ data: Data) throws {
        lock.withLock { storage = data }
    }
}

private enum CanonicalDigestForManifestTests {
    static func digest(_ value: String) -> String {
        // The manifest contract accepts only content-free digests. This tiny
        // deterministic test helper avoids putting any journal value in the
        // parity fixture.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let chunk = String(format: "%016llx", hash)
        return String(repeating: chunk, count: 4)
    }
}
