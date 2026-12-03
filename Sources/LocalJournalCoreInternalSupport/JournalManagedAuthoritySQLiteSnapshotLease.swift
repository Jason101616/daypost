import CryptoKit
import Darwin
import Foundation
import LocalJournalCore
import LocalJournalSQLiteIdentityGuard
import SQLite3

enum JournalManagedAuthoritySQLiteSnapshotLeaseCheckpoint:
    Equatable,
    Sendable
{
    case afterAuthorityReceiptInsertedBeforeMode
    case afterAuthorityModeUpdatedBeforeCommit
    case beforeDecisionRelease
    case afterIdentityGuardArmedBeforeSQLiteOpen
    case afterSnapshotBackupBeforeWriterUpgrade
    case afterRawTripletMembersSynchronizedBeforeManifestPublish
    case afterIdentityGuardDestroyedBeforeSwiftAnchorsClose
}

enum JournalManagedAuthoritySQLiteSnapshotLeaseDisposition:
    Equatable,
    Sendable
{
    case holdingVerification
    case holdingAuthorityDecision
    case completed
    case aborted
    case poisoned
}

enum JournalManagedAuthoritySQLitePostSyncMutationTarget:
    CaseIterable,
    Sendable
{
    case main
    case wal
    case shm
    case managed
    case run
}

enum JournalManagedAuthoritySQLiteSnapshotLeaseError:
    Error,
    Equatable,
    Sendable
{
    case unsafeDatabase
    case unsafeSidecar(String)
    case unsupportedJournalMode
    case unsupportedConnectionConfiguration
    case snapshotTooLarge
    case snapshotChanged
    case evidenceMismatch
    case invalidLeaseState
    case sqlite(code: Int32, stage: String)
    case injectedFailure(JournalManagedAuthoritySQLiteSnapshotLeaseCheckpoint)
    case releaseOutcomeIndeterminate
}

struct JournalManagedAuthoritySQLiteConnectionConfiguration:
    Equatable,
    Sendable
{
    let foreignKeysEnabled: Bool
    let synchronous: Int64
    let tempStore: Int64
    let busyTimeoutMilliseconds: Int64
}

struct JournalManagedAuthoritySQLiteIdentityGuardObservation:
    Equatable,
    Sendable
{
    let mainOpenCount: Int
    let walOpenCount: Int
    let mainShmMapCount: Int
    let unexpectedDeleteCount: Int
}

/// Content-free evidence derived by the verifier while SQLite itself holds the
/// write reservation. Callers cannot choose any digest or database path.
struct JournalManagedAuthoritySQLiteSnapshotEvidence:
    Equatable,
    Sendable
{
    let runID: UUID
    let databaseURL: URL
    let fixtureRunAuthorityDigest: String
    let databaseIdentityDigest: String
    let snapshotDigest: String
    let connectionConfiguration:
        JournalManagedAuthoritySQLiteConnectionConfiguration

    fileprivate init(
        runID: UUID,
        databaseURL: URL,
        fixtureRunAuthorityDigest: String,
        databaseIdentityDigest: String,
        snapshotDigest: String,
        connectionConfiguration:
            JournalManagedAuthoritySQLiteConnectionConfiguration
    ) {
        self.runID = runID
        self.databaseURL = databaseURL
        self.fixtureRunAuthorityDigest = fixtureRunAuthorityDigest
        self.databaseIdentityDigest = databaseIdentityDigest
        self.snapshotDigest = snapshotDigest
        self.connectionConfiguration = connectionConfiguration
    }
}

/// Canonical, content-free receipt written in the same SQLite transaction as
/// the one-way local authority-mode change. It authenticates the exact
/// external witness and the pre-commit snapshot held by this lease.
struct JournalManagedAuthoritySQLiteCommitReceiptV1:
    Codable,
    Equatable,
    Sendable
{
    static let currentSchemaVersion = 1
    static let storeMetaKey = "managed_authority_receipt_v1"

    let schemaVersion: Int
    let runID: UUID
    let rootIdentityDigest: String
    let namespaceID: String
    let localStoreID: String
    let migrationEpochDigest: String
    let manifestDigest: String
    let lineageDigest: String
    let parityDigest: String
    let backupDigest: String
    let writerLockDigest: String
    let witnessDigest: String
    let preparingHighWaterDigest: String
    let fixtureRunAuthorityDigest: String
    let databaseIdentityDigest: String
    let snapshotDigest: String
    let receiptDigest: String

    fileprivate static func issue(
        witness: JournalManagedAuthorityWitness,
        preparation: JournalManagedAuthorityHighWaterRecord,
        rootID: JournalRootID,
        evidence: JournalManagedAuthoritySQLiteSnapshotEvidence
    ) throws -> Self {
        let validatedWitness: JournalManagedAuthorityWitness
        do {
            validatedWitness = try witness.validated(rootID: rootID)
        } catch {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        let validatedPreparation: JournalManagedAuthorityHighWaterRecord
        do {
            validatedPreparation = try preparation.validated(for: rootID)
        } catch {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        guard validatedWitness.runID == evidence.runID,
              validatedWitness.rootIdentityDigest == rootID.opaqueValue,
              validatedWitness.fixtureRunAuthorityDigest
                == evidence.fixtureRunAuthorityDigest,
              validatedWitness.databaseIdentityDigest
                == evidence.databaseIdentityDigest,
              validatedPreparation.state == .cutoverPreparing,
              validatedPreparation.managedWitnessDigest
                == validatedWitness.selfDigest else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        let material = Material(
            schemaVersion: currentSchemaVersion,
            runID: evidence.runID,
            rootIdentityDigest: validatedWitness.rootIdentityDigest,
            namespaceID: validatedWitness.namespaceID,
            localStoreID: validatedWitness.localStoreID,
            migrationEpochDigest: validatedWitness.migrationEpochDigest,
            manifestDigest: validatedWitness.manifestDigest,
            lineageDigest: validatedWitness.lineageDigest,
            parityDigest: validatedWitness.parityDigest,
            backupDigest: validatedWitness.backupDigest,
            writerLockDigest: validatedWitness.writerLockDigest,
            witnessDigest: validatedWitness.selfDigest,
            preparingHighWaterDigest:
                validatedPreparation.selfDigest,
            fixtureRunAuthorityDigest:
                evidence.fixtureRunAuthorityDigest,
            databaseIdentityDigest: evidence.databaseIdentityDigest,
            snapshotDigest: evidence.snapshotDigest
        )
        return Self(
            schemaVersion: material.schemaVersion,
            runID: material.runID,
            rootIdentityDigest: material.rootIdentityDigest,
            namespaceID: material.namespaceID,
            localStoreID: material.localStoreID,
            migrationEpochDigest: material.migrationEpochDigest,
            manifestDigest: material.manifestDigest,
            lineageDigest: material.lineageDigest,
            parityDigest: material.parityDigest,
            backupDigest: material.backupDigest,
            writerLockDigest: material.writerLockDigest,
            witnessDigest: material.witnessDigest,
            preparingHighWaterDigest:
                material.preparingHighWaterDigest,
            fixtureRunAuthorityDigest:
                material.fixtureRunAuthorityDigest,
            databaseIdentityDigest: material.databaseIdentityDigest,
            snapshotDigest: material.snapshotDigest,
            receiptDigest: try digest(material)
        )
    }

    func canonicalJSONData() throws -> Data {
        try validated()
        return try Self.encoder.encode(self)
    }

    static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        guard data.count <= 16 * 1_024 else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        let receipt: Self
        do {
            receipt = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        try receipt.validated()
        guard try encoder.encode(receipt) == data else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        return receipt
    }

    private func validated() throws {
        let material = Material(
            schemaVersion: schemaVersion,
            runID: runID,
            rootIdentityDigest: rootIdentityDigest,
            namespaceID: namespaceID,
            localStoreID: localStoreID,
            migrationEpochDigest: migrationEpochDigest,
            manifestDigest: manifestDigest,
            lineageDigest: lineageDigest,
            parityDigest: parityDigest,
            backupDigest: backupDigest,
            writerLockDigest: writerLockDigest,
            witnessDigest: witnessDigest,
            preparingHighWaterDigest: preparingHighWaterDigest,
            fixtureRunAuthorityDigest: fixtureRunAuthorityDigest,
            databaseIdentityDigest: databaseIdentityDigest,
            snapshotDigest: snapshotDigest
        )
        guard schemaVersion == Self.currentSchemaVersion,
              !localStoreID.isEmpty,
              [
                  rootIdentityDigest,
                  namespaceID,
                  migrationEpochDigest,
                  manifestDigest,
                  lineageDigest,
                  parityDigest,
                  backupDigest,
                  writerLockDigest,
                  witnessDigest,
                  preparingHighWaterDigest,
                  fixtureRunAuthorityDigest,
                  databaseIdentityDigest,
                  snapshotDigest,
                  receiptDigest,
              ].allSatisfy(Self.isDigest),
              receiptDigest == (try Self.digest(material)) else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func digest(_ material: Material) throws -> String {
        var data = Data(
            "LocalJournal.ManagedAuthority.SQLiteCommitReceipt.v1\0".utf8
        )
        data.append(try encoder.encode(material))
        return SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }

    private struct Material: Codable {
        let schemaVersion: Int
        let runID: UUID
        let rootIdentityDigest: String
        let namespaceID: String
        let localStoreID: String
        let migrationEpochDigest: String
        let manifestDigest: String
        let lineageDigest: String
        let parityDigest: String
        let backupDigest: String
        let writerLockDigest: String
        let witnessDigest: String
        let preparingHighWaterDigest: String
        let fixtureRunAuthorityDigest: String
        let databaseIdentityDigest: String
        let snapshotDigest: String
    }
}

/// Task-owned local-only lease that freezes one SQLite WAL snapshot between
/// parity verification and a later authority decision.
///
/// The guarded source first holds a WAL read snapshot while SQLite online
/// backup derives the evidence, then atomically upgrades that same snapshot to
/// a write lease. A concurrent commit makes the upgrade fail rather than
/// letting a stale snapshot cross. This primitive is intentionally not wired
/// to shipping composition or authority cutover yet.
final class JournalManagedAuthoritySQLiteSnapshotLease:
    @unchecked Sendable
{
    typealias FaultInjector =
        @Sendable (JournalManagedAuthoritySQLiteSnapshotLeaseCheckpoint) throws
            -> Void

    let evidence: JournalManagedAuthoritySQLiteSnapshotEvidence

    private let stateLock = NSLock()
    private let runVerification: JournalTaskOwnedFixtureRunVerification
    private let maximumSnapshotBytes: Int
    private let faultInjector: FaultInjector?
    private let mainAnchor: FileAnchor
    private let sidecarAnchors: [SidecarAnchor]
    private let identityGuard: SQLiteIdentityGuard
    private let rawTripletQuarantine: RawTripletQuarantine
    private let baselineTotalChanges: Int64
    private var database: OpaquePointer?
    private var preservationResourcesAbandoned = false
    private var rawTripletWasPublished = false
    private var currentDisposition:
        JournalManagedAuthoritySQLiteSnapshotLeaseDisposition

    var disposition: JournalManagedAuthoritySQLiteSnapshotLeaseDisposition {
        stateLock.withLock { currentDisposition }
    }

    var identityGuardObservation:
        JournalManagedAuthoritySQLiteIdentityGuardObservation
    {
        identityGuard.observation
    }

    var identityGuardVFSNameForTesting: String {
        identityGuard.vfsName
    }

    var preservationResourcesAbandonedForTesting: Bool {
        stateLock.withLock { preservationResourcesAbandoned }
    }

    var rawTripletWasPublishedForTesting: Bool {
        stateLock.withLock { rawTripletWasPublished }
    }

    func armPostSyncMutationForTesting(
        _ target: JournalManagedAuthoritySQLitePostSyncMutationTarget
    ) {
        identityGuard.armPostSyncMutationForTesting(target)
    }

    func armPostCloseMutationForTesting(
        _ target: JournalManagedAuthoritySQLitePostSyncMutationTarget
    ) {
        identityGuard.armPostCloseMutationForTesting(target)
    }

    private init(
        evidence: JournalManagedAuthoritySQLiteSnapshotEvidence,
        runVerification: JournalTaskOwnedFixtureRunVerification,
        maximumSnapshotBytes: Int,
        faultInjector: FaultInjector?,
        mainAnchor: FileAnchor,
        sidecarAnchors: [SidecarAnchor],
        identityGuard: SQLiteIdentityGuard,
        rawTripletQuarantine: RawTripletQuarantine,
        baselineTotalChanges: Int64,
        database: OpaquePointer
    ) {
        self.evidence = evidence
        self.runVerification = runVerification
        self.maximumSnapshotBytes = maximumSnapshotBytes
        self.faultInjector = faultInjector
        self.mainAnchor = mainAnchor
        self.sidecarAnchors = sidecarAnchors
        self.identityGuard = identityGuard
        self.rawTripletQuarantine = rawTripletQuarantine
        self.baselineTotalChanges = baselineTotalChanges
        self.database = database
        self.currentDisposition = .holdingVerification
    }

    deinit {
        stateLock.withLock {
            guard database != nil else { return }
            if currentDisposition == .poisoned,
               !publishPoisonedTriplet(stage: "deinit") {
                abandonPreservationResources()
                return
            }
            let rollback = executeIfOpen("ROLLBACK")
            let close = closeResources()
            if currentDisposition != .completed {
                currentDisposition =
                    rollback == SQLITE_OK && close == SQLITE_OK
                    ? .aborted
                    : .poisoned
            }
        }
    }

    static func acquireTaskOwned(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        maximumSnapshotBytes: Int = 512 * 1_024 * 1_024,
        faultInjector: FaultInjector? = nil,
        rawTripletIncidentIDGeneratorForTesting:
            (@Sendable () -> UUID)? = nil,
        rawTripletAfterFixedChildrenCreatedForTesting:
            (@Sendable (Int32) throws -> Void)? = nil
    ) throws -> JournalManagedAuthoritySQLiteSnapshotLease {
        guard maximumSnapshotBytes > 0 else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .snapshotTooLarge
        }
        try runVerification.revalidate()
        let layout = runVerification.layout
        let fixtureDigest = try runVerification.fixtureRunAuthorityDigest()
        let allocatedDatabaseURL = layout.databaseURL.standardizedFileURL
        let databaseURL = try canonicalDatabaseURL(
            allocatedDatabaseURL
        )
        let rawTripletQuarantine = try RawTripletQuarantine(
            layout: layout,
            fixtureRunAuthorityDigest: fixtureDigest,
            maximumMemberBytes: maximumSnapshotBytes,
            recoveryDirectoryDescriptorValidator: { descriptor in
                try runVerification.requireAuthenticatedRecoveryDirectory(
                    descriptor: descriptor
                )
            },
            incidentIDGenerator:
                rawTripletIncidentIDGeneratorForTesting ?? { UUID() },
            afterFixedChildrenCreatedForTesting:
                rawTripletAfterFixedChildrenCreatedForTesting
        )
        let identityGuard = try SQLiteIdentityGuard(
            databaseURL: databaseURL
        )
        try runVerification.revalidate()
        try identityGuard.validate(requireSQLiteObservations: false)
        let mainAnchor = try FileAnchor.openRequired(
            at: databaseURL,
            error: .unsafeDatabase
        )
        let sidecarURLs = ["-wal", "-shm"].map {
            URL(fileURLWithPath: databaseURL.path + $0)
        }
        let beforeSidecars: [SidecarAnchor]
        do {
            beforeSidecars = try captureSidecars(sidecarURLs)
        } catch {
            mainAnchor.close()
            throw error
        }

        var database: OpaquePointer?
        var transactionStarted = false
        var retainedSidecars: [SidecarAnchor] = []
        do {
            try faultInjector?(.afterIdentityGuardArmedBeforeSQLiteOpen)
            try identityGuard.validate(requireSQLiteObservations: false)
            try runVerification.revalidate()
            let openResult = sqlite3_open_v2(
                databaseURL.path,
                &database,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
                    | SQLITE_OPEN_EXRESCODE | SQLITE_OPEN_NOFOLLOW,
                identityGuard.vfsName
            )
            guard openResult == SQLITE_OK, let opened = database else {
                throw sqliteError(
                    database,
                    fallback: openResult,
                    stage: "open source"
                )
            }
            try identityGuard.validate(requireSQLiteObservations: false)
            try runVerification.revalidate()
            try requirePersistentWAL(opened)
            let busyTimeout = sqlite3_busy_timeout(opened, 5_000)
            guard busyTimeout == SQLITE_OK else {
                throw sqliteError(
                    opened,
                    fallback: busyTimeout,
                    stage: "configure busy timeout"
                )
            }
            try execute(opened, "PRAGMA trusted_schema = OFF", stage: "harden")
            try execute(
                opened,
                "PRAGMA foreign_keys = ON",
                stage: "configure foreign keys"
            )
            try execute(
                opened,
                "PRAGMA synchronous = FULL",
                stage: "configure synchronous"
            )
            try execute(
                opened,
                "PRAGMA temp_store = MEMORY",
                stage: "configure temp store"
            )
            guard try journalMode(opened) == "wal" else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .unsupportedJournalMode
            }
            try execute(
                opened,
                "SELECT count(*) FROM sqlite_schema",
                stage: "force guarded WAL/SHM observation"
            )
            try identityGuard.validate(requireSQLiteObservations: true)
            try runVerification.revalidate()
            let connectionConfiguration =
                JournalManagedAuthoritySQLiteConnectionConfiguration(
                    foreignKeysEnabled:
                        try pragmaInteger(opened, "foreign_keys") == 1,
                    synchronous:
                        try pragmaInteger(opened, "synchronous"),
                    tempStore:
                        try pragmaInteger(opened, "temp_store"),
                    busyTimeoutMilliseconds:
                        try pragmaInteger(opened, "busy_timeout")
                )
            guard connectionConfiguration
                    == JournalManagedAuthoritySQLiteConnectionConfiguration(
                        foreignKeysEnabled: true,
                        synchronous: 2,
                        tempStore: 2,
                        busyTimeoutMilliseconds: 5_000
                    ) else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .unsupportedConnectionConfiguration
            }
            try execute(opened, "BEGIN", stage: "begin snapshot read")
            transactionStarted = true
            try execute(
                opened,
                "SELECT count(*) FROM sqlite_schema",
                stage: "establish snapshot read"
            )

            let snapshotDigest = try snapshotDigest(
                sourceDatabase: opened,
                fixtureRunAuthorityDigest: fixtureDigest,
                maximumBytes: maximumSnapshotBytes
            )
            do {
                try faultInjector?(
                    .afterSnapshotBackupBeforeWriterUpgrade
                )
            } catch {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .injectedFailure(
                        .afterSnapshotBackupBeforeWriterUpgrade
                    )
            }
            try execute(
                opened,
                """
                UPDATE journal_scope
                SET updated_at_ms = updated_at_ms
                WHERE singleton_key = 1
                """,
                stage: "upgrade snapshot to writer lease"
            )
            let baselineTotalChanges = sqlite3_total_changes64(opened)
            guard sqlite3_txn_state(opened, "main") == SQLITE_TXN_WRITE else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .unsupportedConnectionConfiguration
            }
            retainedSidecars = try captureSidecars(sidecarURLs)
            try requireCompatibleSidecars(
                before: beforeSidecars,
                after: retainedSidecars
            )
            beforeSidecars.forEach { $0.close() }
            try identityGuard.validate(requireSQLiteObservations: true)
            try runVerification.revalidate()
            try mainAnchor.revalidate(error: .unsafeDatabase)
            for sidecar in retainedSidecars {
                try sidecar.revalidate()
            }

            let evidence = JournalManagedAuthoritySQLiteSnapshotEvidence(
                runID: layout.runID,
                databaseURL: databaseURL,
                fixtureRunAuthorityDigest: fixtureDigest,
                databaseIdentityDigest: mainAnchor.identityDigest,
                snapshotDigest: snapshotDigest,
                connectionConfiguration: connectionConfiguration
            )
            return JournalManagedAuthoritySQLiteSnapshotLease(
                evidence: evidence,
                runVerification: runVerification,
                maximumSnapshotBytes: maximumSnapshotBytes,
                faultInjector: faultInjector,
                mainAnchor: mainAnchor,
                sidecarAnchors: retainedSidecars,
                identityGuard: identityGuard,
                rawTripletQuarantine: rawTripletQuarantine,
                baselineTotalChanges: baselineTotalChanges,
                database: opened
            )
        } catch {
            let acquisitionError = error
            let retainedGuardError: Error?
            do {
                try identityGuard.validate(
                    requireSQLiteObservations: false
                )
                retainedGuardError = nil
            } catch {
                retainedGuardError = error
            }
            beforeSidecars.forEach { $0.close() }
            retainedSidecars.forEach { $0.close() }
            var cleanupResult = SQLITE_OK
            if transactionStarted, let database {
                if sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                    != SQLITE_OK {
                    cleanupResult = SQLITE_IOERR
                }
            }
            if let database {
                if sqlite3_close_v2(database) == SQLITE_OK {
                    if identityGuard.destroy() != SQLITE_OK {
                        cleanupResult = SQLITE_IOERR
                    }
                } else {
                    identityGuard.abandonAfterIndeterminateSQLiteClose()
                    cleanupResult = SQLITE_IOERR
                }
            } else if identityGuard.destroy() != SQLITE_OK {
                cleanupResult = SQLITE_IOERR
            }
            mainAnchor.close()
            rawTripletQuarantine.discardUnused()
            if cleanupResult != SQLITE_OK {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .releaseOutcomeIndeterminate
            }
            throw retainedGuardError ?? acquisitionError
        }
    }

    /// Revalidates the exact retained SQLite snapshot without transferring it
    /// into an authority-decision state. This narrow check is available only
    /// while the lease remains verification-only.
    func revalidateHeldSnapshot() throws {
        try stateLock.withLock {
            guard currentDisposition == .holdingVerification else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .invalidLeaseState
            }
            do {
                try revalidateSnapshot()
            } catch {
                currentDisposition = .poisoned
                throw error
            }
        }
    }

    func transferToAuthorityDecision() throws {
        try stateLock.withLock {
            guard currentDisposition == .holdingVerification else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .invalidLeaseState
            }
            do {
                try revalidateSnapshot()
                currentDisposition = .holdingAuthorityDecision
            } catch {
                currentDisposition = .poisoned
                throw error
            }
        }
    }

    func completeAuthorityDecision(
        expectedEvidence: JournalManagedAuthoritySQLiteSnapshotEvidence
    ) throws {
        try stateLock.withLock {
            guard currentDisposition == .holdingAuthorityDecision else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .invalidLeaseState
            }
            guard expectedEvidence == evidence else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .evidenceMismatch
            }
            do {
                try revalidateSnapshot()
            } catch {
                currentDisposition = .poisoned
                throw error
            }

            do {
                try faultInjector?(.beforeDecisionRelease)
            } catch {
                let rollback = executeIfOpen("ROLLBACK")
                let close = closeResources()
                currentDisposition =
                    rollback == SQLITE_OK && close == SQLITE_OK
                    ? .aborted
                    : .poisoned
                if rollback != SQLITE_OK || close != SQLITE_OK {
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .injectedFailure(.beforeDecisionRelease)
            }
            do {
                try identityGuard.validate(
                    requireSQLiteObservations: true
                )
            } catch {
                let rollback = executeIfOpen("ROLLBACK")
                let close = closeResources()
                currentDisposition =
                    rollback == SQLITE_OK && close == SQLITE_OK
                    ? .aborted
                    : .poisoned
                if rollback != SQLITE_OK || close != SQLITE_OK {
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                throw error
            }

            let commit = executeIfOpen("COMMIT")
            guard commit == SQLITE_OK else {
                currentDisposition = .poisoned
                guard publishPoisonedTriplet(
                    stage: "completeAuthorityDecision.COMMIT"
                ) else {
                    abandonPreservationResources()
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .releaseOutcomeIndeterminate
            }
            do {
                try identityGuard.validate(
                    requireSQLiteObservations: true
                )
            } catch {
                currentDisposition = .poisoned
                guard publishPoisonedTriplet(
                    stage: "completeAuthorityDecision.postCOMMIT"
                ) else {
                    abandonPreservationResources()
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .releaseOutcomeIndeterminate
            }
            let closeResult = closeResources()
            guard closeResult == SQLITE_OK else {
                currentDisposition = .poisoned
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .releaseOutcomeIndeterminate
            }
            currentDisposition = .completed
        }
    }

    /// Commits the exact prepared external witness receipt and the local
    /// authority-mode flip through the already-held SQLite connection. No
    /// second writer connection is opened between snapshot verification and
    /// COMMIT.
    func commitManagedLocalAuthority(
        witness: JournalManagedAuthorityWitness,
        preparation: JournalManagedAuthorityHighWaterRecord,
        rootID: JournalRootID
    ) throws -> JournalManagedAuthoritySQLiteCommitReceiptV1 {
        try stateLock.withLock {
            guard currentDisposition == .holdingAuthorityDecision,
                  let database else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .invalidLeaseState
            }
            do {
                try revalidateSnapshot()
                let receipt =
                    try JournalManagedAuthoritySQLiteCommitReceiptV1.issue(
                        witness: witness,
                        preparation: preparation,
                        rootID: rootID,
                        evidence: evidence
                    )
                try requireLegacyScope(
                    database,
                    receipt: receipt
                )
                guard try storedAuthorityReceipt(database) == nil else {
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .evidenceMismatch
                }
                try insertAuthorityReceipt(
                    database,
                    receipt: receipt
                )
                try inject(
                    .afterAuthorityReceiptInsertedBeforeMode
                )
                try identityGuard.validate(
                    requireSQLiteObservations: true
                )
                try updateAuthorityMode(
                    database,
                    receipt: receipt
                )
                try requirePreparedAuthorityWrite(
                    database,
                    receipt: receipt
                )
                try inject(
                    .afterAuthorityModeUpdatedBeforeCommit
                )
                try identityGuard.validate(
                    requireSQLiteObservations: true
                )

                let commit = executeIfOpen("COMMIT")
                guard commit == SQLITE_OK else {
                    currentDisposition = .poisoned
                    guard publishPoisonedTriplet(
                        stage: "commitManagedLocalAuthority.COMMIT"
                    ) else {
                        abandonPreservationResources()
                        throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                            .releaseOutcomeIndeterminate
                    }
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                do {
                    try identityGuard.validate(
                        requireSQLiteObservations: true
                    )
                } catch {
                    currentDisposition = .poisoned
                    guard publishPoisonedTriplet(
                        stage: "commitManagedLocalAuthority.postCOMMIT"
                    ) else {
                        abandonPreservationResources()
                        throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                            .releaseOutcomeIndeterminate
                    }
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                let close = closeResources()
                guard close == SQLITE_OK else {
                    currentDisposition = .poisoned
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                currentDisposition = .completed
                return receipt
            } catch let error {
                if currentDisposition == .poisoned {
                    throw error
                }
                let rollback = executeIfOpen("ROLLBACK")
                let close = closeResources()
                guard rollback == SQLITE_OK, close == SQLITE_OK else {
                    currentDisposition = .poisoned
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                currentDisposition = .aborted
                throw error
            }
        }
    }

    func abortAuthorityDecision() throws {
        try stateLock.withLock {
            guard currentDisposition == .holdingVerification
                    || currentDisposition == .holdingAuthorityDecision
                    || currentDisposition == .poisoned else {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .invalidLeaseState
            }
            if currentDisposition == .poisoned {
                guard publishPoisonedTriplet(
                    stage: "abortAuthorityDecision"
                ) else {
                    // The exact original SQLite handles are now the last
                    // recoverable evidence. Deliberately leak the fixture-only
                    // connection, VFS, anchors, and pending incident rather
                    // than closing away those bytes.
                    abandonPreservationResources()
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                let rollback = executeIfOpen("ROLLBACK")
                let close = closeResources()
                currentDisposition = .poisoned
                guard rollback == SQLITE_OK, close == SQLITE_OK else {
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .releaseOutcomeIndeterminate
                }
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .releaseOutcomeIndeterminate
            }
            let rollback = executeIfOpen("ROLLBACK")
            let close = closeResources()
            guard rollback == SQLITE_OK, close == SQLITE_OK else {
                currentDisposition = .poisoned
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .releaseOutcomeIndeterminate
            }
            currentDisposition = .aborted
        }
    }

    private func publishPoisonedTriplet(stage: String) -> Bool {
        if rawTripletWasPublished { return true }
        do {
            try rawTripletQuarantine.publish(
                runID: evidence.runID,
                sourceAnchors: try requiredRawTripletAnchors(),
                safetyReason: "namespace-or-release-outcome-poison",
                safetyStage: stage,
                faultInjector: { [faultInjector] in
                    try faultInjector?(
                        .afterRawTripletMembersSynchronizedBeforeManifestPublish
                    )
                }
            )
            rawTripletWasPublished = true
            return true
        } catch {
            return false
        }
    }

    private func abandonPreservationResources() {
        database = nil
        preservationResourcesAbandoned = true
        identityGuard.abandonAfterIndeterminateSQLiteClose()
        rawTripletQuarantine.abandonPendingIncident()
    }

    private func requiredRawTripletAnchors() throws
        -> [JournalManagedAuthoritySQLiteRawTripletSource]
    {
        guard sidecarAnchors.count == 2,
              let wal = sidecarAnchors.first(where: {
                  $0.suffix == "-wal"
              })?.file,
              let shm = sidecarAnchors.first(where: {
                  $0.suffix == "-shm"
              })?.file else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .releaseOutcomeIndeterminate
        }
        return [
            JournalManagedAuthoritySQLiteRawTripletSource(
                name: "journal.sqlite",
                descriptor: mainAnchor.descriptor
            ),
            JournalManagedAuthoritySQLiteRawTripletSource(
                name: "journal.sqlite-wal",
                descriptor: wal.descriptor
            ),
            JournalManagedAuthoritySQLiteRawTripletSource(
                name: "journal.sqlite-shm",
                descriptor: shm.descriptor
            ),
        ]
    }

    private func revalidateSnapshot() throws {
        guard let database else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .invalidLeaseState
        }
        try runVerification.revalidate()
        try identityGuard.validate(requireSQLiteObservations: true)
        guard sqlite3_txn_state(database, "main") == SQLITE_TXN_WRITE,
              sqlite3_total_changes64(database)
                == baselineTotalChanges else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .snapshotChanged
        }
        try mainAnchor.revalidate(error: .unsafeDatabase)
        for sidecar in sidecarAnchors {
            try sidecar.revalidate()
        }
        try runVerification.revalidate()
        try identityGuard.validate(requireSQLiteObservations: true)
        try mainAnchor.revalidate(error: .unsafeDatabase)
        for sidecar in sidecarAnchors {
            try sidecar.revalidate()
        }
    }

    @discardableResult
    private func closeResources() -> Int32 {
        let closeResult: Int32
        if let database {
            closeResult = sqlite3_close_v2(database)
            if closeResult == SQLITE_OK {
                self.database = nil
            } else {
                identityGuard.abandonAfterIndeterminateSQLiteClose()
            }
        } else {
            closeResult = SQLITE_OK
        }
        let guardResult = closeResult == SQLITE_OK
            ? identityGuard.destroy(requireCleanSafety: true)
            : SQLITE_IOERR
        var postDestroySafetyFailed = false
        do {
            try faultInjector?(
                .afterIdentityGuardDestroyedBeforeSwiftAnchorsClose
            )
            try runVerification.revalidate()
            try mainAnchor.revalidate(error: .unsafeDatabase)
            for sidecar in sidecarAnchors {
                try sidecar.revalidate()
            }
            try runVerification.revalidate()
        } catch {
            postDestroySafetyFailed = true
        }
        if (closeResult != SQLITE_OK || guardResult != SQLITE_OK
                || postDestroySafetyFailed),
           !rawTripletWasPublished {
            guard publishPoisonedTriplet(stage: "closeResources") else {
                abandonPreservationResources()
                return SQLITE_IOERR
            }
        }
        if closeResult != SQLITE_OK {
            database = nil
            preservationResourcesAbandoned = true
        }
        mainAnchor.close()
        sidecarAnchors.forEach { $0.close() }
        rawTripletQuarantine.discardUnused()
        return closeResult == SQLITE_OK && guardResult == SQLITE_OK
                && !postDestroySafetyFailed
            ? SQLITE_OK
            : SQLITE_IOERR
    }

    private func executeIfOpen(_ sql: String) -> Int32 {
        guard let database else { return SQLITE_OK }
        return sqlite3_exec(database, sql, nil, nil, nil)
    }

    private func inject(
        _ checkpoint: JournalManagedAuthoritySQLiteSnapshotLeaseCheckpoint
    ) throws {
        do {
            try faultInjector?(checkpoint)
        } catch {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .injectedFailure(checkpoint)
        }
    }

    private func requireLegacyScope(
        _ database: OpaquePointer,
        receipt: JournalManagedAuthoritySQLiteCommitReceiptV1
    ) throws {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            """
            SELECT namespace_id, local_store_id, migration_epoch, authority_mode
            FROM journal_scope
            """,
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw Self.sqliteError(
                database,
                fallback: result,
                stage: "prepare authority identity"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              Self.columnText(statement, 0) == receipt.namespaceID,
              Self.columnText(statement, 1) == receipt.localStoreID,
              Self.columnText(statement, 2)
                == receipt.migrationEpochDigest,
              sqlite3_column_int64(statement, 3)
                == Int64(
                    JournalManagedLocalAuthorityMode
                        .legacyFilePrimary.sqliteCode
                ),
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
    }

    private func storedAuthorityReceipt(
        _ database: OpaquePointer
    ) throws -> Data? {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            "SELECT value FROM store_meta WHERE key = ?",
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw Self.sqliteError(
                database,
                fallback: result,
                stage: "prepare authority receipt read"
            )
        }
        defer { sqlite3_finalize(statement) }
        try Self.bindText(
            JournalManagedAuthoritySQLiteCommitReceiptV1.storeMetaKey,
            statement: statement,
            index: 1,
            database: database,
            stage: "bind authority receipt key"
        )
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW,
              let bytes = sqlite3_column_blob(statement, 0) else {
            throw Self.sqliteError(
                database,
                fallback: step,
                stage: "read authority receipt"
            )
        }
        let data = Data(
            bytes: bytes,
            count: Int(sqlite3_column_bytes(statement, 0))
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        return data
    }

    private func insertAuthorityReceipt(
        _ database: OpaquePointer,
        receipt: JournalManagedAuthoritySQLiteCommitReceiptV1
    ) throws {
        let data = try receipt.canonicalJSONData()
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            "INSERT INTO store_meta (key, value) VALUES (?, ?)",
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw Self.sqliteError(
                database,
                fallback: result,
                stage: "prepare authority receipt insert"
            )
        }
        defer { sqlite3_finalize(statement) }
        try Self.bindText(
            JournalManagedAuthoritySQLiteCommitReceiptV1.storeMetaKey,
            statement: statement,
            index: 1,
            database: database,
            stage: "bind authority receipt key"
        )
        let bind = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(
                statement,
                2,
                bytes.baseAddress,
                Int32(bytes.count),
                SQLITE_TRANSIENT_MANAGED_AUTHORITY_SNAPSHOT
            )
        }
        guard bind == SQLITE_OK else {
            throw Self.sqliteError(
                database,
                fallback: bind,
                stage: "bind authority receipt"
            )
        }
        let step = sqlite3_step(statement)
        guard step == SQLITE_DONE else {
            throw Self.sqliteError(
                database,
                fallback: step,
                stage: "insert authority receipt"
            )
        }
    }

    private func updateAuthorityMode(
        _ database: OpaquePointer,
        receipt: JournalManagedAuthoritySQLiteCommitReceiptV1
    ) throws {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            """
            UPDATE journal_scope
            SET authority_mode = ?, updated_at_ms = MAX(updated_at_ms, ?)
            WHERE namespace_id = ? AND local_store_id = ?
              AND migration_epoch = ? AND authority_mode = ?
            """,
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw Self.sqliteError(
                database,
                fallback: result,
                stage: "prepare authority mode update"
            )
        }
        defer { sqlite3_finalize(statement) }
        let managed = sqlite3_bind_int64(
            statement,
            1,
            Int64(
                JournalManagedLocalAuthorityMode
                    .managedLocalPrimary.sqliteCode
            )
        )
        let timestamp = sqlite3_bind_int64(
            statement,
            2,
            Int64(Date().timeIntervalSince1970 * 1_000)
        )
        guard managed == SQLITE_OK, timestamp == SQLITE_OK else {
            throw Self.sqliteError(
                database,
                fallback: managed == SQLITE_OK ? timestamp : managed,
                stage: "bind authority mode"
            )
        }
        for (index, value) in [
            receipt.namespaceID,
            receipt.localStoreID,
            receipt.migrationEpochDigest,
        ].enumerated() {
            try Self.bindText(
                value,
                statement: statement,
                index: Int32(index + 3),
                database: database,
                stage: "bind authority identity"
            )
        }
        let legacy = sqlite3_bind_int64(
            statement,
            6,
            Int64(
                JournalManagedLocalAuthorityMode
                    .legacyFilePrimary.sqliteCode
            )
        )
        guard legacy == SQLITE_OK else {
            throw Self.sqliteError(
                database,
                fallback: legacy,
                stage: "bind legacy authority mode"
            )
        }
        let step = sqlite3_step(statement)
        guard step == SQLITE_DONE, sqlite3_changes(database) == 1 else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
    }

    private func requirePreparedAuthorityWrite(
        _ database: OpaquePointer,
        receipt: JournalManagedAuthoritySQLiteCommitReceiptV1
    ) throws {
        guard try storedAuthorityReceipt(database)
                == receipt.canonicalJSONData() else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            """
            SELECT namespace_id, local_store_id, migration_epoch, authority_mode
            FROM journal_scope
            """,
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw Self.sqliteError(
                database,
                fallback: result,
                stage: "prepare committed authority readback"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              Self.columnText(statement, 0) == receipt.namespaceID,
              Self.columnText(statement, 1) == receipt.localStoreID,
              Self.columnText(statement, 2)
                == receipt.migrationEpochDigest,
              sqlite3_column_int64(statement, 3)
                == Int64(
                    JournalManagedLocalAuthorityMode
                        .managedLocalPrimary.sqliteCode
                ),
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .evidenceMismatch
        }
    }

    private static func bindText(
        _ value: String,
        statement: OpaquePointer,
        index: Int32,
        database: OpaquePointer,
        stage: String
    ) throws {
        let result = value.withCString {
            sqlite3_bind_text(
                statement,
                index,
                $0,
                -1,
                SQLITE_TRANSIENT_MANAGED_AUTHORITY_SNAPSHOT
            )
        }
        guard result == SQLITE_OK else {
            throw sqliteError(
                database,
                fallback: result,
                stage: stage
            )
        }
    }

    private static func columnText(
        _ statement: OpaquePointer,
        _ index: Int32
    ) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let value = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: value)
    }
}

private let SQLITE_TRANSIENT_MANAGED_AUTHORITY_SNAPSHOT =
    unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private extension JournalManagedAuthoritySQLiteSnapshotLease {
    final class SQLiteIdentityGuard: @unchecked Sendable {
        private let stateLock = NSLock()
        private var guardPointer: OpaquePointer?
        let vfsName: String

        init(databaseURL: URL) throws {
            let managedURL = databaseURL.deletingLastPathComponent()
            let runURL = managedURL.deletingLastPathComponent()
            let runsURL = runURL.deletingLastPathComponent()
            let issuerURL = runsURL.deletingLastPathComponent()
            let issuerParentURL = issuerURL.deletingLastPathComponent()
            var created: OpaquePointer?
            let result = issuerParentURL.path.withCString { issuerParent in
                issuerURL.lastPathComponent.withCString { issuer in
                    runsURL.lastPathComponent.withCString { runs in
                        runURL.lastPathComponent.withCString { run in
                            managedURL.lastPathComponent.withCString {
                                managed in
                                databaseURL.lastPathComponent.withCString {
                                    database in
                                    LJSQLiteIdentityGuardCreate(
                                        issuerParent,
                                        issuer,
                                        runs,
                                        run,
                                        managed,
                                        database,
                                        &created
                                    )
                                }
                            }
                        }
                    }
                }
            }
            guard result == LJSQLiteIdentityGuardResultOK,
                  let created,
                  let name = LJSQLiteIdentityGuardVFSName(created) else {
                throw Self.error(for: result)
            }
            guardPointer = created
            vfsName = String(cString: name)
        }

        deinit {
            _ = stateLock.withLock {
                guard let guardPointer else { return SQLITE_OK }
                var finalSafety = LJSQLiteIdentityGuardResultOK
                let cleanup = LJSQLiteIdentityGuardDestroy(
                    guardPointer,
                    &finalSafety
                )
                self.guardPointer = nil
                return cleanup == LJSQLiteIdentityGuardResultOK
                    ? SQLITE_OK
                    : SQLITE_IOERR
            }
        }

        func validate(requireSQLiteObservations: Bool) throws {
            let result = stateLock.withLock {
                guard let guardPointer else {
                    return LJSQLiteIdentityGuardResultInvalidArgument
                }
                return LJSQLiteIdentityGuardValidate(
                    guardPointer,
                    requireSQLiteObservations ? 1 : 0
                )
            }
            guard result == LJSQLiteIdentityGuardResultOK else {
                throw Self.error(for: result)
            }
        }

        var observation:
            JournalManagedAuthoritySQLiteIdentityGuardObservation
        {
            stateLock.withLock {
                guard let guardPointer else {
                    return JournalManagedAuthoritySQLiteIdentityGuardObservation(
                        mainOpenCount: 0,
                        walOpenCount: 0,
                        mainShmMapCount: 0,
                        unexpectedDeleteCount: 0
                    )
                }
                let value = LJSQLiteIdentityGuardGetObservation(
                    guardPointer
                )
                return JournalManagedAuthoritySQLiteIdentityGuardObservation(
                    mainOpenCount: Int(value.mainOpenCount),
                    walOpenCount: Int(value.walOpenCount),
                    mainShmMapCount: Int(value.mainShmMapCount),
                    unexpectedDeleteCount:
                        Int(value.unexpectedDeleteCount)
                )
            }
        }

        func armPostSyncMutationForTesting(
            _ target: JournalManagedAuthoritySQLitePostSyncMutationTarget
        ) {
            let cTarget: LJSQLiteIdentityGuardPostSyncMutationTarget
            switch target {
            case .main:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationMain
            case .wal:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationWAL
            case .shm:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationSHM
            case .managed:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationManaged
            case .run:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationRun
            }
            stateLock.withLock {
                guard let guardPointer else { return }
                LJSQLiteIdentityGuardSetPostSyncMutationForTesting(
                    guardPointer,
                    cTarget
                )
            }
        }

        func armPostCloseMutationForTesting(
            _ target: JournalManagedAuthoritySQLitePostSyncMutationTarget
        ) {
            let cTarget: LJSQLiteIdentityGuardPostSyncMutationTarget
            switch target {
            case .main:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationMain
            case .wal:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationWAL
            case .shm:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationSHM
            case .managed:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationManaged
            case .run:
                cTarget = LJSQLiteIdentityGuardPostSyncMutationRun
            }
            stateLock.withLock {
                guard let guardPointer else { return }
                LJSQLiteIdentityGuardSetPostCloseMutationForTesting(
                    guardPointer,
                    cTarget
                )
            }
        }

        @discardableResult
        func destroy(requireCleanSafety: Bool = false) -> Int32 {
            stateLock.withLock {
                guard let guardPointer else { return SQLITE_OK }
                var finalSafety = LJSQLiteIdentityGuardResultOK
                let cleanup = LJSQLiteIdentityGuardDestroy(
                    guardPointer,
                    &finalSafety
                )
                guard cleanup == LJSQLiteIdentityGuardResultOK else {
                    // The C guard deliberately remains allocated/registered
                    // when teardown cannot prove callback safety.
                    self.guardPointer = nil
                    return SQLITE_IOERR
                }
                self.guardPointer = nil
                guard !requireCleanSafety
                        || finalSafety == LJSQLiteIdentityGuardResultOK else {
                    return SQLITE_IOERR
                }
                return SQLITE_OK
            }
        }

        func abandonAfterIndeterminateSQLiteClose() {
            stateLock.withLock {
                // SQLite may still retain the VFS after a failed close. Leaking
                // this fixture-only guard is safer than freeing live callbacks.
                guardPointer = nil
            }
        }

        private static func error(
            for result: LJSQLiteIdentityGuardResult
        ) -> JournalManagedAuthoritySQLiteSnapshotLeaseError {
            switch result {
            case LJSQLiteIdentityGuardResultUnsafeWAL:
                return .unsafeSidecar("-wal")
            case LJSQLiteIdentityGuardResultUnsafeSHM:
                return .unsafeSidecar("-shm")
            case LJSQLiteIdentityGuardResultUnsafeDirectory,
                 LJSQLiteIdentityGuardResultUnsafeMain,
                 LJSQLiteIdentityGuardResultNamespaceChanged:
                return .unsafeDatabase
            default:
                return .sqlite(
                    code: Int32(result.rawValue),
                    stage: "SQLite identity guard"
                )
            }
        }
    }

    final class FileAnchor: @unchecked Sendable {
        let url: URL
        let descriptor: Int32
        let identity: FileIdentity
        let identityDigest: String
        private let closeLock = NSLock()
        private var isClosed = false

        private init(
            url: URL,
            descriptor: Int32,
            identity: FileIdentity
        ) {
            self.url = url
            self.descriptor = descriptor
            self.identity = identity
            self.identityDigest = Self.digest(identity)
        }

        static func openRequired(
            at url: URL,
            error: JournalManagedAuthoritySQLiteSnapshotLeaseError
        ) throws -> FileAnchor {
            guard let value = try openIfPresent(at: url, error: error) else {
                throw error
            }
            return value
        }

        static func openIfPresent(
            at url: URL,
            error: JournalManagedAuthoritySQLiteSnapshotLeaseError
        ) throws -> FileAnchor? {
            var pathInformation = stat()
            var capturedErrno: Int32 = 0
            let pathResult = url.path.withCString { path -> Int32 in
                let result = Darwin.lstat(path, &pathInformation)
                if result != 0 { capturedErrno = errno }
                return result
            }
            if pathResult != 0, capturedErrno == ENOENT {
                return nil
            }
            guard pathResult == 0,
                  isSafeRegular(pathInformation) else {
                throw error
            }
            let descriptor = url.path.withCString {
                Darwin.open(
                    $0,
                    O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
                )
            }
            guard descriptor >= 0 else { throw error }
            var descriptorInformation = stat()
            guard Darwin.fstat(descriptor, &descriptorInformation) == 0,
                  isSafeRegular(descriptorInformation),
                  FileIdentity(pathInformation)
                    == FileIdentity(descriptorInformation) else {
                _ = Darwin.close(descriptor)
                throw error
            }
            return FileAnchor(
                url: url,
                descriptor: descriptor,
                identity: FileIdentity(descriptorInformation)
            )
        }

        func revalidate(
            error: JournalManagedAuthoritySQLiteSnapshotLeaseError
        ) throws {
            var descriptorInformation = stat()
            var pathInformation = stat()
            let pathResult = url.path.withCString {
                Darwin.lstat($0, &pathInformation)
            }
            guard Darwin.fstat(descriptor, &descriptorInformation) == 0,
                  pathResult == 0,
                  Self.isSafeRegular(descriptorInformation),
                  Self.isSafeRegular(pathInformation),
                  FileIdentity(descriptorInformation) == identity,
                  FileIdentity(pathInformation) == identity else {
                throw error
            }
        }

        func close() {
            closeLock.withLock {
                guard !isClosed else { return }
                isClosed = true
                _ = Darwin.close(descriptor)
            }
        }

        private static func isSafeRegular(_ information: stat) -> Bool {
            information.st_mode & S_IFMT == S_IFREG
                && information.st_nlink == 1
        }

        private static func digest(_ identity: FileIdentity) -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            var material = Data(
                "LocalJournal.ManagedAuthority.SQLiteFileIdentity.v1\0".utf8
            )
            material.append((try? encoder.encode(identity)) ?? Data())
            return SHA256.hash(data: material).map {
                String(format: "%02x", $0)
            }.joined()
        }
    }

    struct SidecarAnchor: @unchecked Sendable {
        let suffix: String
        let url: URL
        let file: FileAnchor?

        func revalidate() throws {
            let error = JournalManagedAuthoritySQLiteSnapshotLeaseError
                .unsafeSidecar(suffix)
            if let file {
                try file.revalidate(error: error)
            } else {
                var information = stat()
                var capturedErrno: Int32 = 0
                let result = url.path.withCString { path -> Int32 in
                    let value = Darwin.lstat(path, &information)
                    if value != 0 { capturedErrno = errno }
                    return value
                }
                guard result != 0, capturedErrno == ENOENT else {
                    throw error
                }
            }
        }

        func close() {
            file?.close()
        }
    }

    struct FileIdentity: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanoseconds: Int64
        let generation: UInt32
        let mode: UInt32
        let linkCount: UInt64

        init(_ information: stat) {
            device = UInt64(bitPattern: Int64(information.st_dev))
            inode = UInt64(information.st_ino)
            birthSeconds = Int64(information.st_birthtimespec.tv_sec)
            birthNanoseconds = Int64(information.st_birthtimespec.tv_nsec)
            generation = UInt32(information.st_gen)
            mode = UInt32(information.st_mode)
            linkCount = UInt64(information.st_nlink)
        }
    }

    static func captureSidecars(
        _ urls: [URL]
    ) throws -> [SidecarAnchor] {
        try urls.map { url in
            let suffix = url.path.hasSuffix("-wal") ? "-wal" : "-shm"
            let error = JournalManagedAuthoritySQLiteSnapshotLeaseError
                .unsafeSidecar(suffix)
            return SidecarAnchor(
                suffix: suffix,
                url: url,
                file: try FileAnchor.openIfPresent(at: url, error: error)
            )
        }
    }

    static func canonicalDatabaseURL(
        _ allocatedDatabaseURL: URL
    ) throws -> URL {
        let parentURL = allocatedDatabaseURL.deletingLastPathComponent()
        var resolvedParent = [CChar](
            repeating: 0,
            count: Int(PATH_MAX)
        )
        let resolved = resolvedParent.withUnsafeMutableBufferPointer {
            buffer in
            parentURL.path.withCString {
                Darwin.realpath($0, buffer.baseAddress)
            }
        }
        guard resolved != nil else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .unsafeDatabase
        }
        let resolvedPath = String(
            decoding: resolvedParent.prefix { $0 != 0 }.map {
                UInt8(bitPattern: $0)
            },
            as: UTF8.self
        )
        return URL(
            fileURLWithPath: resolvedPath,
            isDirectory: true
        ).appendingPathComponent(
            allocatedDatabaseURL.lastPathComponent,
            isDirectory: false
        )
    }

    static func requireCompatibleSidecars(
        before: [SidecarAnchor],
        after: [SidecarAnchor]
    ) throws {
        guard before.count == after.count else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .unsafeSidecar("<set>")
        }
        for (old, current) in zip(before, after) {
            if let oldFile = old.file, let currentFile = current.file {
                guard oldFile.identity == currentFile.identity else {
                    throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                        .unsafeSidecar(old.suffix)
                }
            } else if (old.file == nil) != (current.file == nil) {
                throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                    .unsafeSidecar(old.suffix)
            }
        }
    }

    static func execute(
        _ database: OpaquePointer,
        _ sql: String,
        stage: String
    ) throws {
        let result = sqlite3_exec(database, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw sqliteError(database, fallback: result, stage: stage)
        }
    }

    static func journalMode(_ database: OpaquePointer) throws -> String {
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(
            database,
            "PRAGMA journal_mode",
            -1,
            &statement,
            nil
        )
        guard prepareResult == SQLITE_OK, let statement else {
            throw sqliteError(
                database,
                fallback: prepareResult,
                stage: "read journal mode"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else {
            throw sqliteError(
                database,
                fallback: sqlite3_extended_errcode(database),
                stage: "read journal mode"
            )
        }
        return String(cString: text).lowercased()
    }

    static func requirePersistentWAL(_ database: OpaquePointer) throws {
        var enabled: Int32 = 1
        let setResult = sqlite3_file_control(
            database,
            "main",
            SQLITE_FCNTL_PERSIST_WAL,
            &enabled
        )
        var observed: Int32 = -1
        let readResult = sqlite3_file_control(
            database,
            "main",
            SQLITE_FCNTL_PERSIST_WAL,
            &observed
        )
        guard setResult == SQLITE_OK,
              readResult == SQLITE_OK,
              observed == 1 else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .unsupportedConnectionConfiguration
        }
    }

    static func snapshotDigest(
        sourceDatabase: OpaquePointer,
        fixtureRunAuthorityDigest: String,
        maximumBytes: Int
    ) throws -> String {
        var snapshotDatabase: OpaquePointer?
        let openResult = sqlite3_open_v2(
            ":memory:",
            &snapshotDatabase,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
                | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        )
        guard openResult == SQLITE_OK, let snapshotDatabase else {
            if let snapshotDatabase { sqlite3_close_v2(snapshotDatabase) }
            throw sqliteError(
                snapshotDatabase,
                fallback: openResult,
                stage: "open snapshot destination"
            )
        }
        defer { sqlite3_close_v2(snapshotDatabase) }
        guard let backup = sqlite3_backup_init(
            snapshotDatabase,
            "main",
            sourceDatabase,
            "main"
        ) else {
            throw sqliteError(
                snapshotDatabase,
                fallback: sqlite3_extended_errcode(snapshotDatabase),
                stage: "initialize held-source snapshot"
            )
        }
        let stepResult = sqlite3_backup_step(backup, -1)
        let finishResult = sqlite3_backup_finish(backup)
        guard stepResult == SQLITE_DONE else {
            throw sqliteError(
                snapshotDatabase,
                fallback: stepResult,
                stage: "copy held-source snapshot"
            )
        }
        guard finishResult == SQLITE_OK else {
            throw sqliteError(
                snapshotDatabase,
                fallback: finishResult,
                stage: "finish held-source snapshot"
            )
        }

        let pageCount = try pragmaInteger(snapshotDatabase, "page_count")
        let pageSize = try pragmaInteger(snapshotDatabase, "page_size")
        guard pageCount >= 0, pageSize > 0,
              pageCount <= Int64(maximumBytes) / pageSize else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .snapshotTooLarge
        }

        var serializedSize: sqlite3_int64 = 0
        guard let serialized = sqlite3_serialize(
            snapshotDatabase,
            "main",
            &serializedSize,
            0
        ), serializedSize >= 0,
        serializedSize <= sqlite3_int64(maximumBytes) else {
            throw JournalManagedAuthoritySQLiteSnapshotLeaseError
                .snapshotTooLarge
        }
        defer { sqlite3_free(serialized) }
        var hasher = SHA256()
        hasher.update(
            data: Data(
                "LocalJournal.ManagedAuthority.SQLiteSnapshot.v1\0".utf8
            )
        )
        hasher.update(data: Data(fixtureRunAuthorityDigest.utf8))
        hasher.update(
            data: Data(
                bytes: serialized,
                count: Int(serializedSize)
            )
        )
        return hasher.finalize().map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func pragmaInteger(
        _ database: OpaquePointer,
        _ name: String
    ) throws -> Int64 {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            "PRAGMA \(name)",
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw sqliteError(
                database,
                fallback: result,
                stage: "read \(name)"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw sqliteError(
                database,
                fallback: sqlite3_extended_errcode(database),
                stage: "read \(name)"
            )
        }
        return sqlite3_column_int64(statement, 0)
    }

    static func sqliteError(
        _ database: OpaquePointer?,
        fallback: Int32,
        stage: String
    ) -> JournalManagedAuthoritySQLiteSnapshotLeaseError {
        let extended = database.map(sqlite3_extended_errcode) ?? fallback
        return .sqlite(
            code: extended == SQLITE_OK ? fallback : extended,
            stage: stage
        )
    }
}
