import CryptoKit
import Darwin
import Foundation
import LocalJournalCore

enum JournalTaskOwnedFixtureRunAuthorityError: Error, Equatable, Sendable {
    case invalidAuthorityBase
    case allocationFailed
    case unsafeAuthorityArtifact
    case registryMissing
    case registryMismatch
    case receiptMismatch
    case layoutIdentityChanged
    case tokenConsumed
    case runAlreadyConsumed
}

struct JournalTaskOwnedFixtureRunLayout: Equatable, Sendable {
    let runID: UUID
    let runRootURL: URL
    let controlRootURL: URL
    let legacyRootURL: URL
    let managedRootURL: URL
    let recoveryRootURL: URL
    let incidentRecoveryRootURL: URL
    let artifactsRootURL: URL
    let databaseURL: URL
    let repositoryLockURL: URL
    let manifestURL: URL
    let parityReportURL: URL
    let backupURL: URL
    let allocationReceiptURL: URL
    let registryURL: URL

    var reservedDirectories: [URL] {
        [
            controlRootURL,
            legacyRootURL,
            managedRootURL,
            recoveryRootURL,
            artifactsRootURL,
        ]
    }
}

/// A process-local, single-use proof that an exact fixture run was allocated
/// by the authority factory. It is deliberately neither Codable nor public API
/// input; a later cutover slice consumes it instead of caller-claimed paths.
final class JournalTaskOwnedFixtureRunToken: @unchecked Sendable {
    let layout: JournalTaskOwnedFixtureRunLayout

    private let stateLock = NSLock()
    private var consumed = false
    private let snapshot: JournalTaskOwnedFixtureRunAuthoritySnapshot

    fileprivate init(
        layout: JournalTaskOwnedFixtureRunLayout,
        snapshot: JournalTaskOwnedFixtureRunAuthoritySnapshot
    ) {
        self.layout = layout
        self.snapshot = snapshot
    }

    func consumeForPreflight() throws
        -> JournalTaskOwnedFixtureRunVerification
    {
        try stateLock.withLock {
            guard !consumed else {
                throw JournalTaskOwnedFixtureRunAuthorityError.tokenConsumed
            }
            let consumedSnapshot = try snapshot.consumeTerminalGeneration()
            consumed = true
            return JournalTaskOwnedFixtureRunVerification(
                layout: layout,
                snapshot: consumedSnapshot
            )
        }
    }
}

struct JournalTaskOwnedFixtureRunVerification: @unchecked Sendable {
    let layout: JournalTaskOwnedFixtureRunLayout
    private let snapshot: JournalTaskOwnedFixtureRunAuthoritySnapshot

    fileprivate init(
        layout: JournalTaskOwnedFixtureRunLayout,
        snapshot: JournalTaskOwnedFixtureRunAuthoritySnapshot
    ) {
        self.layout = layout
        self.snapshot = snapshot
    }

    func revalidate() throws {
        try snapshot.revalidate()
    }

    func fixtureRunAuthorityDigest() throws -> String {
        try snapshot.fixtureRunAuthorityDigest()
    }

    var migrationManifestArtifactsRootURL: URL {
        layout.artifactsRootURL
    }

    var migrationManifestURL: URL {
        layout.manifestURL
    }

    func requireAuthenticatedRecoveryDirectory(
        descriptor: Int32
    ) throws {
        try snapshot.requireAuthenticatedRecoveryDirectory(
            descriptor: descriptor
        )
    }
}

/// A process-retained issuer for task-owned fixture runs. The only successful
/// constructor creates a fresh private root itself; no existing caller path is
/// adopted. Its HMAC secret intentionally has no path-based recovery API.
final class JournalTaskOwnedFixtureRunFactory: @unchecked Sendable {
    private static let layoutVersion = 3
    private static let activeRegistryGeneration = 1

    let taskOwnedIssuerContainerURL: URL
    let taskOwnedIssuerRootURL: URL
    private let authorityBaseURL: URL
    private let issuerParentURL: URL
    private let runsRootURL: URL
    private let registryRootURL: URL
    private let incidentRecoveryBaseURL: URL
    private let issuerParentIdentity: JournalTaskOwnedFixtureFileIdentity
    private let authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity
    private let runsRootIdentity: JournalTaskOwnedFixtureFileIdentity
    private let registryRootIdentity: JournalTaskOwnedFixtureFileIdentity
    private let incidentRecoveryBaseIdentity:
        JournalTaskOwnedFixtureFileIdentity
    private let authenticationKey: SymmetricKey
    private let runIDGenerator: @Sendable () -> UUID
    private let afterIncidentRecoveryRootCreatedForTesting:
        (@Sendable (URL) throws -> Void)?
    private let processLock = NSRecursiveLock()
    private let lifecycleTracker =
        JournalTaskOwnedFixtureRunLifecycleTracker()

    init(authorityBaseURL: URL) throws {
        _ = authorityBaseURL
        throw JournalTaskOwnedFixtureRunAuthorityError.invalidAuthorityBase
    }

    private init(
        taskOwnedIssuerContainerURL: URL,
        taskOwnedIssuerRootURL: URL,
        authenticationKey: SymmetricKey,
        runIDGenerator: @escaping @Sendable () -> UUID,
        afterIncidentRecoveryRootCreatedForTesting:
            (@Sendable (URL) throws -> Void)?
    ) throws {
        self.taskOwnedIssuerContainerURL =
            taskOwnedIssuerContainerURL.standardizedFileURL
        self.taskOwnedIssuerRootURL =
            taskOwnedIssuerRootURL.standardizedFileURL
        authorityBaseURL = self.taskOwnedIssuerRootURL
        issuerParentURL = self.taskOwnedIssuerContainerURL
        self.authenticationKey = authenticationKey
        self.runIDGenerator = runIDGenerator
        self.afterIncidentRecoveryRootCreatedForTesting =
            afterIncidentRecoveryRootCreatedForTesting
        issuerParentIdentity = try Self.requirePrivateDirectory(
            at: issuerParentURL
        )
        authorityBaseIdentity = try Self.requirePrivateDirectory(
            at: authorityBaseURL
        )
        runsRootURL = authorityBaseURL.appendingPathComponent(
            "runs-v1",
            isDirectory: true
        )
        registryRootURL = authorityBaseURL.appendingPathComponent(
            "registry-v1",
            isDirectory: true
        )
        incidentRecoveryBaseURL = authorityBaseURL.appendingPathComponent(
            "incident-recovery-v1",
            isDirectory: true
        )
        try Self.createPrivateDirectory(at: runsRootURL)
        try Self.createPrivateDirectory(at: registryRootURL)
        try Self.createPrivateDirectory(at: incidentRecoveryBaseURL)
        try Self.synchronizeDirectory(at: authorityBaseURL)
        runsRootIdentity = try Self.requirePrivateDirectory(at: runsRootURL)
        registryRootIdentity = try Self.requirePrivateDirectory(
            at: registryRootURL
        )
        incidentRecoveryBaseIdentity = try Self.requirePrivateDirectory(
            at: incidentRecoveryBaseURL
        )
    }

    static func makeFreshTaskOwnedIssuer(
        runIDGenerator: @escaping @Sendable () -> UUID = { UUID() },
        afterIncidentRecoveryRootCreatedForTesting:
            (@Sendable (URL) throws -> Void)? = nil
    ) throws -> Self {
        let container = try makeFreshPrivateTemporaryDirectory()
        let issuerRoot = container.appendingPathComponent(
            "issuer-v3",
            isDirectory: true
        )
        do {
            try createPrivateDirectory(at: issuerRoot)
            return try Self(
                taskOwnedIssuerContainerURL: container,
                taskOwnedIssuerRootURL: issuerRoot,
                authenticationKey: SymmetricKey(size: .bits256),
                runIDGenerator: runIDGenerator,
                afterIncidentRecoveryRootCreatedForTesting:
                    afterIncidentRecoveryRootCreatedForTesting
            )
        } catch {
            try? FileManager.default.removeItem(at: container)
            throw error
        }
    }

    func removeTaskOwnedIssuer() {
        processLock.withLock {
            guard (try? Self.requirePrivateDirectory(
                at: issuerParentURL
            )) == issuerParentIdentity else {
                return
            }
            try? FileManager.default.removeItem(
                at: taskOwnedIssuerContainerURL
            )
        }
    }

    func allocateSyntheticRun() throws -> JournalTaskOwnedFixtureRunToken {
        try processLock.withLock {
            try validateAuthorityBase()
            let runsFD = try Self.openExactPrivateDirectory(
                at: runsRootURL,
                expectedIdentity: runsRootIdentity
            )
            defer { _ = Darwin.close(runsFD) }
            let registryFD = try Self.openExactPrivateDirectory(
                at: registryRootURL,
                expectedIdentity: registryRootIdentity
            )
            defer { _ = Darwin.close(registryFD) }
            let incidentBaseFD = try Self.openExactPrivateDirectory(
                at: incidentRecoveryBaseURL,
                expectedIdentity: incidentRecoveryBaseIdentity
            )
            defer { _ = Darwin.close(incidentBaseFD) }
            for _ in 0..<32 {
                let runID = runIDGenerator()
                let layout = makeLayout(runID: runID)
                let runName = layout.runRootURL.lastPathComponent
                let registryName = layout.registryURL.lastPathComponent
                var runFD: Int32 = -1
                var incidentFD: Int32 = -1
                do {
                    let creationResult = runName.withCString {
                        Darwin.mkdirat(runsFD, $0, 0o700)
                    }
                    if creationResult != 0 {
                        if errno == EEXIST { continue }
                        throw JournalTaskOwnedFixtureRunAuthorityError
                            .allocationFailed
                    }
                    runFD = try Self.openOwnedDirectory(
                        parent: runsFD,
                        name: runName
                    )
                    _ = try Self.requirePrivateDirectory(
                        descriptor: runFD
                    )
                    for directory in layout.reservedDirectories {
                        let name = directory.lastPathComponent
                        let descriptor = try Self.createOwnedDirectory(
                            parent: runFD,
                            name: name
                        )
                        _ = try Self.requirePrivateDirectory(
                            descriptor: descriptor
                        )
                        _ = Darwin.close(descriptor)
                    }
                    guard runName.withCString({
                        Darwin.mkdirat(incidentBaseFD, $0, 0o700)
                    }) == 0 else {
                        throw JournalTaskOwnedFixtureRunAuthorityError
                            .allocationFailed
                    }
                    incidentFD = try Self.openOwnedDirectory(
                        parent: incidentBaseFD,
                        name: runName
                    )
                    _ = try Self.requirePrivateDirectory(
                        descriptor: incidentFD
                    )
                    try afterIncidentRecoveryRootCreatedForTesting?(
                        layout.incidentRecoveryRootURL
                    )
                    try Self.synchronizeDirectory(at: incidentRecoveryBaseURL)
                    let identities = try observedIdentities(for: layout)
                    let receipt = try AllocationReceipt.issue(
                        layoutVersion: Self.layoutVersion,
                        runID: runID,
                        authorityBaseIdentity: authorityBaseIdentity,
                        incidentRecoveryBaseIdentity:
                            incidentRecoveryBaseIdentity,
                        incidentRecoveryRootIdentity:
                            identities.incidentRecovery,
                        identities: identities,
                        authenticationKey: authenticationKey
                    )
                    let receiptBytes = try Self.encode(receipt)
                    let controlFD = try Self.openExactOwnedDirectory(
                        parent: runFD,
                        name: "control",
                        expectedIdentity: identities.control
                    )
                    defer { _ = Darwin.close(controlFD) }
                    try Self.writeExclusive(
                        receiptBytes,
                        parent: controlFD,
                        name: layout.allocationReceiptURL.lastPathComponent
                    )
                    let registry = try RegistryRecord.issue(
                        layoutVersion: Self.layoutVersion,
                        registryGeneration: Self.activeRegistryGeneration,
                        lifecycleState: .active,
                        runID: runID,
                        issuerOwnerUID: authorityBaseIdentity.ownerUID,
                        issuerMode: authorityBaseIdentity.permissionMode,
                        issuerParentIdentity: issuerParentIdentity,
                        authorityBaseIdentity: authorityBaseIdentity,
                        runsRootIdentity: runsRootIdentity,
                        registryRootIdentity: registryRootIdentity,
                        incidentRecoveryBaseIdentity:
                            incidentRecoveryBaseIdentity,
                        incidentRecoveryRootIdentity:
                            identities.incidentRecovery,
                        runRootIdentity: identities.runRoot,
                        receiptDigest: receipt.selfDigest,
                        authenticationKey: authenticationKey
                    )
                    try Self.writeExclusive(
                        Self.encode(registry),
                        parent: registryFD,
                        name: registryName
                    )
                    try Self.synchronizeDirectory(at: layout.controlRootURL)
                    try Self.synchronizeDirectory(at: registryRootURL)
                    try Self.synchronizeDirectory(at: runsRootURL)
                    try Self.synchronizeDirectory(at: incidentRecoveryBaseURL)
                    let token = try reopenLocked(runID: runID)
                    _ = Darwin.close(runFD)
                    runFD = -1
                    _ = Darwin.close(incidentFD)
                    incidentFD = -1
                    return token
                } catch {
                    if runFD >= 0 {
                        _ = Darwin.close(runFD)
                        runFD = -1
                    }
                    if incidentFD >= 0 {
                        _ = Darwin.close(incidentFD)
                        incidentFD = -1
                    }
                    _ = Darwin.fsync(runsFD)
                    _ = Darwin.fsync(incidentBaseFD)
                    _ = Darwin.fsync(registryFD)
                    throw error
                }
            }
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
    }

    func reopen(runID: UUID) throws -> JournalTaskOwnedFixtureRunToken {
        try processLock.withLock {
            try reopenLocked(runID: runID)
        }
    }

    private func reopenLocked(
        runID: UUID
    ) throws -> JournalTaskOwnedFixtureRunToken {
        try validateAuthorityBase()
        guard !lifecycleTracker.isKnownConsumed(runID) else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .runAlreadyConsumed
        }
        let layout = makeLayout(runID: runID)
        let registry: RegistryRecord
        do {
            registry = try Self.readCanonical(
                RegistryRecord.self,
                at: layout.registryURL,
                maximumBytes: 64 * 1_024
            )
        } catch JournalTaskOwnedFixtureRunAuthorityError.registryMissing {
            throw JournalTaskOwnedFixtureRunAuthorityError.registryMissing
        } catch {
            throw JournalTaskOwnedFixtureRunAuthorityError.registryMismatch
        }
        if try registry.validated(
            expectedLayoutVersion: Self.layoutVersion,
            expectedGeneration: Self.activeRegistryGeneration + 1,
            expectedLifecycleState: .consumed,
            expectedRunID: runID,
            expectedIssuerOwnerUID: authorityBaseIdentity.ownerUID,
            expectedIssuerMode: authorityBaseIdentity.permissionMode,
            expectedIssuerParentIdentity: issuerParentIdentity,
            expectedBaseIdentity: authorityBaseIdentity,
            expectedRunsRootIdentity: runsRootIdentity,
            expectedRegistryRootIdentity: registryRootIdentity,
            expectedIncidentRecoveryBaseIdentity:
                incidentRecoveryBaseIdentity,
            expectedIncidentRecoveryRootIdentity:
                registry.incidentRecoveryRootIdentity,
            authenticationKey: authenticationKey
        ) {
            lifecycleTracker.recordConsumed(runID)
            throw JournalTaskOwnedFixtureRunAuthorityError.runAlreadyConsumed
        }
        guard try registry.validated(
            expectedLayoutVersion: Self.layoutVersion,
            expectedGeneration: Self.activeRegistryGeneration,
            expectedLifecycleState: .active,
            expectedRunID: runID,
            expectedIssuerOwnerUID: authorityBaseIdentity.ownerUID,
            expectedIssuerMode: authorityBaseIdentity.permissionMode,
            expectedIssuerParentIdentity: issuerParentIdentity,
            expectedBaseIdentity: authorityBaseIdentity,
            expectedRunsRootIdentity: runsRootIdentity,
            expectedRegistryRootIdentity: registryRootIdentity,
            expectedIncidentRecoveryBaseIdentity:
                incidentRecoveryBaseIdentity,
            expectedIncidentRecoveryRootIdentity:
                registry.incidentRecoveryRootIdentity,
            authenticationKey: authenticationKey
        ) else {
            throw JournalTaskOwnedFixtureRunAuthorityError.registryMismatch
        }

        let receipt: AllocationReceipt
        do {
            receipt = try Self.readCanonical(
                AllocationReceipt.self,
                at: layout.allocationReceiptURL,
                maximumBytes: 128 * 1_024
            )
        } catch {
            throw JournalTaskOwnedFixtureRunAuthorityError.receiptMismatch
        }
        let identities = try observedIdentities(for: layout)
        guard try receipt.validated(
            expectedLayoutVersion: Self.layoutVersion,
            expectedRunID: runID,
            expectedBaseIdentity: authorityBaseIdentity,
            expectedIncidentRecoveryBaseIdentity:
                incidentRecoveryBaseIdentity,
            expectedIncidentRecoveryRootIdentity:
                identities.incidentRecovery,
            expectedIdentities: identities,
            authenticationKey: authenticationKey
        ),
        registry.runRootIdentity == identities.runRoot,
        registry.receiptDigest == receipt.selfDigest else {
            throw JournalTaskOwnedFixtureRunAuthorityError.receiptMismatch
        }

        let snapshot = JournalTaskOwnedFixtureRunAuthoritySnapshot(
            processLock: processLock,
            lifecycleTracker: lifecycleTracker,
            authenticationKey: authenticationKey,
            issuerParentURL: issuerParentURL,
            issuerParentIdentity: issuerParentIdentity,
            authorityBaseURL: authorityBaseURL,
            authorityBaseIdentity: authorityBaseIdentity,
            runsRootURL: runsRootURL,
            runsRootIdentity: runsRootIdentity,
            registryRootURL: registryRootURL,
            registryRootIdentity: registryRootIdentity,
            incidentRecoveryBaseURL: incidentRecoveryBaseURL,
            incidentRecoveryBaseIdentity: incidentRecoveryBaseIdentity,
            layout: layout,
            identities: identities,
            receipt: receipt,
            registry: registry
        )
        try snapshot.revalidate()
        return JournalTaskOwnedFixtureRunToken(
            layout: layout,
            snapshot: snapshot
        )
    }

    private func makeLayout(
        runID: UUID
    ) -> JournalTaskOwnedFixtureRunLayout {
        let runName = "run-\(runID.uuidString.lowercased())"
        let runRoot = runsRootURL.appendingPathComponent(
            runName,
            isDirectory: true
        )
        let control = runRoot.appendingPathComponent(
            "control",
            isDirectory: true
        )
        let legacy = runRoot.appendingPathComponent(
            "legacy",
            isDirectory: true
        )
        let managed = runRoot.appendingPathComponent(
            "managed",
            isDirectory: true
        )
        let recovery = runRoot.appendingPathComponent(
            "recovery",
            isDirectory: true
        )
        let artifacts = runRoot.appendingPathComponent(
            "artifacts",
            isDirectory: true
        )
        return JournalTaskOwnedFixtureRunLayout(
            runID: runID,
            runRootURL: runRoot,
            controlRootURL: control,
            legacyRootURL: legacy,
            managedRootURL: managed,
            recoveryRootURL: recovery,
            incidentRecoveryRootURL: incidentRecoveryBaseURL
                .appendingPathComponent(
                    runName,
                    isDirectory: true
                ),
            artifactsRootURL: artifacts,
            databaseURL: managed.appendingPathComponent(
                "journal.sqlite",
                isDirectory: false
            ),
            repositoryLockURL: recovery.appendingPathComponent(
                "repository.lock",
                isDirectory: false
            ),
            manifestURL: artifacts.appendingPathComponent(
                "manifest.json",
                isDirectory: false
            ),
            parityReportURL: artifacts.appendingPathComponent(
                "parity.json",
                isDirectory: false
            ),
            backupURL: artifacts.appendingPathComponent(
                "backup.bin",
                isDirectory: false
            ),
            allocationReceiptURL: control.appendingPathComponent(
                "allocation-receipt-v3.json",
                isDirectory: false
            ),
            registryURL: registryRootURL.appendingPathComponent(
                "\(runName).json",
                isDirectory: false
            )
        )
    }

    private func observedIdentities(
        for layout: JournalTaskOwnedFixtureRunLayout
    ) throws -> DirectoryIdentities {
        try DirectoryIdentities(
            runRoot: Self.requireSafeDirectory(at: layout.runRootURL),
            control: Self.requireSafeDirectory(at: layout.controlRootURL),
            legacy: Self.requireSafeDirectory(at: layout.legacyRootURL),
            managed: Self.requireSafeDirectory(at: layout.managedRootURL),
            recovery: Self.requireSafeDirectory(at: layout.recoveryRootURL),
            incidentRecoveryBase: Self.requireSafeDirectory(
                at: incidentRecoveryBaseURL
            ),
            incidentRecovery: Self.requireSafeDirectory(
                at: layout.incidentRecoveryRootURL
            ),
            artifacts: Self.requireSafeDirectory(at: layout.artifactsRootURL)
        )
    }

    private func validateAuthorityBase() throws {
        guard try Self.requirePrivateDirectory(at: issuerParentURL)
                == issuerParentIdentity,
              try Self.requirePrivateDirectory(at: authorityBaseURL)
                == authorityBaseIdentity,
              try Self.requirePrivateDirectory(at: runsRootURL)
                == runsRootIdentity,
              try Self.requirePrivateDirectory(at: registryRootURL)
                == registryRootIdentity,
              try Self.requirePrivateDirectory(at: incidentRecoveryBaseURL)
                == incidentRecoveryBaseIdentity else {
            throw JournalTaskOwnedFixtureRunAuthorityError.invalidAuthorityBase
        }
    }
}

/// A process-retained monotonic floor for a fresh issuer. The authenticated
/// on-disk registry remains the durable record, while this floor prevents an
/// exact, formerly valid active record from being replayed to the same issuer
/// after it has observed or completed the terminal generation.
///
/// This intentionally does not claim crash or cross-process recovery; callers
/// must retain the exact issuer instance for the lifetime of a synthetic run.
private final class JournalTaskOwnedFixtureRunLifecycleTracker:
    @unchecked Sendable
{
    private var consumedRunIDs: Set<UUID> = []

    func isKnownConsumed(_ runID: UUID) -> Bool {
        consumedRunIDs.contains(runID)
    }

    func recordConsumed(_ runID: UUID) {
        consumedRunIDs.insert(runID)
    }
}

private final class JournalTaskOwnedFixtureRunAuthoritySnapshot:
    @unchecked Sendable
{
    let processLock: NSRecursiveLock
    let lifecycleTracker: JournalTaskOwnedFixtureRunLifecycleTracker
    let authenticationKey: SymmetricKey
    let issuerParentURL: URL
    let issuerParentIdentity: JournalTaskOwnedFixtureFileIdentity
    let authorityBaseURL: URL
    let authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity
    let runsRootURL: URL
    let runsRootIdentity: JournalTaskOwnedFixtureFileIdentity
    let registryRootURL: URL
    let registryRootIdentity: JournalTaskOwnedFixtureFileIdentity
    let incidentRecoveryBaseURL: URL
    let incidentRecoveryBaseIdentity: JournalTaskOwnedFixtureFileIdentity
    let layout: JournalTaskOwnedFixtureRunLayout
    let identities: DirectoryIdentities
    let receipt: AllocationReceipt
    let registry: RegistryRecord

    init(
        processLock: NSRecursiveLock,
        lifecycleTracker: JournalTaskOwnedFixtureRunLifecycleTracker,
        authenticationKey: SymmetricKey,
        issuerParentURL: URL,
        issuerParentIdentity: JournalTaskOwnedFixtureFileIdentity,
        authorityBaseURL: URL,
        authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity,
        runsRootURL: URL,
        runsRootIdentity: JournalTaskOwnedFixtureFileIdentity,
        registryRootURL: URL,
        registryRootIdentity: JournalTaskOwnedFixtureFileIdentity,
        incidentRecoveryBaseURL: URL,
        incidentRecoveryBaseIdentity: JournalTaskOwnedFixtureFileIdentity,
        layout: JournalTaskOwnedFixtureRunLayout,
        identities: DirectoryIdentities,
        receipt: AllocationReceipt,
        registry: RegistryRecord
    ) {
        self.processLock = processLock
        self.lifecycleTracker = lifecycleTracker
        self.authenticationKey = authenticationKey
        self.issuerParentURL = issuerParentURL
        self.issuerParentIdentity = issuerParentIdentity
        self.authorityBaseURL = authorityBaseURL
        self.authorityBaseIdentity = authorityBaseIdentity
        self.runsRootURL = runsRootURL
        self.runsRootIdentity = runsRootIdentity
        self.registryRootURL = registryRootURL
        self.registryRootIdentity = registryRootIdentity
        self.incidentRecoveryBaseURL = incidentRecoveryBaseURL
        self.incidentRecoveryBaseIdentity = incidentRecoveryBaseIdentity
        self.layout = layout
        self.identities = identities
        self.receipt = receipt
        self.registry = registry
    }

    func revalidate() throws {
        try processLock.withLock {
            try revalidateLocked()
        }
    }

    func requireAuthenticatedRecoveryDirectory(
        descriptor: Int32
    ) throws {
        try processLock.withLock {
            try requireAuthenticatedRecoveryPathChain()
            var information = stat()
            guard descriptor >= 0,
                  Darwin.fstat(descriptor, &information) == 0,
                  information.st_mode & S_IFMT == S_IFDIR,
                  JournalTaskOwnedFixtureFileIdentity(information)
                    == identities.incidentRecovery else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .layoutIdentityChanged
            }
            // Catch a replacement descriptor opened during an A-B-A window,
            // then recheck the canonical parent chain and final recovery path
            // as one authenticated destination domain. Managed is a sibling,
            // so damage there must not prevent recovery publication.
            try requireAuthenticatedRecoveryPathChain()
        }
    }

    private func requireAuthenticatedRecoveryPathChain() throws {
        guard try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: issuerParentURL
        ) == issuerParentIdentity,
        try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: authorityBaseURL
        ) == authorityBaseIdentity,
        try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: incidentRecoveryBaseURL
        ) == incidentRecoveryBaseIdentity,
        try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: layout.incidentRecoveryRootURL
        ) == identities.incidentRecovery else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .layoutIdentityChanged
        }
    }

    func consumeTerminalGeneration() throws -> Self {
        try processLock.withLock {
            guard !lifecycleTracker.isKnownConsumed(layout.runID) else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .runAlreadyConsumed
            }
            guard registry.lifecycleState == .active,
                  registry.registryGeneration == 1 else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .runAlreadyConsumed
            }
            let current = try RegistryRecord.readValidated(
                at: layout.registryURL
            )
            if try current.validated(
                expectedLayoutVersion: registry.layoutVersion,
                expectedGeneration: registry.registryGeneration + 1,
                expectedLifecycleState: .consumed,
                expectedRunID: registry.runID,
                expectedIssuerOwnerUID: authorityBaseIdentity.ownerUID,
                expectedIssuerMode: authorityBaseIdentity.permissionMode,
                expectedIssuerParentIdentity: issuerParentIdentity,
                expectedBaseIdentity: authorityBaseIdentity,
                expectedRunsRootIdentity: runsRootIdentity,
                expectedRegistryRootIdentity: registryRootIdentity,
                expectedIncidentRecoveryBaseIdentity:
                    incidentRecoveryBaseIdentity,
                expectedIncidentRecoveryRootIdentity:
                    identities.incidentRecovery,
                authenticationKey: authenticationKey
            ) {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .runAlreadyConsumed
            }
            try revalidateLocked()
            guard current == registry else {
                throw JournalTaskOwnedFixtureRunAuthorityError.registryMismatch
            }
            let terminal = try registry.consumed(
                authenticationKey: authenticationKey
            )
            try JournalTaskOwnedFixtureRunFactory.writeReplacing(
                JournalTaskOwnedFixtureRunFactory.encode(terminal),
                to: layout.registryURL,
                parentURL: registryRootURL
            )
            let persisted = try RegistryRecord.readValidated(
                at: layout.registryURL
            )
            guard persisted == terminal else {
                throw JournalTaskOwnedFixtureRunAuthorityError.registryMismatch
            }
            lifecycleTracker.recordConsumed(layout.runID)
            return Self(
                processLock: processLock,
                lifecycleTracker: lifecycleTracker,
                authenticationKey: authenticationKey,
                issuerParentURL: issuerParentURL,
                issuerParentIdentity: issuerParentIdentity,
                authorityBaseURL: authorityBaseURL,
                authorityBaseIdentity: authorityBaseIdentity,
                runsRootURL: runsRootURL,
                runsRootIdentity: runsRootIdentity,
                registryRootURL: registryRootURL,
                registryRootIdentity: registryRootIdentity,
                incidentRecoveryBaseURL: incidentRecoveryBaseURL,
                incidentRecoveryBaseIdentity: incidentRecoveryBaseIdentity,
                layout: layout,
                identities: identities,
                receipt: receipt,
                registry: terminal
            )
        }
    }

    private func revalidateLocked() throws {
        guard try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: issuerParentURL
        ) == issuerParentIdentity,
        try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: authorityBaseURL
        ) == authorityBaseIdentity,
        try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: runsRootURL
        ) == runsRootIdentity,
        try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: registryRootURL
        ) == registryRootIdentity,
        try JournalTaskOwnedFixtureRunFactory.requirePrivateDirectory(
            at: incidentRecoveryBaseURL
        ) == incidentRecoveryBaseIdentity else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .invalidAuthorityBase
        }
        let observed = try DirectoryIdentities(
            runRoot: JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                at: layout.runRootURL
            ),
            control: JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                at: layout.controlRootURL
            ),
            legacy: JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                at: layout.legacyRootURL
            ),
            managed: JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                at: layout.managedRootURL
            ),
            recovery: JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                at: layout.recoveryRootURL
            ),
            incidentRecoveryBase:
                JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                    at: layout.incidentRecoveryRootURL
                        .deletingLastPathComponent()
                ),
            incidentRecovery:
                JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                    at: layout.incidentRecoveryRootURL
                ),
            artifacts: JournalTaskOwnedFixtureRunFactory.requireSafeDirectory(
                at: layout.artifactsRootURL
            )
        )
        let observedReceipt = try AllocationReceipt.readValidated(
            at: layout.allocationReceiptURL
        )
        let observedRegistry = try RegistryRecord.readValidated(
            at: layout.registryURL
        )
        guard observed == identities,
              observedReceipt == receipt,
              try observedReceipt.validated(
                expectedLayoutVersion: receipt.layoutVersion,
                expectedRunID: layout.runID,
                expectedBaseIdentity: authorityBaseIdentity,
                expectedIncidentRecoveryBaseIdentity:
                    incidentRecoveryBaseIdentity,
                expectedIncidentRecoveryRootIdentity:
                    identities.incidentRecovery,
                expectedIdentities: identities,
                authenticationKey: authenticationKey
              ),
              observedRegistry == registry,
              try observedRegistry.validated(
                expectedLayoutVersion: registry.layoutVersion,
                expectedGeneration: registry.registryGeneration,
                expectedLifecycleState: registry.lifecycleState,
                expectedRunID: layout.runID,
                expectedIssuerOwnerUID: authorityBaseIdentity.ownerUID,
                expectedIssuerMode: authorityBaseIdentity.permissionMode,
                expectedIssuerParentIdentity: issuerParentIdentity,
                expectedBaseIdentity: authorityBaseIdentity,
                expectedRunsRootIdentity: runsRootIdentity,
                expectedRegistryRootIdentity: registryRootIdentity,
                expectedIncidentRecoveryBaseIdentity:
                    incidentRecoveryBaseIdentity,
                expectedIncidentRecoveryRootIdentity:
                    identities.incidentRecovery,
                authenticationKey: authenticationKey
              ) else {
            throw JournalTaskOwnedFixtureRunAuthorityError.layoutIdentityChanged
        }
    }

    func fixtureRunAuthorityDigest() throws -> String {
        try JournalTaskOwnedFixtureRunFactory.digest(
            domain: "LocalJournal.TaskOwnedFixture.Verification.v3\0",
            value: AuthorityDigestMaterial(
                runID: layout.runID,
                authorityBaseIdentity: authorityBaseIdentity,
                runsRootIdentity: runsRootIdentity,
                registryRootIdentity: registryRootIdentity,
                incidentRecoveryBaseIdentity:
                    incidentRecoveryBaseIdentity,
                incidentRecoveryRootIdentity:
                    identities.incidentRecovery,
                identities: identities,
                receiptDigest: receipt.selfDigest,
                receiptAuthenticityTag: receipt.authenticityTag,
                registryDigest: registry.selfDigest,
                registryAuthenticityTag: registry.authenticityTag
            )
        )
    }

    private struct AuthorityDigestMaterial: Codable {
        let runID: UUID
        let authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity
        let runsRootIdentity: JournalTaskOwnedFixtureFileIdentity
        let registryRootIdentity: JournalTaskOwnedFixtureFileIdentity
        let incidentRecoveryBaseIdentity:
            JournalTaskOwnedFixtureFileIdentity
        let incidentRecoveryRootIdentity:
            JournalTaskOwnedFixtureFileIdentity
        let identities: DirectoryIdentities
        let receiptDigest: String
        let receiptAuthenticityTag: String
        let registryDigest: String
        let registryAuthenticityTag: String
    }
}

private struct DirectoryIdentities: Codable, Equatable, Sendable {
    let runRoot: JournalTaskOwnedFixtureFileIdentity
    let control: JournalTaskOwnedFixtureFileIdentity
    let legacy: JournalTaskOwnedFixtureFileIdentity
    let managed: JournalTaskOwnedFixtureFileIdentity
    let recovery: JournalTaskOwnedFixtureFileIdentity
    let incidentRecoveryBase: JournalTaskOwnedFixtureFileIdentity
    let incidentRecovery: JournalTaskOwnedFixtureFileIdentity
    let artifacts: JournalTaskOwnedFixtureFileIdentity
}

private struct JournalTaskOwnedFixtureFileIdentity:
    Codable,
    Equatable,
    Sendable
{
    let device: UInt64
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    let generation: UInt32
    let ownerUID: UInt32
    let permissionMode: UInt32

    init(_ information: stat) {
        device = UInt64(bitPattern: Int64(information.st_dev))
        inode = UInt64(information.st_ino)
        birthSeconds = Int64(information.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(information.st_birthtimespec.tv_nsec)
        generation = UInt32(information.st_gen)
        ownerUID = UInt32(information.st_uid)
        permissionMode = UInt32(
            information.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
        )
    }
}

private struct AllocationReceipt: Codable, Equatable, Sendable {
    let layoutVersion: Int
    let runID: UUID
    let authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity
    let incidentRecoveryBaseIdentity:
        JournalTaskOwnedFixtureFileIdentity
    let incidentRecoveryRootIdentity:
        JournalTaskOwnedFixtureFileIdentity
    let identities: DirectoryIdentities
    let selfDigest: String
    let authenticityTag: String

    static func issue(
        layoutVersion: Int,
        runID: UUID,
        authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity,
        incidentRecoveryBaseIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        incidentRecoveryRootIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        identities: DirectoryIdentities,
        authenticationKey: SymmetricKey
    ) throws -> Self {
        let material = Material(
            layoutVersion: layoutVersion,
            runID: runID,
            authorityBaseIdentity: authorityBaseIdentity,
            incidentRecoveryBaseIdentity: incidentRecoveryBaseIdentity,
            incidentRecoveryRootIdentity: incidentRecoveryRootIdentity,
            identities: identities
        )
        let selfDigest = try JournalTaskOwnedFixtureRunFactory.digest(
            domain: "LocalJournal.TaskOwnedFixture.Allocation.v3\0",
            value: material
        )
        return Self(
            layoutVersion: layoutVersion,
            runID: runID,
            authorityBaseIdentity: authorityBaseIdentity,
            incidentRecoveryBaseIdentity: incidentRecoveryBaseIdentity,
            incidentRecoveryRootIdentity: incidentRecoveryRootIdentity,
            identities: identities,
            selfDigest: selfDigest,
            authenticityTag: try JournalTaskOwnedFixtureRunFactory
                .authenticate(
                    domain: "LocalJournal.TaskOwnedFixture.Allocation.HMAC.v3\0",
                    value: AuthenticatedMaterial(
                        material: material,
                        selfDigest: selfDigest
                    ),
                    key: authenticationKey
            )
        )
    }

    func validated(
        expectedLayoutVersion: Int,
        expectedRunID: UUID,
        expectedBaseIdentity: JournalTaskOwnedFixtureFileIdentity,
        expectedIncidentRecoveryBaseIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        expectedIncidentRecoveryRootIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        expectedIdentities: DirectoryIdentities,
        authenticationKey: SymmetricKey
    ) throws -> Bool {
        let expected = try Self.issue(
            layoutVersion: expectedLayoutVersion,
            runID: expectedRunID,
            authorityBaseIdentity: expectedBaseIdentity,
            incidentRecoveryBaseIdentity:
                expectedIncidentRecoveryBaseIdentity,
            incidentRecoveryRootIdentity:
                expectedIncidentRecoveryRootIdentity,
            identities: expectedIdentities,
            authenticationKey: authenticationKey
        )
        return layoutVersion == expected.layoutVersion
            && runID == expected.runID
            && authorityBaseIdentity == expected.authorityBaseIdentity
            && incidentRecoveryBaseIdentity
                == expected.incidentRecoveryBaseIdentity
            && incidentRecoveryRootIdentity
                == expected.incidentRecoveryRootIdentity
            && identities == expected.identities
            && selfDigest == expected.selfDigest
            && JournalTaskOwnedFixtureRunFactory.constantTimeHexEqual(
                authenticityTag,
                expected.authenticityTag
            )
    }

    static func readValidated(at url: URL) throws -> Self {
        let value = try JournalTaskOwnedFixtureRunFactory.readCanonical(
            Self.self,
            at: url,
            maximumBytes: 128 * 1_024
        )
        return value
    }

    private struct Material: Codable {
        let layoutVersion: Int
        let runID: UUID
        let authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity
        let incidentRecoveryBaseIdentity:
            JournalTaskOwnedFixtureFileIdentity
        let incidentRecoveryRootIdentity:
            JournalTaskOwnedFixtureFileIdentity
        let identities: DirectoryIdentities
    }

    private struct AuthenticatedMaterial: Codable {
        let material: Material
        let selfDigest: String
    }
}

private struct RegistryRecord: Codable, Equatable, Sendable {
    enum LifecycleState: String, Codable, Sendable {
        case active
        case consumed
    }

    let layoutVersion: Int
    let registryGeneration: Int
    let lifecycleState: LifecycleState
    let runID: UUID
    let issuerOwnerUID: UInt32
    let issuerMode: UInt32
    let issuerParentIdentity: JournalTaskOwnedFixtureFileIdentity
    let authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity
    let runsRootIdentity: JournalTaskOwnedFixtureFileIdentity
    let registryRootIdentity: JournalTaskOwnedFixtureFileIdentity
    let incidentRecoveryBaseIdentity:
        JournalTaskOwnedFixtureFileIdentity
    let incidentRecoveryRootIdentity:
        JournalTaskOwnedFixtureFileIdentity
    let runRootIdentity: JournalTaskOwnedFixtureFileIdentity
    let receiptDigest: String
    let selfDigest: String
    let authenticityTag: String

    static func issue(
        layoutVersion: Int,
        registryGeneration: Int,
        lifecycleState: LifecycleState,
        runID: UUID,
        issuerOwnerUID: UInt32,
        issuerMode: UInt32,
        issuerParentIdentity: JournalTaskOwnedFixtureFileIdentity,
        authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity,
        runsRootIdentity: JournalTaskOwnedFixtureFileIdentity,
        registryRootIdentity: JournalTaskOwnedFixtureFileIdentity,
        incidentRecoveryBaseIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        incidentRecoveryRootIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        runRootIdentity: JournalTaskOwnedFixtureFileIdentity,
        receiptDigest: String,
        authenticationKey: SymmetricKey
    ) throws -> Self {
        let material = Material(
            layoutVersion: layoutVersion,
            registryGeneration: registryGeneration,
            lifecycleState: lifecycleState,
            runID: runID,
            issuerOwnerUID: issuerOwnerUID,
            issuerMode: issuerMode,
            issuerParentIdentity: issuerParentIdentity,
            authorityBaseIdentity: authorityBaseIdentity,
            runsRootIdentity: runsRootIdentity,
            registryRootIdentity: registryRootIdentity,
            incidentRecoveryBaseIdentity: incidentRecoveryBaseIdentity,
            incidentRecoveryRootIdentity: incidentRecoveryRootIdentity,
            runRootIdentity: runRootIdentity,
            receiptDigest: receiptDigest
        )
        let selfDigest = try JournalTaskOwnedFixtureRunFactory.digest(
            domain: "LocalJournal.TaskOwnedFixture.Registry.v3\0",
            value: material
        )
        return Self(
            layoutVersion: layoutVersion,
            registryGeneration: registryGeneration,
            lifecycleState: lifecycleState,
            runID: runID,
            issuerOwnerUID: issuerOwnerUID,
            issuerMode: issuerMode,
            issuerParentIdentity: issuerParentIdentity,
            authorityBaseIdentity: authorityBaseIdentity,
            runsRootIdentity: runsRootIdentity,
            registryRootIdentity: registryRootIdentity,
            incidentRecoveryBaseIdentity: incidentRecoveryBaseIdentity,
            incidentRecoveryRootIdentity: incidentRecoveryRootIdentity,
            runRootIdentity: runRootIdentity,
            receiptDigest: receiptDigest,
            selfDigest: selfDigest,
            authenticityTag: try JournalTaskOwnedFixtureRunFactory
                .authenticate(
                    domain: "LocalJournal.TaskOwnedFixture.Registry.HMAC.v3\0",
                    value: AuthenticatedMaterial(
                        material: material,
                        selfDigest: selfDigest
                    ),
                    key: authenticationKey
            )
        )
    }

    func validated(
        expectedLayoutVersion: Int,
        expectedGeneration: Int,
        expectedLifecycleState: LifecycleState,
        expectedRunID: UUID,
        expectedIssuerOwnerUID: UInt32,
        expectedIssuerMode: UInt32,
        expectedIssuerParentIdentity: JournalTaskOwnedFixtureFileIdentity,
        expectedBaseIdentity: JournalTaskOwnedFixtureFileIdentity,
        expectedRunsRootIdentity: JournalTaskOwnedFixtureFileIdentity,
        expectedRegistryRootIdentity: JournalTaskOwnedFixtureFileIdentity,
        expectedIncidentRecoveryBaseIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        expectedIncidentRecoveryRootIdentity:
            JournalTaskOwnedFixtureFileIdentity,
        authenticationKey: SymmetricKey
    ) throws -> Bool {
        let expected = try Self.issue(
            layoutVersion: expectedLayoutVersion,
            registryGeneration: expectedGeneration,
            lifecycleState: expectedLifecycleState,
            runID: expectedRunID,
            issuerOwnerUID: expectedIssuerOwnerUID,
            issuerMode: expectedIssuerMode,
            issuerParentIdentity: expectedIssuerParentIdentity,
            authorityBaseIdentity: expectedBaseIdentity,
            runsRootIdentity: expectedRunsRootIdentity,
            registryRootIdentity: expectedRegistryRootIdentity,
            incidentRecoveryBaseIdentity:
                expectedIncidentRecoveryBaseIdentity,
            incidentRecoveryRootIdentity:
                expectedIncidentRecoveryRootIdentity,
            runRootIdentity: runRootIdentity,
            receiptDigest: receiptDigest,
            authenticationKey: authenticationKey
        )
        return layoutVersion == expected.layoutVersion
            && registryGeneration == expected.registryGeneration
            && lifecycleState == expected.lifecycleState
            && runID == expected.runID
            && issuerOwnerUID == expected.issuerOwnerUID
            && issuerMode == expected.issuerMode
            && issuerParentIdentity == expected.issuerParentIdentity
            && authorityBaseIdentity == expected.authorityBaseIdentity
            && runsRootIdentity == expected.runsRootIdentity
            && registryRootIdentity == expected.registryRootIdentity
            && incidentRecoveryBaseIdentity
                == expected.incidentRecoveryBaseIdentity
            && incidentRecoveryRootIdentity
                == expected.incidentRecoveryRootIdentity
            && runRootIdentity == expected.runRootIdentity
            && receiptDigest == expected.receiptDigest
            && selfDigest == expected.selfDigest
            && JournalTaskOwnedFixtureRunFactory.constantTimeHexEqual(
                authenticityTag,
                expected.authenticityTag
            )
    }

    func consumed(authenticationKey: SymmetricKey) throws -> Self {
        guard lifecycleState == .active else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .runAlreadyConsumed
        }
        return try Self.issue(
            layoutVersion: layoutVersion,
            registryGeneration: registryGeneration + 1,
            lifecycleState: .consumed,
            runID: runID,
            issuerOwnerUID: issuerOwnerUID,
            issuerMode: issuerMode,
            issuerParentIdentity: issuerParentIdentity,
            authorityBaseIdentity: authorityBaseIdentity,
            runsRootIdentity: runsRootIdentity,
            registryRootIdentity: registryRootIdentity,
            incidentRecoveryBaseIdentity: incidentRecoveryBaseIdentity,
            incidentRecoveryRootIdentity: incidentRecoveryRootIdentity,
            runRootIdentity: runRootIdentity,
            receiptDigest: receiptDigest,
            authenticationKey: authenticationKey
        )
    }

    static func readValidated(at url: URL) throws -> Self {
        try JournalTaskOwnedFixtureRunFactory.readCanonical(
            Self.self,
            at: url,
            maximumBytes: 64 * 1_024
        )
    }

    private struct Material: Codable {
        let layoutVersion: Int
        let registryGeneration: Int
        let lifecycleState: LifecycleState
        let runID: UUID
        let issuerOwnerUID: UInt32
        let issuerMode: UInt32
        let issuerParentIdentity: JournalTaskOwnedFixtureFileIdentity
        let authorityBaseIdentity: JournalTaskOwnedFixtureFileIdentity
        let runsRootIdentity: JournalTaskOwnedFixtureFileIdentity
        let registryRootIdentity: JournalTaskOwnedFixtureFileIdentity
        let incidentRecoveryBaseIdentity:
            JournalTaskOwnedFixtureFileIdentity
        let incidentRecoveryRootIdentity:
            JournalTaskOwnedFixtureFileIdentity
        let runRootIdentity: JournalTaskOwnedFixtureFileIdentity
        let receiptDigest: String
    }

    private struct AuthenticatedMaterial: Codable {
        let material: Material
        let selfDigest: String
    }
}

private extension JournalTaskOwnedFixtureRunFactory {
    static func openExactPrivateDirectory(
        at url: URL,
        expectedIdentity: JournalTaskOwnedFixtureFileIdentity
    ) throws -> Int32 {
        let descriptor = url.path.withCString {
            Darwin.open(
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        do {
            guard try requirePrivateDirectory(descriptor: descriptor)
                    == expectedIdentity else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .unsafeAuthorityArtifact
            }
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    static func openOwnedDirectory(
        parent: Int32,
        name: String
    ) throws -> Int32 {
        let descriptor = name.withCString {
            Darwin.openat(
                parent,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0, Darwin.fchmod(descriptor, 0o700) == 0 else {
            if descriptor >= 0 { _ = Darwin.close(descriptor) }
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
        _ = try requirePrivateDirectory(descriptor: descriptor)
        return descriptor
    }

    static func openExactOwnedDirectory(
        parent: Int32,
        name: String,
        expectedIdentity: JournalTaskOwnedFixtureFileIdentity
    ) throws -> Int32 {
        let descriptor = name.withCString {
            Darwin.openat(
                parent,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        do {
            guard try requirePrivateDirectory(descriptor: descriptor)
                    == expectedIdentity else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .unsafeAuthorityArtifact
            }
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    static func createOwnedDirectory(
        parent: Int32,
        name: String
    ) throws -> Int32 {
        guard name.withCString({ Darwin.mkdirat(parent, $0, 0o700) }) == 0
        else {
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
        return try openOwnedDirectory(parent: parent, name: name)
    }

    static func requirePrivateDirectory(
        descriptor: Int32
    ) throws -> JournalTaskOwnedFixtureFileIdentity {
        var information = stat()
        guard descriptor >= 0,
              Darwin.fstat(descriptor, &information) == 0,
              information.st_mode & S_IFMT == S_IFDIR else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        let identity = JournalTaskOwnedFixtureFileIdentity(information)
        guard identity.ownerUID == UInt32(geteuid()),
              identity.permissionMode == 0o700 else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        return identity
    }

    static func makeFreshPrivateTemporaryDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory.standardizedFileURL
        var template = Array(
            base.appendingPathComponent(
                "LocalJournalTaskOwnedIssuer.XXXXXX",
                isDirectory: true
            ).path.utf8CString
        )
        let path: String? = template.withUnsafeMutableBufferPointer { buffer in
            guard let pointer = buffer.baseAddress,
                  Darwin.mkdtemp(pointer) != nil else {
                return nil
            }
            return String(cString: pointer)
        }
        guard let path else {
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard chmod(url.path, 0o700) == 0,
              try requirePrivateDirectory(at: url).ownerUID
                == UInt32(geteuid()) else {
            try? FileManager.default.removeItem(at: url)
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
        return url
    }

    static func createPrivateDirectory(at url: URL) throws {
        let result = url.path.withCString { Darwin.mkdir($0, 0o700) }
        if result != 0 {
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
        guard chmod(url.path, 0o700) == 0,
              try requirePrivateDirectory(at: url).ownerUID
                == UInt32(geteuid()) else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
    }

    static func safeDirectoryIdentity(
        at url: URL
    ) throws -> JournalTaskOwnedFixtureFileIdentity? {
        var information = stat()
        let result = url.path.withCString { Darwin.lstat($0, &information) }
        if result != 0 {
            if errno == ENOENT { return nil }
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        guard information.st_mode & S_IFMT == S_IFDIR else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        return JournalTaskOwnedFixtureFileIdentity(information)
    }

    static func requireSafeDirectory(
        at url: URL
    ) throws -> JournalTaskOwnedFixtureFileIdentity {
        guard let identity = try safeDirectoryIdentity(at: url) else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .layoutIdentityChanged
        }
        return identity
    }

    static func requirePrivateDirectory(
        at url: URL
    ) throws -> JournalTaskOwnedFixtureFileIdentity {
        let identity = try requireSafeDirectory(at: url)
        guard identity.ownerUID == UInt32(geteuid()),
              identity.permissionMode == 0o700 else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        return identity
    }

    @discardableResult
    static func writeExclusive(
        _ data: Data,
        to url: URL
    ) throws -> JournalTaskOwnedFixtureFileIdentity {
        let descriptor = url.path.withCString {
            Darwin.open(
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                0o600
            )
        }
        return try finishExclusiveWrite(data, descriptor: descriptor)
    }

    @discardableResult
    static func writeExclusive(
        _ data: Data,
        parent: Int32,
        name: String
    ) throws -> JournalTaskOwnedFixtureFileIdentity {
        let descriptor = name.withCString {
            Darwin.openat(
                parent,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                0o600
            )
        }
        return try finishExclusiveWrite(data, descriptor: descriptor)
    }

    static func finishExclusiveWrite(
        _ data: Data,
        descriptor: Int32
    ) throws -> JournalTaskOwnedFixtureFileIdentity {
        guard descriptor >= 0 else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        var needsClose = true
        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(
                        descriptor,
                        base.advanced(by: offset),
                        raw.count - offset
                    )
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw JournalTaskOwnedFixtureRunAuthorityError
                            .allocationFailed
                    }
                    offset += written
                }
            }
            var information = stat()
            guard Darwin.fsync(descriptor) == 0,
                  Darwin.fstat(descriptor, &information) == 0,
                  information.st_mode & S_IFMT == S_IFREG,
                  information.st_uid == geteuid(),
                  information.st_nlink == 1,
                  information.st_mode & 0o777 == 0o600 else {
                throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
            }
            let identity = JournalTaskOwnedFixtureFileIdentity(information)
            guard Darwin.close(descriptor) == 0 else {
                throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
            }
            needsClose = false
            return identity
        } catch {
            if needsClose { _ = Darwin.close(descriptor) }
            throw error
        }
    }

    static func writeReplacing(
        _ data: Data,
        to url: URL,
        parentURL: URL
    ) throws {
        _ = try requirePrivateDirectory(at: parentURL)
        let temporary = parentURL.appendingPathComponent(
            ".registry-\(UUID().uuidString.lowercased()).tmp"
        )
        do {
            try writeExclusive(data, to: temporary)
            var targetInformation = stat()
            guard url.path.withCString({
                Darwin.lstat($0, &targetInformation)
            }) == 0,
            targetInformation.st_mode & S_IFMT == S_IFREG,
            targetInformation.st_nlink == 1 else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .unsafeAuthorityArtifact
            }
            guard temporary.path.withCString({ source in
                url.path.withCString { destination in
                    Darwin.rename(source, destination)
                }
            }) == 0 else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .allocationFailed
            }
            try synchronizeDirectory(at: parentURL)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func readCanonical<Value: Codable>(
        _ type: Value.Type,
        at url: URL,
        maximumBytes: Int
    ) throws -> Value {
        var pathInformation = stat()
        let pathResult = url.path.withCString {
            Darwin.lstat($0, &pathInformation)
        }
        if pathResult != 0, errno == ENOENT {
            throw JournalTaskOwnedFixtureRunAuthorityError.registryMissing
        }
        guard pathResult == 0,
              pathInformation.st_mode & S_IFMT == S_IFREG,
              pathInformation.st_nlink == 1,
              pathInformation.st_size > 0,
              pathInformation.st_size <= maximumBytes else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        defer { _ = Darwin.close(descriptor) }
        var descriptorInformation = stat()
        guard Darwin.fstat(descriptor, &descriptorInformation) == 0,
              descriptorInformation.st_mode & S_IFMT == S_IFREG,
              descriptorInformation.st_nlink == 1,
              JournalTaskOwnedFixtureFileIdentity(descriptorInformation)
                == JournalTaskOwnedFixtureFileIdentity(pathInformation) else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        var bytes = Data()
        bytes.reserveCapacity(Int(descriptorInformation.st_size))
        var buffer = [UInt8](repeating: 0, count: 8 * 1_024)
        while true {
            let amount = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if amount < 0 {
                if errno == EINTR { continue }
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .unsafeAuthorityArtifact
            }
            if amount == 0 { break }
            guard bytes.count + amount <= maximumBytes else {
                throw JournalTaskOwnedFixtureRunAuthorityError
                    .unsafeAuthorityArtifact
            }
            bytes.append(buffer, count: amount)
        }
        let decoded = try JSONDecoder().decode(Value.self, from: bytes)
        guard try encode(decoded) == bytes else {
            throw JournalTaskOwnedFixtureRunAuthorityError
                .unsafeAuthorityArtifact
        }
        return decoded
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func digest<Value: Encodable>(
        domain: String,
        value: Value
    ) throws -> String {
        var material = Data(domain.utf8)
        material.append(try encode(value))
        return SHA256.hash(data: material).map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func authenticate<Value: Encodable>(
        domain: String,
        value: Value,
        key: SymmetricKey
    ) throws -> String {
        var material = Data(domain.utf8)
        material.append(try encode(value))
        return Data(
            HMAC<SHA256>.authenticationCode(
                for: material,
                using: key
            )
        ).map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func constantTimeHexEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }

    static func synchronizeDirectory(at url: URL) throws {
        let descriptor = url.path.withCString {
            Darwin.open(
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
        defer { _ = Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else {
            throw JournalTaskOwnedFixtureRunAuthorityError.allocationFailed
        }
    }
}
