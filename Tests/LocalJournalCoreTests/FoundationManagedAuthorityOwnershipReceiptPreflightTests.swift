import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthorityOwnershipReceiptPreflightTests:
    XCTestCase
{
    func testLegacyRepositoryLockOverloadAlwaysRequiresFixtureRunToken()
        async throws
    {
        let fixture = try await OwnershipReceiptPreflightFixture(
            label: "legacy-overload"
        )
        defer { fixture.remove() }

        await assertOwnershipPreflightRejected(.fixtureRunTokenRequired) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.evidence(),
                    artifacts: fixture.artifacts(),
                    repositoryLock: fixture.repositoryLock
                )
        }
    }

    func testFactoryTokenMintsOnceAndProvenanceSurvivesWitnessCommit()
        async throws
    {
        let fixture = try await OwnershipReceiptPreflightFixture(
            label: "single-use-provenance"
        )
        defer { fixture.remove() }
        let token = fixture.initialRunToken

        let capability = try await fixture.capability(token: token)
        XCTAssertEqual(
            capability.binding.runID,
            token.layout.runID
        )
        XCTAssertEqual(
            capability.binding.runRootURL,
            token.layout.runRootURL
        )
        XCTAssertEqual(capability.binding.fixtureRunAuthorityDigest.count, 64)
        XCTAssertEqual(capability.binding.databaseIdentityDigest.count, 64)

        await assertOwnershipPreflightRejected(.fixtureRunTokenConsumed) {
            try await fixture.capability(token: token)
        }

        let coordinator = fixture.coordinator()
        let committed = try await coordinator.cutOver(capability: capability)
        XCTAssertEqual(committed.state, .managedCommitted)
        XCTAssertEqual(
            try fixture.witnessStore.load()?.fixtureRunAuthorityDigest,
            capability.binding.fixtureRunAuthorityDigest
        )
        XCTAssertEqual(
            try fixture.witnessStore.load()?.databaseIdentityDigest,
            capability.binding.databaseIdentityDigest
        )
    }

    func testCallerClaimsCannotChangeFactoryFixedLayoutOrOwnership()
        async throws
    {
        let fixture = try await OwnershipReceiptPreflightFixture(
            label: "fixed-layout"
        )
        defer { fixture.remove() }
        let outside = fixture.ownerRootURL.appendingPathComponent(
            "caller-selected-run",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: outside,
            withIntermediateDirectories: false
        )

        await assertOwnershipPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                evidence: fixture.evidence(runRootURL: outside)
            )
        }
        await assertOwnershipPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                evidence: fixture.evidence(
                    legacyRootURL: fixture.runRootURL.appendingPathComponent(
                        "caller-legacy",
                        isDirectory: true
                    )
                )
            )
        }
        await assertOwnershipPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                artifacts: JournalManagedAuthorityCutoverArtifactSet(
                    manifestURL: fixture.ownerRootURL.appendingPathComponent(
                        "caller-manifest.json"
                    ),
                    parityReportURL: fixture.parityReportURL,
                    backupURL: fixture.backupURL,
                    writerLockURL: fixture.writerLockURL
                )
            )
        }
        await assertOwnershipPreflightRejected(.fixtureOwnershipRequired) {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                evidence: fixture.evidence(
                    ownership: .verifiedDisposableCopy
                )
            )
        }
    }

    func testReservedDirectorySwapAcrossAwaitCannotMintCapability()
        async throws
    {
        let fixture = try await OwnershipReceiptPreflightFixture(
            label: "reserved-directory-swap"
        )
        defer { fixture.remove() }

        await assertOwnershipPreflightRejected {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                verificationHook: { checkpoint in
                    guard checkpoint == .beforeStoreValidation else { return }
                    let displaced = fixture.runRootURL.appendingPathComponent(
                        ".displaced-legacy",
                        isDirectory: true
                    )
                    try FileManager.default.moveItem(
                        at: fixture.legacyRootURL,
                        to: displaced
                    )
                    try FileManager.default.createDirectory(
                        at: fixture.legacyRootURL,
                        withIntermediateDirectories: false
                    )
                }
            )
        }
        let mode = try await fixture.authorityMode()
        XCTAssertEqual(mode, .legacyFilePrimary)
    }

    func testFailureImmediatelyAfterWriterLeaseAcquisitionReleasesLockNormally()
        async throws
    {
        let fixture = try await OwnershipReceiptPreflightFixture(
            label: "post-acquire-release"
        )
        defer { fixture.remove() }

        await assertOwnershipPreflightRejected {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                verificationHook: { checkpoint in
                    guard checkpoint
                            == .afterWriterLeaseAcquiredBeforeValidation else {
                        return
                    }
                    let displaced = fixture.runRootURL.appendingPathComponent(
                        ".displaced-control",
                        isDirectory: true
                    )
                    try FileManager.default.moveItem(
                        at: fixture.initialRunToken.layout.controlRootURL,
                        to: displaced
                    )
                    try FileManager.default.createDirectory(
                        at: fixture.initialRunToken.layout.controlRootURL,
                        withIntermediateDirectories: false
                    )
                }
            )
        }

        var bodyCalls = 0
        XCTAssertNoThrow(
            try fixture.repositoryLock.withLock {
                bodyCalls += 1
            }
        )
        XCTAssertEqual(
            bodyCalls,
            1,
            "A recoverable preflight mismatch must release rather than poison the repository lock."
        )
    }

    func testDatabaseInodeReplacementAcrossAwaitCannotMintCapability()
        async throws
    {
        let fixture = try await OwnershipReceiptPreflightFixture(
            label: "database-inode-swap"
        )
        defer { fixture.remove() }
        let replacement = fixture.ownerRootURL.appendingPathComponent(
            "replacement.sqlite"
        )
        try FileManager.default.copyItem(
            at: fixture.databaseURL,
            to: replacement
        )

        await assertOwnershipPreflightRejected {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                verificationHook: { checkpoint in
                    guard checkpoint == .beforeStoreValidation else { return }
                    try FileManager.default.removeItem(at: fixture.databaseURL)
                    try FileManager.default.moveItem(
                        at: replacement,
                        to: fixture.databaseURL
                    )
                }
            )
        }
        let mode = try await fixture.authorityMode()
        XCTAssertEqual(mode, .legacyFilePrimary)
    }

    func testArtifactParentReplacementAcrossAwaitCannotMintCapability()
        async throws
    {
        let fixture = try await OwnershipReceiptPreflightFixture(
            label: "artifact-parent-swap"
        )
        defer { fixture.remove() }

        await assertOwnershipPreflightRejected {
            try await fixture.capability(
                token: try fixture.reopenedRunToken(),
                verificationHook: { checkpoint in
                    guard checkpoint == .beforeStoreValidation else { return }
                    let displaced = fixture.runRootURL.appendingPathComponent(
                        ".displaced-artifacts",
                        isDirectory: true
                    )
                    try FileManager.default.moveItem(
                        at: fixture.artifactsRootURL,
                        to: displaced
                    )
                    try FileManager.default.createDirectory(
                        at: fixture.artifactsRootURL,
                        withIntermediateDirectories: false
                    )
                    try FileManager.default.copyItem(
                        at: displaced.appendingPathComponent("manifest.json"),
                        to: fixture.manifestURL
                    )
                    try FileManager.default.copyItem(
                        at: displaced.appendingPathComponent("parity.json"),
                        to: fixture.parityReportURL
                    )
                    try FileManager.default.copyItem(
                        at: displaced.appendingPathComponent("backup.bin"),
                        to: fixture.backupURL
                    )
                }
            )
        }
        let mode = try await fixture.authorityMode()
        XCTAssertEqual(mode, .legacyFilePrimary)
    }
}

private struct OwnershipReceiptPreflightFixture {
    let taskOwnedFactory: JournalTaskOwnedFixtureRunFactory
    let ownerRootURL: URL
    let authorityBaseURL: URL
    let initialRunToken: JournalTaskOwnedFixtureRunToken
    let runID: UUID
    let runRootURL: URL
    let legacyRootURL: URL
    let recoveryRootURL: URL
    let artifactsRootURL: URL
    let databaseURL: URL
    let manifestURL: URL
    let parityReportURL: URL
    let backupURL: URL
    let writerLockURL: URL
    let repositoryLock: JournalRepositoryLock
    let rootID: JournalRootID
    let scope: JournalManagedStoreScope
    let protectedMirror = OwnershipReceiptAuthorityMirror()
    let keychainMirror = OwnershipReceiptAuthorityMirror()
    let witnessStore = OwnershipReceiptWitnessStore()
    let highWaterLedger: JournalManagedAuthorityHighWaterLedger

    init(label: String) async throws {
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        taskOwnedFactory = factory
        ownerRootURL = factory.taskOwnedIssuerContainerURL
        authorityBaseURL = factory.taskOwnedIssuerRootURL
        initialRunToken = try factory.allocateSyntheticRun()
        let layout = initialRunToken.layout
        runID = layout.runID
        runRootURL = layout.runRootURL
        legacyRootURL = layout.legacyRootURL
        recoveryRootURL = layout.recoveryRootURL
        artifactsRootURL = layout.artifactsRootURL
        databaseURL = layout.databaseURL
        manifestURL = layout.manifestURL
        parityReportURL = layout.parityReportURL
        backupURL = layout.backupURL
        rootID = JournalRootID(
            identityMaterial: "ownership-receipt-\(runID.uuidString)"
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "ownership-receipt-\(runID.uuidString.lowercased())",
            migrationEpoch: String(repeating: "b", count: 64),
            createdAtMilliseconds: 1
        )
        try Self.manifestBytes.write(to: manifestURL, options: .atomic)
        try Self.parityBytes.write(to: parityReportURL, options: .atomic)
        try Self.backupBytes.write(to: backupURL, options: .atomic)
        highWaterLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protectedMirror,
            keychainMirror: keychainMirror
        )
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
            authorityHighWaterLedger: highWaterLedger
        )
        writerLockURL = repositoryLock.lockFileURL
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: scope
        )
        await store.close()
    }

    func reopenedRunToken() throws -> JournalTaskOwnedFixtureRunToken {
        try taskOwnedFactory.reopen(runID: runID)
    }

    func evidence(
        ownership: JournalManagedAuthorityCutoverFixtureOwnership =
            .taskOwnedFixture,
        runRootURL: URL? = nil,
        legacyRootURL: URL? = nil
    ) -> JournalManagedAuthorityCutoverPreflightEvidence {
        JournalManagedAuthorityCutoverPreflightEvidence(
            ownership: ownership,
            runID: runID,
            runRootURL: runRootURL ?? self.runRootURL,
            legacyRootURL: legacyRootURL ?? self.legacyRootURL,
            databaseURL: databaseURL,
            rootID: rootID,
            namespaceID: scope.namespaceID,
            localStoreID: scope.localStoreID,
            migrationEpochDigest: scope.migrationEpoch,
            manifestDigest: Self.sha256(Self.manifestBytes),
            lineageDigest: String(repeating: "f", count: 64),
            parityDigest: Self.sha256(Self.parityBytes),
            backupDigest: Self.sha256(Self.backupBytes),
            writerLockDigest: Self.sha256(Data()),
            writerLockHeld: true,
            unresolvedWorkCount: 0,
            requiredFreeBytes: 1,
            availableFreeBytes: 2,
            cloudEventPublishEnabled: false,
            cloudEventFetchEnabled: false
        )
    }

    func artifacts() -> JournalManagedAuthorityCutoverArtifactSet {
        JournalManagedAuthorityCutoverArtifactSet(
            manifestURL: manifestURL,
            parityReportURL: parityReportURL,
            backupURL: backupURL,
            writerLockURL: writerLockURL
        )
    }

    func capability(
        token: JournalTaskOwnedFixtureRunToken,
        evidence: JournalManagedAuthorityCutoverPreflightEvidence? = nil,
        artifacts: JournalManagedAuthorityCutoverArtifactSet? = nil,
        verificationHook: (
            (JournalManagedAuthorityPreflightCheckpoint) throws -> Void
        )? = nil
    ) async throws -> JournalManagedAuthorityCutoverCapability {
        try await JournalManagedAuthorityCutoverPreflight
            .issueFixtureCapability(
                for: evidence ?? self.evidence(),
                artifacts: artifacts ?? self.artifacts(),
                repositoryLock: repositoryLock,
                fixtureRunToken: token,
                verificationHook: verificationHook
            )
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

    func remove() {
        taskOwnedFactory.removeTaskOwnedIssuer()
    }

    private static let manifestBytes = Data(
        "ownership-receipt-manifest-v1".utf8
    )
    private static let parityBytes = Data(
        "ownership-receipt-parity-v1".utf8
    )
    private static let backupBytes = Data(
        "ownership-receipt-backup-v1".utf8
    )

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

private final class OwnershipReceiptAuthorityMirror:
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

private final class OwnershipReceiptWitnessStore:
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

private func assertOwnershipPreflightRejected(
    _ expected: JournalManagedAuthorityCutoverError? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    operation: () async throws -> JournalManagedAuthorityCutoverCapability
) async {
    do {
        _ = try await operation()
        XCTFail("Expected ownership preflight rejection", file: file, line: line)
    } catch {
        if let expected {
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                expected,
                file: file,
                line: line
            )
        }
    }
}
