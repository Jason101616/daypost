import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationMigrationManifestFileStoreTests: XCTestCase {
    func testDurableStoreWritesExactCanonicalBytesAndReopensStructurally() throws {
        let fixture = try MigrationManifestFileStoreFixture(label: "durable")
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()
        var store: JournalMigrationManifestFileStore? = try fixture.store()

        let proof = try XCTUnwrap(store).persist(prepared)

        XCTAssertFalse(proof.isCutoverEligible)
        XCTAssertEqual(
            try Data(contentsOf: fixture.layout.manifestURL),
            try prepared.manifest.canonicalJSONData()
        )
        XCTAssertEqual(
            try proof.revalidateHeldBoundary(),
            prepared.manifest
        )

        store = nil
        XCTAssertEqual(
            try fixture.store().loadStructuralManifest(),
            prepared.manifest
        )
    }

    func testSameManifestRetryIsIdempotentAndDoesNotReplaceInode() throws {
        let fixture = try MigrationManifestFileStoreFixture(label: "retry")
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()

        _ = try fixture.store().persist(prepared)
        let before = try fileIdentity(at: fixture.layout.manifestURL)
        _ = try fixture.store().persist(prepared)
        let after = try fileIdentity(at: fixture.layout.manifestURL)

        XCTAssertEqual(before, after)
        XCTAssertEqual(
            try fixture.store().loadStructuralManifest(),
            prepared.manifest
        )
    }

    func testForeignExistingDestinationIsRejectedWithoutReplacement() throws {
        let fixture = try MigrationManifestFileStoreFixture(label: "foreign")
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()
        let foreign = Data("foreign-task-owned-artifact".utf8)
        try foreign.write(
            to: fixture.layout.manifestURL,
            options: .withoutOverwriting
        )
        let before = try fileIdentity(at: fixture.layout.manifestURL)

        XCTAssertThrowsError(try fixture.store().persist(prepared))

        XCTAssertEqual(
            try Data(contentsOf: fixture.layout.manifestURL),
            foreign
        )
        XCTAssertEqual(
            try fileIdentity(at: fixture.layout.manifestURL),
            before
        )
    }

    func testForeignManifestTemporaryIsRejectedWithoutDeletionOrInstall() throws {
        let fixture = try MigrationManifestFileStoreFixture(
            label: "foreign-temp"
        )
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()
        let foreignTemporary =
            fixture.layout.artifactsRootURL.appendingPathComponent(
                ".manifest-foreign.tmp",
                isDirectory: false
            )
        let foreign = Data("foreign-task-owned-temporary".utf8)
        try foreign.write(
            to: foreignTemporary,
            options: .withoutOverwriting
        )

        XCTAssertThrowsError(try fixture.store().persist(prepared))

        XCTAssertEqual(try Data(contentsOf: foreignTemporary), foreign)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.layout.manifestURL.path
            )
        )
    }

    func testUnsafeExistingTypesAndNoncanonicalOrOversizeBytesAreRejected() throws {
        enum UnsafeArtifact: CaseIterable {
            case symlink
            case hardlink
            case noncanonical
            case oversize
        }

        for artifact in UnsafeArtifact.allCases {
            let fixture = try MigrationManifestFileStoreFixture(
                label: "unsafe-\(artifact)"
            )
            defer { fixture.remove() }
            let prepared = try fixture.makeVerifiedManifest()
            let target = fixture.layout.artifactsRootURL.appendingPathComponent(
                "foreign-\(artifact)",
                isDirectory: false
            )
            switch artifact {
            case .symlink:
                try Data("foreign".utf8).write(to: target)
                try FileManager.default.createSymbolicLink(
                    at: fixture.layout.manifestURL,
                    withDestinationURL: target
                )
            case .hardlink:
                try prepared.manifest.canonicalJSONData().write(to: target)
                try FileManager.default.linkItem(
                    at: target,
                    to: fixture.layout.manifestURL
                )
            case .noncanonical:
                let canonical = try prepared.manifest.canonicalJSONData()
                try (Data([0x20]) + canonical).write(
                    to: fixture.layout.manifestURL
                )
            case .oversize:
                try Data(
                    repeating: 0x61,
                    count:
                        JournalMigrationManifestV1.maximumCanonicalByteCount + 1
                ).write(to: fixture.layout.manifestURL)
            }

            XCTAssertThrowsError(
                try fixture.store().loadStructuralManifest(),
                "\(artifact)"
            )
            XCTAssertThrowsError(
                try fixture.store().persist(prepared),
                "\(artifact)"
            )
        }
    }

    func testParentSwapAtRetainedDirectoryBoundaryIsRejected() throws {
        let fixture = try MigrationManifestFileStoreFixture(
            label: "parent-swap"
        )
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()
        let original = fixture.layout.artifactsRootURL
        let parked = fixture.layout.runRootURL.appendingPathComponent(
            "artifacts-parked",
            isDirectory: true
        )
        let swapped = MigrationManifestFileStoreLockedFlag()
        let store = try fixture.store { checkpoint in
            guard checkpoint == .afterTemporaryFileSynchronized,
                  !swapped.value else {
                return
            }
            try FileManager.default.moveItem(at: original, to: parked)
            guard original.path.withCString({
                Darwin.mkdir($0, 0o700)
            }) == 0 else {
                throw MigrationManifestFileStoreTestError.injected
            }
            swapped.setTrue()
        }

        XCTAssertThrowsError(try store.persist(prepared))
        XCTAssertTrue(swapped.value)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: original.appendingPathComponent("manifest.json").path
            )
        )

        try FileManager.default.removeItem(at: original)
        try FileManager.default.moveItem(at: parked, to: original)
        XCTAssertNil(try fixture.store().loadStructuralManifest())
    }

    func testFaultCheckpointsHaveDeterministicRetrySemantics() throws {
        let checkpoints: [JournalMigrationManifestFileStoreCheckpoint] = [
            .afterTemporaryFileSynchronized,
            .afterRenameBeforeParentDirectorySynchronized,
            .afterManifestFileSynchronizedBeforeParentDirectory,
            .afterParentDirectorySynchronizedBeforeReadBack,
            .afterManifestBytesReadBeforeFinalIdentityValidation,
        ]

        for checkpoint in checkpoints {
            let fixture = try MigrationManifestFileStoreFixture(
                label: "fault-\(checkpoint)"
            )
            defer { fixture.remove() }
            let prepared = try fixture.makeVerifiedManifest()

            XCTAssertThrowsError(
                try fixture.store { observed in
                    if observed == checkpoint {
                        throw MigrationManifestFileStoreTestError.injected
                    }
                }.persist(prepared),
                "\(checkpoint)"
            )

            let installedBeforeRetry =
                checkpoint != .afterTemporaryFileSynchronized
            XCTAssertEqual(
                FileManager.default.fileExists(
                    atPath: fixture.layout.manifestURL.path
                ),
                installedBeforeRetry,
                "\(checkpoint)"
            )
            let temporaryArtifacts = try FileManager.default
                .contentsOfDirectory(
                    at: fixture.layout.artifactsRootURL,
                    includingPropertiesForKeys: nil
                )
                .filter {
                    $0.lastPathComponent.hasPrefix(".manifest-")
                        && $0.lastPathComponent.hasSuffix(".tmp")
                }
            XCTAssertTrue(temporaryArtifacts.isEmpty, "\(checkpoint)")
            let installedIdentity = installedBeforeRetry
                ? try fileIdentity(at: fixture.layout.manifestURL)
                : nil

            let proof = try fixture.store().persist(prepared)
            XCTAssertEqual(
                try proof.revalidateHeldBoundary(),
                prepared.manifest
            )
            if let installedIdentity {
                XCTAssertEqual(
                    try fileIdentity(at: fixture.layout.manifestURL),
                    installedIdentity,
                    "\(checkpoint)"
                )
            }
        }
    }

    func testExactPreexistingManifestIsFileSynchronizedBeforeDurableProof() throws {
        let fixture = try MigrationManifestFileStoreFixture(
            label: "exact-preexisting"
        )
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()
        try prepared.manifest.canonicalJSONData().write(
            to: fixture.layout.manifestURL,
            options: .withoutOverwriting
        )
        XCTAssertEqual(
            chmod(fixture.layout.manifestURL.path, 0o600),
            0
        )
        let originalIdentity = try fileIdentity(
            at: fixture.layout.manifestURL
        )
        let synchronized = MigrationManifestFileStoreLockedFlag()

        XCTAssertThrowsError(
            try fixture.store { checkpoint in
                guard checkpoint
                        == .afterManifestFileSynchronizedBeforeParentDirectory,
                      !synchronized.value else {
                    return
                }
                synchronized.setTrue()
                throw MigrationManifestFileStoreTestError.injected
            }.persist(prepared)
        )
        XCTAssertTrue(synchronized.value)
        XCTAssertEqual(
            try fileIdentity(at: fixture.layout.manifestURL),
            originalIdentity
        )

        let proof = try fixture.store().persist(prepared)
        XCTAssertEqual(
            try proof.revalidateHeldBoundary(),
            prepared.manifest
        )
        XCTAssertEqual(
            try fileIdentity(at: fixture.layout.manifestURL),
            originalIdentity
        )
    }

    func testFailureAfterTemporaryCreationCleansPartialFileAndRetrySucceeds() throws {
        let fixture = try MigrationManifestFileStoreFixture(
            label: "temporary-create-fault"
        )
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()
        let injected = MigrationManifestFileStoreLockedFlag()

        XCTAssertThrowsError(
            try fixture.store { checkpoint in
                guard checkpoint
                        == .afterTemporaryFileCreatedBeforeWrite,
                      !injected.value else {
                    return
                }
                injected.setTrue()
                throw MigrationManifestFileStoreTestError.injected
            }.persist(prepared)
        )
        XCTAssertTrue(injected.value)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.layout.manifestURL.path
            )
        )
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: fixture.layout.artifactsRootURL,
                includingPropertiesForKeys: nil
            ).filter {
                $0.lastPathComponent.hasPrefix(".manifest-")
                    && $0.lastPathComponent.hasSuffix(".tmp")
            }.isEmpty
        )

        let proof = try fixture.store().persist(prepared)
        XCTAssertEqual(
            try proof.revalidateHeldBoundary(),
            prepared.manifest
        )
    }

    func testStableReadRejectsDestinationReplacementAfterEOF() throws {
        let fixture = try MigrationManifestFileStoreFixture(
            label: "read-replacement"
        )
        defer { fixture.remove() }
        let prepared = try fixture.makeVerifiedManifest()
        _ = try fixture.store().persist(prepared)
        let bytes = try prepared.manifest.canonicalJSONData()
        let manifestURL = fixture.layout.manifestURL
        let replaced = MigrationManifestFileStoreLockedFlag()
        let checking = try fixture.store { checkpoint in
            guard checkpoint
                    == .afterManifestBytesReadBeforeFinalIdentityValidation,
                  !replaced.value else {
                return
            }
            try FileManager.default.removeItem(
                at: manifestURL
            )
            try bytes.write(
                to: manifestURL,
                options: .withoutOverwriting
            )
            replaced.setTrue()
        }

        XCTAssertThrowsError(try checking.loadStructuralManifest())
        XCTAssertTrue(replaced.value)
    }

    func testVerificationFromAnotherTaskOwnedRunCannotStoreManifest() throws {
        let fixture = try MigrationManifestFileStoreFixture(label: "exact-a")
        defer { fixture.remove() }
        let other = try MigrationManifestFileStoreFixture(label: "exact-b")
        defer { other.remove() }
        let prepared = try fixture.makeVerifiedManifest()

        XCTAssertThrowsError(try other.store().persist(prepared))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: other.layout.manifestURL.path
            )
        )
    }
}

private enum MigrationManifestFileStoreTestError: Error {
    case injected
}

private final class MigrationManifestFileStoreLockedFlag:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.withLock { storage }
    }

    func setTrue() {
        lock.withLock { storage = true }
    }
}

private final class MigrationManifestFileStoreFixture {
    let issuer: JournalTaskOwnedFixtureRunFactory
    let layout: JournalTaskOwnedFixtureRunLayout
    let runVerification: JournalTaskOwnedFixtureRunVerification
    let rootID: JournalRootID
    let repositoryLock: JournalRepositoryLock
    let fixtureAuthorityDigest: String

    private let protectedMirror = MigrationManifestFileStoreMirror()
    private let keychainMirror = MigrationManifestFileStoreMirror()

    init(label: String) throws {
        issuer = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        let token = try issuer.allocateSyntheticRun()
        layout = token.layout
        runVerification = try token.consumeForPreflight()
        fixtureAuthorityDigest =
            try runVerification.fixtureRunAuthorityDigest()
        rootID = JournalRootID(
            identityMaterial:
                "task-owned-manifest-file-store-\(label)-\(layout.runID)"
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

    func store(
        faultInjector:
            @escaping @Sendable (
                JournalMigrationManifestFileStoreCheckpoint
            ) throws -> Void = { _ in }
    ) throws -> JournalMigrationManifestFileStore {
        try JournalMigrationManifestFileStore(
            runVerification: runVerification,
            faultInjector: faultInjector
        )
    }

    func makeVerifiedManifest() throws
        -> JournalMigrationVerifiedManifestV1
    {
        let lease = try repositoryLock.acquireCutoverLease(
            authorityRootID: rootID
        )
        let inventory = try JournalLegacyValidatedInventory.freeze(
            branchEvents: [],
            exactPairCandidates: [],
            quarantineEvidence: [],
            drafts: [],
            canonicalDivergences: []
        )
        let report = try Self.exactParityReport(seed: layout.runID.uuidString)
        let verifier = JournalManagedAuthorityFinalFixedPointVerifier()
        let provisionalContext = try JournalLegacyParityScanContext(
            namespaceID: Self.digest("provisional-namespace"),
            migrationEpochDigest: Self.digest("provisional-epoch"),
            frozenManifestDigest: Self.digest("provisional-manifest"),
            managedTargetIntegrityGeneration: 1
        )
        let provisional = try verifier.observe(
            runVerification: runVerification,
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
        let reader = JournalMigrationVersionFloorV1(
            build: 76,
            protocolVersion: 3
        )
        let writer = JournalMigrationVersionFloorV1(
            build: 76,
            protocolVersion: 4
        )
        let candidate = try coordinator.prepareStructuralCandidate(
            observedFixtureAuthorityDigest: fixtureAuthorityDigest,
            observedSourceFingerprintDigest:
                provisional.receipt.sourceFingerprintDigest,
            validatedInventory: inventory,
            migrationProtocolVersion: 5,
            targetManagedVersion: target,
            minimumReader: reader,
            minimumWriter: writer,
            parityContractVersion: 2
        )
        let context = try JournalLegacyParityScanContext(
            namespaceID: candidate.journalNamespaceID,
            migrationEpochDigest: candidate.migrationEpochDigest,
            frozenManifestDigest: candidate.migrationManifestDigest,
            managedTargetIntegrityGeneration: 1
        )
        let first = try verifier.observe(
            runVerification: runVerification,
            writerLease: lease,
            inventory: inventory,
            context: context,
            report: report
        )
        let second = try verifier.observe(
            runVerification: runVerification,
            writerLease: lease,
            inventory: inventory,
            context: context,
            report: report
        )
        let proof = try verifier.verify(
            runVerification: runVerification,
            writerLease: lease,
            inventory: inventory,
            firstObservation: first,
            secondObservation: second
        )
        return try JournalMigrationManifestV1.freezeAuthoritative(
            coordinatorHandoff: coordinator,
            finalProof: proof,
            validatedInventory: inventory,
            migrationProtocolVersion: 5,
            targetManagedVersion: target,
            minimumReader: reader,
            minimumWriter: writer,
            parityContractVersion: 2
        )
    }

    func remove() {
        issuer.removeTaskOwnedIssuer()
    }

    private static func exactParityReport(
        seed: String
    ) throws -> JournalLegacyParityReport {
        try JournalLegacyParityReport(
            measurements: try JournalLegacyParityDimension.allCases.map {
                dimension in
                let value = digest("\(seed)-\(dimension.rawValue)")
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

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private final class MigrationManifestFileStoreMirror:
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

private struct MigrationManifestFileStoreFileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
}

private func fileIdentity(
    at url: URL
) throws -> MigrationManifestFileStoreFileIdentity {
    var information = stat()
    guard url.path.withCString({
        Darwin.lstat($0, &information)
    }) == 0 else {
        throw MigrationManifestFileStoreTestError.injected
    }
    return MigrationManifestFileStoreFileIdentity(
        device: UInt64(bitPattern: Int64(information.st_dev)),
        inode: UInt64(information.st_ino)
    )
}
