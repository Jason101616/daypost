import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthorityFinalFixedPointVerifierTests:
    XCTestCase
{
    func testTwoActualObservationsUnderExactWriterLeaseIssueOpaqueProof()
        throws
    {
        let fixture = try FinalFixedPointFixture(label: "success")
        defer { fixture.remove() }
        let lease = try fixture.acquireWriterLease()
        defer { try? lease.releaseAfterPreflightFailure() }
        let verifier = JournalManagedAuthorityFinalFixedPointVerifier()
        let inventory = try fixture.emptyInventory()
        let report = try fixture.exactReport()
        let context = try fixture.context(generation: 7)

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

        XCTAssertEqual(proof.runID, fixture.layout.runID)
        XCTAssertEqual(proof.contextDigest, context.contextDigest)
        XCTAssertEqual(proof.managedTargetIntegrityGeneration, 7)
        XCTAssertEqual(proof.sourceFingerprintDigest.count, 64)
        XCTAssertEqual(proof.finalReceiptDigest, second.receipt.receiptDigest)
        XCTAssertEqual(proof.fixtureRunAuthorityDigest.count, 64)
        XCTAssertFalse((proof as Any) is any Encodable)
        XCTAssertFalse((proof as Any) is any Decodable)
        XCTAssertNoThrow(try proof.revalidateHeldBoundary())
    }

    func testObservationWithUnexplainedMismatchCannotBecomeFixedPoint()
        throws
    {
        let fixture = try FinalFixedPointFixture(label: "mismatch")
        defer { fixture.remove() }
        let lease = try fixture.acquireWriterLease()
        defer { try? lease.releaseAfterPreflightFailure() }

        XCTAssertThrowsError(
            try JournalManagedAuthorityFinalFixedPointVerifier().observe(
                runVerification: fixture.runVerification,
                writerLease: lease,
                inventory: try fixture.emptyInventory(),
                context: try fixture.context(generation: 7),
                report: try fixture.reportWithUnexplainedMismatch()
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityFinalFixedPointError,
                .unexplainedMismatch
            )
        }
    }

    func testTwoReceiptsMustUseSameContextAndManagedGeneration() throws {
        let fixture = try FinalFixedPointFixture(label: "context")
        defer { fixture.remove() }
        let lease = try fixture.acquireWriterLease()
        defer { try? lease.releaseAfterPreflightFailure() }
        let verifier = JournalManagedAuthorityFinalFixedPointVerifier()
        let inventory = try fixture.emptyInventory()
        let report = try fixture.exactReport()
        let first = try verifier.observe(
            runVerification: fixture.runVerification,
            writerLease: lease,
            inventory: inventory,
            context: try fixture.context(generation: 7),
            report: report
        )
        let second = try verifier.observe(
            runVerification: fixture.runVerification,
            writerLease: lease,
            inventory: inventory,
            context: try fixture.context(generation: 8),
            report: report
        )

        XCTAssertThrowsError(
            try verifier.verify(
                runVerification: fixture.runVerification,
                writerLease: lease,
                inventory: inventory,
                firstObservation: first,
                secondObservation: second
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityFinalFixedPointError,
                .observationContextMismatch
            )
        }
    }

    func testVerificationAndWriterLeaseMustBelongToExactSameRunRoot()
        throws
    {
        let first = try FinalFixedPointFixture(label: "run-a")
        let second = try FinalFixedPointFixture(label: "run-b")
        defer {
            first.remove()
            second.remove()
        }
        let wrongLease = try second.acquireWriterLease()
        defer { try? wrongLease.releaseAfterPreflightFailure() }

        XCTAssertThrowsError(
            try JournalManagedAuthorityFinalFixedPointVerifier().observe(
                runVerification: first.runVerification,
                writerLease: wrongLease,
                inventory: try first.emptyInventory(),
                context: try first.context(generation: 7),
                report: try first.exactReport()
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityFinalFixedPointError,
                .boundaryMismatch
            )
        }
    }

    func testSourceMutationAtLastHookRejectsProofBeforeReturn() throws {
        let fixture = try FinalFixedPointFixture(label: "mutation")
        defer { fixture.remove() }
        let lease = try fixture.acquireWriterLease()
        defer { try? lease.releaseAfterPreflightFailure() }
        let verifier = JournalManagedAuthorityFinalFixedPointVerifier()
        let inventory = try fixture.emptyInventory()
        let report = try fixture.exactReport()
        let context = try fixture.context(generation: 7)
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
        let sourceURL = fixture.sourceURL

        XCTAssertThrowsError(
            try verifier.verify(
                runVerification: fixture.runVerification,
                writerLease: lease,
                inventory: inventory,
                firstObservation: first,
                secondObservation: second,
                faultInjector: { checkpoint in
                    guard checkpoint == .beforeProofReturn else { return }
                    try Data("changed-after-fixed-point".utf8).write(
                        to: sourceURL,
                        options: .atomic
                    )
                }
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityFinalFixedPointError,
                .sourceChanged
            )
        }
    }

    func testNestedDirectoryABARestoresPathWithoutCrossingSourceDomain()
        throws
    {
        let fixture = try FinalFixedPointFixture(label: "nested-aba")
        defer { fixture.remove() }
        let swap = try fixture.prepareNestedDirectoryABA()
        let lease = try fixture.acquireWriterLease()
        defer { try? lease.releaseAfterPreflightFailure() }
        let verifier = JournalManagedAuthorityFinalFixedPointVerifier()
        let inventory = try fixture.emptyInventory()
        let report = try fixture.exactReport()
        let context = try fixture.context(generation: 7)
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
            report: report,
            faultInjector: { checkpoint in
                try swap.handle(checkpoint)
            }
        )
        let proof = try verifier.verify(
            runVerification: fixture.runVerification,
            writerLease: lease,
            inventory: inventory,
            firstObservation: first,
            secondObservation: second
        )

        XCTAssertEqual(
            second.receipt.sourceFingerprintDigest,
            first.receipt.sourceFingerprintDigest
        )
        XCTAssertEqual(
            proof.sourceFingerprintDigest,
            first.receipt.sourceFingerprintDigest
        )
        XCTAssertEqual(
            try Data(contentsOf: swap.originalSourceURL),
            Data("original-task-owned-source".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: swap.replacementSourceURL),
            Data("replacement-task-owned-source".utf8)
        )
    }

    func testUnrestoredNestedDirectoryReplacementFailsClosed() throws {
        let fixture = try FinalFixedPointFixture(label: "nested-unrestored")
        defer { fixture.remove() }
        let swap = try fixture.prepareNestedDirectoryABA(restorePath: false)
        let lease = try fixture.acquireWriterLease()
        defer { try? lease.releaseAfterPreflightFailure() }

        XCTAssertThrowsError(
            try JournalManagedAuthorityFinalFixedPointVerifier().observe(
                runVerification: fixture.runVerification,
                writerLease: lease,
                inventory: try fixture.emptyInventory(),
                context: try fixture.context(generation: 7),
                report: try fixture.exactReport(),
                faultInjector: { checkpoint in
                    try swap.handle(checkpoint)
                }
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityFinalFixedPointError,
                .sourceChanged
            )
        }
    }
}

private final class FinalFixedPointFixture {
    let issuer: JournalTaskOwnedFixtureRunFactory
    let layout: JournalTaskOwnedFixtureRunLayout
    let runVerification: JournalTaskOwnedFixtureRunVerification
    let rootID: JournalRootID
    let repositoryLock: JournalRepositoryLock
    let sourceURL: URL

    private let protectedMirror = FinalFixedPointMirror()
    private let keychainMirror = FinalFixedPointMirror()

    init(label: String) throws {
        issuer = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        let token = try issuer.allocateSyntheticRun()
        layout = token.layout
        sourceURL = layout.legacyRootURL.appendingPathComponent(
            "content-free-\(label).bin",
            isDirectory: false
        )
        runVerification = try token.consumeForPreflight()
        rootID = JournalRootID(
            identityMaterial:
                "task-owned-final-fixed-point-\(label)-\(layout.runID)"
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

    func exactReport() throws -> JournalLegacyParityReport {
        try JournalLegacyParityReport(
            measurements: JournalLegacyParityDimension.allCases.map {
                let value = Self.digest("exact-\($0.rawValue)")
                return try JournalLegacyParityMeasurement(
                    dimension: $0,
                    sourceCount: 0,
                    targetCount: 0,
                    sourceDigest: value,
                    targetDigest: value,
                    status: .exact
                )
            }
        )
    }

    func reportWithUnexplainedMismatch() throws
        -> JournalLegacyParityReport
    {
        var measurements = try exactReport().measurements
        let dimension = measurements[0].dimension
        measurements[0] = try JournalLegacyParityMeasurement(
            dimension: dimension,
            sourceCount: 0,
            targetCount: 1,
            sourceDigest: Self.digest("source-mismatch"),
            targetDigest: Self.digest("target-mismatch"),
            status: .unexplainedMismatch
        )
        return try JournalLegacyParityReport(measurements: measurements)
    }

    func context(generation: Int64) throws
        -> JournalLegacyParityScanContext
    {
        try JournalLegacyParityScanContext(
            namespaceID: Self.digest("namespace"),
            migrationEpochDigest: Self.digest("epoch"),
            frozenManifestDigest: Self.digest("manifest"),
            managedTargetIntegrityGeneration: generation
        )
    }

    func prepareNestedDirectoryABA(
        restorePath: Bool = true
    ) throws -> FinalFixedPointABASwap {
        let nested = layout.legacyRootURL.appendingPathComponent(
            "nested",
            isDirectory: true
        )
        let replacement = layout.artifactsRootURL.appendingPathComponent(
            "nested-replacement",
            isDirectory: true
        )
        let displaced = layout.artifactsRootURL.appendingPathComponent(
            "nested-displaced",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: nested,
            withIntermediateDirectories: false
        )
        try FileManager.default.createDirectory(
            at: replacement,
            withIntermediateDirectories: false
        )
        try Data("original-task-owned-source".utf8).write(
            to: nested.appendingPathComponent("source.bin"),
            options: .atomic
        )
        try Data("replacement-task-owned-source".utf8).write(
            to: replacement.appendingPathComponent("source.bin"),
            options: .atomic
        )
        return FinalFixedPointABASwap(
            nestedURL: nested,
            replacementURL: replacement,
            displacedURL: displaced,
            restorePath: restorePath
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

private final class FinalFixedPointABASwap: @unchecked Sendable {
    let originalSourceURL: URL
    let replacementSourceURL: URL

    private enum State {
        case ready
        case swapped
        case restored
    }

    private let lock = NSLock()
    private let nestedURL: URL
    private let replacementURL: URL
    private let displacedURL: URL
    private let restorePath: Bool
    private var state = State.ready

    init(
        nestedURL: URL,
        replacementURL: URL,
        displacedURL: URL,
        restorePath: Bool
    ) {
        self.nestedURL = nestedURL
        self.replacementURL = replacementURL
        self.displacedURL = displacedURL
        self.restorePath = restorePath
        originalSourceURL = nestedURL.appendingPathComponent("source.bin")
        replacementSourceURL = replacementURL.appendingPathComponent(
            "source.bin"
        )
    }

    func handle(
        _ checkpoint: JournalManagedAuthorityFinalFixedPointCheckpoint
    ) throws {
        try lock.withLock {
            switch (state, checkpoint) {
            case (.ready, .afterSourceDiscoveryBeforeRead):
                try FileManager.default.moveItem(
                    at: nestedURL,
                    to: displacedURL
                )
                try FileManager.default.moveItem(
                    at: replacementURL,
                    to: nestedURL
                )
                state = .swapped
            case (.swapped, .afterSourceReadBeforePathRevalidation):
                guard restorePath else { return }
                try FileManager.default.moveItem(
                    at: nestedURL,
                    to: replacementURL
                )
                try FileManager.default.moveItem(
                    at: displacedURL,
                    to: nestedURL
                )
                state = .restored
            default:
                break
            }
        }
    }
}

private final class FinalFixedPointMirror:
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
