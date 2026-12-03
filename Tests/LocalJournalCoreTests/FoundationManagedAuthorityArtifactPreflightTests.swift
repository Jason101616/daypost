import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthorityArtifactPreflightTests: XCTestCase {
    func testCallerEvidenceWithoutArtifactVerifierCannotMintCapability() async throws {
        let fixture = try await ManagedAuthorityArtifactFixture(
            label: "artifact-evidence-required"
        )
        defer { fixture.remove() }

        await assertArtifactPreflightRejected(.artifactEvidenceRequired) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(for: fixture.evidence())
        }
    }

    func testCapabilityHashesExactTaskOwnedArtifactBytesBeforeIssuing() async throws {
        let fixture = try await ManagedAuthorityArtifactFixture(label: "exact-bytes")
        defer { fixture.remove() }

        let capability = try await JournalManagedAuthorityCutoverPreflight
            .issueFixtureCapability(
                for: fixture.evidence(),
                artifacts: fixture.artifacts(),
                repositoryLock: fixture.repositoryLock,
                fixtureRunToken: try fixture.reopenedRunToken()
            )

        XCTAssertEqual(capability.binding.manifestDigest, fixture.manifestDigest)
        XCTAssertEqual(capability.binding.parityDigest, fixture.parityDigest)
        XCTAssertEqual(capability.binding.backupDigest, fixture.backupDigest)
        XCTAssertEqual(capability.binding.writerLockDigest, fixture.writerLockDigest)

        let tamperedFixture = try await ManagedAuthorityArtifactFixture(
            label: "tampered-after-evidence"
        )
        defer { tamperedFixture.remove() }
        try Data("tampered-after-evidence-was-created".utf8).write(
            to: tamperedFixture.manifestURL,
            options: .atomic
        )

        await assertArtifactPreflightRejected(.preflightEvidenceMismatch) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: tamperedFixture.evidence(),
                    artifacts: tamperedFixture.artifacts(),
                    repositoryLock: tamperedFixture.repositoryLock,
                    fixtureRunToken: try tamperedFixture.reopenedRunToken()
                )
        }
        var lockProbeBodyCount = 0
        try tamperedFixture.repositoryLock.withLock {
            lockProbeBodyCount += 1
        }
        XCTAssertEqual(
            lockProbeBodyCount,
            1,
            "Rejected preflight must release its still-owned lease exactly once."
        )
    }

    func testMissingOrTamperedArtifactFailsClosedForEveryRequiredArtifact() async throws {
        for kind in ManagedAuthorityArtifactKind.allCases {
            for damage in ManagedAuthorityArtifactDamage.allCases {
                let fixture = try await ManagedAuthorityArtifactFixture(
                    label: "\(kind)-\(damage)"
                )
                defer { fixture.remove() }

                switch damage {
                case .missing:
                    try FileManager.default.removeItem(at: fixture.url(for: kind))
                case .tampered:
                    try Data("forged-\(kind)".utf8).write(
                        to: fixture.url(for: kind),
                        options: .atomic
                    )
                }

                await assertArtifactPreflightRejected(.preflightEvidenceMismatch) {
                    try await JournalManagedAuthorityCutoverPreflight
                        .issueFixtureCapability(
                            for: fixture.evidence(),
                            artifacts: fixture.artifacts(),
                            repositoryLock: fixture.repositoryLock,
                            fixtureRunToken: try fixture.reopenedRunToken()
                        )
                }
            }
        }
    }

    func testArtifactPathOutsideRunRootAndSymlinkEscapeFailClosed() async throws {
        let fixture = try await ManagedAuthorityArtifactFixture(label: "path-boundary")
        defer { fixture.remove() }

        try fixture.parityBytes.write(to: fixture.outsideURL, options: .atomic)
        await assertArtifactPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.evidence(),
                    artifacts: fixture.artifacts(
                        parityReportURL: fixture.outsideURL
                    ),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        }

        let symlinkURL = fixture.runRootURL.appendingPathComponent(
            "artifacts/parity-symlink.json"
        )
        try FileManager.default.createSymbolicLink(
            at: symlinkURL,
            withDestinationURL: fixture.outsideURL
        )
        await assertArtifactPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.evidence(),
                    artifacts: fixture.artifacts(parityReportURL: symlinkURL),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        }
    }

    func testLegacyRootAndDatabaseSymlinkEscapesFailClosed() async throws {
        let legacyFixture = try await ManagedAuthorityArtifactFixture(
            label: "legacy-root-symlink"
        )
        defer { legacyFixture.remove() }
        let outsideLegacyRoot = legacyFixture.ownerRootURL.appendingPathComponent(
            "outside-legacy",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: outsideLegacyRoot,
            withIntermediateDirectories: false
        )
        let legacySymlink = legacyFixture.runRootURL.appendingPathComponent(
            "legacy-symlink",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: legacySymlink,
            withDestinationURL: outsideLegacyRoot
        )

        await assertArtifactPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: legacyFixture.evidence(legacyRootURL: legacySymlink),
                    artifacts: legacyFixture.artifacts(),
                    repositoryLock: legacyFixture.repositoryLock,
                    fixtureRunToken: try legacyFixture.reopenedRunToken()
                )
        }

        let databaseFixture = try await ManagedAuthorityArtifactFixture(
            label: "database-symlink"
        )
        defer { databaseFixture.remove() }
        let outsideDatabase = databaseFixture.ownerRootURL.appendingPathComponent(
            "outside-journal.sqlite"
        )
        try FileManager.default.moveItem(
            at: databaseFixture.databaseURL,
            to: outsideDatabase
        )
        try FileManager.default.createSymbolicLink(
            at: databaseFixture.databaseURL,
            withDestinationURL: outsideDatabase
        )

        await assertArtifactPreflightRejected(.fixtureOwnershipRequired) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: databaseFixture.evidence(),
                    artifacts: databaseFixture.artifacts(),
                    repositoryLock: databaseFixture.repositoryLock,
                    fixtureRunToken: try databaseFixture.reopenedRunToken()
                )
        }
    }

    func testRunRootSymlinkCannotAnchorArtifactVerifier() async throws {
        let fixture = try await ManagedAuthorityArtifactFixture(
            label: "run-root-symlink"
        )
        defer { fixture.remove() }
        let runRootSymlink = fixture.ownerRootURL.appendingPathComponent(
            "run-root-symlink",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: runRootSymlink,
            withDestinationURL: fixture.runRootURL
        )

        await assertArtifactPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.evidence(
                        runRootURL: runRootSymlink,
                        legacyRootURL: runRootSymlink.appendingPathComponent(
                            "legacy",
                            isDirectory: true
                        ),
                        databaseURL: runRootSymlink.appendingPathComponent(
                            "managed/journal.sqlite"
                        )
                    ),
                    artifacts: JournalManagedAuthorityCutoverArtifactSet(
                        manifestURL: runRootSymlink.appendingPathComponent(
                            "preflight/manifest.json"
                        ),
                        parityReportURL: runRootSymlink.appendingPathComponent(
                            "preflight/parity.json"
                        ),
                        backupURL: runRootSymlink.appendingPathComponent(
                            "preflight/backup.bin"
                        ),
                        writerLockURL: runRootSymlink.appendingPathComponent(
                            "preflight/writer.lock"
                        )
                    ),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        }
    }

    func testArtifactSymlinkAliasAndHardlinkFailClosed() async throws {
        let symlinkFixture = try await ManagedAuthorityArtifactFixture(
            label: "artifact-in-root-symlink"
        )
        defer { symlinkFixture.remove() }
        let manifestSymlink = symlinkFixture.runRootURL.appendingPathComponent(
            "artifacts/manifest-symlink.json"
        )
        try FileManager.default.createSymbolicLink(
            at: manifestSymlink,
            withDestinationURL: symlinkFixture.manifestURL
        )

        await assertArtifactPreflightRejected(.fixtureRunAuthorityMismatch) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: symlinkFixture.evidence(),
                    artifacts: symlinkFixture.artifacts(
                        manifestURL: manifestSymlink
                    ),
                    repositoryLock: symlinkFixture.repositoryLock,
                    fixtureRunToken: try symlinkFixture.reopenedRunToken()
                )
        }

        let hardlinkFixture = try await ManagedAuthorityArtifactFixture(
            label: "artifact-hardlink"
        )
        defer { hardlinkFixture.remove() }
        let outsideHardlink = hardlinkFixture.ownerRootURL.appendingPathComponent(
            "manifest-hardlink.json"
        )
        try FileManager.default.linkItem(
            at: hardlinkFixture.manifestURL,
            to: outsideHardlink
        )

        await assertArtifactPreflightRejected(.fixtureOwnershipRequired) {
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: hardlinkFixture.evidence(),
                    artifacts: hardlinkFixture.artifacts(),
                    repositoryLock: hardlinkFixture.repositoryLock,
                    fixtureRunToken: try hardlinkFixture.reopenedRunToken()
                )
        }
    }
}

private enum ManagedAuthorityArtifactKind: String, CaseIterable {
    case manifest
    case parityReport
    case backup
    case writerLock
}

private enum ManagedAuthorityArtifactDamage: String, CaseIterable {
    case missing
    case tampered
}

private struct ManagedAuthorityArtifactFixture {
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
    let outsideURL: URL
    let rootID: JournalRootID
    let scope: JournalManagedStoreScope
    let protectedMirror = ManagedArtifactAuthorityMirror()
    let keychainMirror = ManagedArtifactAuthorityMirror()
    let highWaterLedger: JournalManagedAuthorityHighWaterLedger

    let manifestBytes = Data("task-owned-manifest-v1".utf8)
    let parityBytes = Data("task-owned-parity-report-v1".utf8)
    let backupBytes = Data("task-owned-backup-v1".utf8)
    let writerLockBytes = Data()

    var manifestDigest: String { sha256(manifestBytes) }
    var parityDigest: String { sha256(parityBytes) }
    var backupDigest: String { sha256(backupBytes) }
    var writerLockDigest: String { sha256(writerLockBytes) }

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
        outsideURL = ownerRootURL.appendingPathComponent("outside-parity.json")
        rootID = JournalRootID(
            identityMaterial: "artifact-preflight-\(label)-\(runID.uuidString)"
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "artifact-fixture-\(runID.uuidString.lowercased())",
            migrationEpoch: String(repeating: "b", count: 64),
            createdAtMilliseconds: 1
        )

        try manifestBytes.write(to: manifestURL, options: .atomic)
        try parityBytes.write(to: parityReportURL, options: .atomic)
        try backupBytes.write(to: backupURL, options: .atomic)
        highWaterLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protectedMirror,
            keychainMirror: keychainMirror
        )
        _ = try highWaterLedger.confirmLegacyAuthority(
            JournalLegacyAuthorityVerification(
                rootID: rootID,
                writerRegistryGenerationDigest: String(repeating: "d", count: 64),
                accountScopeDigest: String(repeating: "e", count: 64),
                rootFingerprint: String(repeating: "f", count: 64),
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

        let store = try await JournalManagedStore.create(at: databaseURL, scope: scope)
        await store.close()
    }

    func reopenedRunToken() throws -> JournalTaskOwnedFixtureRunToken {
        try taskOwnedFactory.reopen(runID: runID)
    }

    func artifacts(
        manifestURL: URL? = nil,
        parityReportURL: URL? = nil,
        backupURL: URL? = nil,
        writerLockURL: URL? = nil
    ) -> JournalManagedAuthorityCutoverArtifactSet {
        JournalManagedAuthorityCutoverArtifactSet(
            manifestURL: manifestURL ?? self.manifestURL,
            parityReportURL: parityReportURL ?? self.parityReportURL,
            backupURL: backupURL ?? self.backupURL,
            writerLockURL: writerLockURL ?? self.writerLockURL
        )
    }

    func evidence(
        runRootURL: URL? = nil,
        legacyRootURL: URL? = nil,
        databaseURL: URL? = nil
    ) -> JournalManagedAuthorityCutoverPreflightEvidence {
        JournalManagedAuthorityCutoverPreflightEvidence(
            ownership: .taskOwnedFixture,
            runID: runID,
            runRootURL: runRootURL ?? self.runRootURL,
            legacyRootURL: legacyRootURL ?? self.legacyRootURL,
            databaseURL: databaseURL ?? self.databaseURL,
            rootID: rootID,
            namespaceID: scope.namespaceID,
            localStoreID: scope.localStoreID,
            migrationEpochDigest: scope.migrationEpoch,
            manifestDigest: manifestDigest,
            lineageDigest: String(repeating: "c", count: 64),
            parityDigest: parityDigest,
            backupDigest: backupDigest,
            writerLockDigest: writerLockDigest,
            writerLockHeld: true,
            unresolvedWorkCount: 0,
            requiredFreeBytes: 16 * 1_024 * 1_024,
            availableFreeBytes: 128 * 1_024 * 1_024,
            cloudEventPublishEnabled: false,
            cloudEventFetchEnabled: false
        )
    }

    func url(for kind: ManagedAuthorityArtifactKind) -> URL {
        switch kind {
        case .manifest: manifestURL
        case .parityReport: parityReportURL
        case .backup: backupURL
        case .writerLock: writerLockURL
        }
    }

    func remove() {
        taskOwnedFactory.removeTaskOwnedIssuer()
    }
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class ManagedArtifactAuthorityMirror:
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

private func assertArtifactPreflightRejected(
    _ expected: JournalManagedAuthorityCutoverError? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    operation: () async throws -> JournalManagedAuthorityCutoverCapability
) async {
    do {
        _ = try await operation()
        XCTFail("Expected artifact preflight rejection", file: file, line: line)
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
