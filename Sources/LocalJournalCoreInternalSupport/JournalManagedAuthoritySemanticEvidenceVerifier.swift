import CryptoKit
import Darwin
import Foundation
import LocalJournalCore
import SQLite3

enum JournalManagedAuthoritySemanticEvidenceError:
    Error,
    Equatable,
    Sendable
{
    case fixtureAuthorityRejected
    case unsafeArtifact
    case invalidManifest
    case invalidParityEvidence
    case invalidBackupReceipt
    case invalidDatabaseSnapshot
    case insufficientFreeSpace
    case evidenceMismatch
    case verificationConsumed
}

/// Verifier-derived, content-free evidence. It deliberately has no Codable
/// conformance and retains the exact task-owned run proof for later local
/// preflight integration.
struct JournalManagedAuthorityVerifiedSemanticEvidence:
    @unchecked Sendable
{
    let runID: UUID
    let fixtureRunAuthorityDigest: String
    let rootIdentityDigest: String
    let namespaceID: String
    let localStoreID: String
    let migrationEpochDigest: String
    let managedLineageID: String
    let migrationManifestDigest: String
    let sourceFingerprintDigest: String
    let parityReportDigest: String
    let parityReceiptDigest: String
    let databaseSnapshotDigest: String
    let databaseByteDigest: String
    let backupReceiptDigest: String
    let requiredFreeBytes: Int64
    let availableFreeBytes: Int64

    fileprivate let runVerification:
        JournalTaskOwnedFixtureRunVerification
}

private final class JournalManagedAuthoritySemanticEvidenceState:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var consumed = false

    func consume() throws {
        try lock.withLock {
            guard !consumed else {
                throw JournalManagedAuthoritySemanticEvidenceError
                    .verificationConsumed
            }
            consumed = true
        }
    }
}

/// Opaque, single-use result. Consumption repeats the complete derivation so
/// a path, receipt, database, or free-space change after issue fails closed.
final class JournalManagedAuthoritySemanticEvidenceVerification:
    @unchecked Sendable
{
    private let state = JournalManagedAuthoritySemanticEvidenceState()
    private let runVerification: JournalTaskOwnedFixtureRunVerification
    private let expected: JournalManagedAuthoritySemanticEvidenceDerived

    fileprivate init(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        expected: JournalManagedAuthoritySemanticEvidenceDerived
    ) {
        self.runVerification = runVerification
        self.expected = expected
    }

    func consumeForPreflight() async throws
        -> JournalManagedAuthorityVerifiedSemanticEvidence
    {
        try state.consume()
        let observed = try await
            JournalManagedAuthoritySemanticEvidenceVerifier.derive(
                runVerification: runVerification
            )
        guard observed.sameBoundEvidence(as: expected) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .evidenceMismatch
        }
        return observed.verified(runVerification: runVerification)
    }
}

/// Parses only the fixed artifact locations belonging to a freshly issued
/// task-owned run. No URL, digest, parity boolean, ownership claim, namespace,
/// lineage, or free-space value is accepted from the caller.
struct JournalManagedAuthoritySemanticEvidenceVerifier: Sendable {
    func verify(
        fixtureRunToken: JournalTaskOwnedFixtureRunToken
    ) async throws -> JournalManagedAuthoritySemanticEvidenceVerification {
        let runVerification: JournalTaskOwnedFixtureRunVerification
        do {
            runVerification = try fixtureRunToken.consumeForPreflight()
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .fixtureAuthorityRejected
        }
        let derived = try await Self.derive(
            runVerification: runVerification
        )
        return JournalManagedAuthoritySemanticEvidenceVerification(
            runVerification: runVerification,
            expected: derived
        )
    }

    fileprivate static func derive(
        runVerification: JournalTaskOwnedFixtureRunVerification
    ) async throws -> JournalManagedAuthoritySemanticEvidenceDerived {
        do {
            try runVerification.revalidate()
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .fixtureAuthorityRejected
        }
        let layout = runVerification.layout

        let rootID: JournalRootID
        do {
            let fileSystem = try POSIXJournalFileSystem(
                rootURL: layout.legacyRootURL
            )
            guard let rootIdentity = fileSystem.rootIdentity else {
                throw JournalManagedAuthoritySemanticEvidenceError
                    .fixtureAuthorityRejected
            }
            rootID = JournalRootID(
                fileSystemRootIdentity: rootIdentity
            )
        } catch let error as JournalManagedAuthoritySemanticEvidenceError {
            throw error
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .fixtureAuthorityRejected
        }

        let manifestArtifact = try SemanticEvidenceArtifactReader.read(
            at: layout.manifestURL,
            maximumBytes: 16 * 1_024 * 1_024,
            collectBytes: true
        )
        let handoff: JournalLegacyShadowImportHandoff
        do {
            handoff = try .decodeCanonicalJSONData(
                try manifestArtifact.requireBytes()
            )
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidManifest
        }

        let parityArtifact = try SemanticEvidenceArtifactReader.read(
            at: layout.parityReportURL,
            maximumBytes: 4 * 1_024 * 1_024,
            collectBytes: true
        )
        let parity: SemanticEvidenceParityEnvelope
        do {
            let bytes = try parityArtifact.requireBytes()
            parity = try JSONDecoder().decode(
                SemanticEvidenceParityEnvelope.self,
                from: bytes
            )
            guard try SemanticEvidenceCodec.encode(parity) == bytes,
                  parity.report.unexplainedMismatchCount == 0,
                  parity.receipt.reportDigest
                    == parity.report.reportDigest,
                  parity.receipt.sourceFingerprintDigest
                    == parity.sourceFingerprint.fingerprintDigest else {
                throw JournalManagedAuthoritySemanticEvidenceError
                    .invalidParityEvidence
            }
        } catch let error as JournalManagedAuthoritySemanticEvidenceError {
            throw error
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidParityEvidence
        }

        let backupReceiptURL = URL(
            fileURLWithPath: layout.backupURL.path
                + ".localjournal-verification.json",
            isDirectory: false
        )
        let backupReceiptArtifact =
            try SemanticEvidenceArtifactReader.read(
                at: backupReceiptURL,
                maximumBytes: 1 * 1_024 * 1_024,
                collectBytes: true
            )
        let backupReceipt: SemanticEvidenceSQLiteBackupReceipt
        do {
            let bytes = try backupReceiptArtifact.requireBytes()
            backupReceipt = try JSONDecoder().decode(
                SemanticEvidenceSQLiteBackupReceipt.self,
                from: bytes
            )
            guard try SemanticEvidenceCodec.encode(backupReceipt) == bytes,
                  backupReceipt.schemaVersion == 1,
                  backupReceipt.format
                    == "LocalJournal.SQLiteRecoveryBackup.v1" else {
                throw JournalManagedAuthoritySemanticEvidenceError
                    .invalidBackupReceipt
            }
        } catch let error as JournalManagedAuthoritySemanticEvidenceError {
            throw error
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidBackupReceipt
        }

        let backupBefore = try SemanticEvidenceArtifactReader.read(
            at: layout.backupURL,
            maximumBytes: 1_099_511_627_776,
            collectBytes: false
        )
        let observedBackup: JournalSQLiteBackupVerification
        do {
            observedBackup = try await
                JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
                    at: layout.backupURL
                )
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        guard backupReceipt.verification == observedBackup else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidBackupReceipt
        }
        let databaseBinding = try SemanticEvidenceDatabaseBinding.read(
            at: layout.backupURL
        )
        let backupAfter = try SemanticEvidenceArtifactReader.read(
            at: layout.backupURL,
            maximumBytes: 1_099_511_627_776,
            collectBytes: false
        )
        guard backupBefore.sameStableArtifact(as: backupAfter) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }

        let currentDatabaseBefore =
            try SemanticEvidenceArtifactReader.read(
                at: layout.databaseURL,
                maximumBytes: 1_099_511_627_776,
                collectBytes: false
            )
        let requiredFreeBytes = try requiredFreeBytes(
            databaseByteCount: max(
                currentDatabaseBefore.byteCount,
                backupAfter.byteCount
            )
        )
        var availableFreeBytes = try availableFreeBytes(
            at: layout.managedRootURL
        )
        guard availableFreeBytes >= requiredFreeBytes else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .insufficientFreeSpace
        }

        // Observe the live SQLite state through its online-backup API. Hashing
        // only the main file would miss committed WAL pages. The destination is
        // a unique child of this exact task-owned run and is always unlinked.
        let currentSnapshotURL = layout.artifactsRootURL
            .appendingPathComponent(
                ".semantic-current-\(UUID().uuidString.lowercased()).sqlite",
                isDirectory: false
            )
        defer {
            removeTemporarySQLiteObservation(at: currentSnapshotURL)
        }
        let observedCurrent: JournalSQLiteBackupVerification
        do {
            observedCurrent = try await
                JournalSQLiteRecoveryBackup.createVerifiedBackup(
                    sourceDatabaseURL: layout.databaseURL,
                    destinationDatabaseURL: currentSnapshotURL
                )
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        let currentSnapshotBefore =
            try SemanticEvidenceArtifactReader.read(
                at: currentSnapshotURL,
                maximumBytes: 1_099_511_627_776,
                collectBytes: false
            )
        let currentDatabaseBinding =
            try SemanticEvidenceDatabaseBinding.read(
                at: currentSnapshotURL
            )
        let currentSnapshotAfter =
            try SemanticEvidenceArtifactReader.read(
                at: currentSnapshotURL,
                maximumBytes: 1_099_511_627_776,
                collectBytes: false
            )
        let currentDatabaseAfter =
            try SemanticEvidenceArtifactReader.read(
                at: layout.databaseURL,
                maximumBytes: 1_099_511_627_776,
                collectBytes: false
            )
        guard currentSnapshotBefore.sameStableArtifact(
                as: currentSnapshotAfter
              ),
              currentDatabaseBefore.sameStableArtifact(
                as: currentDatabaseAfter
              ) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        guard observedCurrent == observedBackup,
              currentDatabaseBinding == databaseBinding else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .evidenceMismatch
        }

        let context = handoff.context
        guard parity.receipt.namespaceID == context.journalNamespaceID,
              parity.receipt.migrationEpochDigest
                == context.migrationEpochDigest,
              parity.receipt.frozenManifestDigest
                == context.migrationManifestDigest,
              databaseBinding.namespaceID
                == context.journalNamespaceID,
              databaseBinding.migrationEpochDigest
                == context.migrationEpochDigest,
              databaseBinding.legacyRootFingerprint
                == parity.sourceFingerprint.canonicalListingDigest,
              databaseBinding.ledger.migrationManifestDigest
                == context.migrationManifestDigest,
              databaseBinding.ledger.sourceFingerprint
                == handoff.sourceFingerprint,
              databaseBinding.ledger.isComplete,
              SemanticEvidenceCodec.isDigest(
                context.managedLineageID
              ) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .evidenceMismatch
        }

        let databaseSnapshotDigest: String
        do {
            databaseSnapshotDigest = try SemanticEvidenceCodec.digest(
                domain:
                    "LocalJournal.ManagedAuthority.DatabaseSnapshot.v1\0",
                value: observedBackup
            )
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        availableFreeBytes = try Self.availableFreeBytes(
            at: layout.managedRootURL
        )
        guard availableFreeBytes >= requiredFreeBytes else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .insufficientFreeSpace
        }

        do {
            try runVerification.revalidate()
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .fixtureAuthorityRejected
        }
        let fixtureRunAuthorityDigest: String
        do {
            fixtureRunAuthorityDigest =
                try runVerification.fixtureRunAuthorityDigest()
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .fixtureAuthorityRejected
        }
        return JournalManagedAuthoritySemanticEvidenceDerived(
            runID: layout.runID,
            fixtureRunAuthorityDigest: fixtureRunAuthorityDigest,
            rootIdentityDigest: rootID.opaqueValue,
            namespaceID: context.journalNamespaceID,
            localStoreID: databaseBinding.localStoreID,
            migrationEpochDigest: context.migrationEpochDigest,
            managedLineageID: context.managedLineageID,
            migrationManifestDigest:
                context.migrationManifestDigest,
            sourceFingerprintDigest:
                parity.sourceFingerprint.fingerprintDigest,
            parityReportDigest: parity.report.reportDigest,
            parityReceiptDigest: parity.receipt.receiptDigest,
            databaseSnapshotDigest: databaseSnapshotDigest,
            databaseByteDigest: currentDatabaseAfter.sha256,
            backupReceiptDigest: backupReceiptArtifact.sha256,
            requiredFreeBytes: requiredFreeBytes,
            availableFreeBytes: availableFreeBytes,
            manifestArtifactDigest: manifestArtifact.sha256,
            parityArtifactDigest: parityArtifact.sha256,
            databaseIdentity: currentDatabaseAfter.identity,
            backupIdentity: backupAfter.identity,
            backupReceiptIdentity: backupReceiptArtifact.identity
        )
    }

    private static func requiredFreeBytes(
        databaseByteCount: UInt64
    ) throws -> Int64 {
        let copies: UInt64 = 4
        let fixedHeadroom: UInt64 = 64 * 1_024 * 1_024
        guard databaseByteCount <= (UInt64.max - fixedHeadroom) / copies else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        let calculated = databaseByteCount * copies + fixedHeadroom
        let minimum: UInt64 = 256 * 1_024 * 1_024
        let required = max(calculated, minimum)
        guard required <= UInt64(Int64.max) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        return Int64(required)
    }

    private static func availableFreeBytes(
        at directoryURL: URL
    ) throws -> Int64 {
        do {
            let values = try directoryURL.resourceValues(
                forKeys: [
                    .volumeAvailableCapacityForImportantUsageKey,
                ]
            )
            guard let available =
                    values.volumeAvailableCapacityForImportantUsage,
                  available >= 0 else {
                throw JournalManagedAuthoritySemanticEvidenceError
                    .insufficientFreeSpace
            }
            return available
        } catch let error as JournalManagedAuthoritySemanticEvidenceError {
            throw error
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .insufficientFreeSpace
        }
    }

    private static func removeTemporarySQLiteObservation(
        at databaseURL: URL
    ) {
        [
            databaseURL,
            URL(
                fileURLWithPath: databaseURL.path
                    + ".localjournal-verification.json"
            ),
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm"),
            URL(fileURLWithPath: databaseURL.path + "-journal"),
        ].forEach { url in
            url.withUnsafeFileSystemRepresentation { path in
                if let path { _ = Darwin.unlink(path) }
            }
        }
    }
}

private struct JournalManagedAuthoritySemanticEvidenceDerived:
    Equatable,
    Sendable
{
    let runID: UUID
    let fixtureRunAuthorityDigest: String
    let rootIdentityDigest: String
    let namespaceID: String
    let localStoreID: String
    let migrationEpochDigest: String
    let managedLineageID: String
    let migrationManifestDigest: String
    let sourceFingerprintDigest: String
    let parityReportDigest: String
    let parityReceiptDigest: String
    let databaseSnapshotDigest: String
    let databaseByteDigest: String
    let backupReceiptDigest: String
    let requiredFreeBytes: Int64
    let availableFreeBytes: Int64
    let manifestArtifactDigest: String
    let parityArtifactDigest: String
    let databaseIdentity: SemanticEvidenceFileIdentity
    let backupIdentity: SemanticEvidenceFileIdentity
    let backupReceiptIdentity: SemanticEvidenceFileIdentity

    func sameBoundEvidence(
        as other: Self
    ) -> Bool {
        runID == other.runID
            && fixtureRunAuthorityDigest
                == other.fixtureRunAuthorityDigest
            && rootIdentityDigest == other.rootIdentityDigest
            && namespaceID == other.namespaceID
            && localStoreID == other.localStoreID
            && migrationEpochDigest == other.migrationEpochDigest
            && managedLineageID == other.managedLineageID
            && migrationManifestDigest
                == other.migrationManifestDigest
            && sourceFingerprintDigest
                == other.sourceFingerprintDigest
            && parityReportDigest == other.parityReportDigest
            && parityReceiptDigest == other.parityReceiptDigest
            && databaseSnapshotDigest
                == other.databaseSnapshotDigest
            && databaseByteDigest == other.databaseByteDigest
            && backupReceiptDigest == other.backupReceiptDigest
            && requiredFreeBytes == other.requiredFreeBytes
            && manifestArtifactDigest
                == other.manifestArtifactDigest
            && parityArtifactDigest == other.parityArtifactDigest
            && databaseIdentity == other.databaseIdentity
            && backupIdentity == other.backupIdentity
            && backupReceiptIdentity == other.backupReceiptIdentity
            && availableFreeBytes >= requiredFreeBytes
            && other.availableFreeBytes >= other.requiredFreeBytes
    }

    func verified(
        runVerification: JournalTaskOwnedFixtureRunVerification
    ) -> JournalManagedAuthorityVerifiedSemanticEvidence {
        JournalManagedAuthorityVerifiedSemanticEvidence(
            runID: runID,
            fixtureRunAuthorityDigest: fixtureRunAuthorityDigest,
            rootIdentityDigest: rootIdentityDigest,
            namespaceID: namespaceID,
            localStoreID: localStoreID,
            migrationEpochDigest: migrationEpochDigest,
            managedLineageID: managedLineageID,
            migrationManifestDigest: migrationManifestDigest,
            sourceFingerprintDigest: sourceFingerprintDigest,
            parityReportDigest: parityReportDigest,
            parityReceiptDigest: parityReceiptDigest,
            databaseSnapshotDigest: databaseSnapshotDigest,
            databaseByteDigest: databaseByteDigest,
            backupReceiptDigest: backupReceiptDigest,
            requiredFreeBytes: requiredFreeBytes,
            availableFreeBytes: availableFreeBytes,
            runVerification: runVerification
        )
    }
}

private struct SemanticEvidenceParityEnvelope: Codable {
    let sourceFingerprint: JournalLegacySourceFingerprint
    let report: JournalLegacyParityReport
    let receipt: JournalLegacyParityScanReceipt
}

private struct SemanticEvidenceSQLiteBackupReceipt: Codable {
    let schemaVersion: Int
    let format: String
    let verification: JournalSQLiteBackupVerification
}

private struct SemanticEvidenceDatabaseBinding: Equatable {
    let namespaceID: String
    let localStoreID: String
    let migrationEpochDigest: String
    let legacyRootFingerprint: String
    let ledger: JournalLegacyShadowImportLedger

    static func read(
        at databaseURL: URL
    ) throws -> Self {
        var database: OpaquePointer?
        let location = databaseURL.absoluteString + "?immutable=1"
        let openResult = sqlite3_open_v2(
            location,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
                | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        )
        guard openResult == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        defer { sqlite3_close_v2(database) }

        var statement: OpaquePointer?
        let sql = """
        SELECT j.namespace_id, j.local_store_id, j.migration_epoch,
               j.legacy_root_fingerprint, j.authority_mode,
               m.cursor, m.source_snapshot_digest, m.phase,
               m.last_error_class, m.completed_at_ms
        FROM journal_scope j
        JOIN migration_ledger m
          ON m.namespace_id = j.namespace_id
         AND m.migration_epoch = j.migration_epoch
        """
        let prepareResult = sqlite3_prepare_v2(
            database,
            sql,
            -1,
            &statement,
            nil
        )
        guard prepareResult == SQLITE_OK, let statement else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let namespaceID = text(statement, column: 0),
              let localStoreID = text(statement, column: 1),
              let migrationEpoch = text(statement, column: 2),
              let legacyRootFingerprint = text(statement, column: 3),
              sqlite3_column_int64(statement, 4) == 0,
              let cursor = data(statement, column: 5),
              let sourceSnapshotDigest = text(statement, column: 6),
              sqlite3_column_int64(statement, 7) == 1,
              sqlite3_column_type(statement, 8) == SQLITE_NULL,
              sqlite3_column_type(statement, 9) != SQLITE_NULL else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        let ledger: JournalLegacyShadowImportLedger
        do {
            ledger = try .decodeCanonicalJSONData(cursor)
        } catch {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        guard sqlite3_step(statement) == SQLITE_DONE,
              ledger.isComplete,
              sourceSnapshotDigest == ledger.sourceFingerprint,
              SemanticEvidenceCodec.isDigest(namespaceID),
              SemanticEvidenceCodec.isDigest(migrationEpoch),
              SemanticEvidenceCodec.isDigest(legacyRootFingerprint),
              !localStoreID.isEmpty,
              localStoreID.utf8.count <= 256,
              localStoreID.utf8.allSatisfy({
                  $0 >= 0x21 && $0 <= 0x7e
              }) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .invalidDatabaseSnapshot
        }
        return Self(
            namespaceID: namespaceID,
            localStoreID: localStoreID,
            migrationEpochDigest: migrationEpoch,
            legacyRootFingerprint: legacyRootFingerprint,
            ledger: ledger
        )
    }

    private static func text(
        _ statement: OpaquePointer,
        column: Int32
    ) -> String? {
        guard let value = sqlite3_column_text(statement, column) else {
            return nil
        }
        return String(cString: value)
    }

    private static func data(
        _ statement: OpaquePointer,
        column: Int32
    ) -> Data? {
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        guard let bytes = sqlite3_column_blob(statement, column) else {
            return nil
        }
        return Data(bytes: bytes, count: count)
    }
}

private struct SemanticEvidenceArtifactSnapshot {
    let identity: SemanticEvidenceFileIdentity
    let byteCount: UInt64
    let sha256: String
    let bytes: Data?

    func requireBytes() throws -> Data {
        guard let bytes else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .unsafeArtifact
        }
        return bytes
    }

    func sameStableArtifact(
        as other: Self
    ) -> Bool {
        identity == other.identity
            && byteCount == other.byteCount
            && sha256 == other.sha256
    }
}

private struct SemanticEvidenceFileIdentity:
    Equatable,
    Sendable
{
    let device: UInt64
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    let generation: UInt32

    init(_ information: stat) {
        device = UInt64(bitPattern: Int64(information.st_dev))
        inode = UInt64(information.st_ino)
        birthSeconds = Int64(information.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(information.st_birthtimespec.tv_nsec)
        generation = UInt32(information.st_gen)
    }
}

private enum SemanticEvidenceArtifactReader {
    static func read(
        at url: URL,
        maximumBytes: UInt64,
        collectBytes: Bool
    ) throws -> SemanticEvidenceArtifactSnapshot {
        let parentURL = url.deletingLastPathComponent()
        let parentDescriptor = parentURL.withUnsafeFileSystemRepresentation {
            guard let path = $0 else { return Int32(-1) }
            return Darwin.open(
                path,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard parentDescriptor >= 0 else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .unsafeArtifact
        }
        defer { _ = Darwin.close(parentDescriptor) }
        let name = url.lastPathComponent
        guard !name.isEmpty, !name.contains("/") else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .unsafeArtifact
        }

        var inspected = stat()
        let inspectResult = name.withCString {
            Darwin.fstatat(
                parentDescriptor,
                $0,
                &inspected,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard inspectResult == 0,
              isSafeRegularFile(inspected),
              inspected.st_size > 0,
              UInt64(inspected.st_size) <= maximumBytes else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .unsafeArtifact
        }
        let descriptor = name.withCString {
            Darwin.openat(
                parentDescriptor,
                $0,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .unsafeArtifact
        }
        defer { _ = Darwin.close(descriptor) }

        var opened = stat()
        guard Darwin.fstat(descriptor, &opened) == 0,
              isSafeRegularFile(opened),
              SemanticEvidenceFileIdentity(opened)
                == SemanticEvidenceFileIdentity(inspected),
              sameStableFile(opened, inspected) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .unsafeArtifact
        }

        var collected = collectBytes ? Data() : nil
        if collectBytes {
            collected?.reserveCapacity(Int(opened.st_size))
        }
        var hasher = SHA256()
        var observedBytes: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let amount = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if amount == 0 { break }
            if amount < 0 {
                if errno == EINTR { continue }
                throw JournalManagedAuthoritySemanticEvidenceError
                    .unsafeArtifact
            }
            let amountValue = UInt64(amount)
            guard amountValue <= maximumBytes,
                  observedBytes <= maximumBytes - amountValue else {
                throw JournalManagedAuthoritySemanticEvidenceError
                    .unsafeArtifact
            }
            observedBytes += amountValue
            let chunk = Data(buffer.prefix(amount))
            hasher.update(data: chunk)
            collected?.append(chunk)
        }

        var finalDescriptorInformation = stat()
        var finalPathInformation = stat()
        let finalPathResult = name.withCString {
            Darwin.fstatat(
                parentDescriptor,
                $0,
                &finalPathInformation,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard Darwin.fstat(
                descriptor,
                &finalDescriptorInformation
              ) == 0,
              finalPathResult == 0,
              isSafeRegularFile(finalDescriptorInformation),
              isSafeRegularFile(finalPathInformation),
              sameStableFile(finalDescriptorInformation, opened),
              sameStableFile(finalPathInformation, opened),
              observedBytes == UInt64(opened.st_size) else {
            throw JournalManagedAuthoritySemanticEvidenceError
                .unsafeArtifact
        }
        return SemanticEvidenceArtifactSnapshot(
            identity: SemanticEvidenceFileIdentity(opened),
            byteCount: observedBytes,
            sha256: hasher.finalize().map {
                String(format: "%02x", $0)
            }.joined(),
            bytes: collected
        )
    }

    private static func isSafeRegularFile(_ information: stat) -> Bool {
        information.st_mode & S_IFMT == S_IFREG
            && information.st_nlink == 1
    }

    private static func sameStableFile(
        _ lhs: stat,
        _ rhs: stat
    ) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_mode == rhs.st_mode
            && lhs.st_nlink == rhs.st_nlink
            && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
            && lhs.st_birthtimespec.tv_sec == rhs.st_birthtimespec.tv_sec
            && lhs.st_birthtimespec.tv_nsec == rhs.st_birthtimespec.tv_nsec
            && lhs.st_gen == rhs.st_gen
    }
}

private enum SemanticEvidenceCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func digest<T: Encodable>(
        domain: String,
        value: T
    ) throws -> String {
        var bytes = Data(domain.utf8)
        bytes.append(try encode(value))
        return SHA256.hash(data: bytes).map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39)
                || ($0 >= 0x61 && $0 <= 0x66)
        }
    }
}
