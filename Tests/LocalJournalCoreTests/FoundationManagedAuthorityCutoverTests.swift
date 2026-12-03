import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthorityCutoverTests: XCTestCase {
    func testTaskOwnedPreflightCapabilityIsExactSingleUseAndNonCodable() async throws {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "exact-capability"
        )
        defer { fixture.remove() }
        let evidence = fixture.preflightEvidence()

        let capability = try await JournalManagedAuthorityCutoverPreflight
            .issueFixtureCapability(
                for: evidence,
                artifacts: fixture.artifacts(),
                repositoryLock: fixture.repositoryLock,
                fixtureRunToken: try fixture.reopenedRunToken()
            )

        XCTAssertEqual(capability.binding.runID, fixture.runID)
        XCTAssertEqual(capability.binding.runRootURL, fixture.runRootURL)
        XCTAssertEqual(capability.binding.legacyRootURL, fixture.legacyRootURL)
        XCTAssertEqual(capability.binding.databaseURL, fixture.databaseURL)
        XCTAssertEqual(capability.binding.rootID, fixture.rootID)
        XCTAssertEqual(capability.binding.namespaceID, fixture.scope.namespaceID)
        XCTAssertEqual(capability.binding.localStoreID, fixture.scope.localStoreID)
        XCTAssertEqual(
            capability.binding.migrationEpochDigest,
            fixture.scope.migrationEpoch
        )
        XCTAssertEqual(capability.binding.manifestDigest, fixture.manifestDigest)
        XCTAssertEqual(capability.binding.lineageDigest, fixture.lineageDigest)
        XCTAssertEqual(capability.binding.parityDigest, fixture.parityDigest)
        XCTAssertEqual(capability.binding.backupDigest, fixture.backupDigest)
        XCTAssertEqual(capability.binding.writerLockDigest, fixture.writerLockDigest)
        XCTAssertEqual(capability.binding.unresolvedWorkCount, 0)
        XCTAssertGreaterThanOrEqual(
            capability.binding.availableFreeBytes,
            capability.binding.requiredFreeBytes
        )
        XCTAssertFalse(capability.binding.cloudEventPublishEnabled)
        XCTAssertFalse(capability.binding.cloudEventFetchEnabled)
        XCTAssertFalse((capability as Any) is any Encodable)
        XCTAssertFalse((capability as Any) is any Decodable)

        let coordinator = fixture.coordinator()
        _ = try await coordinator.prepare(capability: capability)
        await XCTAssertThrowsErrorAsync(
            try await coordinator.prepare(capability: capability)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .capabilityConsumed
            )
        }
    }

    func testCutoverOrdersPreparingSQLiteAuthorityAndManagedCommitted() async throws {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "ordered-cutover"
        )
        defer { fixture.remove() }
        let coordinator = fixture.coordinator()
        let capability = try await fixture.capability()

        let prepared = try await coordinator.prepare(capability: capability)

        XCTAssertEqual(prepared.state, .cutoverPreparing)
        XCTAssertEqual(try fixture.highWaterLedger.load()?.state, .cutoverPreparing)
        let preparingMode = try await fixture.authorityMode()
        XCTAssertEqual(
            preparingMode,
            .legacyFilePrimary,
            "Preparing must consume legacy authorization without committing SQLite authority yet."
        )
        XCTAssertEqual(
            try fixture.witnessStore.load()?.selfDigest,
            prepared.managedWitnessDigest
        )

        let committed = try await coordinator.commitManagedAuthority(
            preparation: prepared
        )

        let committedMode = try await fixture.authorityMode()
        XCTAssertEqual(committedMode, .managedLocalPrimary)
        XCTAssertEqual(committed.state, .managedCommitted)
        XCTAssertEqual(try fixture.highWaterLedger.load()?.state, .managedCommitted)
        XCTAssertEqual(
            try fixture.witnessStore.load()?.selfDigest,
            committed.managedWitnessDigest
        )
        let committedAuthority = try await coordinator.discoverAuthority()
        XCTAssertEqual(committedAuthority, .managedSQLiteWritable)
    }

    func testEveryCutoverBoundaryFaultLeavesAtMostOneWritableAuthority() async throws {
        for fault in JournalManagedAuthorityCutoverPoint.allCases {
            let fixture = try await ManagedAuthorityCutoverFixture(
                label: "boundary-\(fault.rawValue)"
            )
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()

            do {
                _ = try await coordinator.cutOver(
                    capability: try await fixture.capability(),
                    failurePoint: fault
                )
                XCTFail("Expected injected cutover interruption at \(fault)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedAuthorityCutoverError,
                    .injectedFailure(fault)
                )
            }

            let highWater = try fixture.highWaterLedger.load()?.state
            let mode = try await fixture.authorityMode()
            let authority = try await coordinator.discoverAuthority()
            XCTAssertLessThanOrEqual(authority.writableAuthorityCount, 1)
            if highWater == .cutoverPreparing || highWater == .managedCommitted {
                XCTAssertNotEqual(authority, .legacyFileWritable)
            }
            if mode == .managedLocalPrimary {
                XCTAssertNotEqual(authority, .legacyFileWritable)
            }
        }
    }

    func testCutoverPreparingWithMissingOrCorruptStoreNeverFallsBackToFile() async throws {
        for damage in ManagedAuthorityStoreDamage.allCases {
            let fixture = try await ManagedAuthorityCutoverFixture(
                label: "preparing-\(damage)"
            )
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            _ = try await coordinator.prepare(
                capability: try await fixture.capability()
            )

            try await fixture.damageStore(damage)

            let authority = try await coordinator.discoverAuthority()
            XCTAssertEqual(authority, .failClosedRecoveryRequired)
            XCTAssertEqual(
                try fixture.highWaterLedger.load()?.state,
                .cutoverPreparing
            )
        }
    }

    func testCrashWindowWithManagedSQLiteAndPreparingHighWaterRejectsOldWriterBody()
        async throws
    {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "crash-window-managed-sqlite"
        )
        defer { fixture.remove() }
        _ = try fixture.highWaterLedger.advanceManagedAuthority(
            to: .cutoverPreparing,
            witnessDigest: String(repeating: "f", count: 64)
        )
        let store = try await JournalManagedStore.open(at: fixture.databaseURL)
        do {
            try await store.commitManagedLocalAuthority(
                expectedNamespaceID: fixture.scope.namespaceID,
                expectedLocalStoreID: fixture.scope.localStoreID,
                expectedMigrationEpochDigest: fixture.scope.migrationEpoch
            )
            await store.close()
        } catch {
            await store.close()
            throw error
        }
        let crashWindowMode = try await fixture.authorityMode()
        XCTAssertEqual(crashWindowMode, .managedLocalPrimary)

        var legacyBodyCount = 0
        XCTAssertThrowsError(
            try fixture.repositoryLock.withLock {
                legacyBodyCount += 1
            }
        ) { error in
            guard case JournalRepositoryLockError
                .legacyAuthorityUnavailable = error else {
                return XCTFail("Unexpected crash-window fence error: \(error)")
            }
        }
        XCTAssertEqual(legacyBodyCount, 0)
    }

    func testStaleLegacyHighWaterCannotDowngradePreparingOrCommittedAuthority() async throws {
        for stopAtPreparing in [true, false] {
            let fixture = try await ManagedAuthorityCutoverFixture(
                label: stopAtPreparing ? "stale-preparing" : "stale-committed"
            )
            defer { fixture.remove() }
            let staleLegacyData = try XCTUnwrap(fixture.protectedMirror.data)
            let coordinator = fixture.coordinator()
            let prepared = try await coordinator.prepare(
                capability: try await fixture.capability()
            )
            if !stopAtPreparing {
                _ = try await coordinator.commitManagedAuthority(
                    preparation: prepared
                )
            }

            fixture.protectedMirror.seed(staleLegacyData)

            let expected: JournalManagedAuthorityHighWaterState = stopAtPreparing
                ? .cutoverPreparing
                : .managedCommitted
            XCTAssertEqual(try fixture.highWaterLedger.load()?.state, expected)
            XCTAssertEqual(
                fixture.protectedMirror.data,
                fixture.keychainMirror.data,
                "The highest compatible record must repair the stale mirror."
            )
            let authority = try await coordinator.discoverAuthority()
            XCTAssertNotEqual(authority, .legacyFileWritable)
        }
    }

    func testMirrorWitnessOrStoreMismatchFailsClosed() async throws {
        let mirrorFixture = try await ManagedAuthorityCutoverFixture(
            label: "mirror-mismatch"
        )
        defer { mirrorFixture.remove() }
        let mirrorCoordinator = mirrorFixture.coordinator()
        _ = try await mirrorCoordinator.prepare(
            capability: try await mirrorFixture.capability()
        )
        mirrorFixture.keychainMirror.seed(Data("not-canonical-json".utf8))
        let mirrorAuthority = try await mirrorCoordinator.discoverAuthority()
        XCTAssertEqual(mirrorAuthority, .failClosedRecoveryRequired)

        let witnessFixture = try await ManagedAuthorityCutoverFixture(
            label: "witness-mismatch"
        )
        defer { witnessFixture.remove() }
        let witnessCoordinator = witnessFixture.coordinator()
        let witnessPreparation = try await witnessCoordinator.prepare(
            capability: try await witnessFixture.capability()
        )
        let donorFixture = try await ManagedAuthorityCutoverFixture(
            label: "witness-mismatch-donor"
        )
        defer { donorFixture.remove() }
        _ = try await donorFixture.coordinator().prepare(
            capability: try await donorFixture.capability()
        )
        witnessFixture.witnessStore.seed(
            try XCTUnwrap(donorFixture.witnessStore.load())
        )
        let witnessAuthority = try await witnessCoordinator.discoverAuthority()
        XCTAssertEqual(witnessAuthority, .failClosedRecoveryRequired)
        await XCTAssertThrowsErrorAsync(
            try await witnessCoordinator.commitManagedAuthority(
                preparation: witnessPreparation
            )
        )

        let storeFixture = try await ManagedAuthorityCutoverFixture(
            label: "store-mismatch"
        )
        defer { storeFixture.remove() }
        let storeCoordinator = storeFixture.coordinator()
        _ = try await storeCoordinator.prepare(
            capability: try await storeFixture.capability()
        )
        try await storeFixture.replaceStoreWithMismatchedScope()
        let storeAuthority = try await storeCoordinator.discoverAuthority()
        XCTAssertEqual(storeAuthority, .failClosedRecoveryRequired)
    }

    func testLiveOrUnownedRootCannotReceiveFixtureCutoverCapability() async throws {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "ownership-rejection"
        )
        defer { fixture.remove() }

        await XCTAssertThrowsErrorAsync(
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.preflightEvidence(
                        ownership: .livePersonalJournal
                    ),
                    artifacts: fixture.artifacts(),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .fixtureOwnershipRequired
            )
        }

        let outsideRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "localjournal-unowned-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: outsideRoot,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: outsideRoot) }
        await XCTAssertThrowsErrorAsync(
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.preflightEvidence(
                        legacyRootURL: outsideRoot
                    ),
                    artifacts: fixture.artifacts(),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .fixtureRunAuthorityMismatch
            )
        }
    }

    func testIncompleteOrMismatchedPreflightEvidenceCannotIssueCapability() async throws {
        let invalidEvidenceFactories: [
            (ManagedAuthorityCutoverFixture)
                -> JournalManagedAuthorityCutoverPreflightEvidence
        ] = [
            { $0.preflightEvidence(unresolvedWorkCount: 1) },
            { $0.preflightEvidence(availableFreeBytes: 1) },
            { $0.preflightEvidence(cloudEventPublishEnabled: true) },
            { $0.preflightEvidence(cloudEventFetchEnabled: true) },
            { $0.preflightEvidence(
                namespaceID: String(repeating: "f", count: 64)
            ) },
            { $0.preflightEvidence(writerLockHeld: false) },
        ]

        for (index, makeInvalidEvidence) in
            invalidEvidenceFactories.enumerated()
        {
            let fixture = try await ManagedAuthorityCutoverFixture(
                label: "preflight-rejection-\(index)"
            )
            defer { fixture.remove() }
            let evidence = makeInvalidEvidence(fixture)
            await XCTAssertThrowsErrorAsync(
                try await JournalManagedAuthorityCutoverPreflight
                    .issueFixtureCapability(
                        for: evidence,
                        artifacts: fixture.artifacts(),
                        repositoryLock: fixture.repositoryLock,
                        fixtureRunToken: try fixture.reopenedRunToken()
                    )
            ) { error in
                XCTAssertEqual(
                    error as? JournalManagedAuthorityCutoverError,
                    .preflightEvidenceMismatch
                )
            }
        }

        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "preflight-layout-rejection"
        )
        defer { fixture.remove() }
        await XCTAssertThrowsErrorAsync(
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.preflightEvidence(
                        databaseURL: fixture.runRootURL.appendingPathComponent(
                            "other.sqlite"
                        )
                    ),
                    artifacts: fixture.artifacts(),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .fixtureRunAuthorityMismatch
            )
        }
    }

    func testArtifactOnlyCallerClaimCannotMintWriterLeaseCapability() async throws {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "writer-lease-required"
        )
        defer { fixture.remove() }

        await XCTAssertThrowsErrorAsync(
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.preflightEvidence(writerLockHeld: true),
                    artifacts: fixture.artifacts()
                )
        )
    }

    func testRepositoryLockWithoutExactDurableFenceCannotMintCapability()
        async throws
    {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "durable-fence-required",
            bindDurableAuthorityFence: false
        )
        defer { fixture.remove() }

        await XCTAssertThrowsErrorAsync(
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.preflightEvidence(),
                    artifacts: fixture.artifacts(),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .durableAuthorityFenceRequired
            )
        }
    }

    func testLookalikeWriterLockArtifactCannotMintCapability() async throws {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "lookalike-writer-lock"
        )
        defer { fixture.remove() }
        let lookalikeURL = fixture.runRootURL.appendingPathComponent(
            "artifacts/lookalike-repository.lock"
        )
        try Data().write(to: lookalikeURL, options: .atomic)

        await XCTAssertThrowsErrorAsync(
            try await issueLeaseBoundCapabilityForTest(
                evidence: fixture.preflightEvidence(),
                artifacts: fixture.artifacts(writerLockURL: lookalikeURL),
                repositoryLock: fixture.repositoryLock,
                fixtureRunToken: try fixture.reopenedRunToken()
            )
        )
    }

    func testExactRepositoryLeaseBlocksLockPrimitiveUntilManagedCommitted()
        async throws
    {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "exact-writer-lease"
        )
        defer { fixture.remove() }
        let capability = try await issueLeaseBoundCapabilityForTest(
            evidence: fixture.preflightEvidence(),
            artifacts: fixture.artifacts(),
            repositoryLock: fixture.repositoryLock,
            fixtureRunToken: try fixture.reopenedRunToken()
        )
        var lockProbeBodyCount = 0
        #if os(macOS)
        let attemptedURL = fixture.runRootURL.appendingPathComponent(
            "subprocess-lock-attempted"
        )
        let enteredURL = fixture.runRootURL.appendingPathComponent(
            "subprocess-lock-entered"
        )
        let process = managedAuthorityLockContender(
            lockFileURL: fixture.writerLockURL,
            attemptedURL: attemptedURL,
            enteredURL: enteredURL
        )
        defer {
            if process.isRunning {
                process.terminate()
            }
        }
        try process.run()
        XCTAssertTrue(
            waitForManagedAuthorityFile(at: attemptedURL, timeout: 2)
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: enteredURL.path),
            "The subprocess acquired the kernel flock while the cutover lease was active."
        )
        #endif

        await XCTAssertThrowsErrorAsync(
            try fixture.repositoryLock.withLock {
                lockProbeBodyCount += 1
            }
        )
        XCTAssertEqual(lockProbeBodyCount, 0)

        let coordinator = fixture.coordinator()
        let preparation = try await coordinator.prepare(capability: capability)
        await XCTAssertThrowsErrorAsync(
            try fixture.repositoryLock.withLock {
                lockProbeBodyCount += 1
            }
        )
        XCTAssertEqual(lockProbeBodyCount, 0)

        let committed = try await coordinator.commitManagedAuthority(
            preparation: preparation
        )
        XCTAssertEqual(committed.state, .managedCommitted)
        let discoveredAuthority = try await coordinator.discoverAuthority()
        XCTAssertEqual(
            discoveredAuthority,
            .managedSQLiteWritable,
            "Releasing the lock primitive must never restore legacy authority."
        )
        XCTAssertThrowsError(
            try fixture.repositoryLock.withLock {
                lockProbeBodyCount += 1
            }
        )
        XCTAssertEqual(
            lockProbeBodyCount,
            0,
            "Managed high-water must reject the legacy body inside the kernel-lock critical section."
        )
        #if os(macOS)
        XCTAssertTrue(
            waitForManagedAuthorityProcessExit(process, timeout: 2),
            "The subprocess remained blocked after managedCommitted released the lease."
        )
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: enteredURL.path))
        #endif
    }

    func testWrongRepositoryRootAndRecoveryLockCannotMintCapability() async throws {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "exact-lock-target"
        )
        defer { fixture.remove() }
        let wrongFixture = try await ManagedAuthorityCutoverFixture(
            label: "wrong-lock-target"
        )
        defer { wrongFixture.remove() }

        await XCTAssertThrowsErrorAsync(
            try await issueLeaseBoundCapabilityForTest(
                evidence: fixture.preflightEvidence(),
                artifacts: fixture.artifacts(),
                repositoryLock: wrongFixture.repositoryLock,
                fixtureRunToken: try fixture.reopenedRunToken()
            )
        )
    }

    func testAbandonedTransferredLeasePoisonsLockBeforeBodyRuns() async throws {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "abandoned-writer-lease"
        )
        defer { fixture.remove() }
        var capability: JournalManagedAuthorityCutoverCapability? =
            try await issueLeaseBoundCapabilityForTest(
                evidence: fixture.preflightEvidence(),
                artifacts: fixture.artifacts(),
                repositoryLock: fixture.repositoryLock,
                fixtureRunToken: try fixture.reopenedRunToken()
            )
        XCTAssertNotNil(capability)
        capability = nil

        var lockProbeBodyCount = 0
        XCTAssertThrowsError(
            try fixture.repositoryLock.withLock {
                lockProbeBodyCount += 1
            }
        ) { error in
            guard case JournalRepositoryLockError
                .unavailableAfterIndeterminateRelease = error else {
                return XCTFail("Expected poisoned lock, got \(error)")
            }
        }
        XCTAssertEqual(lockProbeBodyCount, 0)
    }

    func testPreCommitFailuresKeepLeaseUntilIdempotentRetryCommits()
        async throws
    {
        let retryableFaults: [JournalManagedAuthorityCutoverPoint] = [
            .afterCapabilityConsumed,
            .afterWitnessPrepared,
            .afterHighWaterPreparing,
            .afterSQLiteAuthority,
            .afterWitnessCommitted,
        ]
        for fault in retryableFaults {
            let fixture = try await ManagedAuthorityCutoverFixture(
                label: "lease-retry-\(fault.rawValue)"
            )
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()

            do {
                _ = try await coordinator.cutOver(
                    capability: try await issueLeaseBoundCapabilityForTest(
                        evidence: fixture.preflightEvidence(),
                        artifacts: fixture.artifacts(),
                        repositoryLock: fixture.repositoryLock,
                        fixtureRunToken: try fixture.reopenedRunToken()
                    ),
                    failurePoint: fault
                )
                XCTFail("Expected injected pre-commit interruption at \(fault)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedAuthorityCutoverError,
                    .injectedFailure(fault)
                )
            }

            var lockProbeBodyCount = 0
            await XCTAssertThrowsErrorAsync(
                try fixture.repositoryLock.withLock {
                    lockProbeBodyCount += 1
                }
            )
            XCTAssertEqual(lockProbeBodyCount, 0)
            let interruptedAuthority = try await coordinator
                .discoverAuthority()
            XCTAssertNotEqual(
                interruptedAuthority,
                .legacyFileWritable
            )

            let committed = try await coordinator
                .resumeManagedAuthorityCutover()
            XCTAssertEqual(committed.state, .managedCommitted)
            let resumedAuthority = try await coordinator.discoverAuthority()
            XCTAssertEqual(
                resumedAuthority,
                .managedSQLiteWritable
            )
            await XCTAssertThrowsErrorAsync(
                try fixture.repositoryLock.withLock {
                    lockProbeBodyCount += 1
                }
            )
            XCTAssertEqual(lockProbeBodyCount, 0)
        }
    }

    func testWrongCoordinatorRejectsBeforeCapabilityConsumptionOrLeaseAdoption()
        async throws
    {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "wrong-coordinator-before-consume"
        )
        defer { fixture.remove() }
        let wrongFixture = try await ManagedAuthorityCutoverFixture(
            label: "wrong-coordinator-donor"
        )
        defer { wrongFixture.remove() }
        let capability = try await fixture.capability()
        let wrongCoordinator = JournalManagedAuthorityCutoverCoordinator(
            rootID: wrongFixture.rootID,
            databaseURL: fixture.databaseURL,
            highWaterLedger: wrongFixture.highWaterLedger,
            witnessStore: fixture.witnessStore
        )

        await XCTAssertThrowsErrorAsync(
            try await wrongCoordinator.prepare(capability: capability)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .preflightEvidenceMismatch
            )
        }

        let correctCoordinator = fixture.coordinator()
        let preparation = try await correctCoordinator.prepare(
            capability: capability
        )
        let committed = try await correctCoordinator.commitManagedAuthority(
            preparation: preparation
        )
        XCTAssertEqual(committed.state, .managedCommitted)
    }

    func testPendingCoordinatorRejectsSecondCapabilityBeforeConsumptionOrAdoption()
        async throws
    {
        let first = try await ManagedAuthorityCutoverFixture(
            label: "pending-coordinator-first"
        )
        defer { first.remove() }
        let second = try await ManagedAuthorityCutoverFixture(
            label: "pending-coordinator-second"
        )
        defer { second.remove() }
        let firstCoordinator = first.coordinator()
        let firstPreparation = try await firstCoordinator.prepare(
            capability: try await first.capability()
        )
        let secondCapability = try await second.capability()

        await XCTAssertThrowsErrorAsync(
            try await firstCoordinator.prepare(capability: secondCapability)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .invalidTransition
            )
        }

        let secondCoordinator = second.coordinator()
        let secondPreparation = try await secondCoordinator.prepare(
            capability: secondCapability
        )
        let secondCommitted = try await secondCoordinator
            .commitManagedAuthority(preparation: secondPreparation)
        XCTAssertEqual(secondCommitted.state, .managedCommitted)
        let firstCommitted = try await firstCoordinator
            .commitManagedAuthority(preparation: firstPreparation)
        XCTAssertEqual(firstCommitted.state, .managedCommitted)
    }

    func testFailureAfterHighWaterCommittedReleasesOnlyLockPrimitive()
        async throws
    {
        let fixture = try await ManagedAuthorityCutoverFixture(
            label: "lease-after-committed"
        )
        defer { fixture.remove() }
        let coordinator = fixture.coordinator()

        do {
            _ = try await coordinator.cutOver(
                capability: try await issueLeaseBoundCapabilityForTest(
                    evidence: fixture.preflightEvidence(),
                    artifacts: fixture.artifacts(),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                ),
                failurePoint: .afterHighWaterCommitted
            )
            XCTFail("Expected post-commit interruption")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .injectedFailure(.afterHighWaterCommitted)
            )
        }

        let committed = try XCTUnwrap(fixture.highWaterLedger.load())
        XCTAssertEqual(committed.state, .managedCommitted)
        let authority = try await coordinator.discoverAuthority()
        XCTAssertEqual(authority, .managedSQLiteWritable)

        var lockProbeBodyCount = 0
        XCTAssertThrowsError(
            try fixture.repositoryLock.withLock {
                lockProbeBodyCount += 1
            }
        )
        XCTAssertEqual(
            lockProbeBodyCount,
            0,
            "The kernel primitive may be free, but its durable guard must reject the legacy body."
        )
    }
}

private func issueLeaseBoundCapabilityForTest(
    evidence: JournalManagedAuthorityCutoverPreflightEvidence,
    artifacts: JournalManagedAuthorityCutoverArtifactSet,
    repositoryLock: JournalRepositoryLock,
    fixtureRunToken: JournalTaskOwnedFixtureRunToken
) async throws -> JournalManagedAuthorityCutoverCapability {
    _ = repositoryLock
    return try await JournalManagedAuthorityCutoverPreflight
        .issueFixtureCapability(
            for: evidence,
            artifacts: artifacts,
            repositoryLock: repositoryLock,
            fixtureRunToken: fixtureRunToken
        )
}

#if os(macOS)
private func managedAuthorityLockContender(
    lockFileURL: URL,
    attemptedURL: URL,
    enteredURL: URL
) -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
        "-c",
        """
        import fcntl, os, sys
        descriptor = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
        with open(sys.argv[2], "wb") as marker:
            marker.write(b"attempted")
            marker.flush()
            os.fsync(marker.fileno())
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        with open(sys.argv[3], "wb") as marker:
            marker.write(b"entered")
            marker.flush()
            os.fsync(marker.fileno())
        fcntl.flock(descriptor, fcntl.LOCK_UN)
        os.close(descriptor)
        """,
        lockFileURL.path,
        attemptedURL.path,
        enteredURL.path,
    ]
    return process
}

private func waitForManagedAuthorityFile(
    at url: URL,
    timeout: TimeInterval
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: url.path) {
            return true
        }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return FileManager.default.fileExists(atPath: url.path)
}

private func waitForManagedAuthorityProcessExit(
    _ process: Process,
    timeout: TimeInterval
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    return !process.isRunning
}
#endif

private enum ManagedAuthorityStoreDamage: CaseIterable {
    case missing
    case corrupt
}

private struct ManagedAuthorityCutoverFixture {
    let taskOwnedFactory: JournalTaskOwnedFixtureRunFactory
    let runID: UUID
    let ownerRootURL: URL
    let authorityBaseURL: URL
    let runRootURL: URL
    let legacyRootURL: URL
    let recoveryRootURL: URL
    let databaseURL: URL
    let manifestURL: URL
    let parityReportURL: URL
    let backupURL: URL
    let writerLockURL: URL
    let repositoryLock: JournalRepositoryLock
    let rootID: JournalRootID
    let scope: JournalManagedStoreScope
    var manifestDigest: String { Self.sha256(Self.manifestBytes) }
    let lineageDigest = String(repeating: "2", count: 64)
    var parityDigest: String { Self.sha256(Self.parityBytes) }
    var backupDigest: String { Self.sha256(Self.backupBytes) }
    var writerLockDigest: String { Self.sha256(Self.writerLockBytes) }
    let protectedMirror = ManagedAuthorityCutoverMirror()
    let keychainMirror = ManagedAuthorityCutoverMirror()
    let witnessStore = ManagedAuthorityCutoverWitnessStore()
    let highWaterLedger: JournalManagedAuthorityHighWaterLedger

    init(
        label: String,
        bindDurableAuthorityFence: Bool = true
    ) async throws {
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        taskOwnedFactory = factory
        ownerRootURL = factory.taskOwnedIssuerContainerURL
        authorityBaseURL = factory.taskOwnedIssuerRootURL
        let token = try factory.allocateSyntheticRun()
        let layout = token.layout
        runID = layout.runID
        runRootURL = layout.runRootURL
        legacyRootURL = layout.legacyRootURL
        recoveryRootURL = layout.recoveryRootURL
        databaseURL = layout.databaseURL
        manifestURL = layout.manifestURL
        parityReportURL = layout.parityReportURL
        backupURL = layout.backupURL
        try Self.manifestBytes.write(to: manifestURL, options: .atomic)
        try Self.parityBytes.write(to: parityReportURL, options: .atomic)
        try Self.backupBytes.write(to: backupURL, options: .atomic)
        rootID = JournalRootID(
            identityMaterial: "task-owned-cutover-\(label)-\(runID.uuidString)"
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "fixture-store-\(runID.uuidString.lowercased())",
            migrationEpoch: String(repeating: "b", count: 64),
            createdAtMilliseconds: 1
        )
        highWaterLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protectedMirror,
            keychainMirror: keychainMirror
        )
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: scope
        )
        await store.close()
        _ = try highWaterLedger.confirmLegacyAuthority(
            JournalLegacyAuthorityVerification(
                rootID: rootID,
                writerRegistryGenerationDigest: String(repeating: "c", count: 64),
                accountScopeDigest: String(repeating: "d", count: 64),
                rootFingerprint: String(repeating: "e", count: 64),
                minimumWriterBuild: 76,
                writerProtocolVersion: .branchSnapshotV4
            )
        )
        repositoryLock = try JournalRepositoryLock(
            rootURL: legacyRootURL,
            recoveryRootURL: recoveryRootURL,
            authorityHighWaterLedger: bindDurableAuthorityFence
                ? highWaterLedger
                : nil
        )
        writerLockURL = repositoryLock.lockFileURL
    }

    func preflightEvidence(
        ownership: JournalManagedAuthorityCutoverFixtureOwnership = .taskOwnedFixture,
        legacyRootURL: URL? = nil,
        databaseURL: URL? = nil,
        namespaceID: String? = nil,
        writerLockHeld: Bool = true,
        unresolvedWorkCount: Int = 0,
        availableFreeBytes: Int64 = 128 * 1_024 * 1_024,
        cloudEventPublishEnabled: Bool = false,
        cloudEventFetchEnabled: Bool = false
    ) -> JournalManagedAuthorityCutoverPreflightEvidence {
        JournalManagedAuthorityCutoverPreflightEvidence(
            ownership: ownership,
            runID: runID,
            runRootURL: runRootURL,
            legacyRootURL: legacyRootURL ?? self.legacyRootURL,
            databaseURL: databaseURL ?? self.databaseURL,
            rootID: rootID,
            namespaceID: namespaceID ?? scope.namespaceID,
            localStoreID: scope.localStoreID,
            migrationEpochDigest: scope.migrationEpoch,
            manifestDigest: manifestDigest,
            lineageDigest: lineageDigest,
            parityDigest: parityDigest,
            backupDigest: backupDigest,
            writerLockDigest: writerLockDigest,
            writerLockHeld: writerLockHeld,
            unresolvedWorkCount: unresolvedWorkCount,
            requiredFreeBytes: 16 * 1_024 * 1_024,
            availableFreeBytes: availableFreeBytes,
            cloudEventPublishEnabled: cloudEventPublishEnabled,
            cloudEventFetchEnabled: cloudEventFetchEnabled
        )
    }

    func artifacts(
        writerLockURL: URL? = nil
    ) -> JournalManagedAuthorityCutoverArtifactSet {
        JournalManagedAuthorityCutoverArtifactSet(
            manifestURL: manifestURL,
            parityReportURL: parityReportURL,
            backupURL: backupURL,
            writerLockURL: writerLockURL ?? self.writerLockURL
        )
    }

    func capability() async throws -> JournalManagedAuthorityCutoverCapability {
        try await JournalManagedAuthorityCutoverPreflight.issueFixtureCapability(
            for: preflightEvidence(),
            artifacts: artifacts(),
            repositoryLock: repositoryLock,
            fixtureRunToken: try reopenedRunToken()
        )
    }

    func reopenedRunToken() throws -> JournalTaskOwnedFixtureRunToken {
        try taskOwnedFactory.reopen(runID: runID)
    }

    func coordinator() -> JournalManagedAuthorityCutoverCoordinator {
        JournalManagedAuthorityCutoverCoordinator(
            rootID: rootID,
            databaseURL: databaseURL,
            highWaterLedger: highWaterLedger,
            witnessStore: witnessStore
        )
    }

    func authorityMode() async throws -> JournalManagedLocalAuthorityMode {
        let store = try await JournalManagedStore.open(at: databaseURL)
        let mode = try await store.localAuthorityMode()
        await store.close()
        return mode
    }

    func damageStore(_ damage: ManagedAuthorityStoreDamage) async throws {
        switch damage {
        case .missing:
            try FileManager.default.removeItem(at: databaseURL)
        case .corrupt:
            try Data("not-a-sqlite-database".utf8).write(
                to: databaseURL,
                options: .atomic
            )
        }
    }

    func replaceStoreWithMismatchedScope() async throws {
        try FileManager.default.removeItem(at: databaseURL)
        let replacement = try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: String(repeating: "f", count: 64),
                localStoreID: "mismatched-store",
                migrationEpoch: String(repeating: "9", count: 64),
                createdAtMilliseconds: 2
            )
        )
        await replacement.close()
    }

    func remove() {
        taskOwnedFactory.removeTaskOwnedIssuer()
    }

    private static let manifestBytes = Data(
        "task-owned-cutover-manifest-v1".utf8
    )
    private static let parityBytes = Data(
        "task-owned-cutover-parity-v1".utf8
    )
    private static let backupBytes = Data(
        "task-owned-cutover-backup-v1".utf8
    )
    private static let writerLockBytes = Data()

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

private final class ManagedAuthorityCutoverMirror:
    JournalManagedAuthorityMirror,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storage: Data?

    var data: Data? {
        lock.withLock { storage }
    }

    func load() throws -> Data? {
        data
    }

    func persist(_ data: Data) throws {
        lock.withLock { storage = data }
    }

    func seed(_ data: Data?) {
        lock.withLock { storage = data }
    }
}

private final class ManagedAuthorityCutoverWitnessStore:
    JournalManagedAuthorityWitnessStore,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var witness: JournalManagedAuthorityWitness?

    func load() throws -> JournalManagedAuthorityWitness? {
        lock.withLock { witness }
    }

    func persist(_ witness: JournalManagedAuthorityWitness) throws {
        lock.withLock { self.witness = witness }
    }

    func seed(_ witness: JournalManagedAuthorityWitness?) {
        lock.withLock { self.witness = witness }
    }
}

private extension JournalManagedAuthorityDisposition {
    var writableAuthorityCount: Int {
        switch self {
        case .legacyFileWritable, .managedSQLiteWritable:
            return 1
        case .failClosedRecoveryRequired:
            return 0
        }
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
