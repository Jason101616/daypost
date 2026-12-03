import Darwin
import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthoritySQLiteSnapshotLeaseTests: XCTestCase {
    func testLeaseProducesVerifierSnapshotAndTransfersWithoutBecomingCodable()
        async throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(label: "transfer")
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()

        XCTAssertEqual(lease.evidence.snapshotDigest.count, 64)
        XCTAssertEqual(lease.evidence.databaseIdentityDigest.count, 64)
        XCTAssertEqual(
            lease.evidence.connectionConfiguration,
            JournalManagedAuthoritySQLiteConnectionConfiguration(
                foreignKeysEnabled: true,
                synchronous: 2,
                tempStore: 2,
                busyTimeoutMilliseconds: 5_000
            )
        )
        XCTAssertEqual(
            lease.evidence.runID,
            fixture.runToken.layout.runID
        )
        XCTAssertFalse((lease as Any) is any Encodable)
        XCTAssertFalse((lease as Any) is any Decodable)

        let transferredDigest = try await Task.detached {
            try lease.transferToAuthorityDecision()
            return lease.evidence.snapshotDigest
        }.value
        XCTAssertEqual(transferredDigest, lease.evidence.snapshotDigest)
        XCTAssertEqual(lease.disposition, .holdingAuthorityDecision)

        try lease.completeAuthorityDecision(
            expectedEvidence: lease.evidence
        )
        XCTAssertEqual(lease.disposition, .completed)
        XCTAssertEqual(try fixture.insertFromIndependentWriter(), SQLITE_OK)
    }

    func testConcurrentWriterAndTruncateCheckpointStayBusyUntilDecisionCompletes()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(label: "busy")
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()
        try lease.transferToAuthorityDecision()

        XCTAssertEqual(
            try fixture.insertFromIndependentWriter(),
            SQLITE_BUSY
        )
        XCTAssertTrue(
            try fixture.truncateCheckpointIsBusy(),
            "A WAL truncate checkpoint crossed the held snapshot/write lease."
        )

        try lease.completeAuthorityDecision(
            expectedEvidence: lease.evidence
        )

        XCTAssertEqual(try fixture.insertFromIndependentWriter(), SQLITE_OK)
        XCTAssertFalse(try fixture.truncateCheckpointIsBusy())
    }

    func testDatabaseSymlinkOrHardLinkCannotAcquireSnapshotLease() throws {
        for damage in SQLiteSnapshotLeaseDatabaseDamage.allCases {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "unsafe-db-\(damage)"
            )
            defer { fixture.remove() }
            try fixture.damageDatabase(damage)

            XCTAssertThrowsError(try fixture.acquireLease()) { error in
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .unsafeDatabase
                )
            }
        }
    }

    func testMissingWALOrSHMSidecarFailsClosedBeforeSQLiteCanRecreateIt()
        throws
    {
        for suffix in ["-wal", "-shm"] {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "missing-\(suffix.dropFirst())"
            )
            defer { fixture.remove() }
            try fixture.removeSidecarIfPresent(suffix: suffix)

            XCTAssertThrowsError(try fixture.acquireLease()) { error in
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .unsafeSidecar(suffix)
                )
            }
        }
    }

    func testGuardObservesOneMainOneWALAndMainSHMWithoutSecondSnapshotOpen()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "guard-observations"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()

        XCTAssertEqual(lease.identityGuardObservation.mainOpenCount, 1)
        XCTAssertEqual(lease.identityGuardObservation.walOpenCount, 1)
        XCTAssertGreaterThanOrEqual(
            lease.identityGuardObservation.mainShmMapCount,
            1
        )
        XCTAssertEqual(
            lease.identityGuardObservation.unexpectedDeleteCount,
            0
        )

        try lease.revalidateHeldSnapshot()
        try lease.revalidateHeldSnapshot()
        XCTAssertEqual(
            lease.identityGuardObservation.mainOpenCount,
            1,
            "Snapshot digest opened a second pathname source."
        )
        XCTAssertEqual(lease.identityGuardObservation.walOpenCount, 1)
        try lease.abortAuthorityDecision()
    }

    func testPreheldSHMMappingMustMatchAuthenticatedSidecarIdentity()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "preheld-shm-mapping-identity"
        )
        defer { fixture.remove() }
        let expectedTriplet = try fixture.rawTripletBytes()
        try fixture.replaceSHMWithByteIdenticalNewInode()

        XCTAssertThrowsError(try fixture.acquireLease()) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .unsafeSidecar("-shm")
            )
        }
        XCTAssertEqual(try fixture.rawTripletBytes(), expectedTriplet)
        XCTAssertEqual(
            fixture.closeFixtureOwnedSidecarKeeper(),
            SQLITE_OK
        )
        XCTAssertEqual(
            try fixture.authorityMode(),
            JournalManagedLocalAuthorityMode.legacyFilePrimary.sqliteCode
        )
        XCTAssertNil(try fixture.authorityReceipt())
    }

    func testHeldSourceBackupIncludesCommittedUncheckpointedWALBytes()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "backup-wal"
        )
        defer { fixture.remove() }
        let mainBefore = try fixture.mainDatabaseBytes()
        try fixture.insertUncheckpointedWALProbe()
        XCTAssertEqual(
            try fixture.mainDatabaseBytes(),
            mainBefore,
            "Probe unexpectedly checkpointed into the main database."
        )
        let expectedImage = try fixture.onlineBackupImage()

        let lease = try fixture.acquireLease()
        var hasher = SHA256()
        hasher.update(
            data: Data(
                "LocalJournal.ManagedAuthority.SQLiteSnapshot.v1\0".utf8
            )
        )
        hasher.update(
            data: Data(lease.evidence.fixtureRunAuthorityDigest.utf8)
        )
        hasher.update(data: expectedImage)
        let expectedDigest = hasher.finalize().map {
            String(format: "%02x", $0)
        }.joined()

        XCTAssertEqual(lease.evidence.snapshotDigest, expectedDigest)
        try lease.abortAuthorityDecision()
    }

    func testWriterCrossingAfterBackupMakesSnapshotUpgradeFailClosed()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "backup-upgrade-race"
        )
        defer { fixture.remove() }

        XCTAssertThrowsError(
            try fixture.acquireLease { checkpoint in
                guard checkpoint
                        == .afterSnapshotBackupBeforeWriterUpgrade else {
                    return
                }
                try fixture.insertCrossingWriter()
            }
        ) { error in
            guard case let JournalManagedAuthoritySQLiteSnapshotLeaseError
                .sqlite(code, stage) = error else {
                return XCTFail("Unexpected upgrade error: \(error)")
            }
            XCTAssertEqual(code, Int32(SQLITE_BUSY | (2 << 8)))
            XCTAssertEqual(stage, "upgrade snapshot to writer lease")
        }
        XCTAssertEqual(try fixture.insertFromIndependentWriter(), SQLITE_OK)
    }

    func testReplaceRestoreABAAcrossAnchoredChainFailsBeforeSQLiteOpen()
        throws
    {
        for target in SQLiteSnapshotLeaseABATarget.allCases {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "aba-\(target.rawValue)"
            )
            defer { fixture.remove() }

            XCTAssertThrowsError(
                try fixture.acquireLease { checkpoint in
                    guard checkpoint
                            == .afterIdentityGuardArmedBeforeSQLiteOpen else {
                        return
                    }
                    try fixture.replaceAndRestore(target: target)
                }
            ) { error in
                let expected: JournalManagedAuthoritySQLiteSnapshotLeaseError
                switch target {
                case .wal:
                    expected = .unsafeSidecar("-wal")
                case .shm:
                    expected = .unsafeSidecar("-shm")
                default:
                    expected = .unsafeDatabase
                }
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    expected
                )
            }
        }
    }

    func testTransientHardLinkABAFailsEvenAfterLinkCountReturnsToOne()
        throws
    {
        for suffix in ["", "-wal", "-shm"] {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "hard-link-aba-\(suffix)"
            )
            defer { fixture.remove() }

            XCTAssertThrowsError(
                try fixture.acquireLease { checkpoint in
                    guard checkpoint
                            == .afterIdentityGuardArmedBeforeSQLiteOpen else {
                        return
                    }
                    try fixture.createAndRemoveTransientHardLink(
                        suffix: suffix
                    )
                }
            ) { error in
                let expected: JournalManagedAuthoritySQLiteSnapshotLeaseError
                switch suffix {
                case "-wal", "-shm":
                    expected = .unsafeSidecar(suffix)
                default:
                    expected = .unsafeDatabase
                }
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    expected
                )
            }
        }
    }

    func testExistingHardLinkedSidecarFailsClosed() throws {
        for suffix in ["-wal", "-shm"] {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "hardlinked-\(suffix.dropFirst())"
            )
            defer { fixture.remove() }
            try fixture.addHardLink(toSidecar: suffix)

            XCTAssertThrowsError(try fixture.acquireLease()) { error in
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .unsafeSidecar(suffix)
                )
            }
        }
    }

    func testGuardRejectsManagedDirectoryDeleteBeforeParentSideEffect()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "managed-delete"
        )
        defer { fixture.remove() }
        let sentinel = try fixture.createManagedDeleteSentinel()
        let expected = try Data(contentsOf: sentinel)
        let lease = try fixture.acquireLease()
        let expectedTriplet = try fixture.rawTripletBytes()
        let vfs = try XCTUnwrap(
            sqlite3_vfs_find(lease.identityGuardVFSNameForTesting)
        )
        let deleteResult = sentinel.path.withCString {
            vfs.pointee.xDelete(vfs, $0, 0)
        }

        XCTAssertNotEqual(deleteResult, SQLITE_OK)
        XCTAssertEqual(try? Data(contentsOf: sentinel), expected)
        XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
        XCTAssertEqual(lease.disposition, .poisoned)
        XCTAssertThrowsError(try lease.abortAuthorityDecision()) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .releaseOutcomeIndeterminate
            )
        }
        XCTAssertEqual(lease.disposition, .poisoned)
        let bundle = try XCTUnwrap(fixture.completeRawTripletBundleURL())
        try fixture.assertCompleteRawTripletBundle(
            at: bundle,
            expectedTriplet: expectedTriplet,
            evidence: lease.evidence
        )
    }

    func testReplacingWALOrSHMSidecarPoisonsAndQuarantinesOnAbort()
        throws
    {
        for suffix in ["-wal", "-shm"] {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "sidecar-\(suffix.dropFirst())"
            )
            defer { fixture.remove() }
            let lease = try fixture.acquireLease()
            try lease.transferToAuthorityDecision()
            let expectedTriplet = try fixture.rawTripletBytes()
            try fixture.replaceSidecar(suffix: suffix)

            XCTAssertThrowsError(
                try lease.completeAuthorityDecision(
                    expectedEvidence: lease.evidence
                )
            ) { error in
                guard let observed = error
                        as? JournalManagedAuthoritySQLiteSnapshotLeaseError else {
                    return XCTFail("Unexpected sidecar error: \(error)")
                }
                switch observed {
                case .unsafeDatabase:
                    break
                case let .unsafeSidecar(actual):
                    XCTAssertEqual(actual, suffix)
                default:
                    XCTFail("Unexpected sidecar error: \(error)")
                }
            }
            XCTAssertEqual(lease.disposition, .poisoned)

            XCTAssertThrowsError(try lease.abortAuthorityDecision()) {
                error in
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .releaseOutcomeIndeterminate
                )
            }
            XCTAssertEqual(lease.disposition, .poisoned)
            let bundle = try XCTUnwrap(
                fixture.completeRawTripletBundleURL()
            )
            try fixture.assertCompleteRawTripletBundle(
                at: bundle,
                expectedTriplet: expectedTriplet,
                evidence: lease.evidence
            )
        }
    }

    func testUnlinkedOriginalTripletIsDurablyQuarantinedBeforeLastAnchorCloses()
        throws
    {
        for suffix in ["", "-wal", "-shm"] {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "unlink-quarantine-\(suffix.isEmpty ? "main" : suffix)"
            )
            defer { fixture.remove() }
            let lease = try fixture.acquireLease()
            let expectedTriplet = try fixture.rawTripletBytes()
            try fixture.unlinkDatabaseMember(suffix: suffix)

            XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
            XCTAssertEqual(lease.disposition, .poisoned)
            XCTAssertThrowsError(
                try lease.abortAuthorityDecision()
            ) { error in
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .releaseOutcomeIndeterminate
                )
            }
            XCTAssertEqual(lease.disposition, .poisoned)

            guard let bundleURL = fixture.completeRawTripletBundleURL() else {
                XCTFail("No complete raw-triplet quarantine was published.")
                continue
            }
            try fixture.assertCompleteRawTripletBundle(
                at: bundleURL,
                expectedTriplet: expectedTriplet,
                evidence: lease.evidence
            )
        }
    }

    func testQuarantinedTripletRestoresExactCommittedUncheckpointedWALProbe()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "quarantine-exact-wal-restore"
        )
        defer { fixture.remove() }
        let mainBefore = try fixture.mainDatabaseBytes()
        try fixture.insertUncheckpointedWALProbe()
        XCTAssertEqual(
            try fixture.mainDatabaseBytes(),
            mainBefore,
            "Committed probe unexpectedly reached the main database bytes."
        )
        let lease = try fixture.acquireLease()
        let expectedTriplet = try fixture.rawTripletBytes()
        try fixture.unlinkDatabaseMember(suffix: "")

        XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
        XCTAssertThrowsError(try lease.abortAuthorityDecision())
        let bundle = try XCTUnwrap(fixture.completeRawTripletBundleURL())
        try fixture.assertCompleteRawTripletBundle(
            at: bundle,
            expectedTriplet: expectedTriplet,
            evidence: lease.evidence,
            expectedProbe: (id: 3, value: "uncheckpointed-wal")
        )
    }

    func testQuarantineFaultLeavesPendingIncidentAndAbandonsLastAnchors()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "quarantine-fault"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquireLease { checkpoint in
            if checkpoint
                == .afterRawTripletMembersSynchronizedBeforeManifestPublish {
                throw SQLiteSnapshotLeaseTestError.injected
            }
        }
        try fixture.unlinkDatabaseMember(suffix: "")
        XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
        XCTAssertThrowsError(
            try lease.abortAuthorityDecision()
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .releaseOutcomeIndeterminate
            )
        }
        XCTAssertEqual(lease.disposition, .poisoned)
        XCTAssertTrue(lease.preservationResourcesAbandonedForTesting)
        XCTAssertEqual(fixture.pendingRawTripletBundleURLs().count, 1)
        XCTAssertTrue(fixture.completeRawTripletBundleURLs().isEmpty)
    }

    func testQuarantineNamespaceABAAbandonsInsteadOfPublishingDetachedArtifacts()
        throws
    {
        for target in QuarantineNamespaceABATarget.allCases {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "quarantine-namespace-aba-\(target.rawValue)"
            )
            defer { fixture.remove() }
            let lease = try fixture.acquireLease { checkpoint in
                if checkpoint
                    == .afterRawTripletMembersSynchronizedBeforeManifestPublish {
                    try fixture.replacePendingQuarantineArtifact(target)
                }
            }
            try fixture.unlinkDatabaseMember(suffix: "-wal")
            XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
            XCTAssertThrowsError(try lease.abortAuthorityDecision())
            XCTAssertFalse(lease.rawTripletWasPublishedForTesting)
            XCTAssertTrue(lease.preservationResourcesAbandonedForTesting)
            XCTAssertTrue(fixture.completeRawTripletBundleURLs().isEmpty)
            XCTAssertEqual(fixture.pendingRawTripletBundleURLs().count, 1)
        }
    }

    func testQuarantineManifestPublishNeverReplacesExistingFinalName()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "quarantine-manifest-final-collision"
        )
        defer { fixture.remove() }
        let sentinel = Data("unowned-manifest-final".utf8)
        let lease = try fixture.acquireLease(
            rawTripletAfterFixedChildrenCreated: { stagingFD in
                try fixture.writeManifestFinalCollision(
                    sentinel,
                    stagingFD: stagingFD
                )
            }
        )
        try fixture.unlinkDatabaseMember(suffix: "-wal")
        XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
        XCTAssertThrowsError(try lease.abortAuthorityDecision())
        XCTAssertFalse(lease.rawTripletWasPublishedForTesting)
        XCTAssertTrue(lease.preservationResourcesAbandonedForTesting)
        XCTAssertEqual(
            try fixture.pendingManifestFinalCollisionBytes(),
            sentinel
        )
    }

    func testQuarantineOuterPublishNeverReplacesExistingFinalDirectory()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "quarantine-outer-final-collision"
        )
        defer { fixture.remove() }
        let incidentID = UUID()
        let expectedIdentity = try fixture.createEmptyFinalIncident(
            incidentID: incidentID
        )
        let lease = try fixture.acquireLease(
            rawTripletIncidentID: incidentID
        )
        try fixture.unlinkDatabaseMember(suffix: "-wal")
        XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
        XCTAssertThrowsError(try lease.abortAuthorityDecision())
        XCTAssertFalse(lease.rawTripletWasPublishedForTesting)
        XCTAssertTrue(lease.preservationResourcesAbandonedForTesting)
        XCTAssertEqual(
            try fixture.finalIncidentIdentity(incidentID: incidentID),
            expectedIdentity
        )
    }

    func testDroppingPoisonedLeasePublishesTripletBeforeDeinitClosesAnchors()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "poisoned-deinit"
        )
        defer { fixture.remove() }
        var lease: JournalManagedAuthoritySQLiteSnapshotLease? =
            try fixture.acquireLease()
        let evidence = try XCTUnwrap(lease).evidence
        let expectedTriplet = try fixture.rawTripletBytes()
        try fixture.unlinkDatabaseMember(suffix: "-wal")
        XCTAssertThrowsError(try lease?.revalidateHeldSnapshot())
        lease = nil

        guard let bundleURL = fixture.completeRawTripletBundleURL() else {
            return XCTFail(
                "Poisoned lease deinit closed anchors without quarantine."
            )
        }
        try fixture.assertCompleteRawTripletBundle(
            at: bundleURL,
            expectedTriplet: expectedTriplet,
            evidence: evidence
        )
    }

    func testRawTripletQuarantineRejectsRecoveryRootDescriptorABA()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "recovery-root-descriptor-aba"
        )
        defer { fixture.remove() }
        let verification = try fixture.consumeRunVerification()
        try verification.revalidate()
        let displacedOriginal = try fixture.replaceRecoveryRoot()
        var restored = false
        defer {
            if !restored {
                try? fixture.restoreRecoveryRoot(
                    from: displacedOriginal
                )
            }
        }

        let attemptedQuarantine = Result {
            try RawTripletQuarantine(
                layout: verification.layout,
                fixtureRunAuthorityDigest:
                    verification.fixtureRunAuthorityDigest(),
                maximumMemberBytes: 8 * 1_024 * 1_024,
                recoveryDirectoryDescriptorValidator: { descriptor in
                    try verification.requireAuthenticatedRecoveryDirectory(
                        descriptor: descriptor
                    )
                },
                afterRecoveryRootOpenForTesting: {
                    try fixture.restoreRecoveryRoot(
                        from: displacedOriginal
                    )
                    restored = true
                }
            )
        }
        try verification.revalidate()

        XCTAssertThrowsError(try attemptedQuarantine.get()) { error in
            guard case JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .unsafeRecoveryDirectory = error else {
                return XCTFail("Unexpected recovery-root error: \(error)")
            }
        }
    }

    func testRawTripletInitEEXISTNeverDeletesUnownedPendingDirectory()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "raw-init-pending-eexist"
        )
        defer { fixture.remove() }
        let verification = try fixture.consumeRunVerification()
        let incidentID = UUID()
        let pending = verification.layout.incidentRecoveryRootURL
            .appendingPathComponent(
                "sqlite-incident-\(incidentID.uuidString.lowercased()).pending",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: pending,
            withIntermediateDirectories: false
        )
        guard chmod(pending.path, 0o700) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }

        XCTAssertThrowsError(
            try RawTripletQuarantine(
                layout: verification.layout,
                fixtureRunAuthorityDigest:
                    verification.fixtureRunAuthorityDigest(),
                maximumMemberBytes: 8 * 1_024 * 1_024,
                recoveryDirectoryDescriptorValidator: { descriptor in
                    try verification.requireAuthenticatedRecoveryDirectory(
                        descriptor: descriptor
                    )
                },
                incidentIDGenerator: { incidentID }
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
    }

    func testRecoveryRootDisplacementBeforePoisonPublishFailsClosed()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "recovery-root-publish-displacement"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()
        let displacedOriginal = try fixture.replaceRecoveryRoot()
        defer {
            try? fixture.restoreRecoveryRoot(
                from: displacedOriginal
            )
        }

        XCTAssertThrowsError(try lease.revalidateHeldSnapshot())
        XCTAssertEqual(lease.disposition, .poisoned)
        XCTAssertThrowsError(try lease.abortAuthorityDecision()) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .releaseOutcomeIndeterminate
            )
        }
        XCTAssertFalse(lease.rawTripletWasPublishedForTesting)
        XCTAssertTrue(lease.preservationResourcesAbandonedForTesting)
        XCTAssertNil(fixture.completeRawTripletBundleURL())
    }

    func testPostParentSyncSafetyFailureCannotCompleteAuthorityDecision()
        throws
    {
        for target in
            JournalManagedAuthoritySQLitePostSyncMutationTarget.allCases
        {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "post-sync-\(target)"
            )
            defer { fixture.remove() }
            let lease = try fixture.acquireLease()
            try lease.transferToAuthorityDecision()
            let witness = try fixture.witness(for: lease)
            let preparation = try fixture.preparation(for: witness)
            // The SHM branch is an explicitly synthetic UnsafeSHM first
            // cause after parent xSync. Mutating a live Darwin SHM vnode
            // would poison SQLite's shared pShmNode and make an independent
            // same-process read impossible. Separate tests cover real SHM
            // replacement, hard-link ABA, and stale-object rejection; this
            // branch proves xSync postflight ordering without mutating the
            // SHM namespace.
            let shmBefore = target == .shm
                ? try fixture.shmState()
                : nil
            lease.armPostSyncMutationForTesting(target)

            XCTAssertThrowsError(
                try lease.commitManagedLocalAuthority(
                    witness: witness,
                    preparation: preparation,
                    rootID: fixture.rootID
                )
            ) { error in
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .releaseOutcomeIndeterminate
                )
            }
            XCTAssertEqual(lease.disposition, .poisoned)
            XCTAssertNotNil(fixture.completeRawTripletBundleURL())
            XCTAssertThrowsError(try lease.abortAuthorityDecision()) {
                error in
                XCTAssertEqual(
                    error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .releaseOutcomeIndeterminate
                )
            }
            XCTAssertEqual(
                try fixture.authorityMode(),
                JournalManagedLocalAuthorityMode.legacyFilePrimary.sqliteCode,
                "Post-sync safety target \(target) left authority unreadable."
            )
            XCTAssertNil(
                try fixture.authorityReceipt(),
                "Post-sync safety target \(target) left receipt unreadable."
            )
            if let shmBefore {
                let shmAfter = try fixture.shmState()
                XCTAssertEqual(shmBefore.linkCount, 1)
                XCTAssertEqual(shmAfter.linkCount, 1)
                XCTAssertEqual(shmAfter.device, shmBefore.device)
                XCTAssertEqual(shmAfter.inode, shmBefore.inode)
                XCTAssertEqual(shmAfter.byteCount, shmBefore.byteCount)
            }
        }
    }

    func testPostParentClosePoisonPublishesBeforeSwiftAnchorsClose()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "post-close-poison"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()
        try lease.transferToAuthorityDecision()
        lease.armPostCloseMutationForTesting(.managed)

        XCTAssertThrowsError(
            try lease.completeAuthorityDecision(
                expectedEvidence: lease.evidence
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .releaseOutcomeIndeterminate
            )
        }
        XCTAssertEqual(lease.disposition, .poisoned)
        XCTAssertNotNil(fixture.completeRawTripletBundleURL())
    }

    func testPostParentClosePoisonOnAbortPublishesBeforeAnchorsClose()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "post-close-poison-abort"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()
        lease.armPostCloseMutationForTesting(.managed)

        XCTAssertThrowsError(try lease.abortAuthorityDecision()) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .releaseOutcomeIndeterminate
            )
        }
        XCTAssertEqual(lease.disposition, .poisoned)
        XCTAssertNotNil(fixture.completeRawTripletBundleURL())
    }

    func testPostParentClosePoisonOnDeinitPublishesBeforeAnchorsClose()
        throws
    {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "post-close-poison-deinit"
        )
        defer { fixture.remove() }
        var lease: JournalManagedAuthoritySQLiteSnapshotLease? =
            try fixture.acquireLease()
        try XCTUnwrap(lease).armPostCloseMutationForTesting(.managed)
        lease = nil

        XCTAssertNotNil(fixture.completeRawTripletBundleURL())
    }

    func testMutationAfterGuardDestroyCannotCloseSwiftAnchorsAsCompleted()
        throws
    {
        for target in SQLiteSnapshotLeaseABATarget.allCases where
            [.main, .wal, .shm, .managed, .run].contains(target)
        {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "post-destroy-\(target.rawValue)"
            )
            defer { fixture.remove() }
            let lease = try fixture.acquireLease { checkpoint in
                guard checkpoint
                        == .afterIdentityGuardDestroyedBeforeSwiftAnchorsClose
                else {
                    return
                }
                try fixture.displaceWithoutRestore(target: target)
            }
            try lease.transferToAuthorityDecision()
            let witness = try fixture.witness(for: lease)
            let preparation = try fixture.preparation(for: witness)

            XCTAssertThrowsError(
                try lease.commitManagedLocalAuthority(
                    witness: witness,
                    preparation: preparation,
                    rootID: fixture.rootID
                )
            )
            XCTAssertEqual(lease.disposition, .poisoned)
            XCTAssertTrue(
                lease.rawTripletWasPublishedForTesting,
                "Post-destroy target \(target.rawValue) did not publish."
            )
            XCTAssertFalse(
                lease.preservationResourcesAbandonedForTesting
            )
        }
    }

    func testInjectedReleaseFaultRollsBackAndNeverReportsCompletion() throws {
        let fixture = try SQLiteSnapshotLeaseFixture(label: "release-fault")
        defer { fixture.remove() }
        let lease = try fixture.acquireLease { checkpoint in
            if checkpoint == .beforeDecisionRelease {
                throw SQLiteSnapshotLeaseTestError.injected
            }
        }
        try lease.transferToAuthorityDecision()

        XCTAssertThrowsError(
            try lease.completeAuthorityDecision(
                expectedEvidence: lease.evidence
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .injectedFailure(.beforeDecisionRelease)
            )
        }
        XCTAssertEqual(lease.disposition, .aborted)
        XCTAssertNotEqual(lease.disposition, .completed)
        XCTAssertThrowsError(
            try lease.completeAuthorityDecision(
                expectedEvidence: lease.evidence
            )
        )
        XCTAssertEqual(try fixture.insertFromIndependentWriter(), SQLITE_OK)
    }

    func testAuthorityReceiptAndModeCommitAtomicallyOnHeldConnection() throws {
        let fixture = try SQLiteSnapshotLeaseFixture(label: "authority-commit")
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()
        try lease.transferToAuthorityDecision()
        let witness = try fixture.witness(for: lease)
        let preparation = try fixture.preparation(for: witness)

        let receipt = try lease.commitManagedLocalAuthority(
            witness: witness,
            preparation: preparation,
            rootID: fixture.rootID
        )

        XCTAssertEqual(lease.disposition, .completed)
        XCTAssertEqual(
            try fixture.authorityMode(),
            JournalManagedLocalAuthorityMode.managedLocalPrimary.sqliteCode
        )
        XCTAssertEqual(
            try fixture.authorityReceipt(),
            receipt
        )
        XCTAssertEqual(receipt.runID, fixture.runToken.layout.runID)
        XCTAssertEqual(receipt.witnessDigest, witness.selfDigest)
        XCTAssertEqual(
            receipt.preparingHighWaterDigest,
            preparation.selfDigest
        )
        XCTAssertEqual(receipt.snapshotDigest, lease.evidence.snapshotDigest)
        XCTAssertEqual(
            receipt.databaseIdentityDigest,
            lease.evidence.databaseIdentityDigest
        )
        XCTAssertEqual(try fixture.insertFromIndependentWriter(), SQLITE_OK)
    }

    func testFaultAfterAuthorityReceiptInsertRollsBackReceiptAndMode() throws {
        try assertAuthorityCommitFaultRollsBack(
            at: .afterAuthorityReceiptInsertedBeforeMode
        )
    }

    func testFaultAfterAuthorityModeUpdateRollsBackReceiptAndMode() throws {
        try assertAuthorityCommitFaultRollsBack(
            at: .afterAuthorityModeUpdatedBeforeCommit
        )
    }

    func testMismatchedWitnessCannotCommitAuthorityReceiptOrMode() throws {
        let fixture = try SQLiteSnapshotLeaseFixture(label: "witness-mismatch")
        defer { fixture.remove() }
        let lease = try fixture.acquireLease()
        try lease.transferToAuthorityDecision()
        let witness = try fixture.witness(
            for: lease,
            databaseIdentityDigest: String(repeating: "f", count: 64)
        )
        let preparation = try fixture.preparation(for: witness)

        XCTAssertThrowsError(
            try lease.commitManagedLocalAuthority(
                witness: witness,
                preparation: preparation,
                rootID: fixture.rootID
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .evidenceMismatch
            )
        }
        XCTAssertEqual(lease.disposition, .aborted)
        XCTAssertEqual(
            try fixture.authorityMode(),
            JournalManagedLocalAuthorityMode.legacyFilePrimary.sqliteCode
        )
        XCTAssertNil(try fixture.authorityReceipt())
    }

    func testCommittedOrWrongPreparingHighWaterCannotCommitSQLiteAuthority()
        throws
    {
        for mismatch in SQLiteAuthorityPreparationMismatch.allCases {
            let fixture = try SQLiteSnapshotLeaseFixture(
                label: "wrong-high-water-\(mismatch.rawValue)"
            )
            defer { fixture.remove() }
            let lease = try fixture.acquireLease()
            try lease.transferToAuthorityDecision()
            let witness = try fixture.witness(for: lease)
            let preparation: JournalManagedAuthorityHighWaterRecord
            switch mismatch {
            case .committed:
                preparation = try fixture.preparation(
                    for: witness,
                    state: .managedCommitted
                )
            case .differentWitness:
                preparation =
                    try JournalManagedAuthorityHighWaterRecord.managed(
                        state: .cutoverPreparing,
                        rootID: fixture.rootID,
                        legacyReceipt: nil,
                        managedWitnessDigest:
                            String(repeating: "0", count: 64)
                    )
            }

            XCTAssertThrowsError(
                try lease.commitManagedLocalAuthority(
                    witness: witness,
                    preparation: preparation,
                    rootID: fixture.rootID
                )
            ) { error in
                XCTAssertEqual(
                    error
                        as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                    .evidenceMismatch
                )
            }
            XCTAssertEqual(lease.disposition, .aborted)
            XCTAssertEqual(
                try fixture.authorityMode(),
                JournalManagedLocalAuthorityMode
                    .legacyFilePrimary.sqliteCode
            )
            XCTAssertNil(try fixture.authorityReceipt())
        }
    }

    private func assertAuthorityCommitFaultRollsBack(
        at checkpoint: JournalManagedAuthoritySQLiteSnapshotLeaseCheckpoint
    ) throws {
        let fixture = try SQLiteSnapshotLeaseFixture(
            label: "authority-fault-\(checkpoint)"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquireLease { observed in
            if observed == checkpoint {
                throw SQLiteSnapshotLeaseTestError.injected
            }
        }
        try lease.transferToAuthorityDecision()
        let witness = try fixture.witness(for: lease)
        let preparation = try fixture.preparation(for: witness)

        XCTAssertThrowsError(
            try lease.commitManagedLocalAuthority(
                witness: witness,
                preparation: preparation,
                rootID: fixture.rootID
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .injectedFailure(checkpoint)
            )
        }
        XCTAssertEqual(lease.disposition, .aborted)
        XCTAssertEqual(
            try fixture.authorityMode(),
            JournalManagedLocalAuthorityMode.legacyFilePrimary.sqliteCode
        )
        XCTAssertNil(try fixture.authorityReceipt())
        XCTAssertEqual(try fixture.insertFromIndependentWriter(), SQLITE_OK)
    }
}

private enum SQLiteSnapshotLeaseTestError: Error {
    case injected
}

private enum QuarantineNamespaceABATarget: String, CaseIterable {
    case staging
    case member
    case manifest
}

private struct QuarantineDirectoryIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64

    init(_ information: stat) {
        device = UInt64(bitPattern: Int64(information.st_dev))
        inode = UInt64(information.st_ino)
        birthSeconds = Int64(information.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(information.st_birthtimespec.tv_nsec)
    }
}

private struct SQLiteSnapshotLeaseSHMState: Equatable {
    let device: UInt64
    let inode: UInt64
    let byteCount: Int64
    let linkCount: UInt64
}

private enum SQLiteAuthorityPreparationMismatch: String, CaseIterable {
    case committed
    case differentWitness
}

private enum SQLiteSnapshotLeaseDatabaseDamage: String, CaseIterable {
    case symbolicLink
    case hardLink
}

private enum SQLiteSnapshotLeaseABATarget: String, CaseIterable {
    case main
    case wal
    case shm
    case managed
    case run
    case runs
    case issuer
    case issuerParent
}

private final class SQLiteSnapshotLeaseFixture: @unchecked Sendable {
    let issuer: JournalTaskOwnedFixtureRunFactory
    let runToken: JournalTaskOwnedFixtureRunToken
    let rootID: JournalRootID

    private let namespaceID: String
    private let localStoreID: String
    private let migrationEpochDigest: String
    private var sidecarKeeper: OpaquePointer?

    private var ownerRootURL: URL {
        issuer.taskOwnedIssuerContainerURL
    }
    private var databaseURL: URL { runToken.layout.databaseURL }

    init(label: String) throws {
        _ = label
        issuer = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        runToken = try issuer.allocateSyntheticRun()
        rootID = JournalRootID(identityMaterial: "sqlite-lease-\(label)")
        namespaceID = String(repeating: "a", count: 64)
        localStoreID = "sqlite-lease-store-\(label)"
        migrationEpochDigest = String(repeating: "b", count: 64)
        try withDatabase(
            at: databaseURL,
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        ) { database in
            try execute(database, "PRAGMA journal_mode = WAL")
            var persistentWAL: Int32 = 1
            guard sqlite3_file_control(
                database,
                "main",
                SQLITE_FCNTL_PERSIST_WAL,
                &persistentWAL
            ) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
            try execute(
                database,
                """
                CREATE TABLE store_meta (
                    key TEXT PRIMARY KEY NOT NULL,
                    value BLOB NOT NULL
                ) WITHOUT ROWID
                """
            )
            try execute(
                database,
                """
                CREATE TABLE journal_scope (
                    namespace_id TEXT PRIMARY KEY NOT NULL,
                    singleton_key INTEGER NOT NULL UNIQUE
                        CHECK (singleton_key = 1),
                    local_store_id TEXT NOT NULL UNIQUE,
                    authority_mode INTEGER NOT NULL,
                    migration_epoch TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL
                ) WITHOUT ROWID
                """
            )
            try executePrepared(
                database,
                """
                INSERT INTO journal_scope (
                    namespace_id, singleton_key, local_store_id,
                    authority_mode, migration_epoch, updated_at_ms
                ) VALUES (?, 1, ?, ?, ?, 0)
                """,
                textBindings: [
                    namespaceID,
                    localStoreID,
                    String(
                        JournalManagedLocalAuthorityMode
                            .legacyFilePrimary.sqliteCode
                    ),
                    migrationEpochDigest,
                ]
            )
            try execute(
                database,
                """
                CREATE TABLE parity_probe (
                    id INTEGER PRIMARY KEY,
                    value TEXT NOT NULL
                )
                """
            )
            try execute(
                database,
                "INSERT INTO parity_probe (id, value) VALUES (1, 'baseline')"
            )
        }
        var keeper: OpaquePointer?
        let keeperOpen = sqlite3_open_v2(
            databaseURL.path,
            &keeper,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
                | SQLITE_OPEN_EXRESCODE,
            nil
        )
        guard keeperOpen == SQLITE_OK, let keeper else {
            if let keeper { sqlite3_close_v2(keeper) }
            throw CocoaError(.fileReadUnknown)
        }
        sidecarKeeper = keeper
        var persistentWAL: Int32 = 1
        guard sqlite3_file_control(
            keeper,
            "main",
            SQLITE_FCNTL_PERSIST_WAL,
            &persistentWAL
        ) == SQLITE_OK else {
            sqlite3_close_v2(keeper)
            sidecarKeeper = nil
            throw CocoaError(.fileWriteUnknown)
        }
        try execute(
            keeper,
            "SELECT count(*) FROM sqlite_schema"
        )
    }

    func witness(
        for lease: JournalManagedAuthoritySQLiteSnapshotLease,
        databaseIdentityDigest: String? = nil
    ) throws -> JournalManagedAuthorityWitness {
        let manifestDigest = String(repeating: "c", count: 64)
        let evidence = JournalManagedAuthorityCutoverPreflightEvidence(
            ownership: .taskOwnedFixture,
            runID: runToken.layout.runID,
            runRootURL: runToken.layout.runRootURL,
            legacyRootURL: runToken.layout.legacyRootURL,
            databaseURL: runToken.layout.databaseURL,
            rootID: rootID,
            namespaceID: namespaceID,
            localStoreID: localStoreID,
            migrationEpochDigest: migrationEpochDigest,
            manifestDigest: manifestDigest,
            lineageDigest: String(repeating: "d", count: 64),
            parityDigest: String(repeating: "e", count: 64),
            backupDigest: String(repeating: "1", count: 64),
            writerLockDigest: String(repeating: "2", count: 64),
            writerLockHeld: true,
            unresolvedWorkCount: 0,
            requiredFreeBytes: 1,
            availableFreeBytes: 2,
            cloudEventPublishEnabled: false,
            cloudEventFetchEnabled: false
        )
        let binding = JournalManagedAuthorityCutoverBinding(
            evidence,
            fixtureRunAuthorityDigest:
                lease.evidence.fixtureRunAuthorityDigest,
            databaseIdentityDigest:
                databaseIdentityDigest
                    ?? lease.evidence.databaseIdentityDigest
        )
        return try JournalManagedAuthorityWitness.issue(binding: binding)
    }

    func preparation(
        for witness: JournalManagedAuthorityWitness,
        state: JournalManagedAuthorityHighWaterState = .cutoverPreparing
    ) throws -> JournalManagedAuthorityHighWaterRecord {
        return try JournalManagedAuthorityHighWaterRecord.managed(
            state: state,
            rootID: rootID,
            legacyReceipt: nil,
            managedWitnessDigest: witness.selfDigest
        )
    }

    func authorityMode() throws -> Int {
        try withDatabaseResult(
            at: databaseURL,
            flags: SQLITE_OPEN_READONLY
        ) { database in
            try integerQuery(
                database,
                "SELECT authority_mode FROM journal_scope"
            )
        }
    }

    func authorityReceipt()
        throws -> JournalManagedAuthoritySQLiteCommitReceiptV1?
    {
        try withDatabaseResult(
            at: databaseURL,
            flags: SQLITE_OPEN_READONLY
        ) { database in
            var statement: OpaquePointer?
            let prepare = sqlite3_prepare_v2(
                database,
                """
                SELECT value FROM store_meta
                WHERE key = 'managed_authority_receipt_v1'
                """,
                -1,
                &statement,
                nil
            )
            guard prepare == SQLITE_OK, let statement else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_finalize(statement) }
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return nil }
            guard step == SQLITE_ROW,
                  let bytes = sqlite3_column_blob(statement, 0) else {
                throw CocoaError(.fileReadUnknown)
            }
            let count = Int(sqlite3_column_bytes(statement, 0))
            return try JournalManagedAuthoritySQLiteCommitReceiptV1
                .decodeCanonicalJSONData(
                    Data(bytes: bytes, count: count)
                )
        }
    }

    func closeFixtureOwnedSidecarKeeper() -> Int32 {
        guard let sidecarKeeper else { return SQLITE_MISUSE }
        let result = sqlite3_close_v2(sidecarKeeper)
        if result == SQLITE_OK { self.sidecarKeeper = nil }
        return result
    }

    func shmState() throws -> SQLiteSnapshotLeaseSHMState {
        let shmURL = URL(fileURLWithPath: databaseURL.path + "-shm")
        let descriptor = shmURL.path.withCString {
            Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { _ = Darwin.close(descriptor) }

        var before = stat()
        guard Darwin.fstat(descriptor, &before) == 0,
              before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1,
              before.st_size >= 0,
              before.st_size <= 1_024 * 1_024 else {
            throw CocoaError(.fileReadUnknown)
        }
        var named = stat()
        guard shmURL.path.withCString({ Darwin.lstat($0, &named) }) == 0,
              named.st_dev == before.st_dev,
              named.st_ino == before.st_ino else {
            throw CocoaError(.fileReadUnknown)
        }
        var after = stat()
        guard Darwin.fstat(descriptor, &after) == 0,
              after.st_dev == before.st_dev,
              after.st_ino == before.st_ino,
              after.st_size == before.st_size,
              after.st_nlink == before.st_nlink else {
            throw CocoaError(.fileReadUnknown)
        }
        return SQLiteSnapshotLeaseSHMState(
            device: UInt64(bitPattern: Int64(after.st_dev)),
            inode: UInt64(after.st_ino),
            byteCount: Int64(after.st_size),
            linkCount: UInt64(after.st_nlink)
        )
    }

    func acquireLease(
        faultInjector: (
            @Sendable (JournalManagedAuthoritySQLiteSnapshotLeaseCheckpoint) throws
                -> Void
        )? = nil,
        rawTripletIncidentID: UUID? = nil,
        rawTripletAfterFixedChildrenCreated:
            (@Sendable (Int32) throws -> Void)? = nil
    ) throws -> JournalManagedAuthoritySQLiteSnapshotLease {
        let verification = try issuer
            .reopen(runID: runToken.layout.runID)
            .consumeForPreflight()
        let incidentIDGenerator: (@Sendable () -> UUID)?
        if let rawTripletIncidentID {
            incidentIDGenerator = { rawTripletIncidentID }
        } else {
            incidentIDGenerator = nil
        }
        return try JournalManagedAuthoritySQLiteSnapshotLease.acquireTaskOwned(
            runVerification: verification,
            maximumSnapshotBytes: 8 * 1_024 * 1_024,
            faultInjector: faultInjector,
            rawTripletIncidentIDGeneratorForTesting:
                incidentIDGenerator,
            rawTripletAfterFixedChildrenCreatedForTesting:
                rawTripletAfterFixedChildrenCreated
        )
    }

    func consumeRunVerification()
        throws -> JournalTaskOwnedFixtureRunVerification
    {
        try issuer
            .reopen(runID: runToken.layout.runID)
            .consumeForPreflight()
    }

    func replaceRecoveryRoot() throws -> URL {
        let recovery = runToken.layout.incidentRecoveryRootURL
        let displaced = ownerRootURL.appendingPathComponent(
            "recovery-original-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.moveItem(at: recovery, to: displaced)
        try FileManager.default.createDirectory(
            at: recovery,
            withIntermediateDirectories: false
        )
        guard chmod(recovery.path, 0o700) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return displaced
    }

    func restoreRecoveryRoot(from displacedOriginal: URL) throws {
        let recovery = runToken.layout.incidentRecoveryRootURL
        let displacedReplacement = ownerRootURL.appendingPathComponent(
            "recovery-replacement-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.moveItem(
            at: recovery,
            to: displacedReplacement
        )
        try FileManager.default.moveItem(
            at: displacedOriginal,
            to: recovery
        )
    }

    func insertFromIndependentWriter() throws -> Int32 {
        try withDatabaseResult(
            at: databaseURL,
            flags: SQLITE_OPEN_READWRITE
        ) { database in
            sqlite3_busy_timeout(database, 0)
            let begin = sqlite3_exec(
                database,
                "BEGIN IMMEDIATE",
                nil,
                nil,
                nil
            )
            guard begin == SQLITE_OK else {
                return begin & 0xFF
            }
            let insert = sqlite3_exec(
                database,
                """
                INSERT OR REPLACE INTO parity_probe (id, value)
                VALUES (2, 'independent')
                """,
                nil,
                nil,
                nil
            )
            if insert == SQLITE_OK {
                _ = sqlite3_exec(database, "COMMIT", nil, nil, nil)
            } else {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            }
            return insert & 0xFF
        }
    }

    func truncateCheckpointIsBusy() throws -> Bool {
        try withDatabaseResult(
            at: databaseURL,
            flags: SQLITE_OPEN_READWRITE
        ) { database in
            sqlite3_busy_timeout(database, 0)
            var statement: OpaquePointer?
            let prepare = sqlite3_prepare_v2(
                database,
                "PRAGMA wal_checkpoint(TRUNCATE)",
                -1,
                &statement,
                nil
            )
            guard prepare == SQLITE_OK, let statement else {
                return true
            }
            defer { sqlite3_finalize(statement) }
            let step = sqlite3_step(statement)
            if step == SQLITE_BUSY || step == SQLITE_LOCKED {
                return true
            }
            guard step == SQLITE_ROW else { return true }
            return sqlite3_column_int(statement, 0) != 0
        }
    }

    func damageDatabase(_ damage: SQLiteSnapshotLeaseDatabaseDamage) throws {
        let target = ownerRootURL.appendingPathComponent("database-target.sqlite")
        switch damage {
        case .symbolicLink:
            try FileManager.default.moveItem(at: databaseURL, to: target)
            try FileManager.default.createSymbolicLink(
                at: databaseURL,
                withDestinationURL: target
            )
        case .hardLink:
            try FileManager.default.linkItem(at: databaseURL, to: target)
        }
    }

    func replaceSidecar(suffix: String) throws {
        let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
        guard FileManager.default.fileExists(atPath: sidecar.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let displaced = ownerRootURL.appendingPathComponent(
            "displaced\(suffix)"
        )
        try FileManager.default.moveItem(at: sidecar, to: displaced)
        try Data(repeating: 0, count: 4 * 1_024).write(
            to: sidecar,
            options: .withoutOverwriting
        )
    }

    func replaceSHMWithByteIdenticalNewInode() throws {
        let sidecar = URL(fileURLWithPath: databaseURL.path + "-shm")
        let bytes = try Data(contentsOf: sidecar)
        let displaced = ownerRootURL.appendingPathComponent(
            "preheld-shm-\(UUID().uuidString)",
            isDirectory: false
        )
        try FileManager.default.moveItem(at: sidecar, to: displaced)
        try bytes.write(to: sidecar, options: .withoutOverwriting)
    }

    func removeSidecarIfPresent(suffix: String) throws {
        let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
        if FileManager.default.fileExists(atPath: sidecar.path) {
            try FileManager.default.removeItem(at: sidecar)
        }
    }

    func addHardLink(toSidecar suffix: String) throws {
        let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
        let link = ownerRootURL.appendingPathComponent(
            "linked-\(UUID().uuidString)\(suffix)"
        )
        try FileManager.default.linkItem(at: sidecar, to: link)
    }

    func createManagedDeleteSentinel() throws -> URL {
        let sentinel = runToken.layout.managedRootURL
            .appendingPathComponent(
                "guard-delete-sentinel",
                isDirectory: false
            )
        try Data("do-not-delete".utf8).write(
            to: sentinel,
            options: .withoutOverwriting
        )
        return sentinel
    }

    func mainDatabaseBytes() throws -> Data {
        try Data(contentsOf: databaseURL)
    }

    func rawTripletBytes() throws -> [String: Data] {
        try Dictionary(
            uniqueKeysWithValues: ["", "-wal", "-shm"].map { suffix in
                let name = "journal.sqlite\(suffix)"
                let url = URL(
                    fileURLWithPath: databaseURL.path + suffix
                )
                return (name, try Data(contentsOf: url))
            }
        )
    }

    func unlinkDatabaseMember(suffix: String) throws {
        try FileManager.default.removeItem(
            at: URL(fileURLWithPath: databaseURL.path + suffix)
        )
    }

    func completeRawTripletBundleURL() -> URL? {
        completeRawTripletBundleURLs().first
    }

    func completeRawTripletBundleURLs() -> [URL] {
        rawTripletBundleURLs().filter {
            !$0.lastPathComponent.hasSuffix(".pending")
                && FileManager.default.fileExists(
                    atPath: $0.appendingPathComponent(
                        "manifest.json"
                    ).path
                )
        }
    }

    func pendingRawTripletBundleURLs() -> [URL] {
        rawTripletBundleURLs().filter {
            $0.lastPathComponent.hasSuffix(".pending")
        }
    }

    private func rawTripletBundleURLs() -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: runToken.layout.incidentRecoveryRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            return []
        }
        return children
    }

    func replacePendingQuarantineArtifact(
        _ target: QuarantineNamespaceABATarget
    ) throws {
        let pending = try XCTUnwrap(
            pendingRawTripletBundleURLs().first,
            "No pending quarantine bundle exists."
        )
        let source: URL
        switch target {
        case .staging:
            source = pending
        case .member:
            source = pending.appendingPathComponent("journal.sqlite-wal")
        case .manifest:
            source = pending.appendingPathComponent("manifest.json.pending")
        }
        let displaced = ownerRootURL.appendingPathComponent(
            "quarantine-displaced-\(target.rawValue)-\(UUID().uuidString)",
            isDirectory: target == .staging
        )
        try FileManager.default.moveItem(at: source, to: displaced)
        if target == .staging {
            try FileManager.default.createDirectory(
                at: source,
                withIntermediateDirectories: false
            )
            guard chmod(source.path, 0o700) == 0 else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else {
            try Data("replacement-\(target.rawValue)".utf8).write(to: source)
            guard chmod(source.path, 0o600) == 0 else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }

    func writeManifestFinalCollision(
        _ data: Data,
        stagingFD: Int32
    ) throws {
        let descriptor = "manifest.json".withCString {
            Darwin.openat(
                stagingFD,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                0o600
            )
        }
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = Darwin.close(descriptor) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(
                    descriptor,
                    bytes.baseAddress?.advanced(by: offset),
                    bytes.count - offset
                )
                if written < 0, errno == EINTR { continue }
                guard written > 0 else {
                    throw CocoaError(.fileWriteUnknown)
                }
                offset += written
            }
        }
        guard Darwin.fsync(descriptor) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func pendingManifestFinalCollisionBytes() throws -> Data {
        let pending = try XCTUnwrap(pendingRawTripletBundleURLs().first)
        return try Data(
            contentsOf: pending.appendingPathComponent("manifest.json")
        )
    }

    func createEmptyFinalIncident(
        incidentID: UUID
    ) throws -> QuarantineDirectoryIdentity {
        let final = finalIncidentURL(incidentID: incidentID)
        try FileManager.default.createDirectory(
            at: final,
            withIntermediateDirectories: false
        )
        guard chmod(final.path, 0o700) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return try directoryIdentity(at: final)
    }

    func finalIncidentIdentity(
        incidentID: UUID
    ) throws -> QuarantineDirectoryIdentity {
        try directoryIdentity(at: finalIncidentURL(incidentID: incidentID))
    }

    private func finalIncidentURL(incidentID: UUID) -> URL {
        runToken.layout.incidentRecoveryRootURL.appendingPathComponent(
            "sqlite-incident-\(incidentID.uuidString.lowercased())",
            isDirectory: true
        )
    }

    private func directoryIdentity(
        at url: URL
    ) throws -> QuarantineDirectoryIdentity {
        var information = stat()
        guard url.path.withCString({ Darwin.lstat($0, &information) }) == 0,
              information.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadUnknown)
        }
        return QuarantineDirectoryIdentity(information)
    }

    func assertCompleteRawTripletBundle(
        at bundleURL: URL,
        expectedTriplet: [String: Data],
        evidence: JournalManagedAuthoritySQLiteSnapshotEvidence,
        expectedProbe: (id: Int, value: String)? = nil
    ) throws {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        guard var manifest = try JSONSerialization.jsonObject(
            with: manifestData
        ) as? [String: Any] else {
            return XCTFail("Quarantine manifest is not an object.")
        }
        XCTAssertEqual(
            manifest["format"] as? String,
            "LocalJournal.SQLiteRawTripletIncident.v1"
        )
        XCTAssertEqual(manifest["complete"] as? Bool, true)
        XCTAssertEqual(
            manifest["runID"] as? String,
            evidence.runID.uuidString.lowercased()
        )
        XCTAssertEqual(
            manifest["fixtureRunAuthorityDigest"] as? String,
            evidence.fixtureRunAuthorityDigest
        )
        let observedSelfDigest = manifest["selfDigest"] as? String
        manifest["selfDigest"] = ""
        var selfDigestMaterial = Data(
            "LocalJournal.SQLiteRawTripletIncident.Manifest.v1\0".utf8
        )
        selfDigestMaterial.append(
            try JSONSerialization.data(
                withJSONObject: manifest,
                options: [.sortedKeys]
            )
        )
        XCTAssertEqual(
            observedSelfDigest,
            SHA256.hash(data: selfDigestMaterial).map {
                String(format: "%02x", $0)
            }.joined()
        )

        let members = manifest["members"] as? [[String: Any]]
        XCTAssertEqual(members?.count, expectedTriplet.count)
        let restoreRoot = ownerRootURL.appendingPathComponent(
            "quarantine-restore-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: restoreRoot,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: restoreRoot) }
        for (name, expectedBytes) in expectedTriplet {
            let quarantinedURL = bundleURL.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: quarantinedURL), expectedBytes)
            let member = members?.first { $0["name"] as? String == name }
            XCTAssertEqual(
                member?["byteLength"] as? Int,
                expectedBytes.count
            )
            XCTAssertEqual(
                member?["sha256"] as? String,
                SHA256.hash(data: expectedBytes).map {
                    String(format: "%02x", $0)
                }.joined()
            )
            let restoredURL = restoreRoot.appendingPathComponent(name)
            try FileManager.default.copyItem(
                at: quarantinedURL,
                to: restoredURL
            )
            XCTAssertEqual(try Data(contentsOf: restoredURL), expectedBytes)
        }
        try withDatabaseResult(
            at: restoreRoot.appendingPathComponent("journal.sqlite"),
            flags: SQLITE_OPEN_READONLY
        ) { database in
            XCTAssertEqual(sqlite3_db_readonly(database, "main"), 1)
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                database,
                "PRAGMA quick_check",
                -1,
                &statement,
                nil
            ) == SQLITE_OK, let statement else {
                return XCTFail("Could not prepare restored quick_check.")
            }
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            XCTAssertEqual(
                sqlite3_column_text(statement, 0).map {
                    String(cString: $0)
                },
                "ok"
            )
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            XCTAssertGreaterThanOrEqual(
                try integerQuery(
                    database,
                    "SELECT count(*) FROM parity_probe"
                ),
                1
            )
            if let expectedProbe {
                XCTAssertEqual(
                    try textQuery(
                        database,
                        "SELECT value FROM parity_probe WHERE id = \(expectedProbe.id)"
                    ),
                    expectedProbe.value
                )
            }
        }
    }

    func insertUncheckpointedWALProbe() throws {
        try insertProbe(
            id: 3,
            value: "uncheckpointed-wal"
        )
    }

    func insertCrossingWriter() throws {
        try insertProbe(
            id: 4,
            value: "crossing-writer"
        )
    }

    func onlineBackupImage() throws -> Data {
        try withDatabaseResult(
            at: databaseURL,
            flags: SQLITE_OPEN_READONLY
        ) { source in
            var destination: OpaquePointer?
            guard sqlite3_open_v2(
                ":memory:",
                &destination,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
                    | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
                nil
            ) == SQLITE_OK, let destination else {
                if let destination { sqlite3_close_v2(destination) }
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_close_v2(destination) }
            guard let backup = sqlite3_backup_init(
                destination,
                "main",
                source,
                "main"
            ) else {
                throw CocoaError(.fileReadUnknown)
            }
            guard sqlite3_backup_step(backup, -1) == SQLITE_DONE,
                  sqlite3_backup_finish(backup) == SQLITE_OK else {
                throw CocoaError(.fileReadUnknown)
            }
            var size: sqlite3_int64 = 0
            guard let bytes = sqlite3_serialize(
                destination,
                "main",
                &size,
                0
            ), size >= 0 else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_free(bytes) }
            return Data(bytes: bytes, count: Int(size))
        }
    }

    private func insertProbe(id: Int, value: String) throws {
        try withDatabase(
            at: databaseURL,
            flags: SQLITE_OPEN_READWRITE
        ) { database in
            try execute(database, "PRAGMA wal_autocheckpoint = 0")
            try execute(
                database,
                """
                INSERT INTO parity_probe (id, value)
                VALUES (\(id), '\(value)')
                """
            )
        }
    }

    func createAndRemoveTransientHardLink(suffix: String) throws {
        let source = URL(fileURLWithPath: databaseURL.path + suffix)
        let link = ownerRootURL.appendingPathComponent(
            "transient-\(UUID().uuidString)\(suffix)"
        )
        try FileManager.default.linkItem(at: source, to: link)
        try FileManager.default.removeItem(at: link)
    }

    func replaceAndRestore(target: SQLiteSnapshotLeaseABATarget) throws {
        let targetURL: URL
        let isDirectory: Bool
        switch target {
        case .main:
            targetURL = databaseURL
            isDirectory = false
        case .wal:
            targetURL = URL(fileURLWithPath: databaseURL.path + "-wal")
            isDirectory = false
        case .shm:
            targetURL = URL(fileURLWithPath: databaseURL.path + "-shm")
            isDirectory = false
        case .managed:
            targetURL = runToken.layout.managedRootURL
            isDirectory = true
        case .run:
            targetURL = runToken.layout.runRootURL
            isDirectory = true
        case .runs:
            targetURL = runToken.layout.runRootURL
                .deletingLastPathComponent()
            isDirectory = true
        case .issuer:
            targetURL = issuer.taskOwnedIssuerRootURL
            isDirectory = true
        case .issuerParent:
            targetURL = issuer.taskOwnedIssuerContainerURL
            isDirectory = true
        }
        let displacementParent = target == .issuerParent
            ? ownerRootURL.deletingLastPathComponent()
            : ownerRootURL
        let displaced = displacementParent.appendingPathComponent(
            "aba-\(target.rawValue)-\(UUID().uuidString)",
            isDirectory: isDirectory
        )
        try FileManager.default.moveItem(at: targetURL, to: displaced)
        if isDirectory {
            try FileManager.default.createDirectory(
                at: targetURL,
                withIntermediateDirectories: false
            )
        } else {
            try Data([0]).write(to: targetURL, options: .withoutOverwriting)
        }
        try FileManager.default.removeItem(at: targetURL)
        try FileManager.default.moveItem(at: displaced, to: targetURL)
    }

    func displaceWithoutRestore(
        target: SQLiteSnapshotLeaseABATarget
    ) throws {
        let targetURL: URL
        let isDirectory: Bool
        switch target {
        case .main:
            targetURL = databaseURL
            isDirectory = false
        case .wal:
            targetURL = URL(fileURLWithPath: databaseURL.path + "-wal")
            isDirectory = false
        case .shm:
            targetURL = URL(fileURLWithPath: databaseURL.path + "-shm")
            isDirectory = false
        case .managed:
            targetURL = runToken.layout.managedRootURL
            isDirectory = true
        case .run:
            targetURL = runToken.layout.runRootURL
            isDirectory = true
        case .runs, .issuer, .issuerParent:
            throw CocoaError(.fileWriteNoPermission)
        }
        let displaced = ownerRootURL.appendingPathComponent(
            "post-destroy-\(target.rawValue)-\(UUID().uuidString)",
            isDirectory: isDirectory
        )
        try FileManager.default.moveItem(at: targetURL, to: displaced)
        if isDirectory {
            try FileManager.default.createDirectory(
                at: targetURL,
                withIntermediateDirectories: false
            )
        } else {
            try Data([0]).write(to: targetURL, options: .withoutOverwriting)
        }
    }

    func remove() {
        if let sidecarKeeper {
            _ = sqlite3_close_v2(sidecarKeeper)
            self.sidecarKeeper = nil
        }
        issuer.removeTaskOwnedIssuer()
    }
}

private func withDatabase(
    at url: URL,
    flags: Int32,
    operation: (OpaquePointer) throws -> Void
) throws {
    _ = try withDatabaseResult(at: url, flags: flags) { database in
        try operation(database)
        return ()
    }
}

private func withDatabaseResult<Value>(
    at url: URL,
    flags: Int32,
    operation: (OpaquePointer) throws -> Value
) throws -> Value {
    var database: OpaquePointer?
    let result = sqlite3_open_v2(
        url.path,
        &database,
        flags | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
        nil
    )
    guard result == SQLITE_OK, let database else {
        if let database { sqlite3_close_v2(database) }
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close_v2(database) }
    return try operation(database)
}

private func execute(_ database: OpaquePointer, _ sql: String) throws {
    let result = sqlite3_exec(database, sql, nil, nil, nil)
    guard result == SQLITE_OK else {
        throw CocoaError(.fileWriteUnknown)
    }
}

private func executePrepared(
    _ database: OpaquePointer,
    _ sql: String,
    textBindings: [String]
) throws {
    var statement: OpaquePointer?
    let prepare = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
    guard prepare == SQLITE_OK, let statement else {
        throw CocoaError(.fileWriteUnknown)
    }
    defer { sqlite3_finalize(statement) }
    for (offset, value) in textBindings.enumerated() {
        let result = value.withCString {
            sqlite3_bind_text(
                statement,
                Int32(offset + 1),
                $0,
                -1,
                unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            )
        }
        guard result == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
    guard sqlite3_step(statement) == SQLITE_DONE else {
        throw CocoaError(.fileWriteUnknown)
    }
}

private func integerQuery(
    _ database: OpaquePointer,
    _ sql: String
) throws -> Int {
    var statement: OpaquePointer?
    let prepare = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
    guard prepare == SQLITE_OK, let statement else {
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw CocoaError(.fileReadUnknown)
    }
    let value = Int(sqlite3_column_int64(statement, 0))
    guard sqlite3_step(statement) == SQLITE_DONE else {
        throw CocoaError(.fileReadUnknown)
    }
    return value
}

private func textQuery(
    _ database: OpaquePointer,
    _ sql: String
) throws -> String {
    var statement: OpaquePointer?
    let prepare = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
    guard prepare == SQLITE_OK, let statement else {
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
          let bytes = sqlite3_column_text(statement, 0) else {
        throw CocoaError(.fileReadUnknown)
    }
    let value = String(cString: bytes)
    guard sqlite3_step(statement) == SQLITE_DONE else {
        throw CocoaError(.fileReadUnknown)
    }
    return value
}
