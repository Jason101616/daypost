import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class Phase9ManagedRemoteAuthorityFenceTests: XCTestCase {
    func testBindingRequiresExactProductionPrivateFixedNamespaceAndClosureProofs() throws {
        XCTAssertNoThrow(try makeBinding())

        XCTAssertThrowsError(try makeBinding(containerIdentifier: "wrong.container"))
        XCTAssertThrowsError(try makeBinding(environment: .development))
        XCTAssertThrowsError(try makeBinding(databaseScope: .publicDatabase))
        XCTAssertThrowsError(try makeBinding(zoneName: "WrongZone"))
        XCTAssertThrowsError(try makeBinding(recordName: "WrongRecord"))
        XCTAssertThrowsError(try makeBinding(parityDigest: "not-a-digest"))
        XCTAssertThrowsError(try makeBinding(baselineClosureDigest: ""))
    }

    func testPreparationRequiresExactValidatedLegacyReceiptAndAccountScope() throws {
        let rootID = JournalRootID(identityMaterial: "phase9-preparation")
        let binding = try makeBinding()
        let receipt = try makeReceipt(rootID: rootID)

        let fence = try JournalManagedRemoteAuthorityFence.prepare(
            binding: binding,
            rootID: rootID,
            legacyReceipt: receipt
        )

        XCTAssertEqual(fence.phase, .bindingPrepared)
        XCTAssertEqual(fence.authorityDisposition, .noWriter)
        XCTAssertFalse(fence.legacyWriterMayWrite)

        let otherAccount = try makeBinding(accountScopeDigest: digest("e"))
        XCTAssertThrowsError(
            try JournalManagedRemoteAuthorityFence.prepare(
                binding: otherAccount,
                rootID: rootID,
                legacyReceipt: receipt
            )
        )
    }

    func testSaveCallbacksNeverAcknowledgeAndUnknownOutcomeRequiresRefetch() throws {
        let fixture = try makeFixture(label: "save-outcome")

        let callback = fixture.fence.applying(.saveCallbackSucceeded)
        XCTAssertEqual(callback.fence.phase, .awaitingServerRefetch)
        XCTAssertEqual(callback.action, .requireServerRefetch)

        let unknown = fixture.fence.applying(.saveOutcomeUnknown)
        XCTAssertEqual(unknown.fence.phase, .awaitingServerRefetch)
        XCTAssertEqual(unknown.action, .requireServerRefetch)
        XCTAssertNil(unknown.fence.namespaceAcknowledgementDigest)
    }

    func testOnlyExactServerRefetchedNamespaceCanEnterAcknowledged() throws {
        let fixture = try makeFixture(label: "server-ack")
        let serverDigest = digest("f")

        let acknowledged = fixture.fence.applying(
            .serverRefetchedNamespace(
                binding: fixture.binding,
                serverRecordDigest: serverDigest
            )
        )
        XCTAssertEqual(acknowledged.fence.phase, .namespaceAcknowledged)
        XCTAssertEqual(
            acknowledged.action,
            .persistNamespaceAcknowledged(serverRecordDigest: serverDigest)
        )
        XCTAssertEqual(
            acknowledged.fence.namespaceAcknowledgementDigest,
            serverDigest
        )
        XCTAssertFalse(acknowledged.fence.legacyWriterMayWrite)

        let mismatched = fixture.fence.applying(
            .serverRefetchedNamespace(
                binding: try makeBinding(manifestDigest: digest("0")),
                serverRecordDigest: serverDigest
            )
        )
        XCTAssertEqual(mismatched.fence.phase, .recoveryRequired)
        XCTAssertEqual(mismatched.action, .failClosed(.bindingMismatch))

        let stale = fixture.fence.applying(
            .accountContextChanged(
                accountScopeDigest: fixture.binding.accountScopeDigest,
                accountGeneration: try SyncAccountGeneration(1)
            )
        )
        XCTAssertEqual(stale.action, .failClosed(.staleAccountGeneration))

        let switched = fixture.fence.applying(
            .accountContextChanged(
                accountScopeDigest: digest("1"),
                accountGeneration: try SyncAccountGeneration(3)
            )
        )
        XCTAssertEqual(switched.action, .failClosed(.accountMismatch))
    }

    func testPreAckAbsenceCanUnwindOnlyWithNoManagedEventsAndExactLegacyReceipt() throws {
        let fixture = try makeFixture(label: "unwind")
        let absenceDigest = digest("a")
        let valid = fixture.fence.applying(
            .serverRefetchedAbsence(
                binding: fixture.binding,
                absenceProofDigest: absenceDigest,
                managedCanonicalEventCount: 0,
                legacyReceipt: fixture.receipt
            )
        )
        XCTAssertEqual(valid.fence.phase, .unwoundToExactLegacy)
        XCTAssertEqual(valid.action, .unwindToExactLegacy)
        XCTAssertEqual(valid.fence.authorityDisposition, .exactLegacyWriter)
        XCTAssertTrue(valid.fence.legacyWriterMayWrite)

        let withManagedEvent = fixture.fence.applying(
            .serverRefetchedAbsence(
                binding: fixture.binding,
                absenceProofDigest: absenceDigest,
                managedCanonicalEventCount: 1,
                legacyReceipt: fixture.receipt
            )
        )
        XCTAssertEqual(
            withManagedEvent.action,
            .failClosed(.managedEventsAlreadyExist)
        )

        let otherReceipt = try makeReceipt(
            rootID: fixture.rootID,
            rootFingerprint: digest("1")
        )
        let wrongReceipt = fixture.fence.applying(
            .serverRefetchedAbsence(
                binding: fixture.binding,
                absenceProofDigest: absenceDigest,
                managedCanonicalEventCount: 0,
                legacyReceipt: otherReceipt
            )
        )
        XCTAssertEqual(wrongReceipt.action, .failClosed(.legacyReceiptMismatch))
    }

    func testAckIsMonotonicAndServerAbsenceCanNeverRestoreLegacyWriter() throws {
        let fixture = try makeFixture(label: "post-ack")
        let acked = acknowledge(fixture)

        let afterAbsence = acked.applying(
            .serverRefetchedAbsence(
                binding: fixture.binding,
                absenceProofDigest: digest("a"),
                managedCanonicalEventCount: 0,
                legacyReceipt: fixture.receipt
            )
        )

        XCTAssertEqual(afterAbsence.fence.phase, .recoveryRequired)
        XCTAssertEqual(afterAbsence.action, .failClosed(.authorityIsMonotonic))
        XCTAssertFalse(afterAbsence.fence.legacyWriterMayWrite)
        XCTAssertNotEqual(
            afterAbsence.fence.authorityDisposition,
            .exactLegacyWriter
        )
    }

    func testLocalManagedCommitRequiresAckAndPrecedesWitnessRelease() throws {
        let fixture = try makeFixture(label: "ordering")
        let commitDigest = digest("2")
        let witnessDigest = digest("3")

        let prematureLocal = fixture.fence.applying(
            .localSQLiteManagedCommitted(
                binding: fixture.binding,
                commitDigest: commitDigest
            )
        )
        XCTAssertEqual(
            prematureLocal.action,
            .failClosed(.namespaceNotAcknowledged)
        )

        let acked = acknowledge(fixture)
        let prematureWitness = acked.applying(
            .externalWitnessReleaseRequested(
                binding: fixture.binding,
                localCommitDigest: commitDigest,
                witnessDigest: witnessDigest,
                highWaterState: .managedCommitted
            )
        )
        XCTAssertEqual(
            prematureWitness.action,
            .failClosed(.localManagedCommitMissing)
        )

        let committed = acked.applying(
            .localSQLiteManagedCommitted(
                binding: fixture.binding,
                commitDigest: commitDigest
            )
        )
        XCTAssertEqual(committed.fence.phase, .localManagedCommitted)
        XCTAssertEqual(committed.fence.authorityDisposition, .managedSQLite)

        let released = committed.fence.applying(
            .externalWitnessReleaseRequested(
                binding: fixture.binding,
                localCommitDigest: commitDigest,
                witnessDigest: witnessDigest,
                highWaterState: .managedCommitted
            )
        )
        XCTAssertEqual(released.fence.phase, .externalWitnessReleased)
        XCTAssertEqual(
            released.action,
            .persistExternalWitnessAndRelease(witnessDigest: witnessDigest)
        )
        XCTAssertEqual(released.fence.authorityDisposition, .managedSQLite)
        XCTAssertFalse(released.fence.legacyWriterMayWrite)
    }

    func testPauseKeepsSQLiteAuthorityAndNeverReenablesOldWriter() throws {
        let fixture = try makeFixture(label: "pause")
        let committed = acknowledge(fixture).applying(
            .localSQLiteManagedCommitted(
                binding: fixture.binding,
                commitDigest: digest("2")
            )
        ).fence

        let paused = committed.applying(.pauseFetchAndPublish)

        XCTAssertEqual(paused.fence.phase, .syncPausedAfterLocalCommit)
        XCTAssertEqual(paused.action, .pauseRemoteKeepSQLiteAuthority)
        XCTAssertEqual(paused.fence.authorityDisposition, .managedSQLite)
        XCTAssertFalse(paused.fence.legacyWriterMayWrite)
    }

    func testMismatchCorruptionAndSnapshotTamperingFailClosed() throws {
        let fixture = try makeFixture(label: "corrupt")
        let corruptObservation = fixture.fence.applying(.corruptEvidence)
        XCTAssertEqual(
            corruptObservation.action,
            .failClosed(.corruptEvidence)
        )
        XCTAssertFalse(corruptObservation.fence.legacyWriterMayWrite)

        let encoded = try acknowledge(fixture).encodedSnapshot()
        XCTAssertEqual(
            JournalManagedRemoteAuthorityFence.recover(from: encoded),
            .recovered(acknowledge(fixture))
        )

        var tampered = encoded
        tampered[tampered.index(before: tampered.endIndex)] ^= 0x01
        XCTAssertEqual(
            JournalManagedRemoteAuthorityFence.recover(from: tampered),
            .failClosed(.corruptEvidence)
        )
    }

    func testDiagnosticsAndSourceRemainContentFreeAndCoreOnly() throws {
        let fixture = try makeFixture(label: "diagnostics")
        let diagnostic = fixture.fence.diagnosticSummary
        XCTAssertEqual(diagnostic, "remote-authority-fence:binding-prepared")
        XCTAssertFalse(diagnostic.contains(fixture.binding.accountScopeDigest))
        XCTAssertFalse(diagnostic.contains(fixture.binding.containerIdentifier))
        XCTAssertFalse(diagnostic.contains(fixture.receipt.rootIdentityDigest))

        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(
                "Sources/LocalJournalCoreInternalSupport/"
                    + "JournalManagedRemoteAuthorityFence.swift"
            )
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        for forbidden in [
            "import CloudKit",
            "CKContainer",
            "AppModel",
            "FileJournalRepository",
        ] {
            XCTAssertFalse(source.contains(forbidden), "forbidden: \(forbidden)")
        }
    }

    func testRemoteRefetchACKPersistsBeforeLocalCutoverAndWriterLockRelease()
        async throws
    {
        let fixture = try await Phase9RemoteCutoverFixture(
            label: "ordered-remote-cutover"
        )
        defer { fixture.remove() }
        let recorder = Phase9RemoteCutoverRecorder()
        let fenceStore = Phase9RemoteFenceStore(
            initialFence: fixture.remoteFence,
            recorder: recorder
        )
        let writerLock = Phase9RemoteWriterLock(
            expectedDigest: fixture.writerLockDigest,
            recorder: recorder
        )
        let composition = JournalManagedRemoteAuthorityCutoverComposition(
            localCoordinator: fixture.localCoordinator(),
            fenceStore: fenceStore,
            writerLock: writerLock
        )
        let localCapability = try await fixture.localCapability()

        do {
            _ = try await composition.cutOver(
                remoteObservation: .saveCallbackSucceeded,
                localCapability: localCapability
            )
            XCTFail("A save callback must not authorize local cutover.")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedRemoteAuthorityCutoverCompositionError,
                .serverRefetchRequired
            )
        }
        XCTAssertEqual(
            try fenceStore.loadFence()?.phase,
            .awaitingServerRefetch
        )
        let legacyMode = try await fixture.localAuthorityMode()
        XCTAssertEqual(legacyMode, .legacyFilePrimary)
        XCTAssertFalse(writerLock.wasReleased)

        let report = try await composition.cutOver(
            remoteObservation: .serverRefetchedNamespace(
                binding: fixture.remoteBinding,
                serverRecordDigest: digest("f")
            ),
            localCapability: localCapability
        )

        XCTAssertEqual(report.remoteFence.phase, .externalWitnessReleased)
        XCTAssertEqual(report.highWater.state, .managedCommitted)
        XCTAssertEqual(report.localAuthority, .managedSQLiteWritable)
        let managedMode = try await fixture.localAuthorityMode()
        XCTAssertEqual(managedMode, .managedLocalPrimary)
        XCTAssertTrue(writerLock.wasReleased)
        XCTAssertEqual(
            recorder.snapshot(),
            [
                "fence:awaiting-server-refetch",
                "fence:namespace-acknowledged",
                "fence:local-managed-committed",
                "fence:external-witness-released",
                "writer-lock:released",
            ]
        )
    }

    func testPersistedNamespaceACKCanResumeCutoverAfterRestart() async throws {
        let fixture = try await Phase9RemoteCutoverFixture(
            label: "resume-after-ack"
        )
        defer { fixture.remove() }
        let recorder = Phase9RemoteCutoverRecorder()
        let acknowledged = fixture.remoteFence.applying(
            .serverRefetchedNamespace(
                binding: fixture.remoteBinding,
                serverRecordDigest: digest("f")
            )
        ).fence
        let fenceStore = Phase9RemoteFenceStore(
            initialFence: acknowledged,
            recorder: recorder
        )
        let writerLock = Phase9RemoteWriterLock(
            expectedDigest: fixture.writerLockDigest,
            recorder: recorder
        )
        let restartedComposition =
            JournalManagedRemoteAuthorityCutoverComposition(
                localCoordinator: fixture.localCoordinator(),
                fenceStore: fenceStore,
                writerLock: writerLock
            )

        let report = try await restartedComposition.cutOver(
            remoteObservation: .serverRefetchedNamespace(
                binding: fixture.remoteBinding,
                serverRecordDigest: digest("f")
            ),
            localCapability: try await fixture.localCapability()
        )

        XCTAssertEqual(report.remoteFence.phase, .externalWitnessReleased)
        XCTAssertEqual(report.highWater.state, .managedCommitted)
        XCTAssertTrue(writerLock.wasReleased)
        XCTAssertEqual(
            recorder.snapshot(),
            [
                "fence:local-managed-committed",
                "fence:external-witness-released",
                "writer-lock:released",
            ]
        )
    }
}

private extension Phase9ManagedRemoteAuthorityFenceTests {
    struct Fixture {
        let rootID: JournalRootID
        let binding: JournalManagedRemoteAuthorityBinding
        let receipt: JournalLegacyAuthorityReceipt
        let fence: JournalManagedRemoteAuthorityFence
    }

    func digest(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    func makeBinding(
        containerIdentifier: String =
            JournalManagedRemoteAuthorityBinding.productionContainerIdentifier,
        environment: JournalManagedRemoteAuthorityEnvironment = .production,
        databaseScope: JournalManagedRemoteAuthorityDatabaseScope =
            .privateDatabase,
        zoneName: String =
            JournalManagedRemoteAuthorityBinding.fixedZoneName,
        recordName: String =
            JournalManagedRemoteAuthorityBinding.fixedNamespaceRecordName,
        accountScopeDigest: String? = nil,
        manifestDigest: String? = nil,
        parityDigest: String? = nil,
        baselineClosureDigest: String? = nil
    ) throws -> JournalManagedRemoteAuthorityBinding {
        try JournalManagedRemoteAuthorityBinding(
            containerIdentifier: containerIdentifier,
            environment: environment,
            databaseScope: databaseScope,
            zoneName: zoneName,
            recordName: recordName,
            accountScopeDigest: accountScopeDigest ?? digest("d"),
            accountGeneration: try SyncAccountGeneration(2),
            namespaceDigest: digest("a"),
            manifestDigest: manifestDigest ?? digest("b"),
            lineageDigest: digest("c"),
            parityDigest: parityDigest ?? digest("d"),
            baselineClosureDigest: baselineClosureDigest ?? digest("e")
        )
    }

    func makeReceipt(
        rootID: JournalRootID,
        accountScopeDigest: String? = nil,
        rootFingerprint: String? = nil
    ) throws -> JournalLegacyAuthorityReceipt {
        try JournalLegacyAuthorityReceipt.issue(
            from: JournalLegacyAuthorityVerification(
                rootID: rootID,
                writerRegistryGenerationDigest: digest("c"),
                accountScopeDigest: accountScopeDigest ?? digest("d"),
                rootFingerprint: rootFingerprint ?? digest("e"),
                minimumWriterBuild: 76,
                writerProtocolVersion: .branchSnapshotV4
            )
        )
    }

    func makeFixture(label: String) throws -> Fixture {
        let rootID = JournalRootID(identityMaterial: "phase9-\(label)")
        let binding = try makeBinding()
        let receipt = try makeReceipt(rootID: rootID)
        return Fixture(
            rootID: rootID,
            binding: binding,
            receipt: receipt,
            fence: try JournalManagedRemoteAuthorityFence.prepare(
                binding: binding,
                rootID: rootID,
                legacyReceipt: receipt
            )
        )
    }

    func acknowledge(_ fixture: Fixture) -> JournalManagedRemoteAuthorityFence {
        fixture.fence.applying(
            .serverRefetchedNamespace(
                binding: fixture.binding,
                serverRecordDigest: digest("f")
            )
        ).fence
    }
}

private struct Phase9RemoteCutoverFixture {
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
    let storeScope: JournalManagedStoreScope
    let remoteBinding: JournalManagedRemoteAuthorityBinding
    let remoteFence: JournalManagedRemoteAuthorityFence
    let highWaterLedger: JournalManagedAuthorityHighWaterLedger
    let witnessStore = Phase9RemoteAuthorityWitnessStore()
    let protectedMirror = Phase9RemoteAuthorityMirror()
    let keychainMirror = Phase9RemoteAuthorityMirror()
    var manifestDigest: String { Self.sha256(Self.manifestBytes) }
    let lineageDigest = String(repeating: "2", count: 64)
    var parityDigest: String { Self.sha256(Self.parityBytes) }
    var backupDigest: String { Self.sha256(Self.backupBytes) }
    var writerLockDigest: String { Self.sha256(Self.writerLockBytes) }

    init(label: String) async throws {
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
            identityMaterial: "phase9-task-owned-\(label)-\(runID.uuidString)"
        )
        storeScope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "phase9-store-\(runID.uuidString.lowercased())",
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
            scope: storeScope
        )
        await store.close()
        let receipt = try highWaterLedger.confirmLegacyAuthority(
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
            authorityHighWaterLedger: highWaterLedger
        )
        writerLockURL = repositoryLock.lockFileURL
        remoteBinding = try JournalManagedRemoteAuthorityBinding(
            containerIdentifier:
                JournalManagedRemoteAuthorityBinding
                    .productionContainerIdentifier,
            environment: .production,
            databaseScope: .privateDatabase,
            zoneName: JournalManagedRemoteAuthorityBinding.fixedZoneName,
            recordName:
                JournalManagedRemoteAuthorityBinding.fixedNamespaceRecordName,
            accountScopeDigest: String(repeating: "d", count: 64),
            accountGeneration: try SyncAccountGeneration(2),
            namespaceDigest: storeScope.namespaceID,
            manifestDigest: Self.sha256(Self.manifestBytes),
            lineageDigest: lineageDigest,
            parityDigest: Self.sha256(Self.parityBytes),
            baselineClosureDigest: String(repeating: "6", count: 64)
        )
        remoteFence = try JournalManagedRemoteAuthorityFence.prepare(
            binding: remoteBinding,
            rootID: rootID,
            legacyReceipt: receipt
        )
    }

    func localCapability() async throws
        -> JournalManagedAuthorityCutoverCapability
    {
        try await JournalManagedAuthorityCutoverPreflight
            .issueFixtureCapability(
                for: JournalManagedAuthorityCutoverPreflightEvidence(
                    ownership: .taskOwnedFixture,
                    runID: runID,
                    runRootURL: runRootURL,
                    legacyRootURL: legacyRootURL,
                    databaseURL: databaseURL,
                    rootID: rootID,
                    namespaceID: storeScope.namespaceID,
                    localStoreID: storeScope.localStoreID,
                    migrationEpochDigest: storeScope.migrationEpoch,
                    manifestDigest: manifestDigest,
                    lineageDigest: lineageDigest,
                    parityDigest: parityDigest,
                    backupDigest: backupDigest,
                    writerLockDigest: writerLockDigest,
                    writerLockHeld: true,
                    unresolvedWorkCount: 0,
                    requiredFreeBytes: 1,
                    availableFreeBytes: 128 * 1_024 * 1_024,
                    cloudEventPublishEnabled: false,
                    cloudEventFetchEnabled: false
                ),
                artifacts: JournalManagedAuthorityCutoverArtifactSet(
                    manifestURL: manifestURL,
                    parityReportURL: parityReportURL,
                    backupURL: backupURL,
                    writerLockURL: writerLockURL
                ),
                repositoryLock: repositoryLock,
                fixtureRunToken: try reopenedRunToken()
            )
    }

    func reopenedRunToken() throws -> JournalTaskOwnedFixtureRunToken {
        try taskOwnedFactory.reopen(runID: runID)
    }

    func localCoordinator() -> JournalManagedAuthorityCutoverCoordinator {
        JournalManagedAuthorityCutoverCoordinator(
            rootID: rootID,
            databaseURL: databaseURL,
            highWaterLedger: highWaterLedger,
            witnessStore: witnessStore
        )
    }

    func localAuthorityMode() async throws -> JournalManagedLocalAuthorityMode {
        let store = try await JournalManagedStore.open(at: databaseURL)
        let mode = try await store.localAuthorityMode()
        await store.close()
        return mode
    }

    func remove() {
        taskOwnedFactory.removeTaskOwnedIssuer()
    }

    private static let manifestBytes = Data(
        "task-owned-phase9-manifest-v1".utf8
    )
    private static let parityBytes = Data(
        "task-owned-phase9-parity-v1".utf8
    )
    private static let backupBytes = Data(
        "task-owned-phase9-backup-v1".utf8
    )
    private static let writerLockBytes = Data()

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

private final class Phase9RemoteCutoverRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ value: String) {
        lock.withLock { events.append(value) }
    }

    func snapshot() -> [String] {
        lock.withLock { events }
    }
}

private final class Phase9RemoteFenceStore:
    JournalManagedRemoteAuthorityFenceStore,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var data: Data?
    private let recorder: Phase9RemoteCutoverRecorder

    init(
        initialFence: JournalManagedRemoteAuthorityFence,
        recorder: Phase9RemoteCutoverRecorder
    ) {
        data = try! initialFence.encodedSnapshot()
        self.recorder = recorder
    }

    func load() throws -> Data? {
        lock.withLock { data }
    }

    func persist(_ data: Data) throws {
        let phase: JournalManagedRemoteAuthorityFencePhase
        switch JournalManagedRemoteAuthorityFence.recover(from: data) {
        case .recovered(let fence):
            phase = fence.phase
        case .failClosed:
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .fencePersistenceFailed
        }
        lock.withLock { self.data = data }
        recorder.append("fence:\(phase.rawValue)")
    }

    func loadFence() throws -> JournalManagedRemoteAuthorityFence? {
        guard let data = try load() else { return nil }
        switch JournalManagedRemoteAuthorityFence.recover(from: data) {
        case .recovered(let fence):
            return fence
        case .failClosed:
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .corruptFence
        }
    }
}

private final class Phase9RemoteWriterLock:
    JournalManagedRemoteWriterLock,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var released = false
    private let expectedDigest: String
    private let recorder: Phase9RemoteCutoverRecorder

    init(
        expectedDigest: String,
        recorder: Phase9RemoteCutoverRecorder
    ) {
        self.expectedDigest = expectedDigest
        self.recorder = recorder
    }

    var wasReleased: Bool {
        lock.withLock { released }
    }

    func release(expectedDigest: String) throws {
        guard expectedDigest == self.expectedDigest else {
            throw JournalManagedRemoteAuthorityCutoverCompositionError
                .writerLockMismatch
        }
        lock.withLock { released = true }
        recorder.append("writer-lock:released")
    }
}

private final class Phase9RemoteAuthorityMirror:
    JournalManagedAuthorityMirror,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var data: Data?

    func load() throws -> Data? {
        lock.withLock { data }
    }

    func persist(_ data: Data) throws {
        lock.withLock { self.data = data }
    }
}

private final class Phase9RemoteAuthorityWitnessStore:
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
}
