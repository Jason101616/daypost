import Foundation
import LocalJournalCore

enum JournalManagedAuthorityFixtureDualLeaseCheckpoint:
    Equatable,
    Sendable
{
    case afterSQLiteSnapshotLeaseAcquiredBeforeReturn
}

enum JournalManagedAuthorityFixtureDualLeaseLifecycleEvent:
    Equatable,
    Sendable
{
    case sqliteLeaseAcquired
    case sqliteLeaseAbortedBeforeWriterRelease
    case writerLeaseReleased
}

enum JournalManagedAuthorityFixtureDualLeaseDisposition:
    Equatable,
    Sendable
{
    case holdingVerification
    case verifying
    case aborting
    case aborted
    case poisoned
}

enum JournalManagedAuthorityFixtureDualLeaseError:
    Error,
    Equatable,
    Sendable
{
    case fixtureBoundaryMismatch
    case invalidLeaseState
    case injectedFailure(
        JournalManagedAuthorityFixtureDualLeaseCheckpoint
    )
    case cleanupOutcomeIndeterminate
}

/// Opaque proof that one final legacy fixed point and one exact SQLite
/// snapshot remain held together. It cannot authorize or complete a cutover.
final class JournalManagedAuthorityFixtureDualLeaseProof:
    @unchecked Sendable
{
    let isCutoverEligible = false
    let runID: UUID
    let contextDigest: String
    let managedTargetIntegrityGeneration: Int64
    let sourceFingerprintDigest: String
    let finalReceiptDigest: String
    let fixtureRunAuthorityDigest: String
    let sqliteEvidence: JournalManagedAuthoritySQLiteSnapshotEvidence

    private let finalFixedPointProof:
        JournalManagedAuthorityFinalFixedPointProof
    private let sqliteLease: JournalManagedAuthoritySQLiteSnapshotLease
    private let writerLease: JournalRepositoryLock.CutoverLease
    private let authorityRootID: JournalRootID

    fileprivate init(
        finalFixedPointProof: JournalManagedAuthorityFinalFixedPointProof,
        sqliteLease: JournalManagedAuthoritySQLiteSnapshotLease,
        writerLease: JournalRepositoryLock.CutoverLease,
        authorityRootID: JournalRootID
    ) {
        self.finalFixedPointProof = finalFixedPointProof
        self.sqliteLease = sqliteLease
        self.writerLease = writerLease
        self.authorityRootID = authorityRootID
        runID = finalFixedPointProof.runID
        contextDigest = finalFixedPointProof.contextDigest
        managedTargetIntegrityGeneration =
            finalFixedPointProof.managedTargetIntegrityGeneration
        sourceFingerprintDigest =
            finalFixedPointProof.sourceFingerprintDigest
        finalReceiptDigest = finalFixedPointProof.finalReceiptDigest
        fixtureRunAuthorityDigest =
            finalFixedPointProof.fixtureRunAuthorityDigest
        sqliteEvidence = sqliteLease.evidence
    }

    func revalidateHeldBoundary() throws {
        try writerLease.revalidateHeldLegacyAuthority(
            authorityRootID: authorityRootID
        )
        try finalFixedPointProof.revalidateHeldBoundary()
        try sqliteLease.revalidateHeldSnapshot()
        try writerLease.revalidateHeldLegacyAuthority(
            authorityRootID: authorityRootID
        )
        guard sqliteEvidence == sqliteLease.evidence,
              runID == sqliteEvidence.runID,
              fixtureRunAuthorityDigest
                == sqliteEvidence.fixtureRunAuthorityDigest else {
            throw JournalManagedAuthorityFixtureDualLeaseError
                .fixtureBoundaryMismatch
        }
    }
}

/// A local-only composition fixture that keeps the legacy source writer-fenced
/// while SQLite holds one exact WAL snapshot.
///
/// The fixture consumes one task-owned run token exactly once, retains that
/// verification for final fixed-point scans, and has only an abort terminal
/// operation. It cannot commit a SQLite transaction, mint a witness, record a
/// high-water mark, or authorize any repository transition.
final class JournalManagedAuthorityFixtureDualLease:
    @unchecked Sendable
{
    typealias FaultInjector =
        @Sendable (
            JournalManagedAuthorityFixtureDualLeaseCheckpoint
        ) throws -> Void
    typealias LifecycleObserver =
        @Sendable (
            JournalManagedAuthorityFixtureDualLeaseLifecycleEvent
        ) -> Void

    let isCutoverEligible = false
    let sqliteEvidence: JournalManagedAuthoritySQLiteSnapshotEvidence

    private let stateLock = NSLock()
    private let runVerification: JournalTaskOwnedFixtureRunVerification
    private let authorityRootID: JournalRootID
    private let lifecycleObserver: LifecycleObserver?
    private var writerLease: JournalRepositoryLock.CutoverLease?
    private var sqliteLease: JournalManagedAuthoritySQLiteSnapshotLease?
    private var currentDisposition:
        JournalManagedAuthorityFixtureDualLeaseDisposition

    var disposition: JournalManagedAuthorityFixtureDualLeaseDisposition {
        stateLock.withLock { currentDisposition }
    }

    private init(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        writerLease: JournalRepositoryLock.CutoverLease,
        sqliteLease: JournalManagedAuthoritySQLiteSnapshotLease,
        authorityRootID: JournalRootID,
        lifecycleObserver: LifecycleObserver?
    ) {
        self.runVerification = runVerification
        self.writerLease = writerLease
        self.sqliteLease = sqliteLease
        self.authorityRootID = authorityRootID
        self.lifecycleObserver = lifecycleObserver
        sqliteEvidence = sqliteLease.evidence
        currentDisposition = .holdingVerification
    }

    deinit {
        guard let writerLease else { return }

        // Roll SQLite back first. Then poison the shared writer state
        // explicitly: a returned proof may retain this same opaque lease, so
        // waiting for CutoverLease.deinit would leave legacy access merely
        // busy instead of durably failed closed.
        if let sqliteLease {
            try? sqliteLease.abortAuthorityDecision()
        }
        writerLease.poisonAfterAbandonedOperation()
    }

    static func acquireTaskOwned(
        fixtureRunToken: JournalTaskOwnedFixtureRunToken,
        repositoryLock: JournalRepositoryLock,
        authorityRootID: JournalRootID,
        maximumSnapshotBytes: Int = 512 * 1_024 * 1_024,
        faultInjector: FaultInjector? = nil,
        lifecycleObserver: LifecycleObserver? = nil
    ) throws -> JournalManagedAuthorityFixtureDualLease {
        let layout = fixtureRunToken.layout
        guard repositoryLock.rootURL.standardizedFileURL
                == layout.legacyRootURL.standardizedFileURL,
              repositoryLock.recoveryRootURL.standardizedFileURL
                == layout.recoveryRootURL.standardizedFileURL else {
            throw JournalManagedAuthorityFixtureDualLeaseError
                .fixtureBoundaryMismatch
        }
        let writerLease = try repositoryLock.acquireCutoverLease(
            authorityRootID: authorityRootID
        )
        var sqliteLease: JournalManagedAuthoritySQLiteSnapshotLease?

        do {
            let runVerification =
                try fixtureRunToken.consumeForPreflight()
            try runVerification.revalidate()
            try writerLease.revalidateHeldLegacyAuthority(
                authorityRootID: authorityRootID
            )
            guard writerLease.rootURL.standardizedFileURL
                    == runVerification.layout.legacyRootURL
                        .standardizedFileURL,
                  writerLease.recoveryRootURL.standardizedFileURL
                    == runVerification.layout.recoveryRootURL
                        .standardizedFileURL else {
                throw JournalManagedAuthorityFixtureDualLeaseError
                    .fixtureBoundaryMismatch
            }

            let acquired =
                try JournalManagedAuthoritySQLiteSnapshotLease
                    .acquireTaskOwned(
                        runVerification: runVerification,
                        maximumSnapshotBytes: maximumSnapshotBytes
                    )
            sqliteLease = acquired
            lifecycleObserver?(.sqliteLeaseAcquired)
            do {
                try faultInjector?(
                    .afterSQLiteSnapshotLeaseAcquiredBeforeReturn
                )
            } catch {
                throw JournalManagedAuthorityFixtureDualLeaseError
                    .injectedFailure(
                        .afterSQLiteSnapshotLeaseAcquiredBeforeReturn
                    )
            }
            return JournalManagedAuthorityFixtureDualLease(
                runVerification: runVerification,
                writerLease: writerLease,
                sqliteLease: acquired,
                authorityRootID: authorityRootID,
                lifecycleObserver: lifecycleObserver
            )
        } catch {
            if let sqliteLease {
                do {
                    try sqliteLease.abortAuthorityDecision()
                    lifecycleObserver?(
                        .sqliteLeaseAbortedBeforeWriterRelease
                    )
                } catch {
                    writerLease.poisonAfterAbandonedOperation()
                    throw JournalManagedAuthorityFixtureDualLeaseError
                        .cleanupOutcomeIndeterminate
                }
            }
            do {
                try writerLease.releaseAfterPreflightFailure()
                lifecycleObserver?(.writerLeaseReleased)
            } catch {
                throw JournalManagedAuthorityFixtureDualLeaseError
                    .cleanupOutcomeIndeterminate
            }
            throw error
        }
    }

    func verifyFinalFixedPoint(
        inventory: JournalLegacyValidatedInventory,
        context: JournalLegacyParityScanContext,
        report: JournalLegacyParityReport
    ) throws -> JournalManagedAuthorityFixtureDualLeaseProof {
        let resources = try stateLock.withLock {
            guard currentDisposition == .holdingVerification,
                  let writerLease,
                  let sqliteLease,
                  sqliteLease.disposition == .holdingVerification else {
                throw JournalManagedAuthorityFixtureDualLeaseError
                    .invalidLeaseState
            }
            currentDisposition = .verifying
            return (writerLease, sqliteLease)
        }

        do {
            let (writerLease, sqliteLease) = resources
            try writerLease.revalidateHeldLegacyAuthority(
                authorityRootID: authorityRootID
            )
            try sqliteLease.revalidateHeldSnapshot()
            let verifier = JournalManagedAuthorityFinalFixedPointVerifier()
            let first = try verifier.observe(
                runVerification: runVerification,
                writerLease: writerLease,
                inventory: inventory,
                context: context,
                report: report
            )
            let second = try verifier.observe(
                runVerification: runVerification,
                writerLease: writerLease,
                inventory: inventory,
                context: context,
                report: report
            )
            let fixedPointProof = try verifier.verify(
                runVerification: runVerification,
                writerLease: writerLease,
                inventory: inventory,
                firstObservation: first,
                secondObservation: second
            )
            try sqliteLease.revalidateHeldSnapshot()
            try writerLease.revalidateHeldLegacyAuthority(
                authorityRootID: authorityRootID
            )
            let proof = JournalManagedAuthorityFixtureDualLeaseProof(
                finalFixedPointProof: fixedPointProof,
                sqliteLease: sqliteLease,
                writerLease: writerLease,
                authorityRootID: authorityRootID
            )
            stateLock.withLock {
                if currentDisposition == .verifying {
                    currentDisposition = .holdingVerification
                }
            }
            return proof
        } catch {
            stateLock.withLock {
                if currentDisposition == .verifying {
                    currentDisposition = .holdingVerification
                }
            }
            throw error
        }
    }

    func abort() throws {
        let resources = try stateLock.withLock {
            if currentDisposition == .aborted {
                return nil as (
                    JournalManagedAuthoritySQLiteSnapshotLease,
                    JournalRepositoryLock.CutoverLease
                )?
            }
            guard currentDisposition == .holdingVerification,
                  let sqliteLease,
                  let writerLease else {
                throw JournalManagedAuthorityFixtureDualLeaseError
                    .invalidLeaseState
            }
            currentDisposition = .aborting
            return (sqliteLease, writerLease)
        }
        guard let (sqliteLease, writerLease) = resources else { return }

        do {
            try sqliteLease.abortAuthorityDecision()
        } catch {
            writerLease.poisonAfterAbandonedOperation()
            stateLock.withLock {
                currentDisposition = .poisoned
            }
            throw JournalManagedAuthorityFixtureDualLeaseError
                .cleanupOutcomeIndeterminate
        }
        lifecycleObserver?(.sqliteLeaseAbortedBeforeWriterRelease)

        do {
            try writerLease.releaseAfterPreflightFailure()
        } catch {
            stateLock.withLock {
                currentDisposition = .poisoned
            }
            throw JournalManagedAuthorityFixtureDualLeaseError
                .cleanupOutcomeIndeterminate
        }
        lifecycleObserver?(.writerLeaseReleased)

        stateLock.withLock {
            self.sqliteLease = nil
            self.writerLease = nil
            currentDisposition = .aborted
        }
    }
}
