import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Fault points for task-owned SQLite backup fixtures. Production composition is
/// intentionally absent; callers must supply every source and destination URL.
public enum JournalSQLiteRecoveryBackupFailurePoint: String, CaseIterable, Equatable, Sendable {
    case beforeCopy
    case afterCopy
    case beforeValidation
    case beforePublish
}

public enum JournalSQLiteRecoveryBackupStage: Equatable, Sendable {
    case inspectPath
    case openSource
    case openDestination
    case initializeCopy
    case copyPages
    case finishCopy
    case validateSnapshot
    case publishSnapshot
    case createRestoreDirectory
}

/// Deliberately content-free: no path, SQL text, canonical event bytes, account
/// identity, or SQLite diagnostic message crosses this error boundary.
public enum JournalSQLiteRecoveryBackupError: Error, Equatable, Sendable {
    case sourceMissing
    case sourceNotRegularFile
    case destinationAlreadyExists
    case destinationParentMissing
    case restoreDirectoryAlreadyExists
    case restoreParentMissing
    case invalidManagedStore
    case sqlite(code: Int32, stage: JournalSQLiteRecoveryBackupStage)
    case fileSystem(stage: JournalSQLiteRecoveryBackupStage)
    case injectedFailure(JournalSQLiteRecoveryBackupFailurePoint)
}

public struct JournalSQLiteBackupVerification: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let counts: JournalManagedStoreCounts
    public let canonicalEventSHA256: String
    public let operationsSHA256: String
    public let outboxesSHA256: String
    public let projectionsSHA256: String
    public let remoteStateSHA256: String
    public let localProtectionSHA256: String
    public let migrationStateSHA256: String
    public let searchStateSHA256: String

    public init(
        schemaVersion: Int,
        counts: JournalManagedStoreCounts,
        canonicalEventSHA256: String,
        operationsSHA256: String,
        outboxesSHA256: String,
        projectionsSHA256: String,
        remoteStateSHA256: String,
        localProtectionSHA256: String,
        migrationStateSHA256: String,
        searchStateSHA256: String
    ) {
        self.schemaVersion = schemaVersion
        self.counts = counts
        self.canonicalEventSHA256 = canonicalEventSHA256
        self.operationsSHA256 = operationsSHA256
        self.outboxesSHA256 = outboxesSHA256
        self.projectionsSHA256 = projectionsSHA256
        self.remoteStateSHA256 = remoteStateSHA256
        self.localProtectionSHA256 = localProtectionSHA256
        self.migrationStateSHA256 = migrationStateSHA256
        self.searchStateSHA256 = searchStateSHA256
    }
}

private struct JournalSQLitePersistedBackupManifest: Codable, Equatable {
    static let currentSchemaVersion = 2
    static let format = "LocalJournal.SQLiteRecoveryBackup.v2"

    let schemaVersion: Int
    let format: String
    let verification: JournalSQLiteBackupVerification
}

/// SQLite online-backup and restore support for explicitly task-owned stores.
///
/// The service never discovers a journal root, never selects a default backup
/// location, and refuses to replace an existing destination. A snapshot is
/// copied to a unique sibling, validated, and only then atomically published.
public enum JournalSQLiteRecoveryBackup {
    /// Re-validates an immutable, explicitly supplied backup without opening or
    /// composing it as a production repository.
    public static func inspectVerifiedBackup(
        at backupDatabaseURL: URL
    ) async throws -> JournalSQLiteBackupVerification {
        try requireRegularSource(backupDatabaseURL, fileManager: .default)
        try await validateManagedStoreThroughTaskOwnedClone(
            at: backupDatabaseURL
        )
        return try inspectManagedSnapshot(at: backupDatabaseURL, immutable: true)
    }

    public static func createVerifiedBackup(
        sourceDatabaseURL: URL,
        destinationDatabaseURL: URL,
        failurePoint: JournalSQLiteRecoveryBackupFailurePoint? = nil
    ) async throws -> JournalSQLiteBackupVerification {
        let fileManager = FileManager.default
        try requireRegularSource(sourceDatabaseURL, fileManager: fileManager)
        try requireNewDestination(destinationDatabaseURL, fileManager: fileManager)
        let destinationManifestURL = verificationManifestURL(
            for: destinationDatabaseURL
        )
        try requireNewDestination(destinationManifestURL, fileManager: fileManager)

        let parentURL = destinationDatabaseURL.deletingLastPathComponent()
        try requireDirectory(
            parentURL,
            missingError: .destinationParentMissing,
            fileManager: fileManager
        )

        let stagingURL = parentURL.appendingPathComponent(
            ".localjournal-sqlite-backup-\(UUID().uuidString.lowercased()).staging",
            isDirectory: false
        )
        let stagingManifestURL = parentURL.appendingPathComponent(
            ".localjournal-sqlite-backup-\(UUID().uuidString.lowercased()).manifest.staging",
            isDirectory: false
        )
        var published = false
        var publishedManifest = false
        defer {
            if !published {
                removeSQLiteFiles(at: stagingURL, fileManager: fileManager)
                unlink(stagingManifestURL)
                if publishedManifest { unlink(destinationManifestURL) }
            }
        }

        try inject(.beforeCopy, requested: failurePoint)
        try copyOnline(source: sourceDatabaseURL, destination: stagingURL)
        try inject(.afterCopy, requested: failurePoint)
        try inject(.beforeValidation, requested: failurePoint)
        try await validateManagedStore(at: stagingURL)
        let verification = try inspectManagedSnapshot(at: stagingURL)
        try writeVerificationManifest(
            verification,
            to: stagingManifestURL
        )
        try inject(.beforePublish, requested: failurePoint)

        // Publish the independent verification binding first and the database
        // last. Database existence remains the pair's commit point.
        guard try !itemExists(destinationDatabaseURL, fileManager: fileManager),
              try !itemExists(destinationManifestURL, fileManager: fileManager) else {
            throw JournalSQLiteRecoveryBackupError.destinationAlreadyExists
        }
        let manifestPublishResult = hardLink(
            from: stagingManifestURL,
            to: destinationManifestURL
        )
        guard manifestPublishResult == 0 else {
            if manifestPublishResult == EEXIST
                || (try? itemExists(destinationManifestURL, fileManager: fileManager)) == true {
                throw JournalSQLiteRecoveryBackupError.destinationAlreadyExists
            }
            throw JournalSQLiteRecoveryBackupError.fileSystem(stage: .publishSnapshot)
        }
        publishedManifest = true
        let publishResult = hardLink(from: stagingURL, to: destinationDatabaseURL)
        guard publishResult == 0 else {
            if publishResult == EEXIST
                || (try? itemExists(destinationDatabaseURL, fileManager: fileManager)) == true {
                throw JournalSQLiteRecoveryBackupError.destinationAlreadyExists
            }
            throw JournalSQLiteRecoveryBackupError.fileSystem(stage: .publishSnapshot)
        }
        published = true
        stagingURL.withUnsafeFileSystemRepresentation { path in
            if let path { _ = Darwin.unlink(path) }
        }
        unlink(stagingManifestURL)
        removeSQLiteFiles(at: stagingURL, fileManager: fileManager)
        return verification
    }

    /// Restores into a directory that did not exist at entry and opens the
    /// restored managed store. On any failure, only that newly-created directory
    /// is removed; an existing directory is never entered or modified.
    public static func restoreAndOpenVerifiedBackup(
        backupDatabaseURL: URL,
        restoreDirectoryURL: URL
    ) async throws -> JournalManagedStore {
        let fileManager = FileManager.default
        try requireRegularSource(backupDatabaseURL, fileManager: fileManager)
        let expectedVerification = try readVerificationManifest(
            for: backupDatabaseURL,
            fileManager: fileManager
        ).verification
        let observedVerification = try inspectManagedSnapshot(
            at: backupDatabaseURL,
            immutable: true
        )
        guard observedVerification.hasSameCanonicalState(as: expectedVerification) else {
            throw JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
        guard try !itemExists(restoreDirectoryURL, fileManager: fileManager) else {
            throw JournalSQLiteRecoveryBackupError.restoreDirectoryAlreadyExists
        }
        try requireDirectory(
            restoreDirectoryURL.deletingLastPathComponent(),
            missingError: .restoreParentMissing,
            fileManager: fileManager
        )

        do {
            try fileManager.createDirectory(
                at: restoreDirectoryURL,
                withIntermediateDirectories: false
            )
        } catch {
            if (try? itemExists(restoreDirectoryURL, fileManager: fileManager)) == true {
                throw JournalSQLiteRecoveryBackupError.restoreDirectoryAlreadyExists
            }
            throw JournalSQLiteRecoveryBackupError.fileSystem(stage: .createRestoreDirectory)
        }

        var openedStore: JournalManagedStore?
        do {
            let restoredDatabaseURL = restoreDirectoryURL.appendingPathComponent(
                "journal.sqlite",
                isDirectory: false
            )
            try copyOnline(
                source: backupDatabaseURL,
                destination: restoredDatabaseURL
            )
            let restoredVerification = try inspectManagedSnapshot(
                at: restoredDatabaseURL
            )
            guard restoredVerification.hasSameCanonicalState(
                as: expectedVerification
            ) else {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
            let store = try await JournalManagedStore.open(at: restoredDatabaseURL)
            openedStore = store
            if restoredVerification.searchStateSHA256
                != expectedVerification.searchStateSHA256 {
                _ = try await store.recoverDerivedManagedSearchIndex()
            }
            _ = try await store.verifyIntegrity()
            return store
        } catch {
            if let openedStore { await openedStore.close() }
            try? fileManager.removeItem(at: restoreDirectoryURL)
            throw mapValidationError(error)
        }
    }

    private static func copyOnline(source: URL, destination: URL) throws {
        let hasLiveWALSidecar = FileManager.default.fileExists(
            atPath: source.path + "-wal"
        ) || FileManager.default.fileExists(atPath: source.path + "-shm")
        let sourceLocation = hasLiveWALSidecar
            ? source.path
            : source.absoluteString + "?immutable=1"
        let sourceFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            | SQLITE_OPEN_EXRESCODE | (hasLiveWALSidecar ? 0 : SQLITE_OPEN_URI)
        var sourceDatabase: OpaquePointer?
        let sourceResult = sqlite3_open_v2(
            sourceLocation,
            &sourceDatabase,
            sourceFlags,
            nil
        )
        guard sourceResult == SQLITE_OK, let sourceDatabase else {
            if let sourceDatabase { sqlite3_close_v2(sourceDatabase) }
            throw JournalSQLiteRecoveryBackupError.sqlite(
                code: sourceResult,
                stage: .openSource
            )
        }
        defer { sqlite3_close_v2(sourceDatabase) }

        var destinationDatabase: OpaquePointer?
        let destinationResult = sqlite3_open_v2(
            destination.path,
            &destinationDatabase,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE
                | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        )
        guard destinationResult == SQLITE_OK, let destinationDatabase else {
            if let destinationDatabase { sqlite3_close_v2(destinationDatabase) }
            throw JournalSQLiteRecoveryBackupError.sqlite(
                code: destinationResult,
                stage: .openDestination
            )
        }
        defer { sqlite3_close_v2(destinationDatabase) }

        guard let backup = sqlite3_backup_init(
            destinationDatabase,
            "main",
            sourceDatabase,
            "main"
        ) else {
            throw JournalSQLiteRecoveryBackupError.sqlite(
                code: sqlite3_extended_errcode(destinationDatabase),
                stage: .initializeCopy
            )
        }

        var stepResult: Int32 = SQLITE_OK
        var busyRetries = 0
        while true {
            stepResult = sqlite3_backup_step(backup, 128)
            if stepResult == SQLITE_DONE { break }
            if stepResult == SQLITE_OK { continue }
            if stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED {
                busyRetries += 1
                guard busyRetries <= 100 else { break }
                sqlite3_sleep(5)
                continue
            }
            break
        }
        let finishResult = sqlite3_backup_finish(backup)
        guard stepResult == SQLITE_DONE else {
            throw JournalSQLiteRecoveryBackupError.sqlite(
                code: stepResult,
                stage: .copyPages
            )
        }
        guard finishResult == SQLITE_OK else {
            throw JournalSQLiteRecoveryBackupError.sqlite(
                code: finishResult,
                stage: .finishCopy
            )
        }
    }

    /// Reuses the store's pre-publication verifier. The supplied URL is always
    /// a task-owned staging or restore artifact; shipping journal roots are
    /// never discovered or opened by this service.
    private static func validateManagedStore(at databaseURL: URL) async throws {
        var store: JournalManagedStore?
        do {
            let opened = try await JournalManagedStore.open(at: databaseURL)
            store = opened
            _ = try await opened.verifyIntegrity()
            await opened.close()
            store = nil
        } catch {
            if let store { await store.close() }
            throw JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
    }

    /// Immutable backup inspection must not mutate the supplied artifact.
    /// Validate an online copy in a unique task-owned temporary location, then
    /// fingerprint the original through the immutable read connection.
    private static func validateManagedStoreThroughTaskOwnedClone(
        at databaseURL: URL
    ) async throws {
        let cloneURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "localjournal-backup-validation-\(UUID().uuidString.lowercased()).sqlite",
                isDirectory: false
            )
        defer {
            removeSQLiteFiles(at: cloneURL, fileManager: .default)
        }
        do {
            try copyOnline(source: databaseURL, destination: cloneURL)
            try await validateManagedStore(at: cloneURL)
        } catch let error as JournalSQLiteRecoveryBackupError {
            throw error
        } catch {
            throw JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
    }

    private static func inspectManagedSnapshot(
        at databaseURL: URL,
        immutable: Bool = false
    ) throws -> JournalSQLiteBackupVerification {
        let database: SQLiteBackupReadConnection
        do {
            database = try SQLiteBackupReadConnection(
                url: databaseURL,
                immutable: immutable
            )
        } catch let error as JournalSQLiteRecoveryBackupError {
            throw error
        } catch {
            throw JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
        defer { database.close() }

        do {
            try database.validateCanonicalManagedEvents()
            guard try database.text("PRAGMA quick_check") == "ok",
                  try database.integer("PRAGMA application_id")
                    == Int(JournalManagedStoreSchema.applicationID),
                  try database.integer("PRAGMA user_version")
                    == JournalManagedStoreSchema.currentVersion,
                  try database.userTableNames()
                    .isSuperset(of: JournalManagedStoreSchema.tableNames),
                  try database.integer("SELECT COUNT(*) FROM journal_scope") == 1,
                  try database.integer(
                    """
                    SELECT COUNT(*) FROM (
                        SELECT o.namespace_id, o.operation_id
                        FROM operations o
                        LEFT JOIN operation_members m
                          ON m.namespace_id = o.namespace_id
                         AND m.operation_id = o.operation_id
                        GROUP BY o.namespace_id, o.operation_id
                        HAVING o.completeness_state != 1
                            OR o.completed_at_ms IS NULL
                            OR COUNT(m.entry_id) != o.expected_member_count
                    )
                    """
                  ) == 0,
                  try database.integer(
                    """
                    SELECT COUNT(*) FROM (
                        SELECT o.namespace_id, o.operation_id
                        FROM operations o
                        LEFT JOIN sync_outbox s
                          ON s.namespace_id = o.namespace_id
                         AND s.operation_id = o.operation_id
                        LEFT JOIN readable_text_inbound_materialization i
                          ON i.namespace_id = o.namespace_id
                         AND i.operation_id = o.operation_id
                        WHERE o.operation_kind = 0
                        GROUP BY o.namespace_id, o.operation_id
                        HAVING COUNT(s.change_id) > 1
                            OR COUNT(i.operation_id) > 1
                            OR (
                                COUNT(s.change_id) = 0
                                AND COUNT(i.operation_id) = 0
                            )
                    )
                    """
                  ) == 0,
                  try database.integer(
                    """
                    SELECT COUNT(*)
                    FROM entry_projection p
                    LEFT JOIN event_nodes e
                      ON e.namespace_id = p.namespace_id
                     AND e.event_hash = p.selected_event_hash
                     AND e.entry_id = p.entry_id
                    WHERE p.selected_event_hash IS NOT NULL
                      AND e.event_hash IS NULL
                    """
                  ) == 0,
                  try database.integer(
                    """
                    SELECT COUNT(*)
                    FROM event_nodes e
                    LEFT JOIN purge_fences f
                      ON f.namespace_id = e.namespace_id
                     AND f.entry_id = e.entry_id
                     AND f.purge_id = e.purge_id
                    LEFT JOIN redaction_manifests r
                      ON r.namespace_id = e.namespace_id
                     AND r.entry_id = e.entry_id
                     AND r.original_event_hash = e.event_hash
                     AND r.purge_id = e.purge_id
                    WHERE (e.node_kind = 1 AND (
                               e.canonical_event IS NOT NULL
                            OR e.canonical_stub IS NULL
                            OR e.purge_id IS NULL
                            OR f.purge_id IS NULL
                            OR r.original_event_hash IS NULL
                          ))
                       OR (e.node_kind = 0 AND (
                               e.canonical_event IS NULL
                            OR e.canonical_stub IS NOT NULL
                            OR e.purge_id IS NOT NULL
                          ))
                    """
                  ) == 0,
                  try database.integer(
                    "SELECT COUNT(*) FROM event_nodes WHERE length(canonical_event) = 0"
                  ) == 0,
                  try database.integer(
                    "SELECT COUNT(*) FROM cloud_inbox WHERE length(encoded_transport) = 0"
                  ) == 0,
                  try database.integer(
                    "SELECT COUNT(*) FROM sync_engine_state WHERE length(state_serialization) = 0"
                  ) == 0,
                  try database.integer(
                    "SELECT COUNT(*) FROM readable_text_inbound_component WHERE length(canonical_payload) = 0"
                  ) == 0,
                  try database.integer(
                    "SELECT COUNT(*) FROM readable_text_inbound_materialization WHERE length(canonical_publication_receipt) = 0"
                  ) == 0,
                  try database.integer(
                    "SELECT COUNT(*) FROM readable_text_inbound_quarantine WHERE length(canonical_evidence) = 0"
                  ) == 0,
                  try database.integer(
                    """
                    SELECT COUNT(*)
                    FROM remote_component_ack a
                    LEFT JOIN cloud_record_map m
                      ON m.namespace_id = a.namespace_id
                     AND m.logical_digest = a.logical_digest
                     AND m.record_type = a.record_type
                     AND m.record_name = a.record_name
                     AND m.engine_generation = a.engine_generation
                    LEFT JOIN remote_required_components r
                      ON r.namespace_id = a.namespace_id
                     AND r.owner_kind = a.owner_kind
                     AND r.owner_digest = a.owner_digest
                     AND r.component_digest = a.logical_digest
                     AND r.record_type = a.record_type
                     AND r.record_name = a.record_name
                     AND r.engine_generation = a.engine_generation
                     AND r.operation_id IS a.operation_id
                     AND r.event_hash IS a.event_hash
                     AND r.event_binding_key = a.event_binding_key
                    WHERE m.record_name IS NULL OR r.component_digest IS NULL
                    """
                  ) == 0,
                  try database.integer(
                    "SELECT COUNT(*) FROM pragma_foreign_key_check"
                  ) == 0 else {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }

            let counts = JournalManagedStoreCounts(
                events: try database.integer("SELECT COUNT(*) FROM event_nodes"),
                operations: try database.integer("SELECT COUNT(*) FROM operations"),
                operationMembers: try database.integer("SELECT COUNT(*) FROM operation_members"),
                headCandidates: try database.integer("SELECT COUNT(*) FROM entry_head_candidates"),
                projections: try database.integer("SELECT COUNT(*) FROM entry_projection"),
                syncOutboxItems: try database.integer("SELECT COUNT(*) FROM sync_outbox"),
                exportOutboxItems: try database.integer("SELECT COUNT(*) FROM export_outbox")
            )
            return JournalSQLiteBackupVerification(
                schemaVersion: JournalManagedStoreSchema.currentVersion,
                counts: counts,
                canonicalEventSHA256: try database.fingerprint(
                    """
                    SELECT namespace_id, event_hash, entry_id, operation_id,
                           schema_version, node_kind, payload_kind,
                           canonical_event, canonical_stub, purge_id,
                           source_kind, inserted_at_ms
                    FROM event_nodes
                    ORDER BY namespace_id, event_hash
                    """
                ),
                operationsSHA256: try database.combinedFingerprint([
                    """
                    SELECT namespace_id, operation_id, expected_member_count,
                           canonical_manifest, semantic_digest, completeness_state,
                           first_seen_at_ms, completed_at_ms, operation_kind
                    FROM operations
                    ORDER BY namespace_id, operation_id
                    """,
                    """
                    SELECT namespace_id, event_hash, entry_id, parent_hash, ordinal
                    FROM event_parents
                    ORDER BY namespace_id, event_hash, entry_id, ordinal
                    """,
                    """
                    SELECT namespace_id, operation_id, entry_id, event_hash,
                           complete_head_set_digest, ordinal
                    FROM operation_members
                    ORDER BY namespace_id, operation_id, entry_id
                    """,
                    """
                    SELECT namespace_id, entry_id, event_hash, head_kind
                    FROM entry_head_candidates
                    ORDER BY namespace_id, entry_id, event_hash
                    """,
                    """
                    SELECT namespace_id, entry_id, conflict_digest,
                           canonical_conflict, detected_at_ms
                    FROM conflicts
                    ORDER BY namespace_id, entry_id, conflict_digest
                    """,
                ]),
                outboxesSHA256: try database.combinedFingerprint([
                    """
                    SELECT namespace_id, change_id, operation_id,
                           logical_kind, logical_digest, state, attempt_count,
                           next_attempt_at_ms, last_error_class,
                           lease_account_scope_digest,
                           lease_engine_generation, lease_token,
                           lease_expires_at_ms,
                           created_at_ms, updated_at_ms
                    FROM sync_outbox
                    ORDER BY namespace_id, change_id
                    """,
                    """
                    SELECT namespace_id, entry_id, complete_head_set_digest,
                           export_target_digest, state, attempt_count,
                           next_attempt_at_ms, created_at_ms
                    FROM export_outbox
                    ORDER BY namespace_id, entry_id,
                             complete_head_set_digest, export_target_digest
                    """
                ]),
                projectionsSHA256: try database.fingerprint(
                    """
                    SELECT namespace_id, entry_id, selected_event_hash,
                           complete_head_set_digest, title, body, created_at_ms,
                           created_at_provenance, updated_at_ms,
                           is_starred, lifecycle_state,
                           conflict_state, projection_generation, journal_day
                    FROM entry_projection
                    ORDER BY namespace_id, entry_id
                    """
                ),
                remoteStateSHA256: try database.combinedFingerprint([
                    """
                    SELECT namespace_id, logical_digest, record_type, record_name,
                           engine_generation, change_tag, remote_state,
                           acknowledged_at_ms
                    FROM cloud_record_map
                    ORDER BY namespace_id, logical_digest, record_type
                    """,
                    """
                    SELECT namespace_id, owner_kind, owner_digest,
                           component_digest, record_type, record_name,
                           engine_generation, operation_id, event_hash,
                           event_binding_key
                    FROM remote_required_components
                    ORDER BY namespace_id, owner_kind, owner_digest,
                             component_digest, record_type
                    """,
                    """
                    SELECT namespace_id, owner_kind, owner_digest,
                           logical_digest, record_type, record_name,
                           engine_generation, operation_id, event_hash,
                           event_binding_key, server_change_tag,
                           acknowledged_at_ms
                    FROM remote_component_ack
                    ORDER BY namespace_id, logical_digest, record_type
                    """,
                    """
                    SELECT namespace_id, record_name, record_type,
                           encoded_transport, receive_generation,
                           validation_state, received_at_ms
                    FROM cloud_inbox
                    ORDER BY namespace_id, record_name
                    """,
                    """
                    SELECT namespace_id, account_scope_digest, zone_name,
                           state_serialization, engine_generation, updated_at_ms
                    FROM sync_engine_state
                    ORDER BY namespace_id, account_scope_digest, zone_name
                    """,
                    """
                    SELECT namespace_id, component_kind, component_digest,
                           opaque_record_name, canonical_payload,
                           receive_generation, received_at_ms, disposition
                    FROM readable_text_inbound_component
                    ORDER BY namespace_id, component_kind, component_digest
                    """,
                    """
                    SELECT namespace_id, component_kind, component_digest,
                           opaque_record_name_digest, operation_id,
                           transport_entry_set_digest,
                           first_receive_generation, first_received_at_ms
                    FROM readable_text_inbound_component_identity
                    ORDER BY namespace_id, component_kind, component_digest
                    """,
                    """
                    SELECT namespace_id, transport_entry_set_digest, entry_id
                    FROM readable_text_inbound_transport_entry_membership
                    ORDER BY namespace_id, transport_entry_set_digest, entry_id
                    """,
                    """
                    SELECT namespace_id, operation_id, root_component_digest,
                           materialized_at_ms,
                           canonical_publication_receipt, receipt_state,
                           purge_id, redacted_at_ms
                    FROM readable_text_inbound_materialization
                    ORDER BY namespace_id, operation_id
                    """,
                    """
                    SELECT namespace_id, operation_id, entry_id,
                           initial_head_set_digest, projection_digest,
                           conflict_digest
                    FROM readable_text_inbound_publication_entry_evidence
                    ORDER BY namespace_id, operation_id, entry_id
                    """,
                    """
                    SELECT namespace_id, operation_id, entry_id,
                           event_operation_id, event_hash,
                           canonical_event_digest, parent_vector_digest,
                           is_head
                    FROM readable_text_inbound_publication_event_evidence
                    ORDER BY namespace_id, operation_id, entry_id, event_hash
                    """,
                    """
                    SELECT namespace_id, component_kind, component_digest,
                           opaque_record_name_digest, operation_id, entry_id,
                           event_hash, transport_entry_set_digest, purge_id,
                           canonical_evidence, receive_generation,
                           quarantined_at_ms
                    FROM readable_text_inbound_quarantine
                    ORDER BY namespace_id, component_kind,
                             component_digest, entry_id, purge_id,
                             receive_generation
                    """,
                ]),
                localProtectionSHA256: try database.combinedFingerprint([
                    """
                    SELECT * FROM device_media_bindings
                    ORDER BY namespace_id, portable_media_id, binding_kind
                    """,
                    """
                    SELECT * FROM purge_fences
                    ORDER BY namespace_id, entry_id
                    """,
                    """
                    SELECT * FROM redaction_manifests
                    ORDER BY namespace_id, original_event_hash
                    """,
                    """
                    SELECT namespace_id, operation_id, entry_id, event_hash,
                           purge_id, canonical_redaction_receipt,
                           redacted_at_ms
                    FROM readable_text_inbound_redaction_receipt
                    ORDER BY namespace_id, operation_id, entry_id,
                             event_hash, purge_id
                    """,
                    """
                    SELECT * FROM purge_reachability
                    ORDER BY namespace_id, entry_id, purge_id,
                             copy_kind, copy_digest
                    """,
                    """
                    SELECT * FROM protected_draft_generations
                    ORDER BY namespace_id, draft_id, generation
                    """,
                    """
                    SELECT * FROM protected_draft_state
                    ORDER BY namespace_id, draft_id
                    """,
                    """
                    SELECT * FROM draft_promotions
                    ORDER BY namespace_id, draft_id, generation
                    """,
                ]),
                migrationStateSHA256: try database.combinedFingerprint([
                    """
                    SELECT * FROM journal_scope
                    ORDER BY namespace_id
                    """,
                    """
                    SELECT * FROM migration_ledger
                    ORDER BY namespace_id, migration_epoch
                    """,
                    """
                    SELECT * FROM legacy_import_artifacts
                    ORDER BY namespace_id, migration_epoch, source_kind, source_digest
                    """,
                ]),
                searchStateSHA256: try database.combinedFingerprint([
                    """
                    SELECT namespace_id, entry_id, projection_generation, title, body
                    FROM managed_entry_fts
                    ORDER BY namespace_id, entry_id, projection_generation
                    """,
                    """
                    SELECT * FROM search_index_state
                    ORDER BY namespace_id
                    """,
                ])
            )
        } catch let error as JournalSQLiteRecoveryBackupError {
            throw error
        } catch {
            throw JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
    }

    private static func verificationManifestURL(for databaseURL: URL) -> URL {
        URL(
            fileURLWithPath: databaseURL.path + ".localjournal-verification.json",
            isDirectory: false
        )
    }

    private static func writeVerificationManifest(
        _ verification: JournalSQLiteBackupVerification,
        to url: URL
    ) throws {
        let manifest = JournalSQLitePersistedBackupManifest(
            schemaVersion: JournalSQLitePersistedBackupManifest.currentSchemaVersion,
            format: JournalSQLitePersistedBackupManifest.format,
            verification: verification
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(to: url, options: .atomic)
        } catch {
            throw JournalSQLiteRecoveryBackupError.fileSystem(
                stage: .validateSnapshot
            )
        }
    }

    private static func readVerificationManifest(
        for databaseURL: URL,
        fileManager: FileManager
    ) throws -> JournalSQLitePersistedBackupManifest {
        let url = verificationManifestURL(for: databaseURL)
        do {
            try requireRegularSource(url, fileManager: fileManager)
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard !data.isEmpty, data.count <= 1_048_576 else {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
            let manifest = try JSONDecoder().decode(
                JournalSQLitePersistedBackupManifest.self,
                from: data
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard manifest.schemaVersion
                    == JournalSQLitePersistedBackupManifest.currentSchemaVersion,
                  manifest.format == JournalSQLitePersistedBackupManifest.format,
                  try encoder.encode(manifest) == data,
                  manifest.verification.isWellFormed else {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
            return manifest
        } catch let error as JournalSQLiteRecoveryBackupError {
            switch error {
            case .invalidManagedStore:
                throw error
            default:
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
        } catch {
            throw JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
    }

    private static func hardLink(from source: URL, to destination: URL) -> Int32 {
        source.withUnsafeFileSystemRepresentation { sourcePath in
            destination.withUnsafeFileSystemRepresentation { destinationPath in
                guard let sourcePath, let destinationPath else { return Int32(EINVAL) }
                return Darwin.link(sourcePath, destinationPath) == 0 ? 0 : errno
            }
        }
    }

    private static func unlink(_ url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            if let path { _ = Darwin.unlink(path) }
        }
    }

    private static func requireRegularSource(
        _ url: URL,
        fileManager: FileManager
    ) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            if isNoSuchFile(error) {
                throw JournalSQLiteRecoveryBackupError.sourceMissing
            }
            throw JournalSQLiteRecoveryBackupError.fileSystem(stage: .inspectPath)
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw JournalSQLiteRecoveryBackupError.sourceNotRegularFile
        }
    }

    private static func requireNewDestination(
        _ url: URL,
        fileManager: FileManager
    ) throws {
        guard try !itemExists(url, fileManager: fileManager) else {
            throw JournalSQLiteRecoveryBackupError.destinationAlreadyExists
        }
    }

    private static func requireDirectory(
        _ url: URL,
        missingError: JournalSQLiteRecoveryBackupError,
        fileManager: FileManager
    ) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            if isNoSuchFile(error) { throw missingError }
            throw JournalSQLiteRecoveryBackupError.fileSystem(stage: .inspectPath)
        }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw missingError
        }
    }

    private static func itemExists(_ url: URL, fileManager: FileManager) throws -> Bool {
        do {
            _ = try fileManager.attributesOfItem(atPath: url.path)
            return true
        } catch {
            if isNoSuchFile(error) { return false }
            throw JournalSQLiteRecoveryBackupError.fileSystem(stage: .inspectPath)
        }
    }

    private static func isNoSuchFile(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain && error.code == 260)
            || (error.domain == NSPOSIXErrorDomain && error.code == 2)
    }

    private static func inject(
        _ point: JournalSQLiteRecoveryBackupFailurePoint,
        requested: JournalSQLiteRecoveryBackupFailurePoint?
    ) throws {
        guard point == requested else { return }
        throw JournalSQLiteRecoveryBackupError.injectedFailure(point)
    }

    private static func removeSQLiteFiles(at url: URL, fileManager _: FileManager) {
        for candidate in [
            url,
            URL(fileURLWithPath: url.path + "-wal"),
            URL(fileURLWithPath: url.path + "-shm"),
            URL(fileURLWithPath: url.path + "-journal"),
        ] {
            candidate.withUnsafeFileSystemRepresentation { path in
                if let path { _ = Darwin.unlink(path) }
            }
        }
    }

    private static func mapValidationError(_ error: Error) -> Error {
        if error is JournalManagedStoreError {
            return JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
        return error
    }
}

private extension JournalSQLiteBackupVerification {
    var isWellFormed: Bool {
        schemaVersion == JournalManagedStoreSchema.currentVersion
            && [
                counts.events,
                counts.operations,
                counts.operationMembers,
                counts.headCandidates,
                counts.projections,
                counts.syncOutboxItems,
                counts.exportOutboxItems,
            ].allSatisfy { $0 >= 0 }
            && [
                canonicalEventSHA256,
                operationsSHA256,
                outboxesSHA256,
                projectionsSHA256,
                remoteStateSHA256,
                localProtectionSHA256,
                migrationStateSHA256,
                searchStateSHA256,
            ].allSatisfy(Self.isCanonicalDigest)
    }

    func hasSameCanonicalState(
        as other: JournalSQLiteBackupVerification
    ) -> Bool {
        schemaVersion == other.schemaVersion
            && counts == other.counts
            && canonicalEventSHA256 == other.canonicalEventSHA256
            && operationsSHA256 == other.operationsSHA256
            && outboxesSHA256 == other.outboxesSHA256
            && projectionsSHA256 == other.projectionsSHA256
            && remoteStateSHA256 == other.remoteStateSHA256
            && localProtectionSHA256 == other.localProtectionSHA256
            && migrationStateSHA256 == other.migrationStateSHA256
    }

    static func isCanonicalDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (97 ... 102).contains($0)
        }
    }
}

private final class SQLiteBackupReadConnection {
    private var database: OpaquePointer?

    init(url: URL, immutable: Bool) throws {
        let location = immutable ? url.absoluteString + "?immutable=1" : url.path
        let flags = immutable
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
                | SQLITE_OPEN_EXRESCODE
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE
        let result = sqlite3_open_v2(
            location,
            &database,
            flags,
            nil
        )
        guard result == SQLITE_OK, database != nil else {
            if let database { sqlite3_close_v2(database) }
            self.database = nil
            throw JournalSQLiteRecoveryBackupError.sqlite(
                code: result,
                stage: .openSource
            )
        }
    }

    func close() {
        if let database { sqlite3_close_v2(database) }
        database = nil
    }

    func integer(_ sql: String) throws -> Int {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else { throw sqlite(result) }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw sqlite(result == SQLITE_ROW ? SQLITE_CORRUPT : result)
        }
        return String(cString: value)
    }

    func userTableNames() throws -> Set<String> {
        let statement = try prepare(
            """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
            """
        )
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return names }
            guard result == SQLITE_ROW,
                  let value = sqlite3_column_text(statement, 0) else {
                throw sqlite(result == SQLITE_ROW ? SQLITE_CORRUPT : result)
            }
            names.insert(String(cString: value))
        }
    }

    func fingerprint(_ sql: String) throws -> String {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var hasher = SHA256()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw sqlite(result) }
            let columnCount = sqlite3_column_count(statement)
            appendLength(Int64(columnCount), to: &hasher)
            for column in 0..<columnCount {
                let type = sqlite3_column_type(statement, column)
                hasher.update(data: Data([UInt8(type & 0xff)]))
                if type == SQLITE_NULL {
                    appendLength(-1, to: &hasher)
                    continue
                }
                let byteCount = Int(sqlite3_column_bytes(statement, column))
                appendLength(Int64(byteCount), to: &hasher)
                if byteCount > 0, let bytes = sqlite3_column_blob(statement, column) {
                    hasher.update(data: Data(bytes: bytes, count: byteCount))
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func combinedFingerprint(_ statements: [String]) throws -> String {
        var hasher = SHA256()
        for statement in statements {
            let digest = try fingerprint(statement)
            appendLength(Int64(digest.utf8.count), to: &hasher)
            hasher.update(data: Data(digest.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func validateCanonicalManagedEvents() throws {
        let statement = try prepare(
            """
            SELECT namespace_id, event_hash, entry_id, operation_id,
                   node_kind, canonical_event, canonical_stub, purge_id
            FROM event_nodes
            ORDER BY namespace_id, event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { throw sqlite(result) }
            guard let namespaceBytes = sqlite3_column_text(statement, 0),
                  let hashBytes = sqlite3_column_text(statement, 1),
                  let entryBytes = sqlite3_column_text(statement, 2),
                  let operationBytes = sqlite3_column_text(statement, 3) else {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
            let nodeKind = sqlite3_column_int64(statement, 4)
            if nodeKind == 1 {
                guard sqlite3_column_type(statement, 5) == SQLITE_NULL,
                      sqlite3_column_bytes(statement, 6) > 0,
                      sqlite3_column_blob(statement, 6) != nil,
                      sqlite3_column_type(statement, 7) != SQLITE_NULL else {
                    throw JournalSQLiteRecoveryBackupError.invalidManagedStore
                }
                continue
            }
            let byteCount = Int(sqlite3_column_bytes(statement, 5))
            guard nodeKind == 0, byteCount > 0,
                  let canonicalBytes = sqlite3_column_blob(statement, 5),
                  sqlite3_column_type(statement, 6) == SQLITE_NULL,
                  sqlite3_column_type(statement, 7) == SQLITE_NULL else {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
            let event: JournalManagedEventV1
            do {
                event = try JournalManagedEventV1.decodeCanonicalJSONData(
                    Data(bytes: canonicalBytes, count: byteCount)
                )
            } catch {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
            guard event.journalNamespaceID == String(cString: namespaceBytes),
                  event.selfHash == String(cString: hashBytes),
                  event.entryID.description == String(cString: entryBytes),
                  event.operationID.uuidString.lowercased()
                    == String(cString: operationBytes) else {
                throw JournalSQLiteRecoveryBackupError.invalidManagedStore
            }
        }
    }

    private func appendLength(_ value: Int64, to hasher: inout SHA256) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes in
            hasher.update(data: Data(bytes))
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard let database else {
            throw JournalSQLiteRecoveryBackupError.invalidManagedStore
        }
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw sqlite(result) }
        return statement
    }

    private func sqlite(_ code: Int32) -> JournalSQLiteRecoveryBackupError {
        .sqlite(code: code, stage: .validateSnapshot)
    }
}
