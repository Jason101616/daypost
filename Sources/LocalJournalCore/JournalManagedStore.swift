import CryptoKit
import Foundation
import SQLite3

public actor JournalManagedStore {
    private let databaseURL: URL
    private var database: OpaquePointer?
    private var namespaceID: String?

    private init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    public static func create(
        at databaseURL: URL,
        scope: JournalManagedStoreScope,
        migrationFailurePoint: JournalManagedSchemaMigrationPoint? = nil
    ) async throws -> JournalManagedStore {
        let store = JournalManagedStore(databaseURL: databaseURL)
        try await store.initializeNew(scope: scope, failurePoint: migrationFailurePoint)
        return store
    }

    public static func open(
        at databaseURL: URL,
        migrationFailurePoint: JournalManagedSchemaMigrationPoint? = nil
    ) async throws -> JournalManagedStore {
        let store = JournalManagedStore(databaseURL: databaseURL)
        try await store.initializeExisting(failurePoint: migrationFailurePoint)
        return store
    }

    public func schemaVersion() throws -> Int {
        try JournalManagedStoreSchema.integer(requireDatabase(), sql: "PRAGMA user_version")
    }

    public func journalNamespaceID() throws -> String {
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        return namespaceID
    }

    package func authorityIdentity() throws -> JournalManagedStoreAuthorityIdentity {
        let database = try requireDatabase()
        let statement = try prepare(
            database,
            sql: """
            SELECT namespace_id, local_store_id, migration_epoch, authority_mode
            FROM journal_scope
            """
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.integrityFailure(.journalScopeCardinality)
        }
        let identity = JournalManagedStoreAuthorityIdentity(
            namespaceID: try columnText(statement, at: 0),
            localStoreID: try columnText(statement, at: 1),
            migrationEpochDigest: try columnText(statement, at: 2),
            authorityMode: try JournalManagedLocalAuthorityMode(
                sqliteCode: Int(sqlite3_column_int64(statement, 3))
            )
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.integrityFailure(.journalScopeCardinality)
        }
        return identity
    }

    func localAuthorityMode() throws -> JournalManagedLocalAuthorityMode {
        try authorityIdentity().authorityMode
    }

    /// Executes a rolled-back schema probe so a migrated database cannot gain
    /// cutover authority merely by advertising the latest user_version while
    /// retaining an older event_nodes CHECK that forbids redaction.
    package func supportsAtomicPurgeRedaction() throws -> Bool {
        let database = try requireDatabase()
        let namespaceID = try journalNamespaceID()
        let nonce = UUID().uuidString.lowercased()
        let entryID = UUID().uuidString.lowercased()
        let operationID = UUID().uuidString.lowercased()
        let purgeID = UUID().uuidString.lowercased()
        let eventHash = legacyDigest(
            domain: "LocalJournal.ManagedPurgeSchemaProbe.Event.v1",
            data: Data(nonce.utf8)
        )
        let digest = legacyDigest(
            domain: "LocalJournal.ManagedPurgeSchemaProbe.Digest.v1",
            data: Data(nonce.utf8)
        )
        try JournalManagedStoreSchema.execute(
            database,
            "SAVEPOINT localjournal_purge_schema_probe",
            diagnostic: .beginTransaction
        )
        do {
            try executePrepared(
                database,
                sql: """
                INSERT INTO operations (
                    namespace_id, operation_id, expected_member_count,
                    canonical_manifest, semantic_digest, completeness_state,
                    first_seen_at_ms, completed_at_ms
                ) VALUES (?, ?, 1, ?, ?, 0, 0, NULL)
                """,
                bindings: [
                    .text(namespaceID), .text(operationID),
                    .blob(Data("schema-probe".utf8)), .text(digest),
                ]
            )
            try executePrepared(
                database,
                sql: """
                INSERT INTO purge_fences (
                    namespace_id, entry_id, purge_id, canonical_fence,
                    fence_digest, remote_state, created_at_ms
                ) VALUES (?, ?, ?, ?, ?, 0, 0)
                """,
                bindings: [
                    .text(namespaceID), .text(entryID), .text(purgeID),
                    .blob(Data("schema-probe-fence".utf8)), .text(digest),
                ]
            )
            try executePrepared(
                database,
                sql: """
                INSERT INTO event_nodes (
                    namespace_id, event_hash, entry_id, operation_id,
                    schema_version, node_kind, payload_kind,
                    canonical_event, canonical_stub, purge_id,
                    source_kind, inserted_at_ms
                ) VALUES (?, ?, ?, ?, 1, 1, 1, NULL, ?, ?, 0, 0)
                """,
                bindings: [
                    .text(namespaceID), .text(eventHash), .text(entryID),
                    .text(operationID), .blob(Data("schema-probe-stub".utf8)),
                    .text(purgeID),
                ]
            )
            try JournalManagedStoreSchema.execute(
                database,
                "ROLLBACK TO localjournal_purge_schema_probe",
                diagnostic: .rollbackTransaction
            )
            try JournalManagedStoreSchema.execute(
                database,
                "RELEASE localjournal_purge_schema_probe",
                diagnostic: .rollbackTransaction
            )
            return true
        } catch {
            try? JournalManagedStoreSchema.execute(
                database,
                "ROLLBACK TO localjournal_purge_schema_probe",
                diagnostic: .rollbackTransaction
            )
            try? JournalManagedStoreSchema.execute(
                database,
                "RELEASE localjournal_purge_schema_probe",
                diagnostic: .rollbackTransaction
            )
            return false
        }
    }

    package func commitManagedLocalAuthority(
        expectedNamespaceID: String,
        expectedLocalStoreID: String,
        expectedMigrationEpochDigest: String
    ) throws {
        let database = try requireDatabase()
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            let statement = try prepare(
                database,
                sql: """
                SELECT namespace_id, local_store_id, migration_epoch, authority_mode
                FROM journal_scope
                """
            )
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW,
                  try columnText(statement, at: 0) == expectedNamespaceID,
                  try columnText(statement, at: 1) == expectedLocalStoreID,
                  try columnText(statement, at: 2) == expectedMigrationEpochDigest
            else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            let mode = try JournalManagedLocalAuthorityMode(
                sqliteCode: Int(sqlite3_column_int64(statement, 3))
            )
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw JournalManagedStoreError.integrityFailure(
                    .journalScopeCardinality
                )
            }
            if mode == .legacyFilePrimary {
                try executePrepared(
                    database,
                    sql: """
                    UPDATE journal_scope
                    SET authority_mode = ?, updated_at_ms = MAX(updated_at_ms, ?)
                    WHERE namespace_id = ? AND authority_mode = ?
                    """,
                    bindings: [
                        .integer(Int64(JournalManagedLocalAuthorityMode.managedLocalPrimary.sqliteCode)),
                        .integer(Int64(Date().timeIntervalSince1970 * 1_000)),
                        .text(expectedNamespaceID),
                        .integer(Int64(JournalManagedLocalAuthorityMode.legacyFilePrimary.sqliteCode)),
                    ]
                )
                guard sqlite3_changes(database) == 1 else {
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
            }
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    public func schemaTableNames() throws -> Set<String> {
        try JournalManagedStoreSchema.userTableNames(requireDatabase())
    }

    public func connectionConfiguration() throws -> JournalManagedConnectionConfiguration {
        let database = try requireDatabase()
        return JournalManagedConnectionConfiguration(
            foreignKeys: try JournalManagedStoreSchema.integer(
                database,
                sql: "PRAGMA foreign_keys"
            ) == 1,
            journalMode: try JournalManagedStoreSchema.text(
                database,
                sql: "PRAGMA journal_mode"
            ),
            synchronous: try JournalManagedStoreSchema.integer(
                database,
                sql: "PRAGMA synchronous"
            ),
            trustedSchema: try JournalManagedStoreSchema.integer(
                database,
                sql: "PRAGMA trusted_schema"
            ) == 1,
            tempStore: try JournalManagedStoreSchema.integer(
                database,
                sql: "PRAGMA temp_store"
            ),
            busyTimeoutMilliseconds: try JournalManagedStoreSchema.integer(
                database,
                sql: "PRAGMA busy_timeout"
            )
        )
    }

    func apply(
        _ mutation: JournalManagedStoreMutation,
        failurePoint: JournalManagedTransactionPoint? = nil,
        purgeRequests: [JournalManagedPurgeRequest] = [],
        draftPromotionRequest: JournalManagedDraftPromotionRequest? = nil,
        ioFault: JournalManagedCommandIOFault? = nil,
        remoteRequirements: [JournalManagedRemoteRequiredComponent] = []
    ) throws -> JournalManagedMutationOutcome {
        let database = try requireDatabase()
        try validate(mutation)
        try validateCanonicalManagedMutation(mutation)
        if !remoteRequirements.isEmpty {
            try validateRemoteRequirements(remoteRequirements)
        }

        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            if try validateExistingOperationIfPresent(mutation, database: database) {
                if !remoteRequirements.isEmpty {
                    let inserted = try registerRequiredRemoteComponents(
                        remoteRequirements,
                        database: database
                    )
                    guard !inserted else {
                        throw JournalManagedStoreError.operationEvidenceMismatch
                    }
                }
                try JournalManagedStoreSchema.execute(
                    database,
                    "COMMIT",
                    diagnostic: .commitTransaction
                )
                return .alreadyCommitted
            }

            let expectedHeadHashes = mutation.members.map(\.expectedHeadHashes)
            let expectedHeadSetDigest = mutation.members.map(\.expectedHeadSetDigest)
            try validateExpectedHeadHashesAndHeadSetDigest(
                mutation,
                expectedHeadHashes: expectedHeadHashes,
                expectedHeadSetDigest: expectedHeadSetDigest,
                database: database
            )

            try insertOperation(mutation, database: database)
            try inject(.afterOperation, requested: failurePoint)

            for member in mutation.members {
                try insertEvent(
                    member,
                    mutation: mutation,
                    database: database
                )
            }
            for member in mutation.members {
                try insertParents(member, mutation: mutation, database: database)
            }
            try inject(.afterEventNodes, requested: failurePoint)

            for binding in mutation.deviceMediaBindings {
                try upsertManagedDeviceMediaBinding(binding, database: database)
            }

            for (ordinal, member) in mutation.members.enumerated() {
                try insertOperationMember(
                    member,
                    ordinal: ordinal,
                    mutation: mutation,
                    database: database
                )
            }
            try completeOperation(mutation, database: database)
            try inject(.afterOperationMembers, requested: failurePoint)

            for member in mutation.members {
                try updateHeadCandidates(member, mutation: mutation, database: database)
            }
            for portableMediaID in mutation.deviceMediaBindingRemovals {
                guard try !liveManagedHeadReferencesPortableMediaID(
                    portableMediaID,
                    excludingEntryID: nil,
                    namespaceID: mutation.namespaceID,
                    database: database
                ) else { continue }
                try executePrepared(
                    database,
                    sql: """
                    DELETE FROM device_media_bindings
                    WHERE namespace_id = ? AND portable_media_id = ?
                    """,
                    bindings: [
                        .text(mutation.namespaceID),
                        .text(portableMediaID.rawValue),
                    ]
                )
            }
            try inject(.afterHeadCandidates, requested: failurePoint)

            for member in mutation.members {
                try upsertProjection(member, mutation: mutation, database: database)
            }
            try inject(.afterProjections, requested: failurePoint)

            try insertSyncOutbox(mutation, database: database)
            if !remoteRequirements.isEmpty {
                _ = try registerRequiredRemoteComponents(
                    remoteRequirements,
                    database: database
                )
            }
            try inject(.afterSyncOutbox, requested: failurePoint)

            for member in mutation.members {
                try insertExportOutbox(member, mutation: mutation, database: database)
            }
            try inject(.afterExportOutbox, requested: failurePoint)
            if let draftPromotionRequest {
                try applyDraftPromotion(
                    draftPromotionRequest,
                    mutation: mutation,
                    database: database
                )
            }
            for purgeRequest in purgeRequests {
                try applyPermanentPurge(
                    purgeRequest,
                    mutation: mutation,
                    database: database
                )
            }
            try markLegacySearchPending(
                sourceGeneration: mutation.members
                    .map(\.projectionGeneration)
                    .max() ?? 0,
                observedAtMilliseconds: mutation.createdAtMilliseconds,
                database: database
            )
            if ioFault == .diskFull {
                throw JournalManagedStoreError.sqlite(
                    code: SQLITE_FULL,
                    diagnostic: .commitTransaction
                )
            }
            try inject(.beforeCommit, requested: failurePoint)

            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return .committed
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    /// Rechecks the complete managed compare-and-save evidence only after the
    /// SQLite writer lock is held and before the first canonical row is
    /// inserted. The repository's earlier check is advisory; this is the
    /// authority-bearing check that closes the cross-process race.
    private func validateExpectedHeadHashesAndHeadSetDigest(
        _ mutation: JournalManagedStoreMutation,
        expectedHeadHashes: [[String]],
        expectedHeadSetDigest: [String?],
        database: OpaquePointer
    ) throws {
        guard expectedHeadHashes.count == mutation.members.count,
              expectedHeadSetDigest.count == mutation.members.count else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        for (index, member) in mutation.members.enumerated() {
            guard member.expectedHeadHashes == expectedHeadHashes[index],
                  member.expectedHeadSetDigest == expectedHeadSetDigest[index]
            else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            guard member.enforceExpectedHeadCAS else { continue }
            let statement = try prepare(
                database,
                sql: """
                SELECT event_hash
                FROM entry_head_candidates
                WHERE namespace_id = ? AND entry_id = ?
                ORDER BY event_hash
                """
            )
            defer { sqlite3_finalize(statement) }
            try bind(mutation.namespaceID, to: statement, at: 1)
            try bind(member.entryID, to: statement, at: 2)
            var currentHeadHashes: [String] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else {
                    throw sqliteError(result, diagnostic: .executeStatement)
                }
                currentHeadHashes.append(try columnText(statement, at: 0))
            }
            guard currentHeadHashes == member.expectedHeadHashes else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }

            if let expectedHeadSetDigest = member.expectedHeadSetDigest {
                let projection = try prepare(
                    database,
                    sql: """
                    SELECT complete_head_set_digest
                    FROM entry_projection
                    WHERE namespace_id = ? AND entry_id = ?
                    """
                )
                defer { sqlite3_finalize(projection) }
                try bind(mutation.namespaceID, to: projection, at: 1)
                try bind(member.entryID, to: projection, at: 2)
                guard sqlite3_step(projection) == SQLITE_ROW,
                      try columnText(projection, at: 0) == expectedHeadSetDigest
                else {
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
            } else if !member.expectedHeadHashes.isEmpty {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
    }

    /// Validates the portable event codec and its projection evidence before
    /// entering the lower-level atomic transaction. The legacy fixture API
    /// remains available for schema fault tests, while managed repositories
    /// must use this entry point.
    public func applyCanonicalManaged(
        _ mutation: JournalManagedStoreMutation,
        failurePoint: JournalManagedTransactionPoint? = nil,
        searchFailurePoint: JournalManagedSearchPoint? = nil,
        ioFault: JournalManagedCommandIOFault? = nil,
        remoteRequirements: [JournalManagedRemoteRequiredComponent] = []
    ) throws -> JournalManagedMutationOutcome {
        try validate(mutation)
        try validateCanonicalManagedMutation(mutation)
        if try registerDelayedPurgeQuarantineIfNeeded(mutation) {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let outcome = try apply(
            mutation,
            failurePoint: failurePoint,
            ioFault: ioFault,
            remoteRequirements: remoteRequirements
        )
        guard searchFailurePoint != .afterCanonicalCommitBeforeSearch else {
            return outcome
        }
        _ = try rebuildLegacyImportSearchIndex(
            database: requireDatabase(),
            failurePoint: searchFailurePoint == .beforeSearchStateCommit
                ? .beforeSearchStateCommit
                : nil
        )
        return outcome
    }

    func applyCanonicalManagedPurge(
        _ mutation: JournalManagedStoreMutation,
        request: JournalManagedPurgeRequest,
        failurePoint: JournalManagedTransactionPoint? = nil,
        ioFault: JournalManagedCommandIOFault? = nil
    ) throws -> JournalManagedMutationOutcome {
        let outcome = try apply(
            mutation,
            failurePoint: failurePoint,
            purgeRequests: [request],
            ioFault: ioFault
        )
        _ = try rebuildLegacyImportSearchIndex(
            database: requireDatabase(),
            failurePoint: nil
        )
        return outcome
    }

    package func applyCanonicalManagedPurges(
        _ mutation: JournalManagedStoreMutation,
        requests: [JournalManagedPurgeRequest],
        failurePoint: JournalManagedTransactionPoint? = nil,
        ioFault: JournalManagedCommandIOFault? = nil
    ) throws -> JournalManagedMutationOutcome {
        guard !requests.isEmpty,
              requests.count == mutation.members.count,
              Set(requests.map(\.entryID.description))
                == Set(mutation.members.map(\.entryID)),
              Set(requests.map(\.purgeID)).count == requests.count else {
            throw JournalManagedStoreError.invalidMutation
        }
        let outcome = try apply(
            mutation,
            failurePoint: failurePoint,
            purgeRequests: requests.sorted {
                $0.entryID.description < $1.entryID.description
            },
            ioFault: ioFault
        )
        _ = try rebuildLegacyImportSearchIndex(
            database: requireDatabase(),
            failurePoint: nil
        )
        return outcome
    }

    /// Promotes one protected generation into the canonical graph. The caller
    /// supplies only identity and command evidence; this actor derives the
    /// entry, payload, and exact parent set from protected SQLite state.
    func promoteProtectedDraft(
        draftID: String,
        generation: Int64,
        operationID: UUID,
        semanticCommandDigest: String,
        writerEvidence: JournalManagedWriterEvidence,
        exportTargetDigest: String,
        createdAtMilliseconds: Int64,
        failurePoint: JournalManagedTransactionPoint? = nil
    ) throws -> JournalManagedMutationOutcome {
        guard Self.isCanonicalDigest(draftID),
              generation >= 0,
              Self.isCanonicalDigest(semanticCommandDigest),
              Self.isCanonicalDigest(exportTargetDigest),
              createdAtMilliseconds >= 0 else {
            throw JournalManagedStoreError.invalidMutation
        }
        if try existingDraftPromotionOutcome(
            draftID: draftID,
            generation: generation,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            writerEvidence: writerEvidence,
            exportTargetDigest: exportTargetDigest,
            promotedAtMilliseconds: createdAtMilliseconds
        ) {
            return .alreadyCommitted
        }

        let prepared: PreparedManagedDraftPromotion
        do {
            prepared = try prepareManagedDraftPromotion(
                draftID: draftID,
                generation: generation,
                operationID: operationID,
                semanticCommandDigest: semanticCommandDigest,
                writerEvidence: writerEvidence,
                exportTargetDigest: exportTargetDigest,
                createdAtMilliseconds: createdAtMilliseconds
            )
        } catch JournalManagedDraftPromotionPreparationError.baseUnavailable {
            try markProtectedDraftManualRecovery(
                draftID: draftID,
                generation: generation,
                observedAtMilliseconds: createdAtMilliseconds
            )
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return try apply(
            prepared.mutation,
            failurePoint: failurePoint,
            draftPromotionRequest: prepared.request
        )
    }

    private func existingDraftPromotionOutcome(
        draftID: String,
        generation: Int64,
        operationID: UUID,
        semanticCommandDigest: String,
        writerEvidence: JournalManagedWriterEvidence,
        exportTargetDigest: String,
        promotedAtMilliseconds: Int64
    ) throws -> Bool {
        let database = try requireDatabase()
        let namespaceID = try journalNamespaceID()
        let statement = try prepare(
            database,
            sql: """
            SELECT p.entry_id, p.operation_id, p.event_hash,
                   p.canonical_receipt, p.promoted_at_ms,
                   o.semantic_digest, o.completeness_state,
                   g.payload_state, g.canonical_payload, g.purge_id,
                   s.current_generation, s.discard_floor, s.lifecycle_state,
                   e.node_kind, e.canonical_event, e.purge_id
            FROM draft_promotions p
            JOIN operations o
              ON o.namespace_id = p.namespace_id
             AND o.operation_id = p.operation_id
            JOIN protected_draft_generations g
              ON g.namespace_id = p.namespace_id
             AND g.draft_id = p.draft_id
             AND g.generation = p.generation
             AND g.entry_id = p.entry_id
            JOIN protected_draft_state s
              ON s.namespace_id = p.namespace_id
             AND s.draft_id = p.draft_id
            JOIN event_nodes e
              ON e.namespace_id = p.namespace_id
             AND e.event_hash = p.event_hash
             AND e.entry_id = p.entry_id
             AND e.operation_id = p.operation_id
            WHERE p.namespace_id = ? AND p.draft_id = ? AND p.generation = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(draftID, to: statement, at: 2)
        try bind(generation, to: statement, at: 3)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let entryID = try columnText(statement, at: 0)
        let storedOperationID = try columnText(statement, at: 1)
        let eventHash = try columnText(statement, at: 2)
        let receiptData = columnData(statement, at: 3)
        let storedPromotedAt = sqlite3_column_int64(statement, 4)
        let storedSemanticDigest = try columnText(statement, at: 5)
        let completenessState = sqlite3_column_int64(statement, 6)
        let payloadState = sqlite3_column_int64(statement, 7)
        let canonicalPayloadIsNull = sqlite3_column_type(statement, 8) == SQLITE_NULL
        let generationPurgeIsNull = sqlite3_column_type(statement, 9) == SQLITE_NULL
        let currentGenerationIsNull = sqlite3_column_type(statement, 10) == SQLITE_NULL
        let discardFloor = sqlite3_column_int64(statement, 11)
        let lifecycleState = sqlite3_column_int64(statement, 12)
        let nodeKind = sqlite3_column_int64(statement, 13)
        let canonicalEvent = sqlite3_column_type(statement, 14) == SQLITE_NULL
            ? nil : columnData(statement, at: 14)
        let eventPurgeIsNull = sqlite3_column_type(statement, 15) == SQLITE_NULL
        guard sqlite3_step(statement) == SQLITE_DONE,
              storedOperationID == operationID.uuidString.lowercased(),
              storedSemanticDigest == semanticCommandDigest,
              storedPromotedAt == promotedAtMilliseconds,
              completenessState == 1,
              payloadState == 2,
              canonicalPayloadIsNull,
              generationPurgeIsNull,
              currentGenerationIsNull,
              discardFloor >= generation,
              lifecycleState == 2,
              nodeKind == 0,
              eventPurgeIsNull,
              let canonicalEvent else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let receipt = try decodeDraftPromotionReceipt(receiptData)
        guard receipt.namespaceID == namespaceID,
              receipt.draftID == draftID,
              receipt.generation == generation,
              receipt.entryID == entryID,
              receipt.operationID == storedOperationID,
              receipt.eventHash == eventHash,
              receipt.semanticCommandDigest == semanticCommandDigest,
              receipt.writerEvidence == writerEvidence,
              receipt.exportTargetDigest == exportTargetDigest,
              receipt.promotedAtMilliseconds == promotedAtMilliseconds,
              receipt.completeHeadSetDigest
                == managedHeadSetDigest([eventHash]),
              receipt.syncLogicalKind >= 0 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let event: JournalManagedEventV1
        do {
            event = try JournalManagedEventV1.decodeCanonicalJSONData(canonicalEvent)
        } catch {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard event.selfHash == eventHash,
              event.entryID.description == entryID,
              event.operationID == operationID,
              event.semanticCommandDigest == semanticCommandDigest,
              event.writerEvidence == writerEvidence,
              try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM operation_members
                WHERE namespace_id = ? AND operation_id = ?
                  AND entry_id = ? AND event_hash = ? AND ordinal = 0
                """,
                bindings: [
                    .text(namespaceID), .text(storedOperationID),
                    .text(entryID), .text(eventHash),
                ]
              ) == 1,
              try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM sync_outbox
                WHERE namespace_id = ? AND operation_id = ?
                  AND change_id = ? AND logical_kind = ?
                  AND logical_digest = ?
                """,
                bindings: [
                    .text(namespaceID), .text(storedOperationID),
                    .text(receipt.syncChangeID),
                    .integer(Int64(receipt.syncLogicalKind)),
                    .text(receipt.syncLogicalDigest),
                ]
              ) == 1,
              try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM export_outbox
                WHERE namespace_id = ? AND entry_id = ?
                  AND complete_head_set_digest = ?
                  AND export_target_digest = ?
                """,
                bindings: [
                    .text(namespaceID), .text(entryID),
                    .text(receipt.completeHeadSetDigest),
                    .text(exportTargetDigest),
                ]
              ) == 1 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return true
    }

    private func prepareManagedDraftPromotion(
        draftID: String,
        generation: Int64,
        operationID: UUID,
        semanticCommandDigest: String,
        writerEvidence: JournalManagedWriterEvidence,
        exportTargetDigest: String,
        createdAtMilliseconds: Int64
    ) throws -> PreparedManagedDraftPromotion {
        let database = try requireDatabase()
        let namespaceID = try journalNamespaceID()
        let generationStatement = try prepare(
            database,
            sql: """
            SELECT g.entry_id, g.base_head_set_digest, g.payload_state,
                   g.canonical_payload, g.purge_id, g.created_at_ms,
                   s.current_generation, s.discard_floor, s.lifecycle_state
            FROM protected_draft_generations g
            JOIN protected_draft_state s
              ON s.namespace_id = g.namespace_id AND s.draft_id = g.draft_id
            WHERE g.namespace_id = ? AND g.draft_id = ? AND g.generation = ?
            """
        )
        defer { sqlite3_finalize(generationStatement) }
        try bind(namespaceID, to: generationStatement, at: 1)
        try bind(draftID, to: generationStatement, at: 2)
        try bind(generation, to: generationStatement, at: 3)
        guard sqlite3_step(generationStatement) == SQLITE_ROW,
              sqlite3_column_int64(generationStatement, 2) == 0,
              sqlite3_column_type(generationStatement, 3) != SQLITE_NULL,
              sqlite3_column_type(generationStatement, 4) == SQLITE_NULL,
              columnOptionalInteger(generationStatement, at: 6) == generation,
              sqlite3_column_int64(generationStatement, 7) < generation,
              sqlite3_column_int64(generationStatement, 8) == 0 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let storedEntryID = try columnText(generationStatement, at: 0)
        let baseHeadSetDigest = columnOptionalText(generationStatement, at: 1)
        let canonicalPayload = columnData(generationStatement, at: 3)
        let protectedCreatedAtMilliseconds = sqlite3_column_int64(
            generationStatement,
            5
        )
        guard sqlite3_step(generationStatement) == SQLITE_DONE else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let draft = try decodeManagedDraftPromotionPayload(
            canonicalPayload,
            generation: generation,
            storedEntryID: storedEntryID
        )
        let entryID = draft.entryID
        guard try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM purge_fences
            WHERE namespace_id = ? AND entry_id = ?
            """,
            bindings: [.text(namespaceID), .text(entryID.description)]
        ) == 0 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }

        let currentHeads = try headEventHashes(entryID: entryID.description)
        let parents: [String]
        let expectedHeads: [String]
        let expectedHeadSetDigest: String?
        if let baseHeadSetDigest {
            guard Self.isCanonicalDigest(baseHeadSetDigest) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            if !currentHeads.isEmpty,
               managedHeadSetDigest(currentHeads) == baseHeadSetDigest {
                parents = currentHeads
                expectedHeads = currentHeads
                expectedHeadSetDigest = baseHeadSetDigest
            } else if currentHeads.isEmpty,
                      let anchor = try exactDraftBaseAnchor(
                        entryID: entryID,
                        headSetDigest: baseHeadSetDigest,
                        database: database
                      ) {
                parents = [anchor]
                expectedHeads = []
                expectedHeadSetDigest = nil
            } else {
                throw JournalManagedDraftPromotionPreparationError.baseUnavailable
            }
        } else {
            let existingNodes = try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM event_nodes
                WHERE namespace_id = ? AND entry_id = ?
                """,
                bindings: [.text(namespaceID), .text(entryID.description)]
            )
            guard currentHeads.isEmpty, existingNodes == 0 else {
                throw JournalManagedDraftPromotionPreparationError.baseUnavailable
            }
            parents = []
            expectedHeads = []
            expectedHeadSetDigest = nil
        }

        let resolvedCreatedAt: Int64?
        let resolvedCreatedAtProvenance: JournalManagedCreatedAtProvenance
        if let protectedCreatedAt = draft.createdAtMilliseconds {
            resolvedCreatedAt = protectedCreatedAt
            resolvedCreatedAtProvenance = .protectedDraftOrigin
        } else if !parents.isEmpty {
            var inherited: [(
                milliseconds: Int64?,
                provenance: JournalManagedCreatedAtProvenance
            )] = []
            for parentHash in parents {
                guard let parent = try canonicalManagedEvent(
                    eventHash: parentHash
                ), case .snapshot(let parentSnapshot) = parent.payload else {
                    throw JournalManagedDraftPromotionPreparationError
                        .baseUnavailable
                }
                inherited.append(
                    (
                        parentSnapshot.createdAtMilliseconds,
                        parentSnapshot.createdAtProvenance
                    )
                )
            }
            guard let first = inherited.first,
                  inherited.dropFirst().allSatisfy({
                    $0.milliseconds == first.milliseconds
                        && $0.provenance == first.provenance
                  }) else {
                throw JournalManagedDraftPromotionPreparationError.baseUnavailable
            }
            resolvedCreatedAt = first.milliseconds
            resolvedCreatedAtProvenance = first.provenance
        } else {
            resolvedCreatedAt = protectedCreatedAtMilliseconds
            resolvedCreatedAtProvenance = .protectedDraftOrigin
        }
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: draft.journalDay,
            title: draft.title,
            body: draft.body,
            isStarred: draft.isStarred,
            isTrashed: draft.isTrashed,
            createdAtMilliseconds: resolvedCreatedAt,
            createdAtProvenance: resolvedCreatedAtProvenance,
            updatedAtMilliseconds: draft.updatedAtMilliseconds,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            parentEventHashes: parents,
            writerEvidence: writerEvidence,
            snapshot: snapshot
        )
        let canonicalEvent = try event.canonicalJSONData()
        let projectionGeneration = try scalar(
            database,
            sql: """
            SELECT COALESCE(MAX(projection_generation), 0) + 1
            FROM entry_projection WHERE namespace_id = ?
            """,
            bindings: [.text(namespaceID)]
        )
        let mutation = JournalManagedStoreMutation(
            namespaceID: namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticCommandDigest,
            canonicalManifest: canonicalEvent,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvent,
                    parentHashes: parents,
                    enforceExpectedHeadCAS: true,
                    expectedHeadHashes: expectedHeads,
                    expectedHeadSetDigest: expectedHeadSetDigest,
                    completeHeadSetDigest: managedHeadSetDigest([event.selfHash]),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: snapshot.isTrashed ? 1 : 0,
                    conflictState: 0,
                    projectionGeneration: Int64(projectionGeneration),
                    exportTargetDigest: exportTargetDigest
                ),
            ],
            syncChangeID: "draft-promotion-\(operationID.uuidString.lowercased())",
            syncLogicalKind: 0,
            syncLogicalDigest: legacyDigest(
                domain: "LocalJournal.ManagedDraftPromotion.Sync.v1",
                data: Data(event.selfHash.utf8)
            ),
            createdAtMilliseconds: createdAtMilliseconds
        )
        let payloadDigest = legacyDigest(
            domain: "LocalJournal.ProtectedDraft.Payload.v1",
            data: canonicalPayload
        )
        let receipt = try draftPromotionReceipt(
            namespaceID: namespaceID,
            draftID: draftID,
            generation: generation,
            entryID: entryID,
            operationID: operationID,
            eventHash: event.selfHash,
            payloadDigest: payloadDigest,
            baseHeadSetDigest: baseHeadSetDigest,
            semanticCommandDigest: semanticCommandDigest,
            writerEvidence: writerEvidence,
            exportTargetDigest: exportTargetDigest,
            promotedAtMilliseconds: createdAtMilliseconds,
            completeHeadSetDigest: mutation.members[0].completeHeadSetDigest,
            syncChangeID: mutation.syncChangeID,
            syncLogicalKind: mutation.syncLogicalKind,
            syncLogicalDigest: mutation.syncLogicalDigest
        )
        return PreparedManagedDraftPromotion(
            mutation: mutation,
            request: JournalManagedDraftPromotionRequest(
                namespaceID: namespaceID,
                draftID: draftID,
                generation: generation,
                entryID: entryID,
                operationID: operationID,
                eventHash: event.selfHash,
                canonicalPayloadDigest: payloadDigest,
                baseHeadSetDigest: baseHeadSetDigest,
                canonicalReceipt: receipt,
                promotedAtMilliseconds: createdAtMilliseconds
            )
        )
    }

    private func decodeManagedDraftPromotionPayload(
        _ payload: Data,
        generation: Int64,
        storedEntryID: String
    ) throws -> ManagedDraftPromotionPayload {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let record = try? JSONDecoder().decode(
            JournalFirstInstallDraftRecord.self,
            from: payload
        ) {
            try JournalFirstInstallDraftStore.validate(record)
            guard Int64(exactly: record.generation) == generation,
                  record.entryID.description == storedEntryID,
                  record.mediaRefs.isEmpty,
                  record.pinnedMedia.isEmpty,
                  record.hiddenMedia.isEmpty,
                  record.canonicalCommit == nil,
                  try encoder.encode(record) == payload else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            return ManagedDraftPromotionPayload(
                entryID: record.entryID,
                journalDay: DateFormatting.dayString(from: record.date),
                title: record.title,
                body: record.body,
                isStarred: false,
                isTrashed: record.isTrashed,
                createdAtMilliseconds: record.createdAt.map(Self.milliseconds),
                updatedAtMilliseconds: Self.milliseconds(record.updatedAt)
            )
        }
        let record: JournalDraftRecoveryRecord
        do {
            record = try JSONDecoder().decode(
                JournalDraftRecoveryRecord.self,
                from: payload
            )
        } catch {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard Int64(exactly: record.generation) == generation,
              let entryID = record.entryID,
              entryID.description == storedEntryID,
              record.date.timeIntervalSinceReferenceDate.isFinite,
              record.updatedAt.timeIntervalSinceReferenceDate.isFinite,
              record.title.utf8.count <= JournalManagedSnapshotV1.maximumTitleBytes,
              record.body.utf8.count <= JournalManagedSnapshotV1.maximumBodyBytes,
              try encoder.encode(record) == payload else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return ManagedDraftPromotionPayload(
            entryID: entryID,
            journalDay: DateFormatting.dayString(from: record.date),
            title: record.title,
            body: record.body,
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: nil,
            updatedAtMilliseconds: Self.milliseconds(record.updatedAt)
        )
    }

    private func exactDraftBaseAnchor(
        entryID: EntryID,
        headSetDigest: String,
        database: OpaquePointer
    ) throws -> String? {
        let statement = try prepare(
            database,
            sql: """
            SELECT event_hash, canonical_event
            FROM event_nodes
            WHERE namespace_id = ? AND entry_id = ? AND node_kind = 0
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(try journalNamespaceID(), to: statement, at: 1)
        try bind(entryID.description, to: statement, at: 2)
        var matches: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let hash = try columnText(statement, at: 0)
            let event = try JournalManagedEventV1.decodeCanonicalJSONData(
                columnData(statement, at: 1)
            )
            if event.migrationRole == .draftBaseAnchor,
               managedHeadSetDigest([hash]) == headSetDigest {
                matches.append(hash)
            }
        }
        guard matches.count <= 1 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return matches.first
    }

    private func markProtectedDraftManualRecovery(
        draftID: String,
        generation: Int64,
        observedAtMilliseconds: Int64
    ) throws {
        let database = try requireDatabase()
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            try executePrepared(
                database,
                sql: """
                UPDATE protected_draft_state
                SET lifecycle_state = 1,
                    updated_at_ms = MAX(updated_at_ms, ?)
                WHERE namespace_id = ? AND draft_id = ?
                  AND current_generation = ? AND lifecycle_state = 0
                """,
                bindings: [
                    .integer(observedAtMilliseconds),
                    .text(try journalNamespaceID()),
                    .text(draftID),
                    .integer(generation),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    private func applyDraftPromotion(
        _ request: JournalManagedDraftPromotionRequest,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        guard request.namespaceID == mutation.namespaceID,
              request.operationID.uuidString.lowercased() == mutation.operationID,
              mutation.members.count == 1,
              mutation.members[0].entryID == request.entryID.description,
              mutation.members[0].eventHash == request.eventHash,
              request.generation >= 0,
              !request.canonicalReceipt.isEmpty else {
            throw JournalManagedStoreError.invalidMutation
        }
        let statement = try prepare(
            database,
            sql: """
            SELECT g.entry_id, g.base_head_set_digest, g.payload_state,
                   g.canonical_payload, g.purge_id,
                   s.current_generation, s.discard_floor, s.lifecycle_state
            FROM protected_draft_generations g
            JOIN protected_draft_state s
              ON s.namespace_id = g.namespace_id AND s.draft_id = g.draft_id
            WHERE g.namespace_id = ? AND g.draft_id = ? AND g.generation = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(request.namespaceID, to: statement, at: 1)
        try bind(request.draftID, to: statement, at: 2)
        try bind(request.generation, to: statement, at: 3)
        guard sqlite3_step(statement) == SQLITE_ROW,
              try columnText(statement, at: 0) == request.entryID.description,
              columnOptionalText(statement, at: 1) == request.baseHeadSetDigest,
              sqlite3_column_int64(statement, 2) == 0,
              sqlite3_column_type(statement, 3) != SQLITE_NULL,
              legacyDigest(
                domain: "LocalJournal.ProtectedDraft.Payload.v1",
                data: columnData(statement, at: 3)
              ) == request.canonicalPayloadDigest,
              sqlite3_column_type(statement, 4) == SQLITE_NULL,
              columnOptionalInteger(statement, at: 5) == request.generation,
              sqlite3_column_int64(statement, 6) < request.generation,
              sqlite3_column_int64(statement, 7) == 0,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM purge_fences
            WHERE namespace_id = ? AND entry_id = ?
            """,
            bindings: [
                .text(request.namespaceID),
                .text(request.entryID.description),
            ]
        ) == 0 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO draft_promotions (
                namespace_id, draft_id, generation, entry_id,
                operation_id, event_hash, canonical_receipt, promoted_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(request.namespaceID),
                .text(request.draftID),
                .integer(request.generation),
                .text(request.entryID.description),
                .text(request.operationID.uuidString.lowercased()),
                .text(request.eventHash),
                .blob(request.canonicalReceipt),
                .integer(request.promotedAtMilliseconds),
            ]
        )
        try executePrepared(
            database,
            sql: """
            UPDATE protected_draft_generations
            SET payload_state = 2, canonical_payload = NULL, purge_id = NULL
            WHERE namespace_id = ? AND draft_id = ? AND generation = ?
              AND payload_state = 0 AND canonical_payload IS NOT NULL
            """,
            bindings: [
                .text(request.namespaceID),
                .text(request.draftID),
                .integer(request.generation),
            ]
        )
        guard sqlite3_changes(database) == 1 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        try executePrepared(
            database,
            sql: """
            UPDATE protected_draft_state
            SET current_generation = NULL,
                discard_floor = MAX(discard_floor, ?),
                lifecycle_state = 2,
                updated_at_ms = MAX(updated_at_ms, ?)
            WHERE namespace_id = ? AND draft_id = ?
              AND current_generation = ? AND lifecycle_state = 0
            """,
            bindings: [
                .integer(request.generation),
                .integer(request.promotedAtMilliseconds),
                .text(request.namespaceID),
                .text(request.draftID),
                .integer(request.generation),
            ]
        )
        guard sqlite3_changes(database) == 1 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
    }

    private func draftPromotionReceipt(
        namespaceID: String,
        draftID: String,
        generation: Int64,
        entryID: EntryID,
        operationID: UUID,
        eventHash: String,
        payloadDigest: String,
        baseHeadSetDigest: String?,
        semanticCommandDigest: String,
        writerEvidence: JournalManagedWriterEvidence,
        exportTargetDigest: String,
        promotedAtMilliseconds: Int64,
        completeHeadSetDigest: String,
        syncChangeID: String,
        syncLogicalKind: Int,
        syncLogicalDigest: String
    ) throws -> Data {
        let payload = ManagedDraftPromotionReceiptPayload(
            schemaVersion: 2,
            namespaceID: namespaceID,
            draftID: draftID,
            generation: generation,
            entryID: entryID.description,
            operationID: operationID.uuidString.lowercased(),
            eventHash: eventHash,
            canonicalPayloadDigest: payloadDigest,
            baseHeadSetDigest: baseHeadSetDigest,
            semanticCommandDigest: semanticCommandDigest,
            writerEvidence: writerEvidence,
            exportTargetDigest: exportTargetDigest,
            promotedAtMilliseconds: promotedAtMilliseconds,
            completeHeadSetDigest: completeHeadSetDigest,
            syncChangeID: syncChangeID,
            syncLogicalKind: syncLogicalKind,
            syncLogicalDigest: syncLogicalDigest
        )
        let payloadData = try canonicalDraftPromotionJSON(payload)
        return try canonicalDraftPromotionJSON(
            ManagedDraftPromotionReceipt(
                payload: payload,
                receiptDigest: legacyDigest(
                    domain: "LocalJournal.ManagedDraftPromotionReceipt.v2",
                    data: payloadData
                )
            )
        )
    }

    private func decodeDraftPromotionReceipt(
        _ data: Data
    ) throws -> ManagedDraftPromotionReceiptPayload {
        let receipt: ManagedDraftPromotionReceipt
        do {
            receipt = try JSONDecoder().decode(
                ManagedDraftPromotionReceipt.self,
                from: data
            )
        } catch {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let payloadData: Data
        do {
            payloadData = try canonicalDraftPromotionJSON(receipt.payload)
            guard try canonicalDraftPromotionJSON(receipt) == data else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        } catch let error as JournalManagedStoreError {
            throw error
        } catch {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard receipt.payload.schemaVersion == 2,
              receipt.receiptDigest == legacyDigest(
                domain: "LocalJournal.ManagedDraftPromotionReceipt.v2",
                data: payloadData
              ) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return receipt.payload
    }

    private func canonicalDraftPromotionJSON<T: Encodable>(
        _ value: T
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func managedHeadSetDigest(_ hashes: [String]) -> String {
        var data = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(Data(hash.utf8))
        }
        return legacyDigest(
            domain: "LocalJournal.ManagedHeadSet.v1",
            data: data
        )
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private func applyPermanentPurge(
        _ request: JournalManagedPurgeRequest,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        guard request.namespaceID == mutation.namespaceID,
              request.operationID.uuidString.lowercased() == mutation.operationID,
              mutation.members.contains(where: {
                  $0.entryID == request.entryID.description
                    && $0.eventHash == request.tombstoneEventHash
                    && $0.lifecycleState == 2
              }) else {
            throw JournalManagedStoreError.invalidMutation
        }
        let purgeID = request.purgeID.lowercased()
        let fence = Data(
            "LocalJournal.ManagedPurgeFence.v1\0\(request.namespaceID)\0\(request.entryID.description)\0\(purgeID)\0\(request.tombstoneEventHash)".utf8
        )
        let fenceDigest = legacyDigest(
            domain: "LocalJournal.ManagedPurgeFenceDigest.v1",
            data: fence
        )
        try executePrepared(
            database,
            sql: """
            INSERT INTO purge_fences (
                namespace_id, entry_id, purge_id, canonical_fence,
                fence_digest, remote_state, created_at_ms
            ) VALUES (?, ?, ?, ?, ?, 0, ?)
            """,
            bindings: [
                .text(request.namespaceID),
                .text(request.entryID.description),
                .text(purgeID),
                .blob(fence),
                .text(fenceDigest),
                .integer(mutation.createdAtMilliseconds),
            ]
        )

        let promotedDraftStatement = try prepare(
            database,
            sql: """
            SELECT p.draft_id, p.generation, p.event_hash,
                   p.canonical_receipt, p.operation_id, p.promoted_at_ms
            FROM draft_promotions p
            JOIN protected_draft_generations g
              ON g.namespace_id = p.namespace_id
             AND g.draft_id = p.draft_id
             AND g.generation = p.generation
             AND g.entry_id = p.entry_id
            WHERE p.namespace_id = ? AND p.entry_id = ?
              AND g.payload_state = 2
              AND g.canonical_payload IS NULL
              AND g.purge_id IS NULL
            ORDER BY p.draft_id, p.generation
            """
        )
        defer { sqlite3_finalize(promotedDraftStatement) }
        try bind(request.namespaceID, to: promotedDraftStatement, at: 1)
        try bind(request.entryID.description, to: promotedDraftStatement, at: 2)
        var promotedDrafts: [ManagedPromotedDraftPurgeEvidence] = []
        while true {
            let result = sqlite3_step(promotedDraftStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let draftID = try columnText(promotedDraftStatement, at: 0)
            let generation = sqlite3_column_int64(promotedDraftStatement, 1)
            let eventHash = try columnText(promotedDraftStatement, at: 2)
            let receipt = try decodeDraftPromotionReceipt(
                columnData(promotedDraftStatement, at: 3)
            )
            let operationID = try columnText(promotedDraftStatement, at: 4)
            let promotedAt = sqlite3_column_int64(promotedDraftStatement, 5)
            guard receipt.namespaceID == request.namespaceID,
                  receipt.draftID == draftID,
                  receipt.generation == generation,
                  receipt.entryID == request.entryID.description,
                  receipt.operationID == operationID,
                  receipt.eventHash == eventHash,
                  receipt.promotedAtMilliseconds == promotedAt else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            promotedDrafts.append(
                ManagedPromotedDraftPurgeEvidence(
                    draftID: draftID,
                    generation: generation,
                    eventHash: eventHash,
                    payloadDigest: receipt.canonicalPayloadDigest
                )
            )
        }

        let eventStatement = try prepare(
            database,
            sql: """
            SELECT event_hash, operation_id, canonical_event
            FROM event_nodes
            WHERE namespace_id = ? AND entry_id = ?
              AND event_hash != ? AND node_kind = 0
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(eventStatement) }
        try bind(
            [
                .text(request.namespaceID),
                .text(request.entryID.description),
                .text(request.tombstoneEventHash),
            ],
            to: eventStatement
        )
        var redactedEvents: [(hash: String, operationID: String)] = []
        var purgedPortableMediaIDs = Set<JournalPortableMediaID>()
        var redactedOperationIDs = Set<String>()
        while true {
            let result = sqlite3_step(eventStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let eventHash = try columnText(eventStatement, at: 0)
            let operationID = try columnText(eventStatement, at: 1)
            let eventData = columnData(eventStatement, at: 2)
            let event: JournalManagedEventV1
            do {
                event = try JournalManagedEventV1.decodeCanonicalJSONData(
                    eventData
                )
            } catch {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            guard event.selfHash == eventHash,
                  event.entryID == request.entryID,
                  event.operationID.uuidString.lowercased() == operationID else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            if case .snapshot(let snapshot) = event.payload {
                purgedPortableMediaIDs.formUnion(
                    snapshot.portableMediaReferences.map(\.portableMediaID)
                )
            }
            redactedEvents.append((eventHash, operationID))
            redactedOperationIDs.insert(operationID)
        }
        for redacted in redactedEvents {
            let stub = Data(
                "LocalJournal.ManagedRedactedStub.v1\0\(request.namespaceID)\0\(request.entryID.description)\0\(redacted.hash)\0\(purgeID)".utf8
            )
            let manifest = Data(
                "LocalJournal.ManagedRedactionManifest.v1\0\(request.namespaceID)\0\(request.entryID.description)\0\(redacted.hash)\0\(purgeID)".utf8
            )
            let manifestDigest = legacyDigest(
                domain: "LocalJournal.ManagedRedactionManifestDigest.v1",
                data: manifest
            )
            try executePrepared(
                database,
                sql: """
                INSERT INTO redaction_manifests (
                    namespace_id, entry_id, original_event_hash, purge_id,
                    canonical_manifest, manifest_digest, created_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                bindings: [
                    .text(request.namespaceID),
                    .text(request.entryID.description),
                    .text(redacted.hash),
                    .text(purgeID),
                    .blob(manifest),
                    .text(manifestDigest),
                    .integer(mutation.createdAtMilliseconds),
                ]
            )
            try executePrepared(
                database,
                sql: """
                UPDATE event_nodes
                SET node_kind = 1, canonical_event = NULL,
                    canonical_stub = ?, purge_id = ?
                WHERE namespace_id = ? AND entry_id = ? AND event_hash = ?
                  AND node_kind = 0
                """,
                bindings: [
                    .blob(stub),
                    .text(purgeID),
                    .text(request.namespaceID),
                    .text(request.entryID.description),
                    .text(redacted.hash),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            try insertPurgeReachability(
                namespaceID: request.namespaceID,
                entryID: request.entryID.description,
                purgeID: purgeID,
                copyKind: 0,
                copyDigest: redacted.hash,
                observedAtMilliseconds: mutation.createdAtMilliseconds,
                database: database
            )
        }
        for operationID in redactedOperationIDs.sorted() {
            try rebuildRedactedOperationManifest(
                namespaceID: request.namespaceID,
                operationID: operationID,
                database: database
            )
        }

        let draftStatement = try prepare(
            database,
            sql: """
            SELECT draft_id, generation, canonical_payload
            FROM protected_draft_generations
            WHERE namespace_id = ? AND entry_id = ?
              AND canonical_payload IS NOT NULL
            ORDER BY draft_id, generation
            """
        )
        defer { sqlite3_finalize(draftStatement) }
        try bind(request.namespaceID, to: draftStatement, at: 1)
        try bind(request.entryID.description, to: draftStatement, at: 2)
        var drafts: [(id: String, generation: Int64, digest: String)] = []
        while true {
            let result = sqlite3_step(draftStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            drafts.append(
                (
                    try columnText(draftStatement, at: 0),
                    sqlite3_column_int64(draftStatement, 1),
                    legacyDigest(
                        domain: "LocalJournal.ManagedPurgedDraftCopy.v1",
                        data: columnData(draftStatement, at: 2)
                    )
                )
            )
        }
        for draft in drafts {
            try insertPurgeReachability(
                namespaceID: request.namespaceID,
                entryID: request.entryID.description,
                purgeID: purgeID,
                copyKind: 1,
                copyDigest: draft.digest,
                observedAtMilliseconds: mutation.createdAtMilliseconds,
                database: database
            )
            try executePrepared(
                database,
                sql: """
                UPDATE protected_draft_generations
                SET payload_state = 1, canonical_payload = NULL,
                    purge_id = ?, updated_at_ms = MAX(updated_at_ms, ?)
                WHERE namespace_id = ? AND draft_id = ? AND generation = ?
                """,
                bindings: [
                    .text(purgeID),
                    .integer(mutation.createdAtMilliseconds),
                    .text(request.namespaceID),
                    .text(draft.id),
                    .integer(draft.generation),
                ]
            )
            try executePrepared(
                database,
                sql: """
                UPDATE protected_draft_state
                SET discard_floor = MAX(discard_floor, ?),
                    lifecycle_state = 1,
                    updated_at_ms = MAX(updated_at_ms, ?)
                WHERE namespace_id = ? AND draft_id = ?
                """,
                bindings: [
                    .integer(draft.generation),
                    .integer(mutation.createdAtMilliseconds),
                    .text(request.namespaceID),
                    .text(draft.id),
                ]
            )
        }
        for promotedDraft in promotedDrafts {
            guard redactedEvents.contains(where: {
                $0.hash == promotedDraft.eventHash
            }) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            try insertPurgeReachability(
                namespaceID: request.namespaceID,
                entryID: request.entryID.description,
                purgeID: purgeID,
                copyKind: 3,
                copyDigest: promotedDraft.payloadDigest,
                observedAtMilliseconds: mutation.createdAtMilliseconds,
                database: database
            )
            try executePrepared(
                database,
                sql: """
                DELETE FROM draft_promotions
                WHERE namespace_id = ? AND draft_id = ? AND generation = ?
                  AND entry_id = ? AND event_hash = ?
                """,
                bindings: [
                    .text(request.namespaceID),
                    .text(promotedDraft.draftID),
                    .integer(promotedDraft.generation),
                    .text(request.entryID.description),
                    .text(promotedDraft.eventHash),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            try executePrepared(
                database,
                sql: """
                UPDATE protected_draft_generations
                SET payload_state = 1, purge_id = ?,
                    updated_at_ms = MAX(updated_at_ms, ?)
                WHERE namespace_id = ? AND draft_id = ? AND generation = ?
                  AND entry_id = ? AND payload_state = 2
                  AND canonical_payload IS NULL AND purge_id IS NULL
                """,
                bindings: [
                    .text(purgeID),
                    .integer(mutation.createdAtMilliseconds),
                    .text(request.namespaceID),
                    .text(promotedDraft.draftID),
                    .integer(promotedDraft.generation),
                    .text(request.entryID.description),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            try executePrepared(
                database,
                sql: """
                UPDATE protected_draft_state
                SET current_generation = NULL,
                    discard_floor = MAX(discard_floor, ?),
                    lifecycle_state = 1,
                    updated_at_ms = MAX(updated_at_ms, ?)
                WHERE namespace_id = ? AND draft_id = ?
                """,
                bindings: [
                    .integer(promotedDraft.generation),
                    .integer(mutation.createdAtMilliseconds),
                    .text(request.namespaceID),
                    .text(promotedDraft.draftID),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
        for portableMediaID in purgedPortableMediaIDs.sorted() {
            guard try !liveManagedHeadReferencesPortableMediaID(
                portableMediaID,
                excludingEntryID: request.entryID.description,
                namespaceID: request.namespaceID,
                database: database
            ) else { continue }
            try executePrepared(
                database,
                sql: """
                DELETE FROM device_media_bindings
                WHERE namespace_id = ? AND portable_media_id = ?
                """,
                bindings: [
                    .text(request.namespaceID),
                    .text(portableMediaID.rawValue),
                ]
            )
        }
        try executePrepared(
            database,
            sql: "DELETE FROM conflicts WHERE namespace_id = ? AND entry_id = ?",
            bindings: [
                .text(request.namespaceID),
                .text(request.entryID.description),
            ]
        )
        try redactReadableTextInboundCachesForPermanentPurge(
            namespaceID: request.namespaceID,
            entryID: request.entryID.description,
            purgeID: purgeID,
            redactedAtMilliseconds: mutation.createdAtMilliseconds,
            database: database
        )
        try quarantineStagedReadableTextInboundForPermanentPurge(
            namespaceID: request.namespaceID,
            entryID: request.entryID.description,
            purgeID: purgeID,
            database: database
        )
    }

    private func backfillPreviouslyQuarantinedReadableTextInbound(
        namespaceID: String,
        entryID: String,
        purgeID: String,
        database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT DISTINCT q.component_kind, q.component_digest,
                            q.opaque_record_name_digest, q.operation_id,
                            q.event_hash, q.transport_entry_set_digest,
                            q.receive_generation, q.quarantined_at_ms
            FROM readable_text_inbound_quarantine q
            JOIN readable_text_inbound_transport_entry_membership m
              ON m.namespace_id = q.namespace_id
             AND m.transport_entry_set_digest =
                    q.transport_entry_set_digest
            WHERE q.namespace_id = ? AND m.entry_id = ?
            ORDER BY q.component_kind, q.component_digest,
                     q.receive_generation
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        var rows:
            [ManagedReadableTextInboundQuarantineProvenance] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            rows.append(
                ManagedReadableTextInboundQuarantineProvenance(
                    componentKind: try columnText(statement, at: 0),
                    componentDigest: try columnText(statement, at: 1),
                    opaqueRecordNameDigest:
                        try columnText(statement, at: 2),
                    operationID: try columnText(statement, at: 3),
                    eventHash: columnOptionalText(statement, at: 4),
                    transportEntrySetDigest:
                        try columnText(statement, at: 5),
                    receiveGeneration:
                        sqlite3_column_int64(statement, 6),
                    quarantinedAtMilliseconds:
                        sqlite3_column_int64(statement, 7)
                )
            )
        }
        for row in rows {
            let identity =
                ManagedReadableTextInboundComponentIdentity(
                    componentKind: row.componentKind,
                    componentDigest: row.componentDigest,
                    opaqueRecordNameDigest:
                        row.opaqueRecordNameDigest,
                    operationID: row.operationID,
                    transportEntrySetDigest:
                        row.transportEntrySetDigest
                )
            let identityAudit =
                try readableTextInboundComponentIdentityAudit(
                    identity,
                    namespaceID: namespaceID,
                    database: database
                )
            let evidence = try readableTextInboundQuarantineEvidence(
                namespaceID: namespaceID,
                componentKind: row.componentKind,
                componentDigest: row.componentDigest,
                opaqueRecordNameDigest: row.opaqueRecordNameDigest,
                operationID: row.operationID,
                entryID: entryID,
                eventHash: row.eventHash,
                transportEntrySetDigest: row.transportEntrySetDigest,
                purgeID: purgeID,
                firstReceiveGeneration:
                    identityAudit.firstReceiveGeneration,
                firstReceivedAtMilliseconds:
                    identityAudit.firstReceivedAtMilliseconds,
                receiveGeneration: row.receiveGeneration,
                quarantinedAtMilliseconds:
                    row.quarantinedAtMilliseconds
            )
            try executePrepared(
                database,
                sql: """
                INSERT INTO readable_text_inbound_quarantine (
                    namespace_id, component_kind, component_digest,
                    opaque_record_name_digest, operation_id, entry_id,
                    event_hash, transport_entry_set_digest, purge_id,
                    canonical_evidence, receive_generation,
                    quarantined_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(
                    namespace_id, component_kind, component_digest,
                    entry_id, purge_id, receive_generation
                ) DO NOTHING
                """,
                bindings: [
                    .text(namespaceID), .text(row.componentKind),
                    .text(row.componentDigest),
                    .text(row.opaqueRecordNameDigest),
                    .text(row.operationID), .text(entryID),
                    row.eventHash.map(SQLiteBinding.text) ?? .null,
                    .text(row.transportEntrySetDigest), .text(purgeID),
                    .blob(evidence), .integer(row.receiveGeneration),
                    .integer(row.quarantinedAtMilliseconds),
                ]
            )
            if sqlite3_changes(database) == 0 {
                guard try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*)
                    FROM readable_text_inbound_quarantine
                    WHERE namespace_id = ? AND component_kind = ?
                      AND component_digest = ?
                      AND opaque_record_name_digest = ?
                      AND operation_id = ? AND entry_id = ?
                      AND event_hash IS ?
                      AND transport_entry_set_digest = ?
                      AND purge_id = ? AND canonical_evidence = ?
                      AND receive_generation = ?
                      AND quarantined_at_ms = ?
                    """,
                    bindings: [
                        .text(namespaceID), .text(row.componentKind),
                        .text(row.componentDigest),
                        .text(row.opaqueRecordNameDigest),
                        .text(row.operationID), .text(entryID),
                        row.eventHash.map(SQLiteBinding.text) ?? .null,
                        .text(row.transportEntrySetDigest),
                        .text(purgeID), .blob(evidence),
                        .integer(row.receiveGeneration),
                        .integer(row.quarantinedAtMilliseconds),
                    ]
                ) == 1 else {
                    throw JournalManagedReadableTextInboundError
                        .storeConflict
                }
            }
            try insertPurgeReachability(
                namespaceID: namespaceID,
                entryID: entryID,
                purgeID: purgeID,
                copyKind: 4,
                copyDigest: row.componentDigest,
                componentKind: row.componentKind,
                observedAtMilliseconds:
                    row.quarantinedAtMilliseconds,
                database: database
            )
            if let eventHash = row.eventHash {
                try insertPurgeReachability(
                    namespaceID: namespaceID,
                    entryID: entryID,
                    purgeID: purgeID,
                    copyKind: 4,
                    copyDigest: eventHash,
                    observedAtMilliseconds:
                        row.quarantinedAtMilliseconds,
                    database: database
                )
            }
        }
    }

    private func quarantineStagedReadableTextInboundForPermanentPurge(
        namespaceID: String,
        entryID: String,
        purgeID: String,
        database: OpaquePointer
    ) throws {
        try backfillPreviouslyQuarantinedReadableTextInbound(
            namespaceID: namespaceID,
            entryID: entryID,
            purgeID: purgeID,
            database: database
        )
        let rows = try readableTextInboundComponents(
            database,
            namespaceID: namespaceID
        )
        var operationIDs = Set<String>()
        for row in rows where row.disposition == 0 {
            let component = JournalManagedReadableTextInboundComponent(
                namespaceID: namespaceID,
                component: row.component,
                opaqueRecordName: row.opaqueRecordName,
                canonicalPayload: row.canonicalPayload,
                receiveGeneration: row.receiveGeneration,
                receivedAtMilliseconds: row.receivedAtMilliseconds
            )
            let metadata = try validateReadableTextInboundPayload(component)
            let owned = Set(
                metadata.operationEntryIDs
                    + [metadata.entryID].compactMap { $0 }
            )
            if owned.contains(entryID) {
                operationIDs.insert(metadata.operationID)
            }
        }
        for operationID in operationIDs.sorted() {
            try quarantineAlreadyStagedReadableTextInboundOperation(
                operationID: operationID,
                fences: [
                    ManagedReadableTextInboundQuarantineFence(
                        entryID: entryID,
                        purgeID: purgeID
                    )
                ],
                namespaceID: namespaceID,
                database: database
            )
        }
    }

    private func redactReadableTextInboundCachesForPermanentPurge(
        namespaceID: String,
        entryID: String,
        purgeID: String,
        redactedAtMilliseconds: Int64,
        database: OpaquePointer
    ) throws {
        try recordReadableTextInboundRedactionsForPermanentPurge(
            namespaceID: namespaceID,
            entryID: entryID,
            purgeID: purgeID,
            redactedAtMilliseconds: redactedAtMilliseconds,
            database: database
        )
        let rows = try readableTextInboundComponents(
            database,
            namespaceID: namespaceID
        )
        let byID = Dictionary(
            uniqueKeysWithValues: rows.map { ($0.component, $0) }
        )
        let statement = try prepare(
            database,
            sql: """
            SELECT i.operation_id, i.root_component_digest,
                   i.canonical_publication_receipt,
                   EXISTS (
                       SELECT 1 FROM operation_members m
                       WHERE m.namespace_id = i.namespace_id
                         AND m.operation_id = i.operation_id
                         AND m.entry_id = ?
                   )
            FROM readable_text_inbound_materialization i
            WHERE i.namespace_id = ? AND i.receipt_state = 0
            ORDER BY i.operation_id
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(entryID, to: statement, at: 1)
        try bind(namespaceID, to: statement, at: 2)
        var closures:
            [String: (receipt: Data, components: Set<SyncComponentID>)] = [:]
        var impactedOperationIDs = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let operationID = try columnText(statement, at: 0)
            let rootID: SyncComponentID
            do {
                rootID = try SyncComponentID(
                    kind: .operationRoot,
                    logicalDigest: try columnText(statement, at: 1)
                )
            } catch {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            guard let root = byID[rootID],
                  let closure = try JournalManagedReadableTextInboundAssembler
                    .assemble(
                        root: root,
                        namespaceID: namespaceID,
                        components: byID
                    ),
                  closure.operationID.uuidString.lowercased() == operationID
            else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            let receipt = columnData(statement, at: 2)
            let decoded = try decodeReadableTextInboundPublicationReceipt(
                receipt
            )
            guard decoded.namespaceID == namespaceID,
                  decoded.operationID == operationID,
                  decoded.rootComponentDigest == rootID.logicalDigest else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            closures[operationID] = (receipt, closure.componentIDs)
            if sqlite3_column_int64(statement, 3) == 1 {
                impactedOperationIDs.insert(operationID)
            }
        }
        var candidateComponents = Set<SyncComponentID>()
        var grew = true
        while grew {
            grew = false
            candidateComponents = impactedOperationIDs.reduce(into: []) {
                result, operationID in
                result.formUnion(closures[operationID]?.components ?? [])
            }
            for (operationID, closure) in closures
                where !impactedOperationIDs.contains(operationID)
                    && !closure.components.isDisjoint(
                        with: candidateComponents
                    ) {
                impactedOperationIDs.insert(operationID)
                grew = true
            }
        }
        guard !impactedOperationIDs.isEmpty else { return }

        for operationID in impactedOperationIDs.sorted() {
            try executePrepared(
                database,
                sql: """
                UPDATE readable_text_inbound_materialization
                SET receipt_state = 1, purge_id = ?, redacted_at_ms = ?
                WHERE namespace_id = ? AND operation_id = ?
                  AND receipt_state = 0
                  AND purge_id IS NULL AND redacted_at_ms IS NULL
                """,
                bindings: [
                    .text(purgeID), .integer(redactedAtMilliseconds),
                    .text(namespaceID), .text(operationID),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
        candidateComponents = impactedOperationIDs.reduce(into: []) {
            result, operationID in
            result.formUnion(closures[operationID]?.components ?? [])
        }
        for component in candidateComponents.sorted() {
            try insertPurgeReachability(
                namespaceID: namespaceID,
                entryID: entryID,
                purgeID: purgeID,
                copyKind: 4,
                copyDigest: component.logicalDigest,
                componentKind: component.kind.rawValue,
                observedAtMilliseconds: redactedAtMilliseconds,
                database: database
            )
            try executePrepared(
                database,
                sql: """
                DELETE FROM readable_text_inbound_component
                WHERE namespace_id = ? AND component_kind = ?
                  AND component_digest = ?
                """,
                bindings: [
                    .text(namespaceID),
                    .text(component.kind.rawValue),
                    .text(component.logicalDigest),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
    }

    private func recordReadableTextInboundRedactionsForPermanentPurge(
        namespaceID: String,
        entryID: String,
        purgeID: String,
        redactedAtMilliseconds: Int64,
        database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT operation_id, root_component_digest,
                   canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE namespace_id = ?
            ORDER BY operation_id
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let operationID = try columnText(statement, at: 0)
            let rootComponentDigest = try columnText(statement, at: 1)
            let publicationReceipt = columnData(statement, at: 2)
            let publication =
                try decodeReadableTextInboundPublicationReceipt(
                    publicationReceipt
                )
            guard publication.namespaceID == namespaceID,
                  publication.operationID == operationID,
                  publication.rootComponentDigest
                    == rootComponentDigest else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            let redactedEvents = publication.closureEvents.filter {
                $0.entryID == entryID
            }
            guard !redactedEvents.isEmpty else { continue }
            for component in publication.components {
                try insertPurgeReachability(
                    namespaceID: namespaceID,
                    entryID: entryID,
                    purgeID: purgeID,
                    copyKind: 4,
                    copyDigest: component.digest,
                    componentKind: component.kind,
                    observedAtMilliseconds: redactedAtMilliseconds,
                    database: database
                )
            }
            for event in redactedEvents {
                let manifestStatement = try prepare(
                    database,
                    sql: """
                    SELECT manifest_digest, created_at_ms
                    FROM redaction_manifests
                    WHERE namespace_id = ? AND entry_id = ?
                      AND original_event_hash = ? AND purge_id = ?
                    """
                )
                try bind(namespaceID, to: manifestStatement, at: 1)
                try bind(entryID, to: manifestStatement, at: 2)
                try bind(event.eventHash, to: manifestStatement, at: 3)
                try bind(purgeID, to: manifestStatement, at: 4)
                let manifestResult = sqlite3_step(manifestStatement)
                if manifestResult == SQLITE_DONE {
                    sqlite3_finalize(manifestStatement)
                    continue
                }
                guard manifestResult == SQLITE_ROW else {
                    sqlite3_finalize(manifestStatement)
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
                let manifestDigest = try columnText(
                    manifestStatement,
                    at: 0
                )
                guard sqlite3_column_int64(manifestStatement, 1)
                        == redactedAtMilliseconds,
                      sqlite3_step(manifestStatement) == SQLITE_DONE else {
                    sqlite3_finalize(manifestStatement)
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
                sqlite3_finalize(manifestStatement)
                let payload =
                    ManagedReadableTextInboundRedactionReceiptPayload(
                        schemaVersion: 1,
                        namespaceID: namespaceID,
                        operationID: operationID,
                        rootComponentDigest: rootComponentDigest,
                        entryID: entryID,
                        eventOperationID: event.operationID,
                        eventHash: event.eventHash,
                        purgeID: purgeID,
                        publicationReceiptDigest: legacyDigest(
                            domain:
                                "LocalJournal.ManagedReadableTextInboundPublicationReceiptBytes.v1",
                            data: publicationReceipt
                        ),
                        canonicalEventDigest:
                            event.canonicalEventDigest,
                        parentVectorDigest: event.parentVectorDigest,
                        redactionManifestDigest: manifestDigest
                    )
                let payloadData = try canonicalDraftPromotionJSON(payload)
                let canonicalReceipt = try canonicalDraftPromotionJSON(
                    ManagedReadableTextInboundRedactionReceipt(
                        payload: payload,
                        receiptDigest: legacyDigest(
                            domain:
                                "LocalJournal.ManagedReadableTextInboundRedactionReceipt.v1",
                            data: payloadData
                        )
                    )
                )
                try executePrepared(
                    database,
                    sql: """
                    INSERT INTO readable_text_inbound_redaction_receipt (
                        namespace_id, operation_id, entry_id, event_hash,
                        purge_id, canonical_redaction_receipt, redacted_at_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(
                        namespace_id, operation_id, entry_id,
                        event_hash, purge_id
                    ) DO NOTHING
                    """,
                    bindings: [
                        .text(namespaceID), .text(operationID),
                        .text(entryID), .text(event.eventHash),
                        .text(purgeID), .blob(canonicalReceipt),
                        .integer(redactedAtMilliseconds),
                    ]
                )
                if sqlite3_changes(database) == 0 {
                    guard try scalar(
                        database,
                        sql: """
                        SELECT COUNT(*)
                        FROM readable_text_inbound_redaction_receipt
                        WHERE namespace_id = ? AND operation_id = ?
                          AND entry_id = ? AND event_hash = ?
                          AND purge_id = ?
                          AND canonical_redaction_receipt = ?
                          AND redacted_at_ms = ?
                        """,
                        bindings: [
                            .text(namespaceID), .text(operationID),
                            .text(entryID), .text(event.eventHash),
                            .text(purgeID), .blob(canonicalReceipt),
                            .integer(redactedAtMilliseconds),
                        ]
                    ) == 1 else {
                        throw JournalManagedStoreError
                            .operationEvidenceMismatch
                    }
                }
            }
        }
    }

    private func liveManagedHeadReferencesPortableMediaID(
        _ portableMediaID: JournalPortableMediaID,
        excludingEntryID: String?,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> Bool {
        let exclusion = excludingEntryID == nil ? "" : "AND h.entry_id != ?"
        let statement = try prepare(
            database,
            sql: """
            SELECT e.canonical_event
            FROM entry_head_candidates h
            JOIN event_nodes e
              ON e.namespace_id = h.namespace_id
             AND e.entry_id = h.entry_id
             AND e.event_hash = h.event_hash
            WHERE h.namespace_id = ? \(exclusion)
              AND e.node_kind = 0 AND e.canonical_event IS NOT NULL
            ORDER BY h.entry_id, h.event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        if let excludingEntryID {
            try bind(excludingEntryID, to: statement, at: 2)
        }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return false }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let event: JournalManagedEventV1
            do {
                event = try JournalManagedEventV1.decodeCanonicalJSONData(
                    columnData(statement, at: 0)
                )
            } catch {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            if case .snapshot(let snapshot) = event.payload,
               snapshot.portableMediaReferences.contains(where: {
                   $0.portableMediaID == portableMediaID
               }) {
                return true
            }
        }
    }

    private func rebuildRedactedOperationManifest(
        namespaceID: String,
        operationID: String,
        database: OpaquePointer
    ) throws {
        let expectedCount = try scalar(
            database,
            sql: """
            SELECT expected_member_count FROM operations
            WHERE namespace_id = ? AND operation_id = ?
            """,
            bindings: [.text(namespaceID), .text(operationID)]
        )
        guard expectedCount > 0 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let statement = try prepare(
            database,
            sql: """
            SELECT m.entry_id, e.node_kind,
                   e.canonical_event, e.canonical_stub, m.ordinal
            FROM operation_members m
            JOIN event_nodes e
              ON e.namespace_id = m.namespace_id
             AND e.entry_id = m.entry_id
             AND e.event_hash = m.event_hash
             AND e.operation_id = m.operation_id
            WHERE m.namespace_id = ? AND m.operation_id = ?
            ORDER BY m.ordinal
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID, to: statement, at: 2)
        var manifest = Data("LocalJournal.ManagedOperationManifest.v1".utf8)
        manifest.append(0)
        var memberCount = 0
        var expectedOrdinal: Int64 = 0
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  sqlite3_column_int64(statement, 4)
                    == expectedOrdinal else {
                if result != SQLITE_ROW {
                    throw sqliteError(
                        result,
                        diagnostic: .executeStatement
                    )
                }
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            let entryID = try columnText(statement, at: 0)
            let nodeKind = sqlite3_column_int64(statement, 1)
            let evidence: Data
            if nodeKind == 0,
               sqlite3_column_type(statement, 2) != SQLITE_NULL {
                evidence = columnData(statement, at: 2)
            } else if nodeKind == 1,
                      sqlite3_column_type(statement, 3) != SQLITE_NULL {
                evidence = columnData(statement, at: 3)
            } else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            appendManagedOperationManifestValue(Data(entryID.utf8), to: &manifest)
            appendManagedOperationManifestValue(evidence, to: &manifest)
            memberCount += 1
            expectedOrdinal += 1
        }
        guard memberCount == expectedCount,
              expectedOrdinal == Int64(expectedCount) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        try executePrepared(
            database,
            sql: """
            UPDATE operations SET canonical_manifest = ?
            WHERE namespace_id = ? AND operation_id = ?
            """,
            bindings: [
                .blob(manifest), .text(namespaceID), .text(operationID),
            ]
        )
        guard sqlite3_changes(database) == 1 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
    }

    private func appendManagedOperationManifestValue(
        _ value: Data,
        to manifest: inout Data
    ) {
        var count = UInt64(value.count).bigEndian
        withUnsafeBytes(of: &count) { manifest.append(contentsOf: $0) }
        manifest.append(value)
    }

    private func registerDelayedPurgeQuarantineIfNeeded(
        _ mutation: JournalManagedStoreMutation
    ) throws -> Bool {
        let database = try requireDatabase()
        var registrations: [(entryID: String, purgeID: String, digest: String)] = []
        for member in mutation.members {
            let statement = try prepare(
                database,
                sql: """
                SELECT purge_id FROM purge_fences
                WHERE namespace_id = ? AND entry_id = ?
                """
            )
            defer { sqlite3_finalize(statement) }
            try bind(mutation.namespaceID, to: statement, at: 1)
            try bind(member.entryID, to: statement, at: 2)
            if sqlite3_step(statement) == SQLITE_ROW {
                registrations.append(
                    (
                        member.entryID,
                        try columnText(statement, at: 0),
                        member.eventHash
                    )
                )
            }
        }
        guard !registrations.isEmpty else { return false }
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            for registration in registrations {
                try insertPurgeReachability(
                    namespaceID: mutation.namespaceID,
                    entryID: registration.entryID,
                    purgeID: registration.purgeID,
                    copyKind: 2,
                    copyDigest: registration.digest,
                    observedAtMilliseconds: mutation.createdAtMilliseconds,
                    database: database
                )
            }
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
        } catch let transactionError {
            try? JournalManagedStoreSchema.execute(
                database,
                "ROLLBACK",
                diagnostic: .rollbackTransaction
            )
            throw transactionError
        }
        return true
    }

    private func insertPurgeReachability(
        namespaceID: String,
        entryID: String,
        purgeID: String,
        copyKind: Int64,
        copyDigest: String,
        componentKind: String? = nil,
        observedAtMilliseconds: Int64,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO purge_reachability (
                namespace_id, entry_id, purge_id, copy_kind,
                copy_digest, disposition, observed_at_ms, component_kind
            ) VALUES (?, ?, ?, ?, ?, 0, ?, ?)
            ON CONFLICT(namespace_id, entry_id, purge_id, copy_kind, copy_digest)
            DO UPDATE SET observed_at_ms =
                MAX(observed_at_ms, excluded.observed_at_ms)
            WHERE component_kind IS excluded.component_kind
            """,
            bindings: [
                .text(namespaceID),
                .text(entryID),
                .text(purgeID),
                .integer(copyKind),
                .text(copyDigest),
                .integer(observedAtMilliseconds),
                componentKind.map(SQLiteBinding.text) ?? .null,
            ]
        )
        guard try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM purge_reachability
            WHERE namespace_id = ? AND entry_id = ? AND purge_id = ?
              AND copy_kind = ? AND copy_digest = ?
              AND component_kind IS ? AND disposition = 0
              AND observed_at_ms >= ?
            """,
            bindings: [
                .text(namespaceID), .text(entryID), .text(purgeID),
                .integer(copyKind), .text(copyDigest),
                componentKind.map(SQLiteBinding.text) ?? .null,
                .integer(observedAtMilliseconds),
            ]
        ) == 1 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
    }

    public func applyLegacyImportBatch(
        _ batch: JournalManagedLegacyImportBatch,
        failurePoint: JournalManagedLegacyImportTransactionPoint? = nil,
        searchFailurePoint: JournalManagedLegacyImportSearchPoint? = nil
    ) throws -> JournalManagedLegacyImportOutcome {
        let database = try requireDatabase()
        let prepared = try prepareLegacyImportBatch(batch, database: database)
        if let existing = try legacyImportLedger(
            migrationEpochDigest: batch.migrationEpochDigest
        ) {
            try validateLegacyCommittedIdentity(
                batch,
                ledger: existing,
                database: database
            )
            if existing == batch.result.ledger {
                try validateLegacyImportFixedPoint(
                    ledger: existing,
                    migrationEpochDigest: batch.migrationEpochDigest,
                    database: database
                )
                try validateLegacySupplementalFixedPoint(
                    batch,
                    database: database
                )
                if searchFailurePoint == .afterCanonicalCommitBeforeSearch {
                    return .alreadyCommitted(searchIndexed: false)
                }
                let indexed = try rebuildLegacyImportSearchIndex(
                    database: database,
                    failurePoint: searchFailurePoint
                )
                return .alreadyCommitted(searchIndexed: indexed)
            }
            if legacyLedger(batch.result.ledger, isExactPrefixFor: existing) {
                try validateLegacyImportFixedPoint(
                    ledger: existing,
                    migrationEpochDigest: batch.migrationEpochDigest,
                    database: database
                )
                try validateLegacySupplementalFixedPoint(
                    batch,
                    database: database
                )
                if searchFailurePoint == .afterCanonicalCommitBeforeSearch {
                    return .alreadyCommitted(searchIndexed: false)
                }
                let indexed = try rebuildLegacyImportSearchIndex(
                    database: database,
                    failurePoint: searchFailurePoint
                )
                return .alreadyCommitted(searchIndexed: indexed)
            }
            guard legacyLedger(existing, isExactPrefixFor: batch.result.ledger),
                  existing.nextCursor == prepared.startCursor else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        } else {
            guard prepared.startCursor == 0 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }

        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            try bindLegacySourceIdentity(batch, database: database)
            for item in prepared.items {
                try insertLegacyImportEvent(item, batch: batch, database: database)
            }
            try injectLegacy(.afterEvents, requested: failurePoint)

            for binding in batch.deviceMediaBindings {
                try insertLegacyDeviceMediaBinding(binding, database: database)
            }
            try injectLegacy(.afterDeviceBindings, requested: failurePoint)

            for draft in batch.draftGenerations {
                try insertLegacyDraftGeneration(
                    draft,
                    batch: batch,
                    database: database
                )
            }
            try injectLegacy(.afterDrafts, requested: failurePoint)

            for item in prepared.items {
                try insertLegacyImportArtifact(item, batch: batch, database: database)
            }
            try injectLegacy(.afterArtifactMappings, requested: failurePoint)

            for entryID in Set(prepared.items.compactMap(\.visibleEntryID)) {
                try rebuildLegacyProjection(
                    entryID: entryID,
                    generation: Int64(batch.result.ledger.nextCursor),
                    database: database
                )
            }
            if batch.result.ledger.isComplete {
                try rebuildLegacyPurgeFences(
                    observedAtMilliseconds: batch.observedAtMilliseconds,
                    database: database
                )
            }
            try upsertLegacyImportLedger(batch, database: database)
            try markLegacySearchPending(
                sourceGeneration: Int64(batch.result.ledger.nextCursor),
                observedAtMilliseconds: batch.observedAtMilliseconds,
                database: database
            )
            try injectLegacy(.afterLedger, requested: failurePoint)
            try injectLegacy(.beforeCommit, requested: failurePoint)
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }

        guard searchFailurePoint != .afterCanonicalCommitBeforeSearch else {
            return .committed(searchIndexed: false)
        }
        let indexed = try rebuildLegacyImportSearchIndex(
            database: database,
            failurePoint: searchFailurePoint
        )
        return .committed(searchIndexed: indexed)
    }

    public func legacyImportLedger(
        migrationEpochDigest: String
    ) throws -> JournalLegacyShadowImportLedger? {
        guard Self.isCanonicalDigest(migrationEpochDigest) else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        let statement = try prepare(
            database,
            sql: """
            SELECT cursor
            FROM migration_ledger
            WHERE namespace_id = ? AND migration_epoch = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(try scopeNamespace(database), to: statement, at: 1)
        try bind(migrationEpochDigest, to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW,
              sqlite3_column_type(statement, 0) != SQLITE_NULL else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return try JournalLegacyShadowImportLedger.decodeCanonicalJSONData(
            columnData(statement, at: 0)
        )
    }

    @discardableResult
    public func resumeLegacyImportSearchIndex() throws -> Bool {
        try rebuildLegacyImportSearchIndex(
            database: requireDatabase(),
            failurePoint: nil
        )
    }

    /// Resumes the derived managed FTS index from the current projection
    /// generation. Canonical events and projections are never rewritten.
    @discardableResult
    public func resumeManagedSearchIndex() throws -> Bool {
        try rebuildLegacyImportSearchIndex(
            database: requireDatabase(),
            failurePoint: nil
        )
    }

    /// Discards only the derived FTS representation and rebuilds it from the
    /// canonical projection table. Recovery backup validation decides whether
    /// this repair is needed before opening the restored store.
    @discardableResult
    func recoverDerivedManagedSearchIndex() throws -> Bool {
        let database = try requireDatabase()
        let namespaceID = try scopeNamespace(database)
        let sourceGeneration = try scalar(
            database,
            sql: """
            SELECT COALESCE(MAX(projection_generation), 0)
            FROM entry_projection
            WHERE namespace_id = ?
            """,
            bindings: [.text(namespaceID)]
        )
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            try executePrepared(
                database,
                sql: "DELETE FROM managed_entry_fts WHERE namespace_id = ?",
                bindings: [.text(namespaceID)]
            )
            try executePrepared(
                database,
                sql: """
                INSERT INTO search_index_state (
                    namespace_id, source_projection_generation,
                    indexed_projection_generation, rebuild_generation,
                    state, cursor_entry_id, updated_at_ms
                ) VALUES (?, ?, 0, 0, 0, NULL, 0)
                ON CONFLICT(namespace_id) DO UPDATE SET
                    source_projection_generation = excluded.source_projection_generation,
                    indexed_projection_generation = 0,
                    state = 0,
                    cursor_entry_id = NULL
                """,
                bindings: [.text(namespaceID), .integer(Int64(sourceGeneration))]
            )
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
        return try rebuildLegacyImportSearchIndex(
            database: database,
            failurePoint: nil
        )
    }

    /// Searches only rows whose derived generation still matches the current
    /// active, non-conflict projection. A stale FTS row therefore cannot leak
    /// a trashed or conflicted entry while a rebuild is pending.
    public func searchManagedProjections(
        _ query: String,
        limit: Int
    ) throws -> [JournalManagedProjectionSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0, limit <= 1_000 else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        let literalQuery = "\"\(trimmed.replacingOccurrences(of: "\"", with: "\"\""))\""
        let statement = try prepare(
            database,
            sql: """
            SELECT p.entry_id, p.selected_event_hash,
                   p.complete_head_set_digest, p.title,
                   p.created_at_ms, p.created_at_provenance,
                   p.updated_at_ms, p.is_starred, p.lifecycle_state,
                   p.conflict_state, p.projection_generation
            FROM managed_entry_fts
            JOIN entry_projection p
              ON p.namespace_id = managed_entry_fts.namespace_id
             AND p.entry_id = managed_entry_fts.entry_id
             AND p.projection_generation = managed_entry_fts.projection_generation
            WHERE managed_entry_fts.namespace_id = ?
              AND managed_entry_fts MATCH ?
              AND p.lifecycle_state = 0
              AND p.conflict_state = 0
            ORDER BY p.updated_at_ms DESC, p.entry_id ASC
            LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(
            [.text(namespaceID), .text(literalQuery), .integer(Int64(limit))],
            to: statement
        )
        var results: [JournalManagedProjectionSummary] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw sqliteError(step, diagnostic: .executeStatement)
            }
            results.append(
                JournalManagedProjectionSummary(
                    entryID: try columnText(statement, at: 0),
                    selectedEventHash: columnOptionalText(statement, at: 1),
                    completeHeadSetDigest: try columnText(statement, at: 2),
                    title: try columnText(statement, at: 3),
                    createdAtMilliseconds: columnOptionalInteger(statement, at: 4),
                    createdAtProvenance: try provenance(
                        code: sqlite3_column_int64(statement, 5)
                    ),
                    updatedAtMilliseconds: sqlite3_column_int64(statement, 6),
                    isStarred: sqlite3_column_int64(statement, 7) == 1,
                    lifecycleState: Int(sqlite3_column_int64(statement, 8)),
                    conflictState: Int(sqlite3_column_int64(statement, 9)),
                    projectionGeneration: sqlite3_column_int64(statement, 10)
                )
            )
        }
        return results
    }

    private func validateCanonicalManagedMutation(
        _ mutation: JournalManagedStoreMutation
    ) throws {
        let sortedEntryIDs = mutation.members.map(\.entryID).sorted()
        for member in mutation.members {
            let event = try JournalManagedEventV1.decodeCanonicalJSONData(
                member.canonicalEvent
            )
            guard event.journalNamespaceID == mutation.namespaceID,
                  event.entryID.description == member.entryID,
                  event.operationID.uuidString.lowercased() == mutation.operationID,
                  event.semanticCommandDigest == mutation.semanticDigest,
                  event.selfHash == member.eventHash,
                  event.parentEventHashes == member.parentHashes else {
                throw JournalManagedEventError.operationPayloadMismatch
            }
            if mutation.members.count == 1 {
                guard event.operationEntryIDs == nil else {
                    throw JournalManagedEventError.invalidOperationMembership
                }
            } else {
                guard event.operationEntryIDs?.map(\.description) == sortedEntryIDs else {
                    throw JournalManagedEventError.invalidOperationMembership
                }
            }
            switch event.payload {
            case .snapshot(let snapshot):
                guard member.title == snapshot.title,
                      member.body == snapshot.body,
                      member.createdAtMilliseconds == snapshot.createdAtMilliseconds,
                      member.createdAtProvenance == snapshot.createdAtProvenance,
                      member.updatedAtMilliseconds == snapshot.updatedAtMilliseconds,
                      member.isStarred == snapshot.isStarred,
                      member.lifecycleState == (snapshot.isTrashed ? 1 : 0) else {
                    throw JournalManagedEventError.operationPayloadMismatch
                }
            case .tombstone(let tombstone):
                let expectedLifecycle = tombstone.deletionSemantic == .trash ? 1 : 2
                guard member.title.isEmpty,
                      member.body.isEmpty,
                      member.createdAtMilliseconds == nil,
                      member.createdAtProvenance == .unknown,
                      member.lifecycleState == expectedLifecycle else {
                    throw JournalManagedEventError.operationPayloadMismatch
                }
            }
        }
    }

    public func projectionWindow(
        lifecycleState: Int? = nil,
        limit: Int,
        offset: Int = 0
    ) throws -> JournalManagedProjectionWindow {
        guard limit > 0, limit <= 1_000, offset >= 0 else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        let whereClause = lifecycleState == nil ? "" : "WHERE lifecycle_state = ?"
        let bindings: [SQLiteBinding] = lifecycleState.map {
            [.integer(Int64($0)), .integer(Int64(limit)), .integer(Int64(offset))]
        } ?? [.integer(Int64(limit)), .integer(Int64(offset))]
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, selected_event_hash, complete_head_set_digest,
                   title, created_at_ms, created_at_provenance,
                   updated_at_ms, is_starred, lifecycle_state,
                   conflict_state, projection_generation
            FROM entry_projection
            \(whereClause)
            ORDER BY updated_at_ms DESC, entry_id ASC
            LIMIT ? OFFSET ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(bindings, to: statement)

        var summaries: [JournalManagedProjectionSummary] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            summaries.append(
                JournalManagedProjectionSummary(
                    entryID: try columnText(statement, at: 0),
                    selectedEventHash: columnOptionalText(statement, at: 1),
                    completeHeadSetDigest: try columnText(statement, at: 2),
                    title: try columnText(statement, at: 3),
                    createdAtMilliseconds: columnOptionalInteger(statement, at: 4),
                    createdAtProvenance: try provenance(
                        code: sqlite3_column_int64(statement, 5)
                    ),
                    updatedAtMilliseconds: sqlite3_column_int64(statement, 6),
                    isStarred: sqlite3_column_int64(statement, 7) == 1,
                    lifecycleState: Int(sqlite3_column_int64(statement, 8)),
                    conflictState: Int(sqlite3_column_int64(statement, 9)),
                    projectionGeneration: sqlite3_column_int64(statement, 10)
                )
            )
        }

        let totalBindings: [SQLiteBinding] = lifecycleState.map {
            [.integer(Int64($0))]
        } ?? []
        let total = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM entry_projection \(whereClause)",
            bindings: totalBindings
        )
        return JournalManagedProjectionWindow(
            summaries: summaries,
            totalMatchingCount: total,
            bodyBytesLoaded: 0
        )
    }

    public func projectionSummary(
        entryID: String
    ) throws -> JournalManagedProjectionSummary? {
        let database = try requireDatabase()
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, selected_event_hash, complete_head_set_digest,
                   title, created_at_ms, created_at_provenance,
                   updated_at_ms, is_starred, lifecycle_state,
                   conflict_state, projection_generation
            FROM entry_projection
            WHERE namespace_id = ? AND entry_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return JournalManagedProjectionSummary(
            entryID: try columnText(statement, at: 0),
            selectedEventHash: columnOptionalText(statement, at: 1),
            completeHeadSetDigest: try columnText(statement, at: 2),
            title: try columnText(statement, at: 3),
            createdAtMilliseconds: columnOptionalInteger(statement, at: 4),
            createdAtProvenance: try provenance(
                code: sqlite3_column_int64(statement, 5)
            ),
            updatedAtMilliseconds: sqlite3_column_int64(statement, 6),
            isStarred: sqlite3_column_int64(statement, 7) == 1,
            lifecycleState: Int(sqlite3_column_int64(statement, 8)),
            conflictState: Int(sqlite3_column_int64(statement, 9)),
            projectionGeneration: sqlite3_column_int64(statement, 10)
        )
    }

    package func projectionBody(entryID: String) throws -> String? {
        let database = try requireDatabase()
        let statement = try prepare(
            database,
            sql: """
            SELECT body FROM entry_projection
            WHERE namespace_id = ? AND entry_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return try columnText(statement, at: 0)
    }

    public func canonicalManagedEvent(eventHash: String) throws -> JournalManagedEventV1? {
        let database = try requireDatabase()
        let statement = try prepare(
            database,
            sql: """
            SELECT namespace_id, entry_id, operation_id, canonical_event
            FROM event_nodes
            WHERE event_hash = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(eventHash, to: statement, at: 1)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        let storedNamespace = try columnText(statement, at: 0)
        let storedEntryID = try columnText(statement, at: 1)
        let storedOperationID = try columnText(statement, at: 2)
        let event = try JournalManagedEventV1.decodeCanonicalJSONData(
            columnData(statement, at: 3)
        )
        guard event.selfHash == eventHash,
              event.journalNamespaceID == storedNamespace,
              event.entryID.description == storedEntryID,
              event.operationID.uuidString.lowercased() == storedOperationID else {
            throw JournalManagedEventError.operationPayloadMismatch
        }
        return event
    }

    public func headEventHashes(entryID: String) throws -> [String] {
        let database = try requireDatabase()
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        let statement = try prepare(
            database,
            sql: """
            SELECT event_hash
            FROM entry_head_candidates
            WHERE namespace_id = ? AND entry_id = ?
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        var hashes: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            hashes.append(try columnText(statement, at: 0))
        }
        return hashes
    }

    package func protectedDeviceMediaPayloads(
        portableMediaIDs: [JournalPortableMediaID]
    ) throws -> [JournalPortableMediaID: Data] {
        let database = try requireDatabase()
        let namespaceID = try journalNamespaceID()
        var payloads: [JournalPortableMediaID: Data] = [:]
        for id in portableMediaIDs {
            let statement = try prepare(
                database,
                sql: """
                SELECT protected_local_payload
                FROM device_media_bindings
                WHERE namespace_id = ? AND portable_media_id = ?
                  AND binding_kind = 0
                """
            )
            defer { sqlite3_finalize(statement) }
            try bind(namespaceID, to: statement, at: 1)
            try bind(id.rawValue, to: statement, at: 2)
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { continue }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            payloads[id] = columnData(statement, at: 0)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
        return payloads
    }

    func nextPendingManagedExportWork() throws -> JournalManagedPendingExportWork? {
        let database = try requireDatabase()
        let namespaceID = try journalNamespaceID()
        let targetStatement = try prepare(
            database,
            sql: """
            SELECT export_target_digest
            FROM export_outbox
            WHERE namespace_id = ? AND state = 0
            ORDER BY created_at_ms, export_target_digest
            LIMIT 1
            """
        )
        defer { sqlite3_finalize(targetStatement) }
        try bind(namespaceID, to: targetStatement, at: 1)
        let targetResult = sqlite3_step(targetStatement)
        if targetResult == SQLITE_DONE { return nil }
        guard targetResult == SQLITE_ROW else {
            throw sqliteError(targetResult, diagnostic: .executeStatement)
        }
        let targetDigest = try columnText(targetStatement, at: 0)
        guard Self.isCanonicalDigest(targetDigest),
              sqlite3_step(targetStatement) == SQLITE_DONE else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let itemStatement = try prepare(
            database,
            sql: """
            SELECT entry_id, complete_head_set_digest
            FROM export_outbox
            WHERE namespace_id = ? AND export_target_digest = ?
              AND state = 0
            ORDER BY entry_id, complete_head_set_digest
            """
        )
        defer { sqlite3_finalize(itemStatement) }
        try bind(namespaceID, to: itemStatement, at: 1)
        try bind(targetDigest, to: itemStatement, at: 2)
        var items: [JournalManagedPendingExportItem] = []
        while true {
            let result = sqlite3_step(itemStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let entryID = try columnText(itemStatement, at: 0)
            let headSetDigest = try columnText(itemStatement, at: 1)
            guard !entryID.isEmpty,
                  Self.isCanonicalDigest(headSetDigest) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            items.append(
                JournalManagedPendingExportItem(
                    entryID: entryID,
                    completeHeadSetDigest: headSetDigest
                )
            )
        }
        guard !items.isEmpty else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return JournalManagedPendingExportWork(
            exportTargetDigest: targetDigest,
            items: items
        )
    }

    func completeManagedExport(
        exactHeads: [JournalManagedPendingExportItem],
        exportTargetDigest: String,
        exportDigest: String,
        exportedAtMilliseconds: Int64
    ) throws {
        guard !exactHeads.isEmpty,
              Set(exactHeads.map(\.entryID)).count == exactHeads.count,
              Self.isCanonicalDigest(exportTargetDigest),
              Self.isCanonicalDigest(exportDigest),
              exportedAtMilliseconds >= 0,
              exactHeads.allSatisfy({
                  !$0.entryID.isEmpty
                    && Self.isCanonicalDigest($0.completeHeadSetDigest)
              }) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let database = try requireDatabase()
        let namespaceID = try journalNamespaceID()
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            for head in exactHeads {
                try executePrepared(
                    database,
                    sql: """
                    INSERT INTO export_ledger (
                        namespace_id, entry_id, complete_head_set_digest,
                        export_target_digest, export_digest, export_state,
                        last_exported_at_ms
                    ) VALUES (?, ?, ?, ?, ?, 1, ?)
                    ON CONFLICT(namespace_id, entry_id, export_target_digest)
                    DO UPDATE SET
                        complete_head_set_digest = excluded.complete_head_set_digest,
                        export_digest = excluded.export_digest,
                        export_state = excluded.export_state,
                        last_exported_at_ms = excluded.last_exported_at_ms
                    """,
                    bindings: [
                        .text(namespaceID),
                        .text(head.entryID),
                        .text(head.completeHeadSetDigest),
                        .text(exportTargetDigest),
                        .text(exportDigest),
                        .integer(exportedAtMilliseconds),
                    ]
                )
                try executePrepared(
                    database,
                    sql: """
                    UPDATE export_outbox
                    SET state = 1, next_attempt_at_ms = NULL
                    WHERE namespace_id = ? AND entry_id = ?
                      AND complete_head_set_digest = ?
                      AND export_target_digest = ? AND state = 0
                    """,
                    bindings: [
                        .text(namespaceID),
                        .text(head.entryID),
                        .text(head.completeHeadSetDigest),
                        .text(exportTargetDigest),
                    ]
                )
                guard sqlite3_changes(database) == 1 else {
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
            }
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    public func storedOperationStatus(
        operationID: UUID
    ) throws -> JournalManagedStoredOperationStatus {
        let database = try requireDatabase()
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        let statement = try prepare(
            database,
            sql: """
            SELECT expected_member_count, completeness_state,
                   (SELECT COUNT(*) FROM operation_members m
                    WHERE m.namespace_id = o.namespace_id
                      AND m.operation_id = o.operation_id)
            FROM operations o
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID.uuidString.lowercased(), to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return .unknown }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        let expected = Int(sqlite3_column_int64(statement, 0))
        let complete = sqlite3_column_int64(statement, 1) == 1
        let actual = Int(sqlite3_column_int64(statement, 2))
        if complete, actual == expected {
            return .complete(expectedMembers: expected, actualMembers: actual)
        }
        return .incomplete(expectedMembers: expected, actualMembers: actual)
    }

    public func storedOperationSemanticDigest(
        operationID: UUID
    ) throws -> String? {
        let database = try requireDatabase()
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        let statement = try prepare(
            database,
            sql: """
            SELECT semantic_digest
            FROM operations
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID.uuidString.lowercased(), to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        let digest = try columnText(statement, at: 0)
        guard sqlite3_step(statement) == SQLITE_DONE,
              Self.isCanonicalDigest(digest) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return digest
    }

    public func storedOperationRevisions(
        operationID: UUID
    ) throws -> [ManagedHeadRevision] {
        let database = try requireDatabase()
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        let statement = try prepare(
            database,
            sql: """
            SELECT m.entry_id, m.event_hash, m.complete_head_set_digest
            FROM operation_members m
            JOIN operations o
              ON o.namespace_id = m.namespace_id
             AND o.operation_id = m.operation_id
            WHERE m.namespace_id = ? AND m.operation_id = ?
              AND o.completeness_state = 1
            ORDER BY m.entry_id
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID.uuidString.lowercased(), to: statement, at: 2)
        var revisions: [ManagedHeadRevision] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            revisions.append(
                try ManagedHeadRevision(
                    entryID: EntryID(try columnText(statement, at: 0)),
                    selectedHeadHash: try columnText(statement, at: 1),
                    completeHeadSetDigest: try columnText(statement, at: 2),
                    operationID: operationID
                )
            )
        }
        return revisions
    }

    /// Claims operation-level remote work. Every unacknowledged component for
    /// an operation shares one durable account/generation/attempt/token lease.
    public func claimDueRemoteChanges(
        accountScopeDigest: String,
        engineGeneration: Int64,
        nowMilliseconds: Int64,
        leaseDurationMilliseconds: Int64,
        maximumOperationCount: Int,
        failurePoint: JournalManagedRemoteDeliveryClaimTransactionPoint? = nil
    ) throws -> [JournalManagedPendingRemoteChange] {
        let database = try requireDatabase()
        guard let namespaceID,
              Self.isCanonicalDigest(accountScopeDigest),
              engineGeneration > 0,
              nowMilliseconds >= 0,
              leaseDurationMilliseconds > 0,
              leaseDurationMilliseconds <= Int64.max - nowMilliseconds,
              maximumOperationCount > 0,
              try scopeAccountScopeDigest(database) == accountScopeDigest else {
            throw JournalManagedStoreError.remoteDeliveryFenceMismatch
        }
        let expiresAtMilliseconds = nowMilliseconds + leaseDurationMilliseconds

        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            let candidateStatement = try prepare(
                database,
                sql: """
                SELECT s.change_id, s.operation_id, s.logical_kind,
                       s.logical_digest, s.state, s.attempt_count,
                       s.created_at_ms, o.semantic_digest
                FROM sync_outbox s
                JOIN operations o
                  ON o.namespace_id = s.namespace_id
                 AND o.operation_id = s.operation_id
                WHERE s.namespace_id = ?
                  AND NOT EXISTS (
                    SELECT 1
                    FROM remote_component_delivery terminal_delivery
                    JOIN remote_required_components terminal_requirement
                      ON terminal_requirement.namespace_id = terminal_delivery.namespace_id
                     AND terminal_requirement.owner_kind = terminal_delivery.owner_kind
                     AND terminal_requirement.owner_digest = terminal_delivery.owner_digest
                     AND terminal_requirement.component_digest = terminal_delivery.component_digest
                     AND terminal_requirement.record_type = terminal_delivery.record_type
                    WHERE terminal_requirement.namespace_id = s.namespace_id
                      AND terminal_requirement.operation_id = s.operation_id
                      AND terminal_delivery.state = 3
                  )
                  AND EXISTS (
                    SELECT 1
                    FROM remote_component_delivery due_delivery
                    JOIN remote_required_components due_requirement
                      ON due_requirement.namespace_id = due_delivery.namespace_id
                     AND due_requirement.owner_kind = due_delivery.owner_kind
                     AND due_requirement.owner_digest = due_delivery.owner_digest
                     AND due_requirement.component_digest = due_delivery.component_digest
                     AND due_requirement.record_type = due_delivery.record_type
                    LEFT JOIN remote_component_ack due_ack
                      ON due_ack.namespace_id = due_requirement.namespace_id
                     AND due_ack.owner_kind = due_requirement.owner_kind
                     AND due_ack.owner_digest = due_requirement.owner_digest
                     AND due_ack.logical_digest = due_requirement.component_digest
                     AND due_ack.record_type = due_requirement.record_type
                    WHERE due_requirement.namespace_id = s.namespace_id
                      AND due_requirement.operation_id = s.operation_id
                      AND due_ack.logical_digest IS NULL
                      AND due_delivery.cost_state = 1
                      AND (
                        (due_delivery.state = 0
                         AND COALESCE(due_delivery.next_attempt_at_ms, 0) <= ?)
                        OR
                        (due_delivery.state = 1
                         AND due_delivery.lease_expires_at_ms IS NOT NULL
                         AND due_delivery.lease_expires_at_ms <= ?)
                      )
                  )
                ORDER BY s.created_at_ms, s.change_id
                LIMIT ?
                """
            )
            try bind(
                [
                    .text(namespaceID),
                    .integer(nowMilliseconds),
                    .integer(nowMilliseconds),
                    .integer(Int64(maximumOperationCount)),
                ],
                to: candidateStatement
            )
            var candidates: [RemoteDeliveryCandidate] = []
            while true {
                let result = sqlite3_step(candidateStatement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else {
                    sqlite3_finalize(candidateStatement)
                    throw sqliteError(result, diagnostic: .executeStatement)
                }
                candidates.append(
                    RemoteDeliveryCandidate(
                        changeID: try columnText(candidateStatement, at: 0),
                        operationID: try columnText(candidateStatement, at: 1),
                        logicalKind: Int(sqlite3_column_int64(candidateStatement, 2)),
                        logicalDigest: try columnText(candidateStatement, at: 3),
                        state: sqlite3_column_int64(candidateStatement, 4),
                        attemptCount: sqlite3_column_int64(candidateStatement, 5),
                        createdAtMilliseconds: sqlite3_column_int64(candidateStatement, 6),
                        semanticDigest: try columnText(candidateStatement, at: 7)
                    )
                )
            }
            sqlite3_finalize(candidateStatement)

            var claimed: [JournalManagedPendingRemoteChange] = []
            for candidate in candidates {
                let requirementBindings: [SQLiteBinding] = [
                    .text(namespaceID),
                    .text(candidate.operationID),
                ]
                let requiredCount = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_required_components
                    WHERE namespace_id = ? AND operation_id = ?
                    """,
                    bindings: requirementBindings
                )
                let generationCount = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_required_components
                    WHERE namespace_id = ? AND operation_id = ?
                      AND engine_generation = ?
                    """,
                    bindings: requirementBindings + [.integer(engineGeneration)]
                )
                guard requiredCount > 0, generationCount == requiredCount else {
                    throw JournalManagedStoreError.remoteDeliveryFenceMismatch
                }
                let unknownCostCount = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*)
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    LEFT JOIN remote_component_ack a
                      ON a.namespace_id = r.namespace_id
                     AND a.owner_kind = r.owner_kind
                     AND a.owner_digest = r.owner_digest
                     AND a.logical_digest = r.component_digest
                     AND a.record_type = r.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                      AND d.cost_state = 0 AND d.state IN (0, 1)
                      AND a.logical_digest IS NULL
                    """,
                    bindings: requirementBindings
                )
                guard unknownCostCount == 0 else {
                    throw JournalManagedStoreError.remoteRequirementMismatch
                }

                let componentStatement = try prepare(
                    database,
                    sql: """
                    SELECT r.owner_kind, r.owner_digest, r.component_digest,
                           r.record_type, r.record_name, r.event_hash,
                           d.delivery_class, d.encoded_byte_count,
                           d.media_byte_count, d.state, d.claim_count,
                           d.retry_count
                    FROM remote_required_components r
                    JOIN cloud_record_map m
                      ON m.namespace_id = r.namespace_id
                     AND m.logical_digest = r.component_digest
                     AND m.record_type = r.record_type
                     AND m.record_name = r.record_name
                     AND m.engine_generation = r.engine_generation
                    LEFT JOIN remote_component_ack a
                      ON a.namespace_id = r.namespace_id
                     AND a.owner_kind = r.owner_kind
                     AND a.owner_digest = r.owner_digest
                     AND a.logical_digest = r.component_digest
                     AND a.record_type = r.record_type
                    JOIN remote_component_delivery d
                      ON d.namespace_id = r.namespace_id
                     AND d.owner_kind = r.owner_kind
                     AND d.owner_digest = r.owner_digest
                     AND d.component_digest = r.component_digest
                     AND d.record_type = r.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                      AND r.engine_generation = ?
                      AND d.cost_state = 1
                      AND a.logical_digest IS NULL
                      AND (
                        (d.state = 0 AND COALESCE(d.next_attempt_at_ms, 0) <= ?)
                        OR
                        (d.state = 1 AND d.lease_expires_at_ms IS NOT NULL
                                     AND d.lease_expires_at_ms <= ?)
                      )
                    ORDER BY r.component_digest, r.record_type,
                             r.owner_kind, r.owner_digest
                    """
                )
                try bind(namespaceID, to: componentStatement, at: 1)
                try bind(candidate.operationID, to: componentStatement, at: 2)
                try bind(engineGeneration, to: componentStatement, at: 3)
                try bind(nowMilliseconds, to: componentStatement, at: 4)
                try bind(nowMilliseconds, to: componentStatement, at: 5)
                var components: [RemoteDeliveryComponent] = []
                while true {
                    let result = sqlite3_step(componentStatement)
                    if result == SQLITE_DONE { break }
                    guard result == SQLITE_ROW,
                          let ownerKind = JournalManagedRemoteOwnerKind(
                            rawValue: Int(sqlite3_column_int64(componentStatement, 0))
                          ),
                          let deliveryClass = JournalManagedRemoteDeliveryClass(
                            rawValue: Int(sqlite3_column_int64(componentStatement, 6))
                          ) else {
                        sqlite3_finalize(componentStatement)
                        throw JournalManagedStoreError.remoteRequirementMismatch
                    }
                    components.append(
                        RemoteDeliveryComponent(
                            ownerKind: ownerKind,
                            ownerDigest: try columnText(componentStatement, at: 1),
                            logicalDigest: try columnText(componentStatement, at: 2),
                            recordType: try columnText(componentStatement, at: 3),
                            recordName: try columnText(componentStatement, at: 4),
                            eventHash: columnOptionalText(componentStatement, at: 5),
                            deliveryClass: deliveryClass,
                            encodedByteCount: sqlite3_column_int64(componentStatement, 7),
                            mediaByteCount: sqlite3_column_int64(componentStatement, 8),
                            priorState: sqlite3_column_int64(componentStatement, 9),
                            claimCount: sqlite3_column_int64(componentStatement, 10),
                            retryCount: sqlite3_column_int64(componentStatement, 11)
                        )
                    )
                }
                sqlite3_finalize(componentStatement)

                let acknowledgedCount = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*)
                    FROM remote_required_components r
                    JOIN remote_component_ack a
                      ON a.namespace_id = r.namespace_id
                     AND a.owner_kind = r.owner_kind
                     AND a.owner_digest = r.owner_digest
                     AND a.logical_digest = r.component_digest
                     AND a.record_type = r.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                    """,
                    bindings: requirementBindings
                )
                guard acknowledgedCount <= requiredCount,
                      components.count <= requiredCount - acknowledgedCount else {
                    throw JournalManagedStoreError.remoteRequirementMismatch
                }

                if components.isEmpty {
                    _ = try reconcileRemoteOutboxAggregate(
                        operationID: candidate.operationID,
                        observedAtMilliseconds: nowMilliseconds,
                        database: database
                    )
                    continue
                }

                guard candidate.attemptCount >= 0,
                      candidate.attemptCount < Int64(UInt32.max),
                      Self.isCanonicalDigest(candidate.semanticDigest) else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
                let nextAttempt = candidate.attemptCount + 1
                let token = UUID().uuidString.lowercased()
                for component in components {
                    try executePrepared(
                        database,
                        sql: """
                        UPDATE remote_component_delivery
                        SET state = 1, claim_count = claim_count + 1,
                            retry_count = retry_count + CASE WHEN state = 1 THEN 1 ELSE 0 END,
                            known_claim_count = known_claim_count + 1,
                            known_retry_count = known_retry_count
                                + CASE WHEN state = 1 THEN 1 ELSE 0 END,
                            attempt_count = ?, next_attempt_at_ms = NULL,
                            last_error_class = NULL,
                            lease_account_scope_digest = ?,
                            lease_engine_generation = ?, lease_token = ?,
                            lease_expires_at_ms = ?,
                            updated_at_ms = MAX(updated_at_ms, ?)
                        WHERE namespace_id = ? AND owner_kind = ?
                          AND owner_digest = ? AND component_digest = ?
                          AND record_type = ? AND state = ?
                          AND claim_count = ? AND retry_count = ?
                        """,
                        bindings: [
                            .integer(nextAttempt), .text(accountScopeDigest),
                            .integer(engineGeneration), .text(token),
                            .integer(expiresAtMilliseconds), .integer(nowMilliseconds),
                            .text(namespaceID),
                            .integer(Int64(component.ownerKind.rawValue)),
                            .text(component.ownerDigest),
                            .text(component.logicalDigest),
                            .text(component.recordType),
                            .integer(component.priorState),
                            .integer(component.claimCount),
                            .integer(component.retryCount),
                        ]
                    )
                    guard sqlite3_changes(database) == 1 else {
                        throw JournalManagedStoreError.remoteDeliveryResultMismatch
                    }
                }
                try executePrepared(
                    database,
                    sql: """
                    UPDATE sync_outbox
                    SET state = 1, attempt_count = ?, next_attempt_at_ms = NULL,
                        lease_account_scope_digest = ?,
                        lease_engine_generation = ?, lease_token = ?,
                        lease_expires_at_ms = ?,
                        updated_at_ms = MAX(updated_at_ms, ?)
                    WHERE namespace_id = ? AND change_id = ?
                      AND attempt_count = ? AND state = ?
                    """,
                    bindings: [
                        .integer(nextAttempt),
                        .text(accountScopeDigest),
                        .integer(engineGeneration),
                        .text(token),
                        .integer(expiresAtMilliseconds),
                        .integer(nowMilliseconds),
                        .text(namespaceID),
                        .text(candidate.changeID),
                        .integer(candidate.attemptCount),
                        .integer(candidate.state),
                    ]
                )
                guard sqlite3_changes(database) == 1 else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
                let lease = JournalManagedRemoteDeliveryLease(
                    accountScopeDigest: accountScopeDigest,
                    engineGeneration: engineGeneration,
                    attemptCount: nextAttempt,
                    token: token,
                    expiresAtMilliseconds: expiresAtMilliseconds
                )
                claimed.append(
                    contentsOf: components.map { component in
                        JournalManagedPendingRemoteChange(
                            namespaceID: namespaceID,
                            changeID: candidate.changeID,
                            operationID: candidate.operationID,
                            operationLogicalKind: candidate.logicalKind,
                            operationLogicalDigest: candidate.logicalDigest,
                            operationSemanticDigest: candidate.semanticDigest,
                            ownerKind: component.ownerKind,
                            ownerDigest: component.ownerDigest,
                            logicalDigest: component.logicalDigest,
                            recordType: component.recordType,
                            recordName: component.recordName,
                            eventHash: component.eventHash,
                            deliveryClass: component.deliveryClass,
                            encodedByteCount: component.encodedByteCount,
                            mediaByteCount: component.mediaByteCount,
                            lease: lease
                        )
                    }
                )
            }

            try injectRemoteDeliveryClaim(.beforeCommit, requested: failurePoint)
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return claimed
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    /// Claims a durable component-level batch under exact record, encoded-byte,
    /// and media-byte limits. Text is preferred, while a namespace-scoped
    /// persisted counter forces bounded media progress after the configured
    /// number of consecutive text records.
    public func claimDueRemoteChangeBatch(
        accountScopeDigest: String,
        engineGeneration: Int64,
        nowMilliseconds: Int64,
        leaseDurationMilliseconds: Int64,
        limits: JournalManagedRemoteDeliveryLimits,
        failurePoint: JournalManagedRemoteDeliveryClaimTransactionPoint? = nil
    ) throws -> JournalManagedRemoteDeliveryBatch {
        let database = try requireDatabase()
        guard let namespaceID,
              Self.isCanonicalDigest(accountScopeDigest),
              engineGeneration > 0,
              nowMilliseconds >= 0,
              leaseDurationMilliseconds > 0,
              leaseDurationMilliseconds <= Int64.max - nowMilliseconds,
              limits.maximumRecordCount > 0,
              limits.maximumEncodedBytes > 0,
              limits.maximumMediaBytes >= 0,
              limits.maximumConsecutiveTextRecords > 0,
              limits.maximumConsecutiveTextRecords <= Int(UInt32.max),
              try scopeAccountScopeDigest(database) == accountScopeDigest else {
            throw JournalManagedStoreError.remoteDeliveryFenceMismatch
        }
        let expiresAtMilliseconds = nowMilliseconds + leaseDurationMilliseconds

        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            let requiredCount = try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM remote_required_components
                WHERE namespace_id = ?
                """,
                bindings: [.text(namespaceID)]
            )
            let generationCount = try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM remote_required_components
                WHERE namespace_id = ? AND engine_generation = ?
                """,
                bindings: [.text(namespaceID), .integer(engineGeneration)]
            )
            guard generationCount == requiredCount else {
                throw JournalManagedStoreError.remoteDeliveryFenceMismatch
            }
            let unknownCostCount = try scalar(
                database,
                sql: """
                SELECT COUNT(*)
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                LEFT JOIN remote_component_ack a
                  ON a.namespace_id = r.namespace_id
                 AND a.owner_kind = r.owner_kind
                 AND a.owner_digest = r.owner_digest
                 AND a.logical_digest = r.component_digest
                 AND a.record_type = r.record_type
                WHERE d.namespace_id = ? AND r.engine_generation = ?
                  AND d.cost_state = 0 AND d.state IN (0, 1)
                  AND a.logical_digest IS NULL
                """,
                bindings: [
                    .text(namespaceID), .integer(engineGeneration),
                ]
            )
            guard unknownCostCount == 0 else {
                throw JournalManagedStoreError.remoteRequirementMismatch
            }
            try executePrepared(
                database,
                sql: """
                INSERT INTO remote_delivery_scheduler (
                    namespace_id, consecutive_text_records, updated_at_ms
                )
                SELECT namespace_id, 0, updated_at_ms
                FROM journal_scope WHERE namespace_id = ?
                ON CONFLICT(namespace_id) DO NOTHING
                """,
                bindings: [.text(namespaceID)]
            )

            let statement = try prepare(
                database,
                sql: """
                SELECT s.change_id, s.operation_id, s.logical_kind,
                       s.logical_digest, o.semantic_digest,
                       d.owner_kind, d.owner_digest, d.component_digest,
                       r.record_type, r.record_name, r.event_hash,
                       d.delivery_class, d.encoded_byte_count,
                       d.media_byte_count, d.state, d.claim_count,
                       d.retry_count, d.attempt_count, d.enqueue_order
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                JOIN sync_outbox s
                  ON s.namespace_id = r.namespace_id
                 AND s.operation_id = r.operation_id
                JOIN operations o
                  ON o.namespace_id = s.namespace_id
                 AND o.operation_id = s.operation_id
                 AND o.completeness_state = 1
                LEFT JOIN remote_component_ack a
                  ON a.namespace_id = r.namespace_id
                 AND a.owner_kind = r.owner_kind
                 AND a.owner_digest = r.owner_digest
                 AND a.logical_digest = r.component_digest
                 AND a.record_type = r.record_type
                WHERE d.namespace_id = ? AND r.engine_generation = ?
                  AND d.cost_state = 1
                  AND a.logical_digest IS NULL
                  AND (
                    (d.state = 0 AND COALESCE(d.next_attempt_at_ms, 0) <= ?)
                    OR
                    (d.state = 1 AND d.lease_expires_at_ms IS NOT NULL
                                 AND d.lease_expires_at_ms <= ?)
                  )
                ORDER BY d.enqueue_order
                """
            )
            defer { sqlite3_finalize(statement) }
            try bind(
                [
                    .text(namespaceID), .integer(engineGeneration),
                    .integer(nowMilliseconds), .integer(nowMilliseconds),
                ],
                to: statement
            )
            var textCandidates: [RemoteBudgetCandidate] = []
            var mediaCandidates: [RemoteBudgetCandidate] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW,
                      let ownerKind = JournalManagedRemoteOwnerKind(
                        rawValue: Int(sqlite3_column_int64(statement, 5))
                      ),
                      let deliveryClass = JournalManagedRemoteDeliveryClass(
                        rawValue: Int(sqlite3_column_int64(statement, 11))
                      ) else {
                    throw JournalManagedStoreError.remoteRequirementMismatch
                }
                let candidate = RemoteBudgetCandidate(
                    changeID: try columnText(statement, at: 0),
                    operationID: try columnText(statement, at: 1),
                    operationLogicalKind: Int(sqlite3_column_int64(statement, 2)),
                    operationLogicalDigest: try columnText(statement, at: 3),
                    operationSemanticDigest: try columnText(statement, at: 4),
                    ownerKind: ownerKind,
                    ownerDigest: try columnText(statement, at: 6),
                    logicalDigest: try columnText(statement, at: 7),
                    recordType: try columnText(statement, at: 8),
                    recordName: try columnText(statement, at: 9),
                    eventHash: columnOptionalText(statement, at: 10),
                    deliveryClass: deliveryClass,
                    encodedByteCount: sqlite3_column_int64(statement, 12),
                    mediaByteCount: sqlite3_column_int64(statement, 13),
                    priorState: sqlite3_column_int64(statement, 14),
                    claimCount: sqlite3_column_int64(statement, 15),
                    retryCount: sqlite3_column_int64(statement, 16),
                    attemptCount: sqlite3_column_int64(statement, 17),
                    enqueueOrder: sqlite3_column_int64(statement, 18)
                )
                guard candidate.encodedByteCount > 0,
                      candidate.mediaByteCount >= 0,
                      candidate.encodedByteCount >= candidate.mediaByteCount else {
                    throw JournalManagedStoreError.remoteRequirementMismatch
                }
                if deliveryClass == .text {
                    textCandidates.append(candidate)
                } else {
                    mediaCandidates.append(candidate)
                }
            }

            let scheduler = try prepare(
                database,
                sql: """
                SELECT consecutive_text_records
                FROM remote_delivery_scheduler
                WHERE namespace_id = ?
                """
            )
            defer { sqlite3_finalize(scheduler) }
            try bind(namespaceID, to: scheduler, at: 1)
            guard sqlite3_step(scheduler) == SQLITE_ROW else {
                throw JournalManagedStoreError.remoteRequirementMismatch
            }
            var consecutiveText = Int(sqlite3_column_int64(scheduler, 0))
            guard sqlite3_step(scheduler) == SQLITE_DONE,
                  consecutiveText >= 0 else {
                throw JournalManagedStoreError.remoteRequirementMismatch
            }

            var selected: [RemoteBudgetCandidate] = []
            var encodedBytes: Int64 = 0
            var mediaBytes: Int64 = 0
            var blocker: JournalManagedRemoteDeliveryBlocker?
            while selected.count < limits.maximumRecordCount,
                  !textCandidates.isEmpty || !mediaCandidates.isEmpty {
                let forceMedia = consecutiveText
                    >= limits.maximumConsecutiveTextRecords
                    && !mediaCandidates.isEmpty
                let candidate: RemoteBudgetCandidate
                if forceMedia || textCandidates.isEmpty {
                    candidate = mediaCandidates.removeFirst()
                } else {
                    candidate = textCandidates.removeFirst()
                }
                let fits = candidate.encodedByteCount
                        <= limits.maximumEncodedBytes - encodedBytes
                    && candidate.mediaByteCount
                        <= limits.maximumMediaBytes - mediaBytes
                if !fits {
                    let fitsEmptyBatch = candidate.encodedByteCount
                            <= limits.maximumEncodedBytes
                        && candidate.mediaByteCount
                            <= limits.maximumMediaBytes
                    if !fitsEmptyBatch, blocker == nil {
                        blocker = JournalManagedRemoteDeliveryBlocker(
                            changeID: candidate.changeID,
                            logicalDigest: candidate.logicalDigest,
                            recordType: candidate.recordType,
                            recordName: candidate.recordName,
                            deliveryClass: candidate.deliveryClass,
                            encodedByteCount: candidate.encodedByteCount,
                            mediaByteCount: candidate.mediaByteCount
                        )
                    }
                    // A permanently oversized media item remains visible as a
                    // blocker, but cannot hold later text hostage. A candidate
                    // that only misses the current remainder is deferred to a
                    // fresh batch while the other class may still progress.
                    continue
                }
                selected.append(candidate)
                encodedBytes += candidate.encodedByteCount
                mediaBytes += candidate.mediaByteCount
                if candidate.deliveryClass == .text {
                    if consecutiveText < limits.maximumConsecutiveTextRecords {
                        consecutiveText += 1
                    }
                } else {
                    consecutiveText = 0
                }
            }

            var changes: [JournalManagedPendingRemoteChange] = []
            changes.reserveCapacity(selected.count)
            for candidate in selected {
                guard candidate.attemptCount >= 0,
                      candidate.attemptCount < Int64(UInt32.max) else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
                let nextAttempt = candidate.attemptCount + 1
                let token = UUID().uuidString.lowercased()
                try executePrepared(
                    database,
                    sql: """
                    UPDATE remote_component_delivery
                    SET state = 1, claim_count = claim_count + 1,
                        retry_count = retry_count + CASE WHEN state = 1 THEN 1 ELSE 0 END,
                        known_claim_count = known_claim_count + 1,
                        known_retry_count = known_retry_count
                            + CASE WHEN state = 1 THEN 1 ELSE 0 END,
                        attempt_count = ?, next_attempt_at_ms = NULL,
                        last_error_class = NULL,
                        lease_account_scope_digest = ?,
                        lease_engine_generation = ?, lease_token = ?,
                        lease_expires_at_ms = ?,
                        updated_at_ms = MAX(updated_at_ms, ?)
                    WHERE namespace_id = ? AND owner_kind = ?
                      AND owner_digest = ? AND component_digest = ?
                      AND record_type = ? AND state = ?
                      AND claim_count = ? AND retry_count = ?
                      AND attempt_count = ?
                    """,
                    bindings: [
                        .integer(nextAttempt), .text(accountScopeDigest),
                        .integer(engineGeneration), .text(token),
                        .integer(expiresAtMilliseconds), .integer(nowMilliseconds),
                        .text(namespaceID),
                        .integer(Int64(candidate.ownerKind.rawValue)),
                        .text(candidate.ownerDigest),
                        .text(candidate.logicalDigest),
                        .text(candidate.recordType),
                        .integer(candidate.priorState),
                        .integer(candidate.claimCount),
                        .integer(candidate.retryCount),
                        .integer(candidate.attemptCount),
                    ]
                )
                guard sqlite3_changes(database) == 1 else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
                let lease = JournalManagedRemoteDeliveryLease(
                    accountScopeDigest: accountScopeDigest,
                    engineGeneration: engineGeneration,
                    attemptCount: nextAttempt,
                    token: token,
                    expiresAtMilliseconds: expiresAtMilliseconds
                )
                changes.append(
                    JournalManagedPendingRemoteChange(
                        namespaceID: namespaceID,
                        changeID: candidate.changeID,
                        operationID: candidate.operationID,
                        operationLogicalKind: candidate.operationLogicalKind,
                        operationLogicalDigest: candidate.operationLogicalDigest,
                        operationSemanticDigest: candidate.operationSemanticDigest,
                        ownerKind: candidate.ownerKind,
                        ownerDigest: candidate.ownerDigest,
                        logicalDigest: candidate.logicalDigest,
                        recordType: candidate.recordType,
                        recordName: candidate.recordName,
                        eventHash: candidate.eventHash,
                        deliveryClass: candidate.deliveryClass,
                        encodedByteCount: candidate.encodedByteCount,
                        mediaByteCount: candidate.mediaByteCount,
                        lease: lease
                    )
                )
            }
            for operationID in Set(selected.map(\.operationID)).sorted() {
                _ = try reconcileRemoteOutboxAggregate(
                    operationID: operationID,
                    observedAtMilliseconds: nowMilliseconds,
                    database: database
                )
            }

            if !selected.isEmpty {
                try executePrepared(
                    database,
                    sql: """
                    UPDATE remote_delivery_scheduler
                    SET consecutive_text_records = ?,
                        updated_at_ms = MAX(updated_at_ms, ?)
                    WHERE namespace_id = ?
                    """,
                    bindings: [
                        .integer(Int64(consecutiveText)),
                        .integer(nowMilliseconds), .text(namespaceID),
                    ]
                )
                guard sqlite3_changes(database) == 1 else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
            }

            let snapshot = try remoteDeliverySnapshot(database)
            try injectRemoteDeliveryClaim(.beforeCommit, requested: failurePoint)
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return JournalManagedRemoteDeliveryBatch(
                changes: changes,
                blocker: blocker,
                snapshot: snapshot
            )
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    /// Applies per-record outcomes while retaining the operation row. A
    /// successful record updates its mapping, exact ACK, and operation state in
    /// one transaction; subset callbacks leave every absent component pending.
    public func applyRemoteDeliveryResults(
        _ results: [JournalManagedRemoteRecordResult],
        failurePoint: JournalManagedRemoteDeliveryResultTransactionPoint? = nil
    ) throws -> JournalManagedMutationOutcome {
        guard !results.isEmpty,
              Set(results.map {
                  "\($0.change.namespaceID):\($0.change.changeID):"
                    + "\($0.change.ownerKind.rawValue):\($0.change.ownerDigest):"
                    + "\($0.change.logicalDigest):\($0.change.recordType)"
              }).count == results.count else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            var changed = false
            var insertedAcknowledgement = false
            var operationObservedAt: [String: Int64] = [:]

            for result in results.sorted(by: Self.remoteResultSort) {
                let change = result.change
                guard change.namespaceID == namespaceID,
                      Self.isCanonicalDigest(change.operationLogicalDigest),
                      Self.isCanonicalDigest(change.operationSemanticDigest),
                      Self.isCanonicalDigest(change.ownerDigest),
                      Self.isCanonicalDigest(change.logicalDigest),
                      !change.changeID.isEmpty,
                      Self.isCanonicalOperationID(change.operationID),
                      !change.recordType.isEmpty,
                      !change.recordName.isEmpty,
                      change.encodedByteCount > 0,
                      change.mediaByteCount >= 0,
                      change.encodedByteCount >= change.mediaByteCount,
                      ((change.deliveryClass == .text && change.mediaByteCount == 0)
                        || (change.deliveryClass == .media
                            && change.mediaByteCount > 0)),
                      change.eventHash.map(Self.isCanonicalDigest) ?? true,
                      Self.isValidRemoteOwnerBinding(
                        ownerKind: change.ownerKind,
                        ownerDigest: change.ownerDigest,
                        operationID: change.operationID,
                        eventHash: change.eventHash
                      ),
                      Self.isCanonicalDigest(change.lease.accountScopeDigest),
                      change.lease.engineGeneration > 0,
                      change.lease.attemptCount > 0,
                      Self.isCanonicalUUID(change.lease.token),
                      change.lease.expiresAtMilliseconds >= 0,
                      result.observedAtMilliseconds >= 0,
                      try scopeAccountScopeDigest(database)
                        == change.lease.accountScopeDigest,
                      Self.isValidRemoteDisposition(
                        result.disposition,
                        observedAtMilliseconds: result.observedAtMilliseconds
                      ) else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }

                let exactOutboxIdentity = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM sync_outbox
                    WHERE namespace_id = ? AND change_id = ?
                      AND operation_id = ? AND logical_kind = ?
                      AND logical_digest = ?
                    """,
                    bindings: [
                        .text(change.namespaceID),
                        .text(change.changeID),
                        .text(change.operationID),
                        .integer(Int64(change.operationLogicalKind)),
                        .text(change.operationLogicalDigest),
                    ]
                )
                guard exactOutboxIdentity == 1 else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
                let exactSemanticDigest = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM operations
                    WHERE namespace_id = ? AND operation_id = ?
                      AND semantic_digest = ? AND completeness_state = 1
                    """,
                    bindings: [
                        .text(change.namespaceID),
                        .text(change.operationID),
                        .text(change.operationSemanticDigest),
                    ]
                )
                guard exactSemanticDigest == 1 else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }

                let eventBinding = change.eventHash ?? Self.absentEventBindingDigest
                let exactRequirement = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*)
                    FROM remote_required_components r
                    JOIN cloud_record_map m
                      ON m.namespace_id = r.namespace_id
                     AND m.logical_digest = r.component_digest
                     AND m.record_type = r.record_type
                     AND m.record_name = r.record_name
                     AND m.engine_generation = r.engine_generation
                    WHERE r.namespace_id = ? AND r.owner_kind = ?
                      AND r.owner_digest = ? AND r.component_digest = ?
                      AND r.record_type = ? AND r.record_name = ?
                      AND r.engine_generation = ? AND r.operation_id = ?
                      AND r.event_binding_key = ?
                    """,
                    bindings: [
                        .text(change.namespaceID),
                        .integer(Int64(change.ownerKind.rawValue)),
                        .text(change.ownerDigest),
                        .text(change.logicalDigest),
                        .text(change.recordType),
                        .text(change.recordName),
                        .integer(change.lease.engineGeneration),
                        .text(change.operationID),
                        .text(eventBinding),
                    ]
                )
                guard exactRequirement == 1 else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
                let exactComponentLease = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_component_delivery
                    WHERE namespace_id = ? AND owner_kind = ?
                      AND owner_digest = ? AND component_digest = ?
                      AND record_type = ? AND cost_state = 1
                      AND delivery_class = ?
                      AND encoded_byte_count = ? AND media_byte_count = ?
                      AND attempt_count = ?
                      AND lease_account_scope_digest = ?
                      AND lease_engine_generation = ? AND lease_token = ?
                      AND lease_expires_at_ms = ? AND state IN (0, 1, 2)
                    """,
                    bindings: [
                        .text(change.namespaceID),
                        .integer(Int64(change.ownerKind.rawValue)),
                        .text(change.ownerDigest), .text(change.logicalDigest),
                        .text(change.recordType),
                        .integer(Int64(change.deliveryClass.rawValue)),
                        .integer(change.encodedByteCount),
                        .integer(change.mediaByteCount),
                        .integer(change.lease.attemptCount),
                        .text(change.lease.accountScopeDigest),
                        .integer(change.lease.engineGeneration),
                        .text(change.lease.token),
                        .integer(change.lease.expiresAtMilliseconds),
                    ]
                )
                guard exactComponentLease == 1 else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }

                let existingACK = try remoteAcknowledgementTag(
                    database,
                    change: change
                )
                switch result.disposition {
                case .success(let serverChangeTag):
                    let mappingState = try remoteMappingState(
                        database,
                        change: change
                    )
                    if existingACK.exists {
                        guard existingACK.serverChangeTag == serverChangeTag,
                              mappingState.remoteState == 1,
                              mappingState.changeTag == serverChangeTag,
                              mappingState.acknowledgedAtMilliseconds != nil else {
                            throw JournalManagedStoreError.remoteDeliveryResultMismatch
                        }
                    } else {
                        if mappingState.remoteState == 0 {
                            guard mappingState.changeTag == nil,
                                  mappingState.acknowledgedAtMilliseconds == nil else {
                                throw JournalManagedStoreError.remoteDeliveryResultMismatch
                            }
                            try executePrepared(
                                database,
                                sql: """
                                UPDATE cloud_record_map
                                SET change_tag = ?, remote_state = 1,
                                    acknowledged_at_ms = ?
                                WHERE namespace_id = ? AND logical_digest = ?
                                  AND record_type = ? AND record_name = ?
                                  AND engine_generation = ? AND remote_state = 0
                                """,
                                bindings: [
                                    serverChangeTag.map(SQLiteBinding.text) ?? .null,
                                    .integer(result.observedAtMilliseconds),
                                    .text(change.namespaceID),
                                    .text(change.logicalDigest),
                                    .text(change.recordType),
                                    .text(change.recordName),
                                    .integer(change.lease.engineGeneration),
                                ]
                            )
                            guard sqlite3_changes(database) == 1 else {
                                throw JournalManagedStoreError.remoteDeliveryResultMismatch
                            }
                        } else if mappingState.remoteState == 1 {
                            guard mappingState.changeTag == serverChangeTag,
                                  mappingState.acknowledgedAtMilliseconds != nil else {
                                throw JournalManagedStoreError.remoteDeliveryResultMismatch
                            }
                        } else {
                            throw JournalManagedStoreError.remoteDeliveryResultMismatch
                        }
                        try executePrepared(
                            database,
                            sql: """
                            INSERT INTO remote_component_ack (
                                namespace_id, owner_kind, owner_digest,
                                logical_digest, record_type, record_name,
                                engine_generation, operation_id, event_hash,
                                event_binding_key, server_change_tag,
                                acknowledged_at_ms
                            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            bindings: [
                                .text(change.namespaceID),
                                .integer(Int64(change.ownerKind.rawValue)),
                                .text(change.ownerDigest),
                                .text(change.logicalDigest),
                                .text(change.recordType),
                                .text(change.recordName),
                                .integer(change.lease.engineGeneration),
                                .text(change.operationID),
                                change.eventHash.map(SQLiteBinding.text) ?? .null,
                                .text(eventBinding),
                                serverChangeTag.map(SQLiteBinding.text) ?? .null,
                                .integer(result.observedAtMilliseconds),
                            ]
                        )
                        insertedAcknowledgement = true
                        changed = true
                    }
                    try executePrepared(
                        database,
                        sql: """
                        UPDATE remote_component_delivery
                        SET state = 2, next_attempt_at_ms = NULL,
                            last_error_class = NULL,
                            updated_at_ms = MAX(updated_at_ms, ?)
                        WHERE namespace_id = ? AND owner_kind = ?
                          AND owner_digest = ? AND component_digest = ?
                          AND record_type = ? AND attempt_count = ?
                          AND lease_token = ? AND state = 1
                        """,
                        bindings: [
                            .integer(result.observedAtMilliseconds),
                            .text(change.namespaceID),
                            .integer(Int64(change.ownerKind.rawValue)),
                            .text(change.ownerDigest), .text(change.logicalDigest),
                            .text(change.recordType),
                            .integer(change.lease.attemptCount),
                            .text(change.lease.token),
                        ]
                    )
                    if sqlite3_changes(database) == 1 {
                        changed = true
                    } else {
                        let alreadyAcknowledged = try scalar(
                            database,
                            sql: """
                            SELECT COUNT(*) FROM remote_component_delivery
                            WHERE namespace_id = ? AND owner_kind = ?
                              AND owner_digest = ? AND component_digest = ?
                              AND record_type = ? AND attempt_count = ?
                              AND lease_token = ? AND state = 2
                            """,
                            bindings: [
                                .text(change.namespaceID),
                                .integer(Int64(change.ownerKind.rawValue)),
                                .text(change.ownerDigest),
                                .text(change.logicalDigest),
                                .text(change.recordType),
                                .integer(change.lease.attemptCount),
                                .text(change.lease.token),
                            ]
                        )
                        guard alreadyAcknowledged == 1 else {
                            throw JournalManagedStoreError.remoteDeliveryResultMismatch
                        }
                    }
                case .retryable(let failure, let nextAttemptAtMilliseconds):
                    guard !existingACK.exists else {
                        throw JournalManagedStoreError.remoteDeliveryResultMismatch
                    }
                    try executePrepared(
                        database,
                        sql: """
                        UPDATE remote_component_delivery
                        SET state = 0, retry_count = retry_count + 1,
                            known_retry_count = known_retry_count + 1,
                            next_attempt_at_ms = ?, last_error_class = ?,
                            updated_at_ms = MAX(updated_at_ms, ?)
                        WHERE namespace_id = ? AND owner_kind = ?
                          AND owner_digest = ? AND component_digest = ?
                          AND record_type = ? AND attempt_count = ?
                          AND lease_token = ? AND state = 1
                        """,
                        bindings: [
                            .integer(nextAttemptAtMilliseconds),
                            .integer(Int64(failure.rawValue)),
                            .integer(result.observedAtMilliseconds),
                            .text(change.namespaceID),
                            .integer(Int64(change.ownerKind.rawValue)),
                            .text(change.ownerDigest), .text(change.logicalDigest),
                            .text(change.recordType),
                            .integer(change.lease.attemptCount),
                            .text(change.lease.token),
                        ]
                    )
                    guard sqlite3_changes(database) == 1 else {
                        throw JournalManagedStoreError.remoteDeliveryResultMismatch
                    }
                    changed = true
                case .terminal(let failure):
                    guard !existingACK.exists else {
                        throw JournalManagedStoreError.remoteDeliveryResultMismatch
                    }
                    try executePrepared(
                        database,
                        sql: """
                        UPDATE remote_component_delivery
                        SET state = 3, last_error_class = ?,
                            next_attempt_at_ms = NULL,
                            updated_at_ms = MAX(updated_at_ms, ?)
                        WHERE namespace_id = ? AND owner_kind = ?
                          AND owner_digest = ? AND component_digest = ?
                          AND record_type = ? AND attempt_count = ?
                          AND lease_token = ? AND state = 1
                        """,
                        bindings: [
                            .integer(Int64(failure.rawValue)),
                            .integer(result.observedAtMilliseconds),
                            .text(change.namespaceID),
                            .integer(Int64(change.ownerKind.rawValue)),
                            .text(change.ownerDigest), .text(change.logicalDigest),
                            .text(change.recordType),
                            .integer(change.lease.attemptCount),
                            .text(change.lease.token),
                        ]
                    )
                    guard sqlite3_changes(database) == 1 else {
                        throw JournalManagedStoreError.remoteDeliveryResultMismatch
                    }
                    changed = true
                }
                operationObservedAt[change.changeID] = max(
                    operationObservedAt[change.changeID] ?? 0,
                    result.observedAtMilliseconds
                )
            }

            if insertedAcknowledgement {
                try injectRemoteDeliveryResult(
                    .afterAcknowledgementBeforeOutboxTransition,
                    requested: failurePoint
                )
            }

            for operationID in Set(results.map(\.change.operationID)).sorted() {
                let changeID = results.first(where: {
                    $0.change.operationID == operationID
                })?.change.changeID
                guard let changeID else {
                    throw JournalManagedStoreError.remoteDeliveryResultMismatch
                }
                if try reconcileRemoteOutboxAggregate(
                    operationID: operationID,
                    observedAtMilliseconds: operationObservedAt[changeID] ?? 0,
                    database: database
                ) {
                    changed = true
                }
            }

            try injectRemoteDeliveryResult(.beforeCommit, requested: failurePoint)
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return changed ? .committed : .alreadyCommitted
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    public func remoteDeliveryStatus(
        changeID: String
    ) throws -> JournalManagedRemoteDeliveryStatus? {
        guard !changeID.isEmpty else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        let row = try remoteDeliveryRow(database, changeID: changeID, optional: true)
        guard let row else { return nil }
        guard let state = JournalManagedRemoteDeliveryState(rawValue: Int(row.state)) else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let failure: JournalManagedRemoteFailureClass?
        if let raw = row.lastFailureRawValue {
            guard let decoded = JournalManagedRemoteFailureClass(rawValue: raw) else {
                throw JournalManagedStoreError.remoteDeliveryResultMismatch
            }
            failure = decoded
        } else {
            failure = nil
        }
        let leaseValues = [
            row.leaseAccountScopeDigest != nil,
            row.leaseEngineGeneration != nil,
            row.leaseToken != nil,
            row.leaseExpiresAtMilliseconds != nil,
        ]
        guard leaseValues.allSatisfy({ $0 }) || leaseValues.allSatisfy({ !$0 }) else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let lease: JournalManagedRemoteDeliveryLease?
        if let account = row.leaseAccountScopeDigest,
           let generation = row.leaseEngineGeneration,
           let token = row.leaseToken,
           let expiry = row.leaseExpiresAtMilliseconds {
            guard Self.isCanonicalDigest(account), generation > 0,
                  row.attemptCount > 0, Self.isCanonicalUUID(token), expiry >= 0 else {
                throw JournalManagedStoreError.remoteDeliveryResultMismatch
            }
            lease = JournalManagedRemoteDeliveryLease(
                accountScopeDigest: account,
                engineGeneration: generation,
                attemptCount: row.attemptCount,
                token: token,
                expiresAtMilliseconds: expiry
            )
        } else {
            lease = nil
        }
        return JournalManagedRemoteDeliveryStatus(
            state: state,
            attemptCount: row.attemptCount,
            nextAttemptAtMilliseconds: row.nextAttemptAtMilliseconds,
            lastFailure: failure,
            lease: lease
        )
    }

    public func registerRemoteRecordMapping(
        _ mapping: JournalManagedRemoteRecordMapping
    ) throws -> JournalManagedMutationOutcome {
        guard mapping.namespaceID == namespaceID,
              Self.isCanonicalDigest(mapping.logicalDigest),
              !mapping.recordType.isEmpty,
              !mapping.recordName.isEmpty,
              mapping.engineGeneration > 0 else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        let existing = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM cloud_record_map
            WHERE namespace_id = ? AND logical_digest = ? AND record_type = ?
              AND record_name = ? AND engine_generation = ?
            """,
            bindings: [
                .text(mapping.namespaceID),
                .text(mapping.logicalDigest),
                .text(mapping.recordType),
                .text(mapping.recordName),
                .integer(mapping.engineGeneration),
            ]
        )
        if existing == 1 { return .alreadyCommitted }
        try executePrepared(
            database,
            sql: """
            INSERT INTO cloud_record_map (
                namespace_id, logical_digest, record_type, record_name,
                engine_generation, change_tag, remote_state,
                acknowledged_at_ms
            ) VALUES (?, ?, ?, ?, ?, NULL, 0, NULL)
            """,
            bindings: [
                .text(mapping.namespaceID),
                .text(mapping.logicalDigest),
                .text(mapping.recordType),
                .text(mapping.recordName),
                .integer(mapping.engineGeneration),
            ]
        )
        return .committed
    }

    /// Atomically records the exact remote identity expected for every
    /// component owned by one logical operation or event. A mapping without a
    /// requirement is deliberately insufficient authority for an ACK.
    public func registerRequiredRemoteComponents(
        _ requirements: [JournalManagedRemoteRequiredComponent]
    ) throws -> JournalManagedMutationOutcome {
        try validateRemoteRequirements(requirements)
        let database = try requireDatabase()
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            let inserted = try registerRequiredRemoteComponents(
                requirements,
                database: database
            )
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return inserted ? .committed : .alreadyCommitted
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    private func validateRemoteRequirements(
        _ requirements: [JournalManagedRemoteRequiredComponent]
    ) throws {
        guard !requirements.isEmpty,
              Set(requirements.map {
                  "\($0.ownerKind.rawValue):\($0.ownerDigest):\($0.logicalDigest):\($0.recordType)"
              }).count == requirements.count,
              requirements.allSatisfy({ requirement in
                  requirement.namespaceID == namespaceID
                    && Self.isCanonicalDigest(requirement.ownerDigest)
                    && Self.isCanonicalDigest(requirement.logicalDigest)
                    && !requirement.recordType.isEmpty
                    && !requirement.recordName.isEmpty
                    && requirement.engineGeneration > 0
                    && requirement.encodedByteCount > 0
                    && requirement.mediaByteCount >= 0
                    && requirement.encodedByteCount >= requirement.mediaByteCount
                    && ((requirement.deliveryClass == .text
                          && requirement.mediaByteCount == 0)
                        || (requirement.deliveryClass == .media
                            && requirement.mediaByteCount > 0))
              }) else {
            throw JournalManagedStoreError.invalidMutation
        }
        guard requirements.allSatisfy({ requirement in
            Self.isValidRemoteOwnerBinding(
                ownerKind: requirement.ownerKind,
                ownerDigest: requirement.ownerDigest,
                operationID: requirement.operationID,
                eventHash: requirement.eventHash
            )
        }) else {
            throw JournalManagedStoreError.invalidRemoteOwnerBinding
        }
    }

    @discardableResult
    private func registerRequiredRemoteComponents(
        _ requirements: [JournalManagedRemoteRequiredComponent],
        database: OpaquePointer
    ) throws -> Bool {
        var inserted = false
        for requirement in requirements {
                let operationBinding = requirement.operationID!
                let eventHashBinding = requirement.eventHash.map(SQLiteBinding.text) ?? .null
                let eventBindingKey = requirement.eventHash ?? Self.absentEventBindingDigest
                let ownerExists: Int
                switch requirement.ownerKind {
                case .operation:
                    ownerExists = try scalar(
                        database,
                        sql: """
                        SELECT COUNT(*)
                        FROM operations o
                        JOIN sync_outbox s
                          ON s.namespace_id = o.namespace_id
                         AND s.operation_id = o.operation_id
                        WHERE o.namespace_id = ? AND o.operation_id = ?
                          AND o.completeness_state = 1
                          AND s.logical_digest = ?
                        """,
                        bindings: [
                            .text(requirement.namespaceID),
                            .text(operationBinding),
                            .text(requirement.ownerDigest),
                        ]
                    )
                case .event:
                    ownerExists = try scalar(
                        database,
                        sql: """
                        SELECT COUNT(*)
                        FROM event_nodes e
                        JOIN operations o
                          ON o.namespace_id = e.namespace_id
                         AND o.operation_id = e.operation_id
                        WHERE e.namespace_id = ? AND e.event_hash = ?
                          AND e.operation_id = ?
                          AND o.completeness_state = 1
                        """,
                        bindings: [
                            .text(requirement.namespaceID),
                            .text(eventBindingKey),
                            .text(operationBinding),
                        ]
                    )
                }
                guard ownerExists == 1 else {
                    throw JournalManagedStoreError.remoteOwnerMissing
                }
                let mapping = JournalManagedRemoteRecordMapping(
                    namespaceID: requirement.namespaceID,
                    logicalDigest: requirement.logicalDigest,
                    recordType: requirement.recordType,
                    recordName: requirement.recordName,
                    engineGeneration: requirement.engineGeneration
                )
                let exactMapping = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM cloud_record_map
                    WHERE namespace_id = ? AND logical_digest = ?
                      AND record_type = ? AND record_name = ?
                      AND engine_generation = ?
                    """,
                    bindings: remoteMappingBindings(mapping)
                )
                let anyMapping = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM cloud_record_map
                    WHERE namespace_id = ? AND logical_digest = ?
                      AND record_type = ?
                    """,
                    bindings: [
                        .text(mapping.namespaceID),
                        .text(mapping.logicalDigest),
                        .text(mapping.recordType),
                    ]
                )
                guard exactMapping == 1 || anyMapping == 0 else {
                    throw JournalManagedStoreError.remoteRequirementMismatch
                }
                if exactMapping == 0 {
                    try executePrepared(
                        database,
                        sql: """
                        INSERT INTO cloud_record_map (
                            namespace_id, logical_digest, record_type,
                            record_name, engine_generation, change_tag,
                            remote_state, acknowledged_at_ms
                        ) VALUES (?, ?, ?, ?, ?, NULL, 0, NULL)
                        """,
                        bindings: remoteMappingBindings(mapping)
                    )
                    inserted = true
                }

                let identityBindings: [SQLiteBinding] = [
                    .text(requirement.namespaceID),
                    .integer(Int64(requirement.ownerKind.rawValue)),
                    .text(requirement.ownerDigest),
                    .text(requirement.logicalDigest),
                    .text(requirement.recordType),
                ]
                let exactRequirement = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_required_components
                    WHERE namespace_id = ? AND owner_kind = ?
                      AND owner_digest = ? AND component_digest = ?
                      AND record_type = ? AND record_name = ?
                      AND engine_generation = ?
                      AND operation_id = ? AND event_hash IS ?
                      AND event_binding_key = ?
                    """,
                    bindings: identityBindings + [
                        .text(requirement.recordName),
                        .integer(requirement.engineGeneration),
                        .text(operationBinding),
                        eventHashBinding,
                        .text(eventBindingKey),
                    ]
                )
                let anyRequirement = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_required_components
                    WHERE namespace_id = ? AND owner_kind = ?
                      AND owner_digest = ? AND component_digest = ?
                      AND record_type = ?
                    """,
                    bindings: identityBindings
                )
                guard exactRequirement == 1 || anyRequirement == 0 else {
                    throw JournalManagedStoreError.remoteRequirementMismatch
                }
                if exactRequirement == 0 {
                    try executePrepared(
                        database,
                        sql: """
                        INSERT INTO remote_required_components (
                            namespace_id, owner_kind, owner_digest,
                            component_digest, record_type, record_name,
                            engine_generation, operation_id, event_hash,
                            event_binding_key
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        bindings: identityBindings + [
                            .text(requirement.recordName),
                            .integer(requirement.engineGeneration),
                            .text(operationBinding),
                            eventHashBinding,
                            .text(eventBindingKey),
                        ]
                    )
                    inserted = true
                }

                try executePrepared(
                    database,
                    sql: """
                    INSERT INTO remote_delivery_scheduler (
                        namespace_id, consecutive_text_records, updated_at_ms
                    )
                    SELECT namespace_id, 0, updated_at_ms
                    FROM journal_scope WHERE namespace_id = ?
                    ON CONFLICT(namespace_id) DO NOTHING
                    """,
                    bindings: [.text(requirement.namespaceID)]
                )
                let exactDelivery = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_component_delivery
                    WHERE namespace_id = ? AND owner_kind = ?
                      AND owner_digest = ? AND component_digest = ?
                      AND record_type = ? AND delivery_class = ?
                      AND encoded_byte_count = ? AND media_byte_count = ?
                    """,
                    bindings: identityBindings + [
                        .integer(Int64(requirement.deliveryClass.rawValue)),
                        .integer(requirement.encodedByteCount),
                        .integer(requirement.mediaByteCount),
                    ]
                )
                let anyDelivery = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_component_delivery
                    WHERE namespace_id = ? AND owner_kind = ?
                      AND owner_digest = ? AND component_digest = ?
                      AND record_type = ?
                    """,
                    bindings: identityBindings
                )
                let unknownDelivery = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM remote_component_delivery
                    WHERE namespace_id = ? AND owner_kind = ?
                      AND owner_digest = ? AND component_digest = ?
                      AND record_type = ? AND cost_state = 0
                    """,
                    bindings: identityBindings
                )
                guard exactDelivery == 1
                        || unknownDelivery == 1
                        || (anyDelivery == 0 && exactRequirement == 0) else {
                    throw JournalManagedStoreError.remoteRequirementMismatch
                }
                if unknownDelivery == 1 {
                    try executePrepared(
                        database,
                        sql: """
                        UPDATE remote_component_delivery
                        SET cost_state = 1, delivery_class = ?,
                            encoded_byte_count = ?, media_byte_count = ?
                        WHERE namespace_id = ? AND owner_kind = ?
                          AND owner_digest = ? AND component_digest = ?
                          AND record_type = ? AND cost_state = 0
                        """,
                        bindings: [
                            .integer(Int64(requirement.deliveryClass.rawValue)),
                            .integer(requirement.encodedByteCount),
                            .integer(requirement.mediaByteCount),
                        ] + identityBindings
                    )
                    guard sqlite3_changes(database) == 1 else {
                        throw JournalManagedStoreError.remoteRequirementMismatch
                    }
                    inserted = true
                } else if exactDelivery == 0 {
                    let enqueueOrder = try scalar(
                        database,
                        sql: """
                        SELECT COALESCE(MAX(enqueue_order), 0) + 1
                        FROM remote_component_delivery
                        WHERE namespace_id = ?
                        """,
                        bindings: [.text(requirement.namespaceID)]
                    )
                    let createdAt = try scalar(
                        database,
                        sql: """
                        SELECT created_at_ms FROM sync_outbox
                        WHERE namespace_id = ? AND operation_id = ?
                        """,
                        bindings: [
                            .text(requirement.namespaceID),
                            .text(operationBinding),
                        ]
                    )
                    guard enqueueOrder > 0, createdAt >= 0 else {
                        throw JournalManagedStoreError.remoteRequirementMismatch
                    }
                    try executePrepared(
                        database,
                        sql: """
                        INSERT INTO remote_component_delivery (
                            namespace_id, owner_kind, owner_digest,
                            component_digest, record_type,
                            cost_state, delivery_class,
                            encoded_byte_count, media_byte_count,
                            enqueue_order, state, claim_count, retry_count,
                            attempt_history_state,
                            known_claim_count, known_retry_count,
                            attempt_count, next_attempt_at_ms, last_error_class,
                            lease_account_scope_digest, lease_engine_generation,
                            lease_token, lease_expires_at_ms,
                            created_at_ms, updated_at_ms
                        ) VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?, ?, 0, 0, 0,
                                  1, 0, 0, 0, NULL, NULL,
                                  NULL, NULL, NULL, NULL, ?, ?)
                        """,
                        bindings: identityBindings + [
                            .integer(Int64(requirement.deliveryClass.rawValue)),
                            .integer(requirement.encodedByteCount),
                            .integer(requirement.mediaByteCount),
                            .integer(Int64(enqueueOrder)),
                            .integer(Int64(createdAt)),
                            .integer(Int64(createdAt)),
                        ]
                    )
                    inserted = true
                }
            }
        return inserted
    }

    /// Fixture-level closure primitive retained for Core migration/backup
    /// tests. Production transports must use the lease-fenced atomic
    /// `applyRemoteDeliveryResults` API.
    func acknowledgeRemoteComponent(
        _ acknowledgement: JournalManagedRemoteAcknowledgement
    ) throws -> JournalManagedMutationOutcome {
        guard acknowledgement.namespaceID == namespaceID,
              Self.isCanonicalDigest(acknowledgement.ownerDigest),
              Self.isCanonicalDigest(acknowledgement.logicalDigest),
              !acknowledgement.recordType.isEmpty,
              !acknowledgement.recordName.isEmpty,
              acknowledgement.engineGeneration > 0,
              acknowledgement.acknowledgedAtMilliseconds >= 0 else {
            throw JournalManagedStoreError.invalidMutation
        }
        guard Self.isValidRemoteOwnerBinding(
            ownerKind: acknowledgement.ownerKind,
            ownerDigest: acknowledgement.ownerDigest,
            operationID: acknowledgement.operationID,
            eventHash: acknowledgement.eventHash
        ) else {
            throw JournalManagedStoreError.invalidRemoteOwnerBinding
        }
        let database = try requireDatabase()
        let operationBinding = acknowledgement.operationID!
        let eventHashBinding = acknowledgement.eventHash.map(SQLiteBinding.text) ?? .null
        let eventBindingKey = acknowledgement.eventHash ?? Self.absentEventBindingDigest
        let requirementBindings: [SQLiteBinding] = [
            .text(acknowledgement.namespaceID),
            .integer(Int64(acknowledgement.ownerKind.rawValue)),
            .text(acknowledgement.ownerDigest),
            .text(acknowledgement.logicalDigest),
            .text(acknowledgement.recordType),
            .text(acknowledgement.recordName),
            .integer(acknowledgement.engineGeneration),
            .text(operationBinding),
            eventHashBinding,
            .text(eventBindingKey),
        ]
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            let exactRequirement = try scalar(
                database,
                sql: """
                SELECT COUNT(*)
                FROM remote_required_components r
                JOIN cloud_record_map m
                  ON m.namespace_id = r.namespace_id
                 AND m.logical_digest = r.component_digest
                 AND m.record_type = r.record_type
                 AND m.record_name = r.record_name
                 AND m.engine_generation = r.engine_generation
                WHERE r.namespace_id = ? AND r.owner_kind = ?
                  AND r.owner_digest = ? AND r.component_digest = ?
                  AND r.record_type = ? AND r.record_name = ?
                  AND r.engine_generation = ?
                  AND r.operation_id = ? AND r.event_hash IS ?
                  AND r.event_binding_key = ?
                """,
                bindings: requirementBindings
            )
            guard exactRequirement == 1 else {
                throw JournalManagedStoreError.remoteRequirementMismatch
            }
            let existing = try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM remote_component_ack
                WHERE namespace_id = ? AND owner_kind = ?
                  AND owner_digest = ? AND logical_digest = ?
                  AND record_type = ? AND record_name = ?
                  AND engine_generation = ? AND operation_id = ?
                  AND event_hash IS ? AND event_binding_key = ?
                  AND server_change_tag IS ?
                """,
                bindings: requirementBindings + [
                    acknowledgement.serverChangeTag
                        .map(SQLiteBinding.text) ?? .null,
                ]
            )
            guard existing == 0 || existing == 1 else {
                throw JournalManagedStoreError.remoteRequirementMismatch
            }

            try executePrepared(
                database,
                sql: """
                UPDATE cloud_record_map
                SET change_tag = ?, remote_state = 1,
                    acknowledged_at_ms = COALESCE(acknowledged_at_ms, ?)
                WHERE namespace_id = ? AND logical_digest = ?
                  AND record_type = ? AND record_name = ?
                  AND engine_generation = ?
                  AND (remote_state = 0
                       OR (remote_state = 1 AND change_tag IS ?))
                """,
                bindings: [
                    acknowledgement.serverChangeTag
                        .map(SQLiteBinding.text) ?? .null,
                    .integer(acknowledgement.acknowledgedAtMilliseconds),
                    .text(acknowledgement.namespaceID),
                    .text(acknowledgement.logicalDigest),
                    .text(acknowledgement.recordType),
                    .text(acknowledgement.recordName),
                    .integer(acknowledgement.engineGeneration),
                    acknowledgement.serverChangeTag
                        .map(SQLiteBinding.text) ?? .null,
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.remoteRequirementMismatch
            }
            if existing == 0 {
                try executePrepared(
                    database,
                    sql: """
                    INSERT INTO remote_component_ack (
                        namespace_id, owner_kind, owner_digest, logical_digest,
                        record_type, record_name, engine_generation,
                        operation_id, event_hash, event_binding_key,
                        server_change_tag, acknowledged_at_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: Array(requirementBindings.prefix(7)) + [
                        requirementBindings[7],
                        requirementBindings[8],
                        requirementBindings[9],
                        acknowledgement.serverChangeTag
                            .map(SQLiteBinding.text) ?? .null,
                        .integer(acknowledgement.acknowledgedAtMilliseconds),
                    ]
                )
            }
            try executePrepared(
                database,
                sql: """
                UPDATE remote_component_delivery
                SET state = 2, next_attempt_at_ms = NULL,
                    last_error_class = NULL,
                    lease_account_scope_digest = NULL,
                    lease_engine_generation = NULL,
                    lease_token = NULL, lease_expires_at_ms = NULL,
                    updated_at_ms = MAX(updated_at_ms, ?)
                WHERE namespace_id = ? AND owner_kind = ?
                  AND owner_digest = ? AND component_digest = ?
                  AND record_type = ? AND state IN (0, 1, 2)
                """,
                bindings: [
                    .integer(acknowledgement.acknowledgedAtMilliseconds),
                ] + Array(requirementBindings.prefix(5))
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedStoreError.remoteRequirementMismatch
            }
            _ = try reconcileRemoteOutboxAggregate(
                operationID: operationBinding,
                observedAtMilliseconds:
                    acknowledgement.acknowledgedAtMilliseconds,
                database: database
            )
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return existing == 0 ? .committed : .alreadyCommitted
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    public func remoteOwnerStatus(
        ownerKind: JournalManagedRemoteOwnerKind,
        ownerDigest: String
    ) throws -> JournalManagedRemoteOwnerStatus {
        guard let namespaceID,
              Self.isCanonicalDigest(ownerDigest) else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        let bindings: [SQLiteBinding] = [
            .text(namespaceID),
            .integer(Int64(ownerKind.rawValue)),
            .text(ownerDigest),
        ]
        let requiredCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM remote_required_components
            WHERE namespace_id = ? AND owner_kind = ? AND owner_digest = ?
            """,
            bindings: bindings
        )
        guard requiredCount > 0 else { return .unknown }
        let acknowledgedCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM remote_component_ack
            WHERE namespace_id = ? AND owner_kind = ? AND owner_digest = ?
            """,
            bindings: bindings
        )
        guard acknowledgedCount <= requiredCount else {
            throw JournalManagedStoreError.remoteClosureIncomplete
        }
        return acknowledgedCount == requiredCount
            ? .acknowledged(required: requiredCount)
            : .pending(required: requiredCount, acknowledged: acknowledgedCount)
    }

    public func loadSyncEngineState(
        accountScopeDigest: String,
        zoneName: String
    ) throws -> JournalManagedSyncEngineState? {
        let database = try requireDatabase()
        guard Self.isCanonicalDigest(accountScopeDigest),
              !zoneName.isEmpty,
              try scopeAccountScopeDigest(database) == accountScopeDigest else {
            throw JournalManagedStoreError.invalidMutation
        }
        return try syncEngineState(
            database,
            accountScopeDigest: accountScopeDigest,
            zoneName: zoneName
        )
    }

    /// Persists a healthy opaque remote-engine state update with no delivered
    /// records, such as an empty exact-zone fetch or internal scheduler change.
    /// Delivered records must continue to use `applyInboundBatch` so inbox
    /// durability and the covering state remain one SQLite transaction.
    public func persistSyncEngineState(
        _ engineState: JournalManagedSyncEngineState,
        failurePoint: JournalManagedSyncEngineStateTransactionPoint? = nil
    ) throws -> JournalManagedMutationOutcome {
        let database = try requireDatabase()
        try validateSyncEngineState(engineState, database: database)
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            let changed = try upsertSyncEngineState(
                engineState,
                database: database
            )
            try injectSyncEngineState(
                .beforeCommit,
                requested: failurePoint
            )
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return changed ? .committed : .alreadyCommitted
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    public func applyInboundBatch(
        envelopes: [JournalManagedInboxEnvelope],
        engineState: JournalManagedSyncEngineState,
        failurePoint: JournalManagedInboundTransactionPoint? = nil
    ) throws -> JournalManagedMutationOutcome {
        guard !envelopes.isEmpty,
              envelopes.allSatisfy({
                  $0.namespaceID == namespaceID
                    && !$0.recordName.isEmpty
                    && !$0.recordType.isEmpty
                    && !$0.encodedTransport.isEmpty
                    && $0.receiveGeneration == engineState.engineGeneration
                    && $0.receivedAtMilliseconds >= 0
              }),
              Set(envelopes.map(\.recordName)).count == envelopes.count else {
            throw JournalManagedStoreError.invalidMutation
        }
        let database = try requireDatabase()
        try validateSyncEngineState(engineState, database: database)
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            var inserted = false
            for envelope in envelopes {
                let exact = try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM cloud_inbox
                    WHERE namespace_id = ? AND record_name = ?
                      AND record_type = ? AND encoded_transport = ?
                      AND receive_generation = ?
                      AND validation_state = ? AND received_at_ms = ?
                    """,
                    bindings: [
                        .text(envelope.namespaceID),
                        .text(envelope.recordName),
                        .text(envelope.recordType),
                        .blob(envelope.encodedTransport),
                        .integer(envelope.receiveGeneration),
                        .integer(Int64(envelope.validationState)),
                        .integer(envelope.receivedAtMilliseconds),
                    ]
                )
                if exact == 1 { continue }
                try executePrepared(
                    database,
                    sql: """
                    INSERT INTO cloud_inbox (
                        namespace_id, record_name, record_type,
                        encoded_transport, receive_generation,
                        validation_state, received_at_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .text(envelope.namespaceID),
                        .text(envelope.recordName),
                        .text(envelope.recordType),
                        .blob(envelope.encodedTransport),
                        .integer(envelope.receiveGeneration),
                        .integer(Int64(envelope.validationState)),
                        .integer(envelope.receivedAtMilliseconds),
                    ]
                )
                inserted = true
            }
            try injectInbound(.afterInboxBeforeEngineState, requested: failurePoint)

            if try upsertSyncEngineState(engineState, database: database) {
                inserted = true
            }
            try injectInbound(.beforeCommit, requested: failurePoint)
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return inserted ? .committed : .alreadyCommitted
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    /// Durably stages transport-neutral readable-text components and, when a
    /// complete canonical closure is present, materializes graph/projection
    /// state in the same SQLite transaction as inbox disposition and the
    /// covering engine state. This path deliberately creates no outbound,
    /// export, ACK, media, shipping, or repository authority.
    public func applyReadableTextInboundBatch(
        components: [JournalManagedReadableTextInboundComponent],
        engineState: JournalManagedSyncEngineState,
        failurePoint: JournalManagedReadableTextInboundTransactionPoint? = nil
    ) throws -> JournalManagedReadableTextInboundOutcome {
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        guard !components.isEmpty,
              components.allSatisfy({ $0.namespaceID == namespaceID }) else {
            throw JournalManagedReadableTextInboundError.scopeMismatch
        }
        let database = try requireDatabase()
        guard engineState.namespaceID == namespaceID,
              try scopeAccountScopeDigest(database)
                == engineState.accountScopeDigest else {
            throw JournalManagedReadableTextInboundError.scopeMismatch
        }
        do {
            try validateSyncEngineState(engineState, database: database)
        } catch {
            throw JournalManagedReadableTextInboundError.invalidComponent
        }
        let allowedKinds: Set<SyncComponentKind> = [
            .operationRoot, .operationPage, .eventEnvelope, .eventChunk,
        ]
        guard components.allSatisfy({ component in
            allowedKinds.contains(component.component.kind)
                && !component.opaqueRecordName.isEmpty
                && component.opaqueRecordName.utf8.count <= 512
                && !component.canonicalPayload.isEmpty
                && component.canonicalPayload.count <= 8 * 1_024 * 1_024
                && component.receiveGeneration == engineState.engineGeneration
                && component.receivedAtMilliseconds >= 0
                && JournalManagedTextWireCodec.componentLogicalDigest(
                    kind: component.component.kind,
                    canonicalPayload: component.canonicalPayload
                ) == component.component.logicalDigest
        }) else {
            if components.contains(where: {
                JournalManagedTextWireCodec.componentLogicalDigest(
                    kind: $0.component.kind,
                    canonicalPayload: $0.canonicalPayload
                ) != $0.component.logicalDigest
            }) {
                throw JournalManagedReadableTextInboundError
                    .componentDigestMismatch
            }
            throw JournalManagedReadableTextInboundError.invalidComponent
        }
        guard Set(components.map(\.component)).count == components.count,
              Set(components.map(\.opaqueRecordName)).count
                == components.count else {
            throw JournalManagedReadableTextInboundError.invalidComponent
        }

        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            var changed = false
            for component in components.sorted(by: {
                $0.component < $1.component
            }) {
                let metadata = try validateReadableTextInboundPayload(
                    component
                )
                try registerReadableTextInboundComponentIdentity(
                    component,
                    metadata: metadata,
                    database: database
                )
                try registerReadableTextInboundTransportMembership(
                    metadata,
                    namespaceID: namespaceID,
                    database: database
                )
                let fences = try readableTextInboundQuarantineFences(
                    metadata: metadata,
                    namespaceID: namespaceID,
                    database: database
                )
                if !fences.isEmpty {
                    for fence in fences {
                        try quarantineReadableTextInboundComponentBeforeStage(
                            component,
                            metadata: metadata,
                            fenceEntryID: fence.entryID,
                            purgeID: fence.purgeID,
                            database: database
                        )
                    }
                    try quarantineAlreadyStagedReadableTextInboundOperation(
                        operationID: metadata.operationID,
                        fences: fences,
                        namespaceID: namespaceID,
                        database: database
                    )
                    changed = true
                    continue
                }
                if try stageReadableTextInboundComponent(
                    component,
                    database: database
                ) {
                    changed = true
                }
            }
            try injectReadableTextInbound(.afterInbox, requested: failurePoint)

            if try quarantinePurgeDominatedReadableTextInbound(
                namespaceID: namespaceID,
                engineState: engineState,
                database: database
            ) {
                changed = true
            }
            let staged = try readableTextInboundComponents(
                database,
                namespaceID: namespaceID
            )
            let byID = Dictionary(
                uniqueKeysWithValues: staged.map { ($0.component, $0) }
            )
            let roots = staged.filter {
                $0.component.kind == .operationRoot && $0.disposition == 0
            }.sorted { $0.component < $1.component }
            var closures: [JournalManagedReadableTextMaterializedClosure] = []
            for root in roots {
                if let closure = try JournalManagedReadableTextInboundAssembler
                    .assemble(
                        root: root,
                        namespaceID: namespaceID,
                        components: byID
                    ) {
                    closures.append(closure)
                }
            }
            try injectReadableTextInbound(
                .afterAssembly,
                requested: failurePoint
            )

            var materialized = false
            var reconciledExisting = false
            var pending = closures
            var madeProgress = true
            while madeProgress, !pending.isEmpty {
                madeProgress = false
                var nextPending:
                    [JournalManagedReadableTextMaterializedClosure] = []
                for closure in pending {
                    if try readableTextInboundExistingOperationMatches(
                        closure,
                        namespaceID: namespaceID,
                        database: database
                    ) {
                        try publishReadableTextInboundMaterialization(
                            closure,
                            namespaceID: namespaceID,
                            database: database
                        )
                        try injectReadableTextInbound(
                            .afterInboxDisposition,
                            requested: failurePoint
                        )
                        reconciledExisting = true
                        changed = true
                        madeProgress = true
                        continue
                    }
                    guard let mutation = try readableTextInboundMutation(
                        closure,
                        namespaceID: namespaceID,
                        database: database
                    ) else {
                        // The transport closure is complete, but one or more
                        // required ancestors have not yet become canonical in
                        // this store. Keep every component staged and retry
                        // after another root in this same transaction, or a
                        // later delivery, materializes the dependency.
                        nextPending.append(closure)
                        continue
                    }
                    try insertOperation(mutation, database: database)
                    try injectReadableTextInbound(
                        .afterOperation,
                        requested: failurePoint
                    )
                    for member in mutation.members {
                        try insertEvent(
                            member,
                            mutation: mutation,
                            database: database
                        )
                    }
                    for member in mutation.members {
                        try insertParents(
                            member,
                            mutation: mutation,
                            database: database
                        )
                    }
                    for (ordinal, eventHash) in closure
                        .operationMemberEventHashes.enumerated() {
                        guard let member = mutation.members.first(where: {
                            $0.eventHash == eventHash
                        }) else {
                            throw JournalManagedReadableTextInboundError
                                .invalidClosure
                        }
                        try insertOperationMember(
                            member,
                            ordinal: ordinal,
                            mutation: mutation,
                            database: database
                        )
                    }
                    try completeOperation(mutation, database: database)
                    try injectReadableTextInbound(
                        .afterEventsAndParents,
                        requested: failurePoint
                    )

                    for member in mutation.members {
                        try updateHeadCandidates(
                            member,
                            mutation: mutation,
                            database: database
                        )
                    }
                    try injectReadableTextInbound(
                        .afterHeadsAndConflicts,
                        requested: failurePoint
                    )
                    for entryID in Set(mutation.members.map(\.entryID)).sorted() {
                        try rebuildReadableTextInboundProjection(
                            entryID: entryID,
                            generation: mutation.members
                                .filter { $0.entryID == entryID }
                                .map(\.projectionGeneration)
                                .max() ?? 1,
                            database: database
                        )
                    }
                    try injectReadableTextInbound(
                        .afterProjection,
                        requested: failurePoint
                    )

                    try publishReadableTextInboundMaterialization(
                        closure,
                        namespaceID: namespaceID,
                        database: database
                    )
                    try injectReadableTextInbound(
                        .afterInboxDisposition,
                        requested: failurePoint
                    )
                    materialized = true
                    changed = true
                    madeProgress = true
                }
                pending = nextPending
            }

            if try upsertSyncEngineState(engineState, database: database) {
                changed = true
            }
            try injectReadableTextInbound(
                .afterEngineState,
                requested: failurePoint
            )
            try injectReadableTextInbound(.beforeCommit, requested: failurePoint)
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            if materialized { return .materialized }
            if reconciledExisting, pending.isEmpty {
                return .alreadyCommitted
            }
            return changed ? .staged : .alreadyCommitted
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    private func quarantinePurgeDominatedReadableTextInbound(
        namespaceID: String,
        engineState: JournalManagedSyncEngineState,
        database: OpaquePointer
    ) throws -> Bool {
        _ = engineState
        let rows = try readableTextInboundComponents(
            database,
            namespaceID: namespaceID
        )
        guard !rows.isEmpty else { return false }
        var changed = false
        var quarantinedOperations = Set<String>()
        for row in rows {
            let component = JournalManagedReadableTextInboundComponent(
                namespaceID: namespaceID,
                component: row.component,
                opaqueRecordName: row.opaqueRecordName,
                canonicalPayload: row.canonicalPayload,
                receiveGeneration: row.receiveGeneration,
                receivedAtMilliseconds: row.receivedAtMilliseconds
            )
            let metadata = try validateReadableTextInboundPayload(component)
            guard !quarantinedOperations.contains(metadata.operationID) else {
                continue
            }
            let fences = try readableTextInboundQuarantineFences(
                    metadata: metadata,
                    namespaceID: namespaceID,
                    database: database
            )
            guard !fences.isEmpty else {
                continue
            }
            try quarantineAlreadyStagedReadableTextInboundOperation(
                operationID: metadata.operationID,
                fences: fences,
                namespaceID: namespaceID,
                database: database
            )
            quarantinedOperations.insert(metadata.operationID)
            changed = true
        }
        return changed
    }

    private func readableTextInboundComponentsBelongingToRoot(
        _ rootRow: JournalManagedReadableTextStagedComponent,
        namespaceID: String,
        components: [SyncComponentID:
            JournalManagedReadableTextStagedComponent]
    ) throws -> Set<SyncComponentID> {
        let root = try JournalManagedTextOperationRootV1
            .decodeCanonicalJSONData(rootRow.canonicalPayload)
        guard root.journalNamespaceID == namespaceID else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        var result: Set<SyncComponentID> = [rootRow.component]
        for pageDigest in root.pageLogicalDigests {
            let pageID = try SyncComponentID(
                kind: .operationPage,
                logicalDigest: pageDigest
            )
            guard let pageRow = components[pageID] else { continue }
            result.insert(pageID)
            let page = try JournalManagedTextOperationPageV1
                .decodeCanonicalJSONData(pageRow.canonicalPayload)
            guard page.operationID == root.operationID else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            for member in page.members {
                let envelopeID = try SyncComponentID(
                    kind: .eventEnvelope,
                    logicalDigest: member.envelopeLogicalDigest
                )
                guard let envelopeRow = components[envelopeID] else {
                    continue
                }
                result.insert(envelopeID)
                let envelope = try JournalManagedTextEventEnvelopeV1
                    .decodeCanonicalJSONData(envelopeRow.canonicalPayload)
                for digest in envelope.chunkLogicalDigests ?? [] {
                    let chunkID = try SyncComponentID(
                        kind: .eventChunk,
                        logicalDigest: digest
                    )
                    if components[chunkID] != nil {
                        result.insert(chunkID)
                    }
                }
            }
        }
        return result
    }

    private func readableTextInboundQuarantineEvidence(
        namespaceID: String,
        componentKind: String,
        componentDigest: String,
        opaqueRecordNameDigest: String,
        operationID: String,
        entryID: String,
        eventHash: String?,
        transportEntrySetDigest: String,
        purgeID: String,
        firstReceiveGeneration: Int64,
        firstReceivedAtMilliseconds: Int64,
        receiveGeneration: Int64,
        quarantinedAtMilliseconds: Int64
    ) throws -> Data {
        let payload = ManagedReadableTextInboundQuarantineReceiptPayload(
            schemaVersion: 2,
            namespaceID: namespaceID,
            componentKind: componentKind,
            componentDigest: componentDigest,
            opaqueRecordNameDigest: opaqueRecordNameDigest,
            operationID: operationID,
            entryID: entryID,
            eventHash: eventHash,
            transportEntrySetDigest: transportEntrySetDigest,
            purgeID: purgeID,
            firstReceiveGeneration: firstReceiveGeneration,
            firstReceivedAtMilliseconds: firstReceivedAtMilliseconds,
            receiveGeneration: receiveGeneration,
            quarantinedAtMilliseconds: quarantinedAtMilliseconds
        )
        let payloadData = try canonicalDraftPromotionJSON(payload)
        return try canonicalDraftPromotionJSON(
            ManagedReadableTextInboundQuarantineReceipt(
                payload: payload,
                receiptDigest: legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundQuarantineReceipt.v1",
                    data: payloadData
                )
            )
        )
    }

    private func decodeReadableTextInboundQuarantineReceipt(
        _ data: Data
    ) throws -> ManagedReadableTextInboundQuarantineReceiptPayload {
        let receipt: ManagedReadableTextInboundQuarantineReceipt
        do {
            receipt = try JSONDecoder().decode(
                ManagedReadableTextInboundQuarantineReceipt.self,
                from: data
            )
            let canonicalPayload = try canonicalDraftPromotionJSON(
                receipt.payload
            )
            guard receipt.payload.schemaVersion == 2,
                  SyncComponentKind(
                    rawValue: receipt.payload.componentKind
                  ) != nil,
                  Self.isCanonicalDigest(
                    receipt.payload.componentDigest
                  ),
                  Self.isCanonicalDigest(
                    receipt.payload.opaqueRecordNameDigest
                  ),
                  receipt.payload.eventHash.map(
                    Self.isCanonicalDigest
                  ) ?? true,
                  Self.isCanonicalDigest(
                    receipt.payload.transportEntrySetDigest
                  ),
                  receipt.payload.firstReceiveGeneration > 0,
                  receipt.payload.firstReceivedAtMilliseconds >= 0,
                  receipt.payload.receiveGeneration
                    >= receipt.payload.firstReceiveGeneration,
                  receipt.payload.receiveGeneration > 0,
                  receipt.payload.quarantinedAtMilliseconds >= 0,
                  try canonicalDraftPromotionJSON(receipt) == data,
                  receipt.receiptDigest == legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundQuarantineReceipt.v1",
                    data: canonicalPayload
                  ) else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        } catch let error as JournalManagedReadableTextInboundError {
            throw error
        } catch {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        return receipt.payload
    }

    public func readableTextInboundCounts()
        throws -> JournalManagedReadableTextInboundCounts {
        let database = try requireDatabase()
        return JournalManagedReadableTextInboundCounts(
            stagedComponentCount: try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE disposition = 0
                """
            ),
            materializedComponentCount: try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE disposition = 1
                """
            ),
            engineStateCount: try scalar(
                database,
                sql: "SELECT COUNT(*) FROM sync_engine_state"
            )
        )
    }

    private func registerReadableTextInboundComponentIdentity(
        _ component: JournalManagedReadableTextInboundComponent,
        metadata: ManagedReadableTextInboundComponentMetadata,
        database: OpaquePointer
    ) throws {
        let identity = try readableTextInboundComponentIdentity(
            component,
            metadata: metadata
        )
        try executePrepared(
            database,
            sql: """
            INSERT INTO readable_text_inbound_component_identity (
                namespace_id, component_kind, component_digest,
                opaque_record_name_digest, operation_id,
                transport_entry_set_digest, first_receive_generation,
                first_received_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT DO NOTHING
            """,
            bindings: [
                .text(component.namespaceID), .text(identity.componentKind),
                .text(identity.componentDigest),
                .text(identity.opaqueRecordNameDigest),
                .text(identity.operationID),
                .text(identity.transportEntrySetDigest),
                .integer(component.receiveGeneration),
                .integer(component.receivedAtMilliseconds),
            ]
        )
        let statement = try prepare(
            database,
            sql: """
            SELECT component_kind, component_digest,
                   opaque_record_name_digest, operation_id,
                   transport_entry_set_digest, first_receive_generation
            FROM readable_text_inbound_component_identity
            WHERE namespace_id = ? AND (
                (component_kind = ? AND component_digest = ?)
                OR opaque_record_name_digest = ?
            )
            ORDER BY component_kind, component_digest
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(component.namespaceID, to: statement, at: 1)
        try bind(identity.componentKind, to: statement, at: 2)
        try bind(identity.componentDigest, to: statement, at: 3)
        try bind(identity.opaqueRecordNameDigest, to: statement, at: 4)
        guard sqlite3_step(statement) == SQLITE_ROW,
              try columnText(statement, at: 0) == identity.componentKind,
              try columnText(statement, at: 1) == identity.componentDigest,
              try columnText(statement, at: 2)
                == identity.opaqueRecordNameDigest,
              try columnText(statement, at: 3) == identity.operationID,
              try columnText(statement, at: 4)
                == identity.transportEntrySetDigest,
              component.receiveGeneration
                >= sqlite3_column_int64(statement, 5),
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
    }

    private func readableTextInboundComponentIdentity(
        _ component: JournalManagedReadableTextInboundComponent,
        metadata: ManagedReadableTextInboundComponentMetadata
    ) throws -> ManagedReadableTextInboundComponentIdentity {
        ManagedReadableTextInboundComponentIdentity(
            componentKind: component.component.kind.rawValue,
            componentDigest: component.component.logicalDigest,
            opaqueRecordNameDigest: legacyDigest(
                domain:
                    "LocalJournal.ManagedReadableTextInboundOpaqueRecordName.v1",
                data: Data(component.opaqueRecordName.utf8)
            ),
            operationID: metadata.operationID,
            transportEntrySetDigest: legacyDigest(
                domain:
                    "LocalJournal.ManagedReadableTextInboundTransportEntrySet.v1",
                data: try canonicalDraftPromotionJSON(
                    metadata.operationEntryIDs
                )
            )
        )
    }

    private func readableTextInboundComponentIdentityAudit(
        _ identity: ManagedReadableTextInboundComponentIdentity,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> ManagedReadableTextInboundComponentIdentityAudit {
        let statement = try prepare(
            database,
            sql: """
            SELECT first_receive_generation, first_received_at_ms
            FROM readable_text_inbound_component_identity
            WHERE namespace_id = ? AND component_kind = ?
              AND component_digest = ?
              AND opaque_record_name_digest = ?
              AND operation_id = ? AND transport_entry_set_digest = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(identity.componentKind, to: statement, at: 2)
        try bind(identity.componentDigest, to: statement, at: 3)
        try bind(identity.opaqueRecordNameDigest, to: statement, at: 4)
        try bind(identity.operationID, to: statement, at: 5)
        try bind(identity.transportEntrySetDigest, to: statement, at: 6)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let audit = ManagedReadableTextInboundComponentIdentityAudit(
            firstReceiveGeneration:
                sqlite3_column_int64(statement, 0),
            firstReceivedAtMilliseconds:
                sqlite3_column_int64(statement, 1)
        )
        guard audit.firstReceiveGeneration > 0,
              audit.firstReceivedAtMilliseconds >= 0,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        return audit
    }

    private func registerReadableTextInboundTransportMembership(
        _ metadata: ManagedReadableTextInboundComponentMetadata,
        namespaceID: String,
        database: OpaquePointer
    ) throws {
        let entries = metadata.operationEntryIDs
        guard !entries.isEmpty,
              Set(entries).count == entries.count,
              entries == entries.sorted() else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let digest = legacyDigest(
            domain:
                "LocalJournal.ManagedReadableTextInboundTransportEntrySet.v1",
            data: try canonicalDraftPromotionJSON(entries)
        )
        for entryID in entries {
            try executePrepared(
                database,
                sql: """
                INSERT OR IGNORE INTO
                    readable_text_inbound_transport_entry_membership (
                        namespace_id, transport_entry_set_digest, entry_id
                    ) VALUES (?, ?, ?)
                """,
                bindings: [
                    .text(namespaceID), .text(digest), .text(entryID),
                ]
            )
        }
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id
            FROM readable_text_inbound_transport_entry_membership
            WHERE namespace_id = ? AND transport_entry_set_digest = ?
            ORDER BY entry_id
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(digest, to: statement, at: 2)
        var stored: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            stored.append(try columnText(statement, at: 0))
        }
        guard stored == entries else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
    }

    private func stageReadableTextInboundComponent(
        _ component: JournalManagedReadableTextInboundComponent,
        database: OpaquePointer
    ) throws -> Bool {
        _ = try validateReadableTextInboundPayload(component)
        let statement = try prepare(
            database,
            sql: """
            SELECT component_kind, component_digest, opaque_record_name,
                   canonical_payload, receive_generation, received_at_ms,
                   disposition
            FROM readable_text_inbound_component
            WHERE namespace_id = ? AND (
                (component_kind = ? AND component_digest = ?)
                OR opaque_record_name = ?
            )
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(component.namespaceID, to: statement, at: 1)
        try bind(component.component.kind.rawValue, to: statement, at: 2)
        try bind(component.component.logicalDigest, to: statement, at: 3)
        try bind(component.opaqueRecordName, to: statement, at: 4)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE {
            try executePrepared(
                database,
                sql: """
                INSERT INTO readable_text_inbound_component (
                    namespace_id, component_kind, component_digest,
                    opaque_record_name, canonical_payload,
                    receive_generation, received_at_ms, disposition
                ) VALUES (?, ?, ?, ?, ?, ?, ?, 0)
                """,
                bindings: [
                    .text(component.namespaceID),
                    .text(component.component.kind.rawValue),
                    .text(component.component.logicalDigest),
                    .text(component.opaqueRecordName),
                    .blob(component.canonicalPayload),
                    .integer(component.receiveGeneration),
                    .integer(component.receivedAtMilliseconds),
                ]
            )
            return true
        }
        guard result == SQLITE_ROW,
              try columnText(statement, at: 0)
                == component.component.kind.rawValue,
              try columnText(statement, at: 1)
                == component.component.logicalDigest,
              try columnText(statement, at: 2)
                == component.opaqueRecordName,
              columnData(statement, at: 3) == component.canonicalPayload else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let storedGeneration = sqlite3_column_int64(statement, 4)
        let storedReceivedAt = sqlite3_column_int64(statement, 5)
        let disposition = sqlite3_column_int64(statement, 6)
        guard sqlite3_step(statement) == SQLITE_DONE,
              disposition == 0 || disposition == 1,
              component.receiveGeneration >= storedGeneration else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let nextReceivedAt = max(
            storedReceivedAt,
            component.receivedAtMilliseconds
        )
        guard component.receiveGeneration != storedGeneration
                || nextReceivedAt != storedReceivedAt else {
            return false
        }
        try executePrepared(
            database,
            sql: """
            UPDATE readable_text_inbound_component
            SET receive_generation = ?, received_at_ms = ?
            WHERE namespace_id = ? AND component_kind = ?
              AND component_digest = ?
              AND receive_generation = ? AND received_at_ms = ?
            """,
            bindings: [
                .integer(component.receiveGeneration),
                .integer(nextReceivedAt),
                .text(component.namespaceID),
                .text(component.component.kind.rawValue),
                .text(component.component.logicalDigest),
                .integer(storedGeneration), .integer(storedReceivedAt),
            ]
        )
        guard sqlite3_changes(database) == 1 else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        return true
    }

    private func validateReadableTextInboundPayload(
        _ component: JournalManagedReadableTextInboundComponent
    ) throws -> ManagedReadableTextInboundComponentMetadata {
        let payloadNamespace: String
        let metadata: ManagedReadableTextInboundComponentMetadata
        do {
            switch component.component.kind {
            case .operationRoot:
                let root = try JournalManagedTextOperationRootV1
                    .decodeCanonicalJSONData(component.canonicalPayload)
                payloadNamespace = root.journalNamespaceID
                metadata = ManagedReadableTextInboundComponentMetadata(
                    operationID: root.operationID.uuidString.lowercased(),
                    entryID: nil,
                    operationEntryIDs: root.operationEntryIDs,
                    eventHash: nil
                )
            case .operationPage:
                let page = try JournalManagedTextOperationPageV1
                    .decodeCanonicalJSONData(component.canonicalPayload)
                payloadNamespace = page.journalNamespaceID
                metadata = ManagedReadableTextInboundComponentMetadata(
                    operationID: page.operationID.uuidString.lowercased(),
                    entryID: nil,
                    operationEntryIDs:
                        page.transportOperationEntryIDs,
                    eventHash: nil
                )
            case .eventEnvelope:
                let envelope = try JournalManagedTextEventEnvelopeV1
                    .decodeCanonicalJSONData(component.canonicalPayload)
                payloadNamespace = envelope.journalNamespaceID
                metadata = ManagedReadableTextInboundComponentMetadata(
                    operationID:
                        envelope.operationID.uuidString.lowercased(),
                    entryID: envelope.entryID,
                    operationEntryIDs:
                        envelope.transportOperationEntryIDs,
                    eventHash: envelope.eventHash
                )
            case .eventChunk:
                let chunk = try JournalManagedTextEventChunkV1
                    .decodeCanonicalJSONData(component.canonicalPayload)
                payloadNamespace = chunk.journalNamespaceID
                metadata = ManagedReadableTextInboundComponentMetadata(
                    operationID:
                        chunk.operationID.uuidString.lowercased(),
                    entryID: chunk.entryID,
                    operationEntryIDs:
                        chunk.transportOperationEntryIDs,
                    eventHash: chunk.eventHash
                )
            default:
                throw JournalManagedReadableTextInboundError.invalidComponent
            }
        } catch let error as JournalManagedReadableTextInboundError {
            throw error
        } catch {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        guard payloadNamespace == component.namespaceID else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        return metadata
    }

    private func readableTextInboundQuarantineFences(
        metadata: ManagedReadableTextInboundComponentMetadata,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> [ManagedReadableTextInboundQuarantineFence] {
        let transportEntrySetDigest = legacyDigest(
            domain:
                "LocalJournal.ManagedReadableTextInboundTransportEntrySet.v1",
            data: try canonicalDraftPromotionJSON(
                metadata.operationEntryIDs
            )
        )
        let existing = try prepare(
            database,
            sql: """
            SELECT DISTINCT entry_id, purge_id,
                            transport_entry_set_digest
            FROM readable_text_inbound_quarantine
            WHERE namespace_id = ? AND operation_id = ?
            ORDER BY entry_id, purge_id
            """
        )
        defer { sqlite3_finalize(existing) }
        try bind(namespaceID, to: existing, at: 1)
        try bind(metadata.operationID, to: existing, at: 2)
        var fences = Set<ManagedReadableTextInboundQuarantineFence>()
        while true {
            let existingResult = sqlite3_step(existing)
            if existingResult == SQLITE_DONE { break }
            guard existingResult == SQLITE_ROW else {
                throw sqliteError(
                    existingResult,
                    diagnostic: .executeStatement
                )
            }
            let entryID = try columnText(existing, at: 0)
            let value = ManagedReadableTextInboundQuarantineFence(
                entryID: entryID,
                purgeID: try columnText(existing, at: 1)
            )
            guard metadata.operationEntryIDs.contains(entryID),
                  try columnText(existing, at: 2)
                    == transportEntrySetDigest else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            fences.insert(value)
        }

        for entryID in metadata.operationEntryIDs.sorted() {
            let fence = try prepare(
                database,
                sql: """
                SELECT purge_id FROM purge_fences
                WHERE namespace_id = ? AND entry_id = ?
                """
            )
            try bind(namespaceID, to: fence, at: 1)
            try bind(entryID, to: fence, at: 2)
            let result = sqlite3_step(fence)
            if result == SQLITE_ROW {
                let value = ManagedReadableTextInboundQuarantineFence(
                    entryID: entryID,
                    purgeID: try columnText(fence, at: 0)
                )
                guard sqlite3_step(fence) == SQLITE_DONE else {
                    sqlite3_finalize(fence)
                    throw JournalManagedReadableTextInboundError.storeConflict
                }
                fences.insert(value)
                sqlite3_finalize(fence)
                continue
            }
            sqlite3_finalize(fence)
            guard result == SQLITE_DONE else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
        }
        return fences.sorted {
            ($0.entryID, $0.purgeID) < ($1.entryID, $1.purgeID)
        }
    }

    private func quarantineReadableTextInboundComponentBeforeStage(
        _ component: JournalManagedReadableTextInboundComponent,
        metadata: ManagedReadableTextInboundComponentMetadata,
        fenceEntryID: String,
        purgeID: String,
        database: OpaquePointer
    ) throws {
        let opaqueNameDigest = legacyDigest(
            domain:
                "LocalJournal.ManagedReadableTextInboundOpaqueRecordName.v1",
            data: Data(component.opaqueRecordName.utf8)
        )
        let transportEntrySetDigest = legacyDigest(
            domain:
                "LocalJournal.ManagedReadableTextInboundTransportEntrySet.v1",
            data: try canonicalDraftPromotionJSON(
                metadata.operationEntryIDs
            )
        )
        let opaqueCollision = try prepare(
            database,
            sql: """
            SELECT component_kind, component_digest, operation_id,
                   transport_entry_set_digest
            FROM readable_text_inbound_quarantine
            WHERE namespace_id = ? AND opaque_record_name_digest = ?
            ORDER BY receive_generation
            """
        )
        defer { sqlite3_finalize(opaqueCollision) }
        try bind(component.namespaceID, to: opaqueCollision, at: 1)
        try bind(opaqueNameDigest, to: opaqueCollision, at: 2)
        while true {
            let result = sqlite3_step(opaqueCollision)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  try columnText(opaqueCollision, at: 0)
                    == component.component.kind.rawValue,
                  try columnText(opaqueCollision, at: 1)
                    == component.component.logicalDigest,
                  try columnText(opaqueCollision, at: 2)
                    == metadata.operationID,
                  try columnText(opaqueCollision, at: 3)
                    == transportEntrySetDigest else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        }
        let identity = try readableTextInboundComponentIdentity(
            component,
            metadata: metadata
        )
        let identityAudit = try readableTextInboundComponentIdentityAudit(
            identity,
            namespaceID: component.namespaceID,
            database: database
        )
        let evidence = try readableTextInboundQuarantineEvidence(
            namespaceID: component.namespaceID,
            componentKind: component.component.kind.rawValue,
            componentDigest: component.component.logicalDigest,
            opaqueRecordNameDigest: opaqueNameDigest,
            operationID: metadata.operationID,
            entryID: fenceEntryID,
            eventHash: metadata.eventHash,
            transportEntrySetDigest: transportEntrySetDigest,
            purgeID: purgeID,
            firstReceiveGeneration:
                identityAudit.firstReceiveGeneration,
            firstReceivedAtMilliseconds:
                identityAudit.firstReceivedAtMilliseconds,
            receiveGeneration: component.receiveGeneration,
            quarantinedAtMilliseconds:
                component.receivedAtMilliseconds
        )
        try executePrepared(
            database,
            sql: """
            INSERT INTO readable_text_inbound_quarantine (
                namespace_id, component_kind, component_digest,
                opaque_record_name_digest, operation_id, entry_id,
                event_hash, transport_entry_set_digest, purge_id,
                canonical_evidence, receive_generation, quarantined_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(
                namespace_id, component_kind, component_digest,
                entry_id, purge_id, receive_generation
            ) DO NOTHING
            """,
            bindings: [
                .text(component.namespaceID),
                .text(component.component.kind.rawValue),
                .text(component.component.logicalDigest),
                .text(opaqueNameDigest), .text(metadata.operationID),
                .text(fenceEntryID),
                metadata.eventHash.map(SQLiteBinding.text) ?? .null,
                .text(transportEntrySetDigest), .text(purgeID),
                .blob(evidence),
                .integer(component.receiveGeneration),
                .integer(component.receivedAtMilliseconds),
            ]
        )
        if sqlite3_changes(database) == 0 {
            guard try scalar(
                database,
                sql: """
                SELECT COUNT(*)
                FROM readable_text_inbound_quarantine
                WHERE namespace_id = ? AND component_kind = ?
                  AND component_digest = ?
                  AND opaque_record_name_digest = ?
                  AND operation_id = ? AND entry_id = ?
                  AND event_hash IS ? AND transport_entry_set_digest = ?
                  AND purge_id = ? AND canonical_evidence = ?
                  AND receive_generation = ? AND quarantined_at_ms = ?
                """,
                bindings: [
                    .text(component.namespaceID),
                    .text(component.component.kind.rawValue),
                    .text(component.component.logicalDigest),
                    .text(opaqueNameDigest), .text(metadata.operationID),
                    .text(fenceEntryID),
                    metadata.eventHash.map(SQLiteBinding.text) ?? .null,
                    .text(transportEntrySetDigest), .text(purgeID),
                    .blob(evidence),
                    .integer(component.receiveGeneration),
                    .integer(component.receivedAtMilliseconds),
                ]
            ) == 1 else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        }
        try insertPurgeReachability(
            namespaceID: component.namespaceID,
            entryID: fenceEntryID,
            purgeID: purgeID,
            copyKind: 4,
            copyDigest: component.component.logicalDigest,
            componentKind: component.component.kind.rawValue,
            observedAtMilliseconds: component.receivedAtMilliseconds,
            database: database
        )
        if let eventHash = metadata.eventHash {
            try insertPurgeReachability(
                namespaceID: component.namespaceID,
                entryID: fenceEntryID,
                purgeID: purgeID,
                copyKind: 4,
                copyDigest: eventHash,
                observedAtMilliseconds: component.receivedAtMilliseconds,
                database: database
            )
        }
    }

    private func quarantineAlreadyStagedReadableTextInboundOperation(
        operationID: String,
        fences: [ManagedReadableTextInboundQuarantineFence],
        namespaceID: String,
        database: OpaquePointer
    ) throws {
        guard !fences.isEmpty else { return }
        let staged = try readableTextInboundComponents(
            database,
            namespaceID: namespaceID
        )
        for row in staged {
            let component = JournalManagedReadableTextInboundComponent(
                namespaceID: namespaceID,
                component: row.component,
                opaqueRecordName: row.opaqueRecordName,
                canonicalPayload: row.canonicalPayload,
                receiveGeneration: row.receiveGeneration,
                receivedAtMilliseconds: row.receivedAtMilliseconds
            )
            let metadata = try validateReadableTextInboundPayload(component)
            guard metadata.operationID == operationID else { continue }
            for fence in fences {
                try quarantineReadableTextInboundComponentBeforeStage(
                    component,
                    metadata: metadata,
                    fenceEntryID: fence.entryID,
                    purgeID: fence.purgeID,
                    database: database
                )
            }
            try executePrepared(
                database,
                sql: """
                DELETE FROM readable_text_inbound_component
                WHERE namespace_id = ? AND component_kind = ?
                  AND component_digest = ?
                """,
                bindings: [
                    .text(namespaceID),
                    .text(row.component.kind.rawValue),
                    .text(row.component.logicalDigest),
                ]
            )
            guard sqlite3_changes(database) == 1 else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        }
    }

    private func readableTextInboundComponents(
        _ database: OpaquePointer,
        namespaceID: String
    ) throws -> [JournalManagedReadableTextStagedComponent] {
        let statement = try prepare(
            database,
            sql: """
            SELECT component_kind, component_digest, opaque_record_name,
                   canonical_payload, receive_generation, received_at_ms,
                   disposition
            FROM readable_text_inbound_component
            WHERE namespace_id = ?
            ORDER BY component_kind, component_digest
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        var rows: [JournalManagedReadableTextStagedComponent] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  let kind = SyncComponentKind(
                    rawValue: try columnText(statement, at: 0)
                  ) else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            let component: SyncComponentID
            do {
                component = try SyncComponentID(
                    kind: kind,
                    logicalDigest: try columnText(statement, at: 1)
                )
            } catch {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            let row = JournalManagedReadableTextStagedComponent(
                component: component,
                opaqueRecordName: try columnText(statement, at: 2),
                canonicalPayload: columnData(statement, at: 3),
                receiveGeneration: sqlite3_column_int64(statement, 4),
                receivedAtMilliseconds: sqlite3_column_int64(statement, 5),
                disposition: Int(sqlite3_column_int64(statement, 6))
            )
            guard JournalManagedTextWireCodec.componentLogicalDigest(
                kind: row.component.kind,
                canonicalPayload: row.canonicalPayload
            ) == row.component.logicalDigest else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            rows.append(row)
        }
        return rows
    }

    private func readableTextInboundMutation(
        _ closure: JournalManagedReadableTextMaterializedClosure,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> JournalManagedStoreMutation? {
        let eventsByHash = Dictionary(
            uniqueKeysWithValues: closure.events.map { ($0.selfHash, $0) }
        )
        let operationMemberHashes = Set(
            closure.operationMemberEventHashes
        )
        guard eventsByHash.count == closure.events.count,
              operationMemberHashes.isSubset(of: Set(eventsByHash.keys)),
              !operationMemberHashes.isEmpty else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        let operationEvents = closure.operationMemberEventHashes.compactMap {
            eventsByHash[$0]
        }
        let entryIDs = operationEvents.map(\.entryID.description)
        guard Set(entryIDs).count == entryIDs.count else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        for event in closure.events
            where !operationMemberHashes.contains(event.selfHash) {
            guard try readableTextInboundStoredEventMatches(
                event,
                namespaceID: namespaceID,
                database: database
            ) else {
                return nil
            }
        }
        for event in operationEvents {
            guard try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM event_nodes
                WHERE namespace_id = ? AND event_hash = ?
                """,
                bindings: [
                    .text(namespaceID), .text(event.selfHash),
                ]
            ) == 0,
            try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM purge_fences
                WHERE namespace_id = ? AND entry_id = ?
                """,
                bindings: [
                    .text(namespaceID), .text(event.entryID.description),
                ]
            ) == 0 else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        }
        let firstProjectionGeneration = try scalar(
            database,
            sql: """
            SELECT COALESCE(MAX(projection_generation), 0) + 1
            FROM entry_projection WHERE namespace_id = ?
            """,
            bindings: [.text(namespaceID)]
        )
        var members: [JournalManagedStoreMutation.Member] = []
        for (offset, eventHash) in closure
            .operationMemberEventHashes.enumerated() {
            guard let event = eventsByHash[eventHash],
                  case .snapshot(let snapshot) = event.payload,
                  snapshot.portableMediaReferences.isEmpty,
                  snapshot.pinnedPortableMediaIDs.isEmpty,
                  snapshot.hiddenPortableMediaIDs.isEmpty else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            var completeHeads = Set(
                try readableTextInboundHeadHashes(
                    entryID: event.entryID.description,
                    namespaceID: namespaceID,
                    database: database
                )
            )
            completeHeads.subtract(event.parentEventHashes)
            completeHeads.insert(event.selfHash)
            guard !completeHeads.isEmpty else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            members.append(
                JournalManagedStoreMutation.Member(
                    entryID: event.entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: try event.canonicalJSONData(),
                    parentHashes: event.parentEventHashes,
                    completeHeadSetDigest: managedHeadSetDigest(
                        Array(completeHeads)
                    ),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: snapshot.isTrashed ? 1 : 0,
                    conflictState: completeHeads.count > 1 ? 1 : 0,
                    projectionGeneration:
                        Int64(firstProjectionGeneration + offset),
                    exportTargetDigest: String(repeating: "0", count: 64)
                )
            )
        }
        return JournalManagedStoreMutation(
            namespaceID: namespaceID,
            operationID: closure.operationID.uuidString.lowercased(),
            semanticDigest: closure.semanticCommandDigest,
            canonicalManifest: closure.canonicalRoot,
            members: members,
            syncChangeID: "inbound-non-outbound-\(closure.rootComponent.logicalDigest)",
            syncLogicalKind: 0,
            syncLogicalDigest: closure.rootComponent.logicalDigest,
            createdAtMilliseconds: closure.observedAtMilliseconds
        )
    }

    /// Returns `false` only for a not-yet-materialized required ancestor.
    /// Any present-but-different row is corruption, not an ordering gap.
    private func readableTextInboundStoredEventMatches(
        _ event: JournalManagedEventV1,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, operation_id, schema_version, node_kind,
                   payload_kind, canonical_event
            FROM event_nodes
            WHERE namespace_id = ? AND event_hash = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(event.selfHash, to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW,
              try columnText(statement, at: 0)
                == event.entryID.description,
              try columnText(statement, at: 1)
                == event.operationID.uuidString.lowercased(),
              sqlite3_column_int64(statement, 2) == 1,
              sqlite3_column_int64(statement, 3) == 0,
              sqlite3_column_int64(statement, 4) == 0,
              columnData(statement, at: 5)
                == (try event.canonicalJSONData()),
              sqlite3_step(statement) == SQLITE_DONE,
              try readableTextInboundParentsMatch(
                event,
                namespaceID: namespaceID,
                database: database
              ) else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        return true
    }

    private func readableTextInboundParentsMatch(
        _ event: JournalManagedEventV1,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT parent_hash, ordinal
            FROM event_parents
            WHERE namespace_id = ? AND event_hash = ? AND entry_id = ?
            ORDER BY ordinal
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(event.selfHash, to: statement, at: 2)
        try bind(event.entryID.description, to: statement, at: 3)
        var parents: [String] = []
        var ordinal: Int64 = 0
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  sqlite3_column_int64(statement, 1) == ordinal else {
                return false
            }
            parents.append(try columnText(statement, at: 0))
            ordinal += 1
        }
        return parents == event.parentEventHashes
    }

    private func readableTextInboundHeadHashes(
        entryID: String,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> [String] {
        let statement = try prepare(
            database,
            sql: """
            SELECT event_hash
            FROM entry_head_candidates
            WHERE namespace_id = ? AND entry_id = ? AND head_kind = 0
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        var values: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            values.append(try columnText(statement, at: 0))
        }
        return values
    }

    /// Reconciles a transport root with canonical state that may have been
    /// committed locally before its exact remote echo arrived. A matching
    /// operation UUID alone is never authority.
    private func readableTextInboundExistingOperationMatches(
        _ closure: JournalManagedReadableTextMaterializedClosure,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> Bool {
        let operationID = closure.operationID.uuidString.lowercased()
        let statement = try prepare(
            database,
            sql: """
            SELECT semantic_digest, canonical_manifest,
                   expected_member_count, completeness_state, operation_kind
            FROM operations
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID, to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        let semanticDigest = try columnText(statement, at: 0)
        let canonicalManifest = columnData(statement, at: 1)
        let expectedMemberCount = Int(sqlite3_column_int64(statement, 2))
        let completenessState = sqlite3_column_int64(statement, 3)
        let operationKind = sqlite3_column_int64(statement, 4)
        guard sqlite3_step(statement) == SQLITE_DONE,
              semanticDigest == closure.semanticCommandDigest,
              expectedMemberCount
                == closure.operationMemberEventHashes.count,
              completenessState == 1,
              operationKind == 0 else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }

        guard canonicalManifest == closure.canonicalRoot else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let syncStatement = try prepare(
            database,
            sql: """
            SELECT logical_kind, logical_digest
            FROM sync_outbox
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(syncStatement) }
        try bind(namespaceID, to: syncStatement, at: 1)
        try bind(operationID, to: syncStatement, at: 2)
        let syncResult = sqlite3_step(syncStatement)
        let syncOutboxCount: Int
        if syncResult == SQLITE_DONE {
            syncOutboxCount = 0
        } else {
            guard syncResult == SQLITE_ROW,
                  sqlite3_column_int64(syncStatement, 0) == 0,
                  try columnText(syncStatement, at: 1)
                    == closure.rootComponent.logicalDigest,
                  sqlite3_step(syncStatement) == SQLITE_DONE else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            syncOutboxCount = 1
        }

        let materializationStatement = try prepare(
            database,
            sql: """
            SELECT root_component_kind, root_component_digest
            FROM readable_text_inbound_materialization
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(materializationStatement) }
        try bind(namespaceID, to: materializationStatement, at: 1)
        try bind(operationID, to: materializationStatement, at: 2)
        let materializationResult = sqlite3_step(materializationStatement)
        if materializationResult == SQLITE_ROW {
            guard try columnText(materializationStatement, at: 0)
                    == SyncComponentKind.operationRoot.rawValue,
                  try columnText(materializationStatement, at: 1)
                    == closure.rootComponent.logicalDigest,
                  sqlite3_step(materializationStatement) == SQLITE_DONE else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        } else if materializationResult != SQLITE_DONE {
            throw sqliteError(
                materializationResult,
                diagnostic: .executeStatement
            )
        }

        let eventsByHash = Dictionary(
            uniqueKeysWithValues: closure.events.map { ($0.selfHash, $0) }
        )
        guard eventsByHash.count == closure.events.count else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        for event in closure.events {
            guard try readableTextInboundStoredEventMatches(
                event,
                namespaceID: namespaceID,
                database: database
            ) else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        }

        let memberStatement = try prepare(
            database,
            sql: """
            SELECT entry_id, event_hash, complete_head_set_digest, ordinal
            FROM operation_members
            WHERE namespace_id = ? AND operation_id = ?
            ORDER BY ordinal
            """
        )
        defer { sqlite3_finalize(memberStatement) }
        try bind(namespaceID, to: memberStatement, at: 1)
        try bind(operationID, to: memberStatement, at: 2)
        var observedMembers: [
            (
                entryID: String,
                eventHash: String,
                completeHeadSetDigest: String,
                ordinal: Int64
            )
        ] = []
        var observedOrdinal: Int64 = 0
        while true {
            let step = sqlite3_step(memberStatement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW,
                  sqlite3_column_int64(memberStatement, 3)
                    == observedOrdinal,
                  Self.isCanonicalDigest(
                    try columnText(memberStatement, at: 2)
                  ) else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            observedMembers.append(
                (
                    entryID: try columnText(memberStatement, at: 0),
                    eventHash: try columnText(memberStatement, at: 1),
                    completeHeadSetDigest:
                        try columnText(memberStatement, at: 2),
                    ordinal: observedOrdinal
                )
            )
            observedOrdinal += 1
        }
        let closureHeadsByEntry = Dictionary(
            grouping: closure.headEventHashes.compactMap { eventsByHash[$0] },
            by: { $0.entryID.description }
        ).mapValues { $0.map(\.selfHash) }
        let expectedMembers = closure.operationMemberEventHashes
            .enumerated().compactMap { ordinal, hash in
            eventsByHash[hash].map {
                (
                    entryID: $0.entryID.description,
                    eventHash: $0.selfHash,
                    completeHeadSetDigest: managedHeadSetDigest(
                        closureHeadsByEntry[$0.entryID.description] ?? []
                    ),
                    ordinal: Int64(ordinal)
                )
            }
        }
        guard observedMembers.count == expectedMembers.count,
              observedMembers.elementsEqual(
                expectedMembers,
                by: {
                    $0.entryID == $1.entryID
                        && $0.eventHash == $1.eventHash
                        && $0.completeHeadSetDigest
                            == $1.completeHeadSetDigest
                        && $0.ordinal == $1.ordinal
                }
              ) else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        _ = syncOutboxCount
        return true
    }

    private func publishReadableTextInboundMaterialization(
        _ closure: JournalManagedReadableTextMaterializedClosure,
        namespaceID: String,
        database: OpaquePointer
    ) throws {
        for componentID in closure.componentIDs {
            try executePrepared(
                database,
                sql: """
                UPDATE readable_text_inbound_component
                SET disposition = 1
                WHERE namespace_id = ? AND component_kind = ?
                  AND component_digest = ? AND disposition = 0
                """,
                bindings: [
                    .text(namespaceID),
                    .text(componentID.kind.rawValue),
                    .text(componentID.logicalDigest),
                ]
            )
            guard try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE namespace_id = ? AND component_kind = ?
                  AND component_digest = ? AND disposition = 1
                """,
                bindings: [
                    .text(namespaceID),
                    .text(componentID.kind.rawValue),
                    .text(componentID.logicalDigest),
                ]
            ) == 1 else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        }
        let operationID = closure.operationID.uuidString.lowercased()
        let existingStatement = try prepare(
            database,
            sql: """
            SELECT root_component_kind, root_component_digest,
                   materialized_at_ms, canonical_publication_receipt,
                   receipt_state, purge_id, redacted_at_ms
            FROM readable_text_inbound_materialization
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(existingStatement) }
        try bind(namespaceID, to: existingStatement, at: 1)
        try bind(operationID, to: existingStatement, at: 2)
        let existingResult = sqlite3_step(existingStatement)
        if existingResult == SQLITE_ROW {
            let materializedAt = sqlite3_column_int64(existingStatement, 2)
            let immutableEntryEvidence =
                try readableTextInboundPublicationEntryEvidence(
                    operationID: operationID,
                    namespaceID: namespaceID,
                    database: database
                )
            let expectedReceipt = try readableTextInboundPublicationReceipt(
                closure,
                namespaceID: namespaceID,
                materializedAtMilliseconds: materializedAt,
                entryEvidenceOverride: immutableEntryEvidence,
                database: database
            )
            guard try columnText(existingStatement, at: 0)
                    == SyncComponentKind.operationRoot.rawValue,
                  try columnText(existingStatement, at: 1)
                    == closure.rootComponent.logicalDigest,
                  columnData(existingStatement, at: 3) == expectedReceipt,
                  sqlite3_column_int64(existingStatement, 4) == 0,
                  sqlite3_column_type(existingStatement, 5) == SQLITE_NULL,
                  sqlite3_column_type(existingStatement, 6) == SQLITE_NULL,
                  sqlite3_step(existingStatement) == SQLITE_DONE else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            return
        }
        guard existingResult == SQLITE_DONE else {
            throw sqliteError(existingResult, diagnostic: .executeStatement)
        }
        let receipt = try readableTextInboundPublicationReceipt(
            closure,
            namespaceID: namespaceID,
            materializedAtMilliseconds: closure.observedAtMilliseconds,
            database: database
        )
        try executePrepared(
            database,
            sql: """
            INSERT INTO readable_text_inbound_materialization (
                namespace_id, operation_id, root_component_kind,
                root_component_digest, materialized_at_ms,
                canonical_publication_receipt, receipt_state,
                purge_id, redacted_at_ms
            ) VALUES (?, ?, 'operationRoot', ?, ?, ?, 0, NULL, NULL)
            """,
            bindings: [
                .text(namespaceID), .text(operationID),
                .text(closure.rootComponent.logicalDigest),
                .integer(closure.observedAtMilliseconds),
                .blob(receipt),
            ]
        )
        try persistReadableTextInboundPublicationEntryEvidence(
            canonicalReceipt: receipt,
            namespaceID: namespaceID,
            operationID: operationID,
            database: database
        )
        try persistReadableTextInboundPublicationEventEvidence(
            canonicalReceipt: receipt,
            namespaceID: namespaceID,
            operationID: operationID,
            database: database
        )
    }

    private func readableTextInboundPublicationEntryEvidence(
        operationID: String,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> [ManagedReadableTextInboundReceiptEntryEvidence] {
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, initial_head_set_digest, projection_digest,
                   conflict_digest
            FROM readable_text_inbound_publication_entry_evidence
            WHERE namespace_id = ? AND operation_id = ?
            ORDER BY entry_id
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID, to: statement, at: 2)
        var evidence: [ManagedReadableTextInboundReceiptEntryEvidence] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            evidence.append(
                ManagedReadableTextInboundReceiptEntryEvidence(
                    entryID: try columnText(statement, at: 0),
                    initialHeadSetDigest:
                        try columnText(statement, at: 1),
                    projectionDigest: try columnText(statement, at: 2),
                    conflictDigest: columnOptionalText(statement, at: 3)
                )
            )
        }
        return evidence
    }

    private func persistReadableTextInboundPublicationEntryEvidence(
        canonicalReceipt: Data,
        namespaceID: String,
        operationID: String,
        database: OpaquePointer
    ) throws {
        let receipt = try decodeReadableTextInboundPublicationReceipt(
            canonicalReceipt
        )
        guard receipt.namespaceID == namespaceID,
              receipt.operationID == operationID else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        for evidence in receipt.entryEvidence {
            try executePrepared(
                database,
                sql: """
                INSERT INTO readable_text_inbound_publication_entry_evidence (
                    namespace_id, operation_id, entry_id,
                    initial_head_set_digest, projection_digest, conflict_digest
                ) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(namespace_id, operation_id, entry_id) DO NOTHING
                """,
                bindings: [
                    .text(namespaceID), .text(operationID),
                    .text(evidence.entryID),
                    .text(evidence.initialHeadSetDigest),
                    .text(evidence.projectionDigest),
                    evidence.conflictDigest.map(SQLiteBinding.text) ?? .null,
                ]
            )
        }
        guard try readableTextInboundPublicationEntryEvidence(
            operationID: operationID,
            namespaceID: namespaceID,
            database: database
        ) == receipt.entryEvidence else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
    }

    private func readableTextInboundPublicationEventEvidence(
        operationID: String,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> [ManagedReadableTextInboundReceiptEvent] {
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, event_operation_id, event_hash,
                   canonical_event_digest, parent_vector_digest
            FROM readable_text_inbound_publication_event_evidence
            WHERE namespace_id = ? AND operation_id = ?
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID, to: statement, at: 2)
        var evidence: [ManagedReadableTextInboundReceiptEvent] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            evidence.append(
                ManagedReadableTextInboundReceiptEvent(
                    entryID: try columnText(statement, at: 0),
                    operationID: try columnText(statement, at: 1),
                    eventHash: try columnText(statement, at: 2),
                    canonicalEventDigest:
                        try columnText(statement, at: 3),
                    parentVectorDigest:
                        try columnText(statement, at: 4)
                )
            )
        }
        return evidence
    }

    private func persistReadableTextInboundPublicationEventEvidence(
        canonicalReceipt: Data,
        namespaceID: String,
        operationID: String,
        database: OpaquePointer
    ) throws {
        let receipt = try decodeReadableTextInboundPublicationReceipt(
            canonicalReceipt
        )
        guard receipt.namespaceID == namespaceID,
              receipt.operationID == operationID else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        for event in receipt.closureEvents {
            try executePrepared(
                database,
                sql: """
                INSERT INTO readable_text_inbound_publication_event_evidence (
                    namespace_id, operation_id, entry_id,
                    event_operation_id, event_hash,
                    canonical_event_digest, parent_vector_digest, is_head
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(
                    namespace_id, operation_id, entry_id, event_hash
                ) DO NOTHING
                """,
                bindings: [
                    .text(namespaceID), .text(operationID),
                    .text(event.entryID), .text(event.operationID),
                    .text(event.eventHash),
                    .text(event.canonicalEventDigest),
                    .text(event.parentVectorDigest),
                    .integer(
                        receipt.initialHeadEventHashes.contains(
                            event.eventHash
                        ) ? 1 : 0
                    ),
                ]
            )
        }
        guard try readableTextInboundPublicationEventEvidence(
            operationID: operationID,
            namespaceID: namespaceID,
            database: database
        ) == receipt.closureEvents else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        guard try readableTextInboundPublicationHeadEvidence(
            operationID: operationID,
            namespaceID: namespaceID,
            database: database
        ) == receipt.initialHeadEventHashes else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
    }

    private func readableTextInboundPublicationHeadEvidence(
        operationID: String,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> [String] {
        let statement = try prepare(
            database,
            sql: """
            SELECT event_hash
            FROM readable_text_inbound_publication_event_evidence
            WHERE namespace_id = ? AND operation_id = ? AND is_head = 1
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(operationID, to: statement, at: 2)
        var heads: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            heads.append(try columnText(statement, at: 0))
        }
        return heads
    }

    private func readableTextInboundReceiptEvents(
        _ events: [JournalManagedEventV1]
    ) throws -> [ManagedReadableTextInboundReceiptEvent] {
        try events.sorted {
            $0.selfHash < $1.selfHash
        }.map { event -> ManagedReadableTextInboundReceiptEvent in
            var parentMaterial = Data()
            for parent in event.parentEventHashes {
                appendManagedOperationManifestValue(
                    Data(parent.utf8),
                    to: &parentMaterial
                )
            }
            return ManagedReadableTextInboundReceiptEvent(
                entryID: event.entryID.description,
                operationID: event.operationID.uuidString.lowercased(),
                eventHash: event.selfHash,
                canonicalEventDigest:
                    JournalManagedTextWireCodec.eventCanonicalDigest(
                        try event.canonicalJSONData()
                    ),
                parentVectorDigest: legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundParents.v1",
                    data: parentMaterial
                )
            )
        }
    }

    private func readableTextInboundPublicationReceipt(
        _ closure: JournalManagedReadableTextMaterializedClosure,
        namespaceID: String,
        materializedAtMilliseconds: Int64,
        entryEvidenceOverride:
            [ManagedReadableTextInboundReceiptEntryEvidence]? = nil,
        database: OpaquePointer
    ) throws -> Data {
        let operationID = closure.operationID.uuidString.lowercased()
        let memberStatement = try prepare(
            database,
            sql: """
            SELECT entry_id, event_hash, complete_head_set_digest, ordinal
            FROM operation_members
            WHERE namespace_id = ? AND operation_id = ?
            ORDER BY ordinal
            """
        )
        defer { sqlite3_finalize(memberStatement) }
        try bind(namespaceID, to: memberStatement, at: 1)
        try bind(operationID, to: memberStatement, at: 2)
        let eventsByHash = Dictionary(
            uniqueKeysWithValues: closure.events.map { ($0.selfHash, $0) }
        )
        var members: [ManagedReadableTextInboundReceiptMember] = []
        var ordinal: Int64 = 0
        while true {
            let result = sqlite3_step(memberStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  sqlite3_column_int64(memberStatement, 3) == ordinal else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            let eventHash = try columnText(memberStatement, at: 1)
            guard let event = eventsByHash[eventHash] else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            let canonical = try event.canonicalJSONData()
            var parentMaterial = Data()
            for parent in event.parentEventHashes {
                appendManagedOperationManifestValue(
                    Data(parent.utf8),
                    to: &parentMaterial
                )
            }
            members.append(
                ManagedReadableTextInboundReceiptMember(
                    entryID: try columnText(memberStatement, at: 0),
                    eventHash: eventHash,
                    completeHeadSetDigest:
                        try columnText(memberStatement, at: 2),
                    wireOrdinal: Int64(
                        closure.operationMemberEventHashes.firstIndex(
                            of: eventHash
                        ) ?? -1
                    ),
                    storedOrdinal: ordinal,
                    canonicalEventDigest:
                        JournalManagedTextWireCodec.eventCanonicalDigest(
                            canonical
                        ),
                    parentVectorDigest: legacyDigest(
                        domain:
                            "LocalJournal.ManagedReadableTextInboundParents.v1",
                        data: parentMaterial
                    )
                )
            )
            ordinal += 1
        }
        guard members.count == closure.operationMemberEventHashes.count else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let componentRows = Dictionary(
            uniqueKeysWithValues: try readableTextInboundComponents(
                database,
                namespaceID: namespaceID
            ).map { ($0.component, $0) }
        )
        let components = try closure.componentIDs.sorted().map {
            component -> ManagedReadableTextInboundReceiptComponent in
            guard let row = componentRows[component],
                  row.disposition == 1 else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            let inbound =
                JournalManagedReadableTextInboundComponent(
                    namespaceID: namespaceID,
                    component: row.component,
                    opaqueRecordName: row.opaqueRecordName,
                    canonicalPayload: row.canonicalPayload,
                    receiveGeneration: row.receiveGeneration,
                    receivedAtMilliseconds: row.receivedAtMilliseconds
                )
            let identity = try readableTextInboundComponentIdentity(
                inbound,
                metadata: validateReadableTextInboundPayload(inbound)
            )
            let identityAudit =
                try readableTextInboundComponentIdentityAudit(
                    identity,
                    namespaceID: namespaceID,
                    database: database
                )
            return ManagedReadableTextInboundReceiptComponent(
                kind: component.kind.rawValue,
                digest: component.logicalDigest,
                opaqueRecordNameDigest: identity.opaqueRecordNameDigest,
                operationID: identity.operationID,
                transportEntrySetDigest:
                    identity.transportEntrySetDigest,
                firstReceiveGeneration:
                    identityAudit.firstReceiveGeneration,
                firstReceivedAtMilliseconds:
                    identityAudit.firstReceivedAtMilliseconds
            )
        }
        let componentInventoryData = try canonicalDraftPromotionJSON(
            components
        )
        let syncCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM sync_outbox
            WHERE namespace_id = ? AND operation_id = ?
            """,
            bindings: [.text(namespaceID), .text(operationID)]
        )
        guard syncCount == 0 || syncCount == 1 else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let closureEvents = try readableTextInboundReceiptEvents(
            closure.events
        )
        let memberEntryIDs = Set(
            closure.operationMemberEventHashes.compactMap {
                eventsByHash[$0]?.entryID.description
            }
        )
        let entryEvidence:
            [ManagedReadableTextInboundReceiptEntryEvidence]
        if syncCount == 0 {
            if let entryEvidenceOverride {
                entryEvidence = entryEvidenceOverride
            } else {
                entryEvidence = try memberEntryIDs.sorted().map {
                    try readableTextInboundEntryPublicationEvidence(
                        entryID: $0,
                        namespaceID: namespaceID,
                        database: database
                    )
                }
            }
            guard entryEvidence.map(\.entryID) == memberEntryIDs.sorted()
            else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        } else {
            guard entryEvidenceOverride?.isEmpty ?? true else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
            entryEvidence = []
        }
        let payload = ManagedReadableTextInboundPublicationReceiptPayload(
            schemaVersion: 2,
            namespaceID: namespaceID,
            operationID: operationID,
            rootComponentDigest: closure.rootComponent.logicalDigest,
            semanticCommandDigest: closure.semanticCommandDigest,
            materializedAtMilliseconds: materializedAtMilliseconds,
            publicationMode: syncCount == 0
                ? "remoteInbound" : "localEcho",
            outboundDisposition: syncCount,
            wireSchemaVersion:
                JournalManagedTextOperationRootV1.currentSchemaVersion,
            initialHeadEventHashes: closure.headEventHashes.sorted(),
            initialHeadSetDigest: managedHeadSetDigest(
                closure.headEventHashes
            ),
            componentCount: components.count,
            componentInventoryDigest: legacyDigest(
                domain:
                    "LocalJournal.ManagedReadableTextInboundComponentInventory.v1",
                data: componentInventoryData
            ),
            components: components,
            members: members,
            closureEvents: closureEvents,
            entryEvidence: entryEvidence
        )
        let payloadData = try canonicalDraftPromotionJSON(payload)
        return try canonicalDraftPromotionJSON(
            ManagedReadableTextInboundPublicationReceipt(
                payload: payload,
                receiptDigest: legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundPublicationReceipt.v1",
                    data: payloadData
                )
            )
        )
    }

    private func decodeReadableTextInboundPublicationReceipt(
        _ data: Data
    ) throws -> ManagedReadableTextInboundPublicationReceiptPayload {
        let receipt: ManagedReadableTextInboundPublicationReceipt
        do {
            receipt = try JSONDecoder().decode(
                ManagedReadableTextInboundPublicationReceipt.self,
                from: data
            )
            let canonicalPayload = try canonicalDraftPromotionJSON(
                receipt.payload
            )
            let componentData = try canonicalDraftPromotionJSON(
                receipt.payload.components
            )
            let componentKeys = receipt.payload.components.map {
                "\($0.kind)\u{0}\($0.digest)"
            }
            let entryEvidenceIDs =
                receipt.payload.entryEvidence.map(\.entryID)
            let closureEventHashes =
                receipt.payload.closureEvents.map(\.eventHash)
            guard receipt.payload.schemaVersion == 2,
                  receipt.payload.wireSchemaVersion
                    == JournalManagedTextOperationRootV1.currentSchemaVersion,
                  receipt.payload.componentCount
                    == receipt.payload.components.count,
                  receipt.payload.componentInventoryDigest == legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundComponentInventory.v1",
                    data: componentData
                  ),
                  receipt.payload.components.allSatisfy({
                      SyncComponentKind(rawValue: $0.kind) != nil
                        && Self.isCanonicalDigest($0.digest)
                        && Self.isCanonicalDigest(
                            $0.opaqueRecordNameDigest
                        )
                        && !$0.operationID.isEmpty
                        && Self.isCanonicalDigest(
                            $0.transportEntrySetDigest
                        )
                        && $0.firstReceiveGeneration > 0
                        && $0.firstReceivedAtMilliseconds >= 0
                  }),
                  Set(componentKeys).count == componentKeys.count,
                  componentKeys == componentKeys.sorted(),
                  receipt.payload.initialHeadSetDigest == managedHeadSetDigest(
                    receipt.payload.initialHeadEventHashes
                  ),
                  Set(entryEvidenceIDs).count == entryEvidenceIDs.count,
                  entryEvidenceIDs == entryEvidenceIDs.sorted(),
                  receipt.payload.entryEvidence.allSatisfy({
                      Self.isCanonicalDigest($0.initialHeadSetDigest)
                        && Self.isCanonicalDigest($0.projectionDigest)
                        && ($0.conflictDigest.map(
                            Self.isCanonicalDigest
                        ) ?? true)
                  }),
                  Set(closureEventHashes).count
                    == closureEventHashes.count,
                  closureEventHashes == closureEventHashes.sorted(),
                  receipt.payload.closureEvents.allSatisfy({
                      Self.isCanonicalDigest($0.eventHash)
                        && Self.isCanonicalDigest(
                            $0.canonicalEventDigest
                        )
                        && Self.isCanonicalDigest(
                            $0.parentVectorDigest
                        )
                  }),
                  try canonicalDraftPromotionJSON(receipt) == data,
                  receipt.receiptDigest == legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundPublicationReceipt.v1",
                    data: canonicalPayload
                  ) else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        } catch let error as JournalManagedReadableTextInboundError {
            throw error
        } catch {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        return receipt.payload
    }

    private func decodeReadableTextInboundRedactionReceipt(
        _ data: Data
    ) throws -> ManagedReadableTextInboundRedactionReceiptPayload {
        let receipt: ManagedReadableTextInboundRedactionReceipt
        do {
            receipt = try JSONDecoder().decode(
                ManagedReadableTextInboundRedactionReceipt.self,
                from: data
            )
            let canonicalPayload = try canonicalDraftPromotionJSON(
                receipt.payload
            )
            guard receipt.payload.schemaVersion == 1,
                  Self.isCanonicalDigest(
                    receipt.payload.rootComponentDigest
                  ),
                  Self.isCanonicalDigest(receipt.payload.eventHash),
                  Self.isCanonicalDigest(
                    receipt.payload.publicationReceiptDigest
                  ),
                  Self.isCanonicalDigest(
                    receipt.payload.canonicalEventDigest
                  ),
                  Self.isCanonicalDigest(
                    receipt.payload.parentVectorDigest
                  ),
                  Self.isCanonicalDigest(
                    receipt.payload.redactionManifestDigest
                  ),
                  try canonicalDraftPromotionJSON(receipt) == data,
                  receipt.receiptDigest == legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundRedactionReceipt.v1",
                    data: canonicalPayload
                  ) else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        } catch let error as JournalManagedReadableTextInboundError {
            throw error
        } catch {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        return receipt.payload
    }

    private func readableTextInboundEntryPublicationEvidence(
        entryID: String,
        namespaceID: String,
        database: OpaquePointer
    ) throws -> ManagedReadableTextInboundReceiptEntryEvidence {
        let statement = try prepare(
            database,
            sql: """
            SELECT selected_event_hash, complete_head_set_digest,
                   journal_day, title, body, created_at_ms,
                   created_at_provenance, updated_at_ms, is_starred,
                   lifecycle_state, conflict_state, projection_generation
            FROM entry_projection
            WHERE namespace_id = ? AND entry_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let material = ManagedReadableTextInboundProjectionDigestMaterial(
            selectedEventHash: columnOptionalText(statement, at: 0),
            completeHeadSetDigest: try columnText(statement, at: 1),
            journalDay: columnOptionalText(statement, at: 2),
            title: try columnText(statement, at: 3),
            body: try columnText(statement, at: 4),
            createdAtMilliseconds: columnOptionalInteger(statement, at: 5),
            createdAtProvenance: sqlite3_column_int64(statement, 6),
            updatedAtMilliseconds: sqlite3_column_int64(statement, 7),
            isStarred: sqlite3_column_int64(statement, 8),
            lifecycleState: sqlite3_column_int64(statement, 9),
            conflictState: sqlite3_column_int64(statement, 10),
            projectionGeneration: sqlite3_column_int64(statement, 11)
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let conflict = try prepare(
            database,
            sql: """
            SELECT conflict_digest FROM conflicts
            WHERE namespace_id = ? AND entry_id = ?
            """
        )
        defer { sqlite3_finalize(conflict) }
        try bind(namespaceID, to: conflict, at: 1)
        try bind(entryID, to: conflict, at: 2)
        let conflictResult = sqlite3_step(conflict)
        let conflictDigest: String?
        if conflictResult == SQLITE_ROW {
            conflictDigest = try columnText(conflict, at: 0)
            guard sqlite3_step(conflict) == SQLITE_DONE else {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        } else {
            guard conflictResult == SQLITE_DONE else {
                throw sqliteError(
                    conflictResult,
                    diagnostic: .executeStatement
                )
            }
            conflictDigest = nil
        }
        let heads = try readableTextInboundHeadHashes(
            entryID: entryID,
            namespaceID: namespaceID,
            database: database
        )
        return ManagedReadableTextInboundReceiptEntryEvidence(
            entryID: entryID,
            initialHeadSetDigest: managedHeadSetDigest(heads),
            projectionDigest: legacyDigest(
                domain:
                    "LocalJournal.ManagedReadableTextInboundProjection.v1",
                data: try canonicalDraftPromotionJSON(material)
            ),
            conflictDigest: conflictDigest
        )
    }

    private func rebuildReadableTextInboundProjection(
        entryID: String,
        generation: Int64,
        database: OpaquePointer
    ) throws {
        let namespaceID = try scopeNamespace(database)
        let statement = try prepare(
            database,
            sql: """
            SELECT e.canonical_event
            FROM entry_head_candidates h
            JOIN event_nodes e
              ON e.namespace_id = h.namespace_id
             AND e.event_hash = h.event_hash
             AND e.entry_id = h.entry_id
            WHERE h.namespace_id = ? AND h.entry_id = ?
              AND h.head_kind = 0
            ORDER BY h.event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        var events: [JournalManagedEventV1] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            do {
                events.append(
                    try JournalManagedEventV1.decodeCanonicalJSONData(
                        columnData(statement, at: 0)
                    )
                )
            } catch {
                throw JournalManagedReadableTextInboundError.storeConflict
            }
        }
        guard !events.isEmpty else {
            throw JournalManagedReadableTextInboundError.storeConflict
        }
        let headHashes = events.map(\.selfHash).sorted()
        let headDigest = managedHeadSetDigest(headHashes)
        try executePrepared(
            database,
            sql: "DELETE FROM conflicts WHERE namespace_id = ? AND entry_id = ?",
            bindings: [.text(namespaceID), .text(entryID)]
        )
        if events.count == 1, let event = events.first {
            try upsertLegacyProjection(
                namespaceID: namespaceID,
                entryID: entryID,
                selectedEventHash: event.selfHash,
                headDigest: headDigest,
                material: legacyProjectionMaterial(event),
                conflictState: 0,
                generation: generation,
                database: database
            )
            return
        }

        let conflictBytes = Data(headHashes.joined(separator: "\n").utf8)
        let conflictDigest = legacyDigest(
            domain: "LocalJournal.ManagedReadableTextInboundConflict.v1",
            data: conflictBytes
        )
        try executePrepared(
            database,
            sql: """
            INSERT INTO conflicts (
                namespace_id, entry_id, conflict_digest,
                canonical_conflict, detected_at_ms
            ) VALUES (?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(namespaceID), .text(entryID),
                .text(conflictDigest), .blob(conflictBytes),
                .integer(
                    events.map(legacyProjectionMaterial)
                        .map(\.updatedAtMilliseconds).max() ?? 0
                ),
            ]
        )
        let materials = events.map(legacyProjectionMaterial)
        let days = Set(materials.compactMap(\.journalDay))
        try upsertLegacyProjection(
            namespaceID: namespaceID,
            entryID: entryID,
            selectedEventHash: nil,
            headDigest: headDigest,
            material: LegacyProjectionMaterial(
                journalDay: days.count == 1 ? days.first : nil,
                title: "",
                body: "",
                createdAtMilliseconds: nil,
                createdAtProvenance: .unknown,
                updatedAtMilliseconds:
                    materials.map(\.updatedAtMilliseconds).max() ?? 0,
                isStarred: false,
                lifecycleState: 3
            ),
            conflictState: 1,
            generation: generation,
            database: database
        )
    }

    private func injectReadableTextInbound(
        _ point: JournalManagedReadableTextInboundTransactionPoint,
        requested: JournalManagedReadableTextInboundTransactionPoint?
    ) throws {
        guard point == requested else { return }
        throw JournalManagedReadableTextInboundError.injectedFailure(point)
    }

    public func ackInboxIntegrity() throws -> JournalManagedAckInboxIntegrity {
        let database = try requireDatabase()
        let tables = try JournalManagedStoreSchema.userTableNames(database)
        let requiredTables = Set([
            "cloud_record_map",
            "remote_required_components",
            "remote_component_ack",
            "cloud_inbox",
            "sync_engine_state",
        ])
        guard tables.isSuperset(of: requiredTables) else {
            throw JournalManagedStoreError.integrityFailure(.quickCheck)
        }
        let mappingCount = try scalar(database, sql: "SELECT COUNT(*) FROM cloud_record_map")
        let requiredCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM remote_required_components"
        )
        let inboxCount = try scalar(database, sql: "SELECT COUNT(*) FROM cloud_inbox")
        let acknowledgementCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM remote_component_ack"
        )
        let engineStateCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM sync_engine_state"
        )
        let invalidRequiredCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM remote_required_components r
            LEFT JOIN cloud_record_map m
              ON m.namespace_id = r.namespace_id
             AND m.logical_digest = r.component_digest
             AND m.record_type = r.record_type
             AND m.record_name = r.record_name
             AND m.engine_generation = r.engine_generation
            WHERE m.record_name IS NULL
            """
        )
        guard invalidRequiredCount == 0 else {
            return .invalidRequiredComponentClosure(count: invalidRequiredCount)
        }
        let invalidOwnerCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM remote_required_components r
            LEFT JOIN operations o
              ON o.namespace_id = r.namespace_id
             AND o.operation_id = r.operation_id
             AND o.completeness_state = 1
            LEFT JOIN sync_outbox s
              ON s.namespace_id = r.namespace_id
             AND s.operation_id = r.operation_id
             AND s.logical_digest = r.owner_digest
            LEFT JOIN event_nodes e
              ON e.namespace_id = r.namespace_id
             AND e.event_hash = r.event_hash
             AND e.operation_id = r.operation_id
            WHERE o.operation_id IS NULL
               OR (r.owner_kind = 0 AND (
                    r.event_hash IS NOT NULL
                    OR r.event_binding_key != '0000000000000000000000000000000000000000000000000000000000000000'
                    OR s.operation_id IS NULL
               ))
               OR (r.owner_kind = 1 AND (
                    r.event_hash IS NULL
                    OR r.event_binding_key != r.event_hash
                    OR r.owner_digest != r.event_hash
                    OR e.event_hash IS NULL
               ))
            """
        )
        guard invalidOwnerCount == 0 else {
            return .invalidRemoteOwnerClosure(count: invalidOwnerCount)
        }
        let invalidAcknowledgementCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM remote_component_ack a
            LEFT JOIN remote_required_components r
              ON r.namespace_id = a.namespace_id
             AND r.owner_kind = a.owner_kind
             AND r.owner_digest = a.owner_digest
             AND r.component_digest = a.logical_digest
             AND r.record_type = a.record_type
             AND r.record_name = a.record_name
             AND r.engine_generation = a.engine_generation
             AND r.operation_id = a.operation_id
             AND r.event_hash IS a.event_hash
             AND r.event_binding_key = a.event_binding_key
            LEFT JOIN cloud_record_map m
              ON m.namespace_id = a.namespace_id
             AND m.logical_digest = a.logical_digest
             AND m.record_type = a.record_type
             AND m.record_name = a.record_name
             AND m.engine_generation = a.engine_generation
            WHERE r.component_digest IS NULL OR m.logical_digest IS NULL
            """
        )
        guard invalidAcknowledgementCount == 0 else {
            return .invalidExactRecordAcknowledgements(
                count: invalidAcknowledgementCount
            )
        }
        let invalidEngineScopeCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM sync_engine_state s
            LEFT JOIN journal_scope j
              ON j.namespace_id = s.namespace_id
             AND j.account_scope_digest = s.account_scope_digest
            WHERE j.namespace_id IS NULL
            """
        )
        guard invalidEngineScopeCount == 0 else {
            return .invalidEngineScopeClosure(count: invalidEngineScopeCount)
        }
        return .verified(
            mappingCount: mappingCount,
            requiredComponentCount: requiredCount,
            inboxCount: inboxCount,
            acknowledgementCount: acknowledgementCount,
            engineStateCount: engineStateCount
        )
    }

    public func inboundStateCounts() throws -> JournalManagedInboundStateCounts {
        let database = try requireDatabase()
        return JournalManagedInboundStateCounts(
            inboxCount: try scalar(database, sql: "SELECT COUNT(*) FROM cloud_inbox"),
            engineStateCount: try scalar(
                database,
                sql: "SELECT COUNT(*) FROM sync_engine_state"
            )
        )
    }

    public func counts() throws -> JournalManagedStoreCounts {
        let database = try requireDatabase()
        return JournalManagedStoreCounts(
            events: try count(database, table: "event_nodes"),
            operations: try count(database, table: "operations"),
            operationMembers: try count(database, table: "operation_members"),
            headCandidates: try count(database, table: "entry_head_candidates"),
            projections: try count(database, table: "entry_projection"),
            syncOutboxItems: try count(database, table: "sync_outbox"),
            exportOutboxItems: try count(database, table: "export_outbox")
        )
    }

    @discardableResult
    public func verifyIntegrity() throws -> JournalManagedIntegrityReport {
        let database = try requireDatabase()
        try requireQuickCheck(database)
        try requireNoForeignKeyViolations(database)

        let scopeCount = try scalar(database, sql: "SELECT COUNT(*) FROM journal_scope")
        guard scopeCount == 1 else {
            throw JournalManagedStoreError.integrityFailure(.journalScopeCardinality)
        }
        guard try JournalManagedStoreSchema.userTableNames(database)
            .isSuperset(of: JournalManagedStoreSchema.tableNames) else {
            throw JournalManagedStoreError.integrityFailure(.quickCheck)
        }

        let incompleteOperations = try scalar(
            database,
            sql: """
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
        )
        guard incompleteOperations == 0 else {
            throw JournalManagedStoreError.integrityFailure(.operationCompleteness)
        }

        let operationsWithoutExactOutbox = try scalar(
            database,
            sql: """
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
        )
        guard operationsWithoutExactOutbox == 0 else {
            throw JournalManagedStoreError.integrityFailure(.operationOutboxCompleteness)
        }

        try verifyRemoteDeliveryIntegrity(database)
        try verifyReadableTextInboundIntegrity(database)

        let invalidProjections = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM entry_projection p
            LEFT JOIN event_nodes e
              ON e.namespace_id = p.namespace_id
             AND e.event_hash = p.selected_event_hash
             AND e.entry_id = p.entry_id
            WHERE p.selected_event_hash IS NOT NULL
              AND e.event_hash IS NULL
            """
        )
        guard invalidProjections == 0 else {
            throw JournalManagedStoreError.integrityFailure(.projectionReference)
        }

        let invalidRedactionEvidence = try scalar(
            database,
            sql: """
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
        )
        guard invalidRedactionEvidence == 0 else {
            throw JournalManagedStoreError.integrityFailure(
                .purgeRedactionEvidence
            )
        }
        try verifyExactPurgeRedactionEvidence(database)

        let invalidDraftPromotionEvidence = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM protected_draft_generations g
            LEFT JOIN draft_promotions p
              ON p.namespace_id = g.namespace_id
             AND p.draft_id = g.draft_id
             AND p.generation = g.generation
             AND p.entry_id = g.entry_id
            LEFT JOIN event_nodes e
              ON e.namespace_id = p.namespace_id
             AND e.event_hash = p.event_hash
             AND e.entry_id = p.entry_id
             AND e.operation_id = p.operation_id
            WHERE g.payload_state = 2
              AND (g.canonical_payload IS NOT NULL
                   OR g.purge_id IS NOT NULL
                   OR p.event_hash IS NULL
                   OR length(p.canonical_receipt) = 0
                   OR e.event_hash IS NULL
                   OR e.node_kind != 0
                   OR e.canonical_event IS NULL)
            """
        )
        guard invalidDraftPromotionEvidence == 0 else {
            throw JournalManagedStoreError.integrityFailure(
                .draftPromotionEvidence
            )
        }

        let purgeDominatedPromotions = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM draft_promotions p
            JOIN purge_fences f
              ON f.namespace_id = p.namespace_id
             AND f.entry_id = p.entry_id
            """
        )
        guard purgeDominatedPromotions == 0 else {
            throw JournalManagedStoreError.integrityFailure(
                .purgeDominatedDraftPromotion
            )
        }

        try verifyDraftPromotionReceipts(database)

        try verifyLegacyImportIntegrity(database)

        return JournalManagedIntegrityReport(
            journalScopeCount: scopeCount,
            operationCount: try count(database, table: "operations"),
            eventCount: try count(database, table: "event_nodes")
        )
    }

    private func verifyExactPurgeRedactionEvidence(
        _ database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT e.namespace_id, e.entry_id, e.event_hash, e.purge_id,
                   e.canonical_stub, r.canonical_manifest,
                   r.manifest_digest
            FROM event_nodes e
            JOIN redaction_manifests r
              ON r.namespace_id = e.namespace_id
             AND r.entry_id = e.entry_id
             AND r.original_event_hash = e.event_hash
             AND r.purge_id = e.purge_id
            WHERE e.node_kind = 1
            ORDER BY e.namespace_id, e.entry_id, e.event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let namespaceID = try columnText(statement, at: 0)
            let entryID = try columnText(statement, at: 1)
            let eventHash = try columnText(statement, at: 2)
            let purgeID = try columnText(statement, at: 3)
            let expectedStub = Data(
                "LocalJournal.ManagedRedactedStub.v1\0\(namespaceID)\0\(entryID)\0\(eventHash)\0\(purgeID)".utf8
            )
            let expectedManifest = Data(
                "LocalJournal.ManagedRedactionManifest.v1\0\(namespaceID)\0\(entryID)\0\(eventHash)\0\(purgeID)".utf8
            )
            guard columnData(statement, at: 4) == expectedStub,
                  columnData(statement, at: 5) == expectedManifest,
                  try columnText(statement, at: 6) == legacyDigest(
                    domain: "LocalJournal.ManagedRedactionManifestDigest.v1",
                    data: expectedManifest
                  ),
                  try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM purge_reachability
                    WHERE namespace_id = ? AND entry_id = ? AND purge_id = ?
                      AND copy_kind = 0 AND copy_digest = ?
                    """,
                    bindings: [
                        .text(namespaceID), .text(entryID),
                        .text(purgeID), .text(eventHash),
                    ]
                  ) == 1 else {
                throw JournalManagedStoreError.integrityFailure(
                    .purgeRedactionEvidence
                )
            }
        }
    }

    private func verifyReadableTextInboundIntegrity(
        _ database: OpaquePointer
    ) throws {
        do {
            try verifyReadableTextInboundIntegrityUnchecked(database)
        } catch let error as JournalManagedStoreError {
            throw error
        } catch {
            throw JournalManagedStoreError.integrityFailure(
                .operationOutboxCompleteness
            )
        }
    }

    private func verifyReadableTextInboundIntegrityUnchecked(
        _ database: OpaquePointer
    ) throws {
        // `initializeExisting` deliberately runs integrity verification before
        // publishing the reopened actor's namespace. Read the singleton scope
        // from the same connection so inbound verification participates in
        // that pre-publication check instead of treating a healthy reopen as a
        // closed actor.
        let namespaceID = try scopeNamespace(database)
        let rows: [JournalManagedReadableTextStagedComponent]
        do {
            rows = try readableTextInboundComponents(
                database,
                namespaceID: namespaceID
            )
            for row in rows {
                _ = try validateReadableTextInboundPayload(
                    JournalManagedReadableTextInboundComponent(
                        namespaceID: namespaceID,
                        component: row.component,
                        opaqueRecordName: row.opaqueRecordName,
                        canonicalPayload: row.canonicalPayload,
                        receiveGeneration: row.receiveGeneration,
                        receivedAtMilliseconds: row.receivedAtMilliseconds
                    )
                )
            }
        } catch {
            throw JournalManagedStoreError.integrityFailure(
                .operationOutboxCompleteness
            )
        }
        let byID = Dictionary(
            uniqueKeysWithValues: rows.map { ($0.component, $0) }
        )
        let statement = try prepare(
            database,
            sql: """
            SELECT i.operation_id, i.root_component_digest,
                   i.materialized_at_ms, i.canonical_publication_receipt,
                   i.receipt_state, i.purge_id, i.redacted_at_ms,
                   o.semantic_digest, o.canonical_manifest,
                   o.expected_member_count, o.completeness_state,
                   o.operation_kind, o.first_seen_at_ms, o.completed_at_ms,
                   (SELECT COUNT(*) FROM sync_outbox s
                    WHERE s.namespace_id = i.namespace_id
                      AND s.operation_id = i.operation_id)
            FROM readable_text_inbound_materialization i
            JOIN operations o
              ON o.namespace_id = i.namespace_id
             AND o.operation_id = i.operation_id
            WHERE i.namespace_id = ?
            ORDER BY i.operation_id
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        var covered = Set<SyncComponentID>()
        var affectedEntryIDs = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let operationID = try columnText(statement, at: 0)
            let materializedAt = sqlite3_column_int64(statement, 2)
            let receipt: ManagedReadableTextInboundPublicationReceiptPayload
            do {
                receipt = try decodeReadableTextInboundPublicationReceipt(
                    columnData(statement, at: 3)
                )
            } catch {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
            let receiptState = sqlite3_column_int64(statement, 4)
            let purgeID = columnOptionalText(statement, at: 5)
            let redactedAt = columnOptionalInteger(statement, at: 6)
            let rootID: SyncComponentID
            do {
                rootID = try SyncComponentID(
                    kind: .operationRoot,
                    logicalDigest: try columnText(statement, at: 1)
                )
            } catch {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
            guard receipt.namespaceID == namespaceID,
                  receipt.operationID == operationID,
                  receipt.rootComponentDigest == rootID.logicalDigest,
                  receipt.materializedAtMilliseconds == materializedAt,
                  receipt.semanticCommandDigest
                    == (try columnText(statement, at: 7)),
                  sqlite3_column_int64(statement, 9)
                    == Int64(receipt.members.count),
                  sqlite3_column_int64(statement, 10) == 1,
                  sqlite3_column_int64(statement, 11) == 0,
                  sqlite3_column_int64(statement, 12) >= 0,
                  columnOptionalInteger(statement, at: 13) != nil,
                  (0...1).contains(
                    Int(sqlite3_column_int64(statement, 14))
                  ),
                  receipt.outboundDisposition
                    == Int(sqlite3_column_int64(statement, 14)),
                  receipt.publicationMode == (
                    sqlite3_column_int64(statement, 14) == 0
                        ? "remoteInbound" : "localEcho"
                  ),
                  (receiptState == 0 && purgeID == nil
                    && redactedAt == nil)
                    || (receiptState == 1 && purgeID != nil
                        && redactedAt != nil) else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
            let syncOutboxCount = Int(
                sqlite3_column_int64(statement, 14)
            )

            let memberStatement = try prepare(
                database,
                sql: """
                SELECT entry_id, event_hash, complete_head_set_digest, ordinal
                FROM operation_members
                WHERE namespace_id = ? AND operation_id = ?
                ORDER BY ordinal
                """
            )
            defer { sqlite3_finalize(memberStatement) }
            try bind(namespaceID, to: memberStatement, at: 1)
            try bind(operationID, to: memberStatement, at: 2)
            var members: [ManagedReadableTextInboundReceiptMember] = []
            var ordinal: Int64 = 0
            while true {
                let memberResult = sqlite3_step(memberStatement)
                if memberResult == SQLITE_DONE { break }
                guard memberResult == SQLITE_ROW,
                      sqlite3_column_int64(memberStatement, 3) == ordinal,
                      Self.isCanonicalDigest(
                        try columnText(memberStatement, at: 2)
                      ) else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
                let entryID = try columnText(memberStatement, at: 0)
                let eventHash = try columnText(memberStatement, at: 1)
                let eventStatement = try prepare(
                    database,
                    sql: """
                    SELECT canonical_event
                    FROM event_nodes
                    WHERE namespace_id = ? AND entry_id = ?
                      AND event_hash = ? AND operation_id = ?
                    """
                )
                try bind(namespaceID, to: eventStatement, at: 1)
                try bind(entryID, to: eventStatement, at: 2)
                try bind(eventHash, to: eventStatement, at: 3)
                try bind(operationID, to: eventStatement, at: 4)
                guard sqlite3_step(eventStatement) == SQLITE_ROW else {
                    sqlite3_finalize(eventStatement)
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
                let eventDigest: String
                if sqlite3_column_type(eventStatement, 0) == SQLITE_NULL {
                    guard receiptState == 1 else {
                        sqlite3_finalize(eventStatement)
                        throw JournalManagedStoreError.integrityFailure(
                            .operationCompleteness
                        )
                    }
                    eventDigest = receipt.members[Int(ordinal)]
                        .canonicalEventDigest
                } else {
                    eventDigest =
                        JournalManagedTextWireCodec.eventCanonicalDigest(
                            columnData(eventStatement, at: 0)
                        )
                }
                guard sqlite3_step(eventStatement) == SQLITE_DONE else {
                    sqlite3_finalize(eventStatement)
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
                sqlite3_finalize(eventStatement)
                let parentStatement = try prepare(
                    database,
                    sql: """
                    SELECT parent_hash FROM event_parents
                    WHERE namespace_id = ? AND entry_id = ?
                      AND event_hash = ?
                    ORDER BY ordinal
                    """
                )
                try bind(namespaceID, to: parentStatement, at: 1)
                try bind(entryID, to: parentStatement, at: 2)
                try bind(eventHash, to: parentStatement, at: 3)
                var parentMaterial = Data()
                while true {
                    let parentResult = sqlite3_step(parentStatement)
                    if parentResult == SQLITE_DONE { break }
                    guard parentResult == SQLITE_ROW else {
                        sqlite3_finalize(parentStatement)
                        throw JournalManagedStoreError.integrityFailure(
                            .operationCompleteness
                        )
                    }
                    appendManagedOperationManifestValue(
                        Data(
                            try columnText(parentStatement, at: 0).utf8
                        ),
                        to: &parentMaterial
                    )
                }
                sqlite3_finalize(parentStatement)
                members.append(
                    ManagedReadableTextInboundReceiptMember(
                        entryID: entryID,
                        eventHash: eventHash,
                        completeHeadSetDigest:
                            try columnText(memberStatement, at: 2),
                        wireOrdinal: ordinal,
                        storedOrdinal: ordinal,
                        canonicalEventDigest: eventDigest,
                        parentVectorDigest: legacyDigest(
                            domain:
                                "LocalJournal.ManagedReadableTextInboundParents.v1",
                            data: parentMaterial
                        )
                    )
                )
                ordinal += 1
            }
            guard members == receipt.members else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            let immutableEntryEvidence =
                try readableTextInboundPublicationEntryEvidence(
                    operationID: operationID,
                    namespaceID: namespaceID,
                    database: database
                )
            let memberEntryIDs = Set(members.map(\.entryID)).sorted()
            if receipt.publicationMode == "remoteInbound" {
                guard receipt.entryEvidence == immutableEntryEvidence,
                      receipt.entryEvidence.map(\.entryID)
                        == memberEntryIDs else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
            } else {
                guard receipt.publicationMode == "localEcho",
                      receipt.entryEvidence.isEmpty,
                      immutableEntryEvidence.isEmpty else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
            }
            guard try readableTextInboundPublicationEventEvidence(
                operationID: operationID,
                namespaceID: namespaceID,
                database: database
            ) == receipt.closureEvents else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            guard try readableTextInboundPublicationHeadEvidence(
                operationID: operationID,
                namespaceID: namespaceID,
                database: database
            ) == receipt.initialHeadEventHashes else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            if receiptState == 0 {
                guard let root = byID[rootID], root.disposition == 1,
                      let closure =
                        try JournalManagedReadableTextInboundAssembler.assemble(
                            root: root,
                            namespaceID: namespaceID,
                            components: byID
                        ),
                      closure.operationID.uuidString.lowercased()
                        == operationID,
                      closure.semanticCommandDigest
                        == receipt.semanticCommandDigest,
                      closure.headEventHashes.sorted()
                        == receipt.initialHeadEventHashes,
                      closure.canonicalRoot == columnData(statement, at: 8),
                      closure.componentIDs.allSatisfy({
                        byID[$0]?.disposition == 1
                      }) else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
                for event in closure.events {
                    guard try readableTextInboundStoredEventMatches(
                        event,
                        namespaceID: namespaceID,
                        database: database
                    ) else {
                        throw JournalManagedStoreError.integrityFailure(
                            .operationCompleteness
                        )
                    }
                    affectedEntryIDs.insert(event.entryID.description)
                }
                guard try readableTextInboundReceiptEvents(closure.events)
                        == receipt.closureEvents else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
                let observedComponents = try closure.componentIDs.sorted().map {
                    component
                        -> ManagedReadableTextInboundReceiptComponent in
                    guard let row = byID[component] else {
                        throw JournalManagedStoreError.integrityFailure(
                            .operationOutboxCompleteness
                        )
                    }
                    let inbound =
                        JournalManagedReadableTextInboundComponent(
                            namespaceID: namespaceID,
                            component: row.component,
                            opaqueRecordName: row.opaqueRecordName,
                            canonicalPayload: row.canonicalPayload,
                            receiveGeneration: row.receiveGeneration,
                            receivedAtMilliseconds:
                                row.receivedAtMilliseconds
                        )
                    let identity =
                        try readableTextInboundComponentIdentity(
                            inbound,
                            metadata:
                                validateReadableTextInboundPayload(inbound)
                        )
                    let identityAudit =
                        try readableTextInboundComponentIdentityAudit(
                            identity,
                            namespaceID: namespaceID,
                            database: database
                        )
                    return ManagedReadableTextInboundReceiptComponent(
                        kind: component.kind.rawValue,
                        digest: component.logicalDigest,
                        opaqueRecordNameDigest:
                            identity.opaqueRecordNameDigest,
                        operationID: identity.operationID,
                        transportEntrySetDigest:
                            identity.transportEntrySetDigest,
                        firstReceiveGeneration:
                            identityAudit.firstReceiveGeneration,
                        firstReceivedAtMilliseconds:
                            identityAudit.firstReceivedAtMilliseconds
                    )
                }
                guard observedComponents == receipt.components else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
                covered.formUnion(closure.componentIDs)
            } else {
                guard let purgeID,
                      try scalar(
                        database,
                        sql: """
                        SELECT COUNT(*)
                        FROM readable_text_inbound_redaction_receipt
                        WHERE namespace_id = ? AND operation_id = ?
                          AND purge_id = ?
                        """,
                        bindings: [
                            .text(namespaceID), .text(operationID),
                            .text(purgeID),
                        ]
                      ) >= 1 else {
                    throw JournalManagedStoreError.integrityFailure(
                        .purgeRedactionEvidence
                    )
                }
            }
            _ = syncOutboxCount
        }
        let materializedRows = Set(
            rows.filter { $0.disposition == 1 }.map(\.component)
        )
        guard covered == materializedRows else {
            throw JournalManagedStoreError.integrityFailure(
                .operationOutboxCompleteness
            )
        }
        for entryID in affectedEntryIDs.sorted() {
            try verifyReadableTextInboundCurrentEntryState(
                entryID: entryID,
                namespaceID: namespaceID,
                database: database
            )
        }
        try verifyReadableTextInboundRedactionReceiptIntegrity(
            namespaceID: namespaceID,
            database: database
        )
        try verifyReadableTextInboundQuarantineIntegrity(
            namespaceID: namespaceID,
            database: database
        )
        try verifyReadableTextInboundComponentIdentityIntegrity(
            namespaceID: namespaceID,
            database: database
        )
    }

    private func verifyReadableTextInboundRedactionReceiptIntegrity(
        namespaceID: String,
        database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT r.operation_id, r.entry_id, r.event_hash, r.purge_id,
                   r.canonical_redaction_receipt, r.redacted_at_ms,
                   i.root_component_digest,
                   i.canonical_publication_receipt,
                   m.manifest_digest, m.created_at_ms,
                   e.operation_id, e.node_kind, e.purge_id
            FROM readable_text_inbound_redaction_receipt r
            JOIN readable_text_inbound_materialization i
              ON i.namespace_id = r.namespace_id
             AND i.operation_id = r.operation_id
            JOIN redaction_manifests m
              ON m.namespace_id = r.namespace_id
             AND m.entry_id = r.entry_id
             AND m.original_event_hash = r.event_hash
             AND m.purge_id = r.purge_id
            JOIN event_nodes e
              ON e.namespace_id = r.namespace_id
             AND e.entry_id = r.entry_id
             AND e.event_hash = r.event_hash
            WHERE r.namespace_id = ?
            ORDER BY r.operation_id, r.entry_id, r.event_hash, r.purge_id
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let operationID = try columnText(statement, at: 0)
            let entryID = try columnText(statement, at: 1)
            let eventHash = try columnText(statement, at: 2)
            let purgeID = try columnText(statement, at: 3)
            let canonicalRedactionReceipt = columnData(statement, at: 4)
            let redactedAt = sqlite3_column_int64(statement, 5)
            let rootComponentDigest = try columnText(statement, at: 6)
            let canonicalPublicationReceipt = columnData(statement, at: 7)
            let manifestDigest = try columnText(statement, at: 8)
            let publication =
                try decodeReadableTextInboundPublicationReceipt(
                    canonicalPublicationReceipt
                )
            let redaction =
                try decodeReadableTextInboundRedactionReceipt(
                    canonicalRedactionReceipt
                )
            for component in publication.components {
                guard try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM purge_reachability
                    WHERE namespace_id = ? AND entry_id = ? AND purge_id = ?
                      AND copy_kind = 4 AND copy_digest = ?
                      AND component_kind = ? AND disposition = 0
                    """,
                    bindings: [
                        .text(namespaceID), .text(entryID), .text(purgeID),
                        .text(component.digest), .text(component.kind),
                    ]
                ) == 1 else {
                    throw JournalManagedStoreError.integrityFailure(
                        .purgeRedactionEvidence
                    )
                }
            }
            guard let closureEvent = publication.closureEvents.first(
                where: {
                    $0.entryID == entryID && $0.eventHash == eventHash
                        && $0.operationID
                            == (try? columnText(statement, at: 10))
                }
            ), redaction == ManagedReadableTextInboundRedactionReceiptPayload(
                schemaVersion: 1,
                namespaceID: namespaceID,
                operationID: operationID,
                rootComponentDigest: rootComponentDigest,
                entryID: entryID,
                eventOperationID: closureEvent.operationID,
                eventHash: eventHash,
                purgeID: purgeID,
                publicationReceiptDigest: legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundPublicationReceiptBytes.v1",
                    data: canonicalPublicationReceipt
                ),
                canonicalEventDigest: closureEvent.canonicalEventDigest,
                parentVectorDigest: closureEvent.parentVectorDigest,
                redactionManifestDigest: manifestDigest
            ), publication.namespaceID == namespaceID,
               publication.operationID == operationID,
               publication.rootComponentDigest == rootComponentDigest,
               redactedAt == sqlite3_column_int64(statement, 9),
               sqlite3_column_int64(statement, 11) == 1,
               columnOptionalText(statement, at: 12) == purgeID else {
                throw JournalManagedStoreError.integrityFailure(
                    .purgeRedactionEvidence
                )
            }
        }

        let materializations = try prepare(
            database,
            sql: """
            SELECT operation_id, canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE namespace_id = ?
            ORDER BY operation_id
            """
        )
        defer { sqlite3_finalize(materializations) }
        try bind(namespaceID, to: materializations, at: 1)
        while true {
            let result = sqlite3_step(materializations)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let operationID = try columnText(materializations, at: 0)
            let publication =
                try decodeReadableTextInboundPublicationReceipt(
                    columnData(materializations, at: 1)
                )
            for event in publication.closureEvents {
                let node = try prepare(
                    database,
                    sql: """
                    SELECT node_kind, purge_id, canonical_event
                    FROM event_nodes
                    WHERE namespace_id = ? AND entry_id = ?
                      AND event_hash = ?
                    """
                )
                try bind(namespaceID, to: node, at: 1)
                try bind(event.entryID, to: node, at: 2)
                try bind(event.eventHash, to: node, at: 3)
                guard sqlite3_step(node) == SQLITE_ROW else {
                    sqlite3_finalize(node)
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
                let nodeKind = sqlite3_column_int64(node, 0)
                let purgeID = columnOptionalText(node, at: 1)
                let canonicalEvent = sqlite3_column_type(node, 2)
                    == SQLITE_NULL ? nil : columnData(node, at: 2)
                guard sqlite3_step(node) == SQLITE_DONE else {
                    sqlite3_finalize(node)
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
                sqlite3_finalize(node)
                if nodeKind == 0 {
                    guard let canonicalEvent,
                          let storedEvent = try? JournalManagedEventV1
                            .decodeCanonicalJSONData(canonicalEvent),
                          try readableTextInboundReceiptEvents(
                            [storedEvent]
                          ) == [event] else {
                        throw JournalManagedStoreError.integrityFailure(
                            .operationCompleteness
                        )
                    }
                } else if nodeKind == 1 {
                    guard let purgeID,
                          try scalar(
                            database,
                            sql: """
                            SELECT COUNT(*)
                            FROM readable_text_inbound_redaction_receipt
                            WHERE namespace_id = ? AND operation_id = ?
                              AND entry_id = ? AND event_hash = ?
                              AND purge_id = ?
                            """,
                            bindings: [
                                .text(namespaceID), .text(operationID),
                                .text(event.entryID),
                                .text(event.eventHash), .text(purgeID),
                            ]
                          ) == 1 else {
                        throw JournalManagedStoreError.integrityFailure(
                            .purgeRedactionEvidence
                        )
                    }
                } else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationCompleteness
                    )
                }
            }
        }
    }

    private func verifyReadableTextInboundQuarantineIntegrity(
        namespaceID: String,
        database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT component_kind, component_digest,
                   opaque_record_name_digest, operation_id, entry_id,
                   event_hash, transport_entry_set_digest, purge_id,
                   canonical_evidence, receive_generation, quarantined_at_ms
            FROM readable_text_inbound_quarantine
            WHERE namespace_id = ?
            ORDER BY component_kind, component_digest, entry_id,
                     purge_id, receive_generation
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let receipt: ManagedReadableTextInboundQuarantineReceiptPayload
            do {
                receipt = try decodeReadableTextInboundQuarantineReceipt(
                    columnData(statement, at: 8)
                )
            } catch {
                throw JournalManagedStoreError.integrityFailure(
                    .purgeRedactionEvidence
                )
            }
            guard receipt.namespaceID == namespaceID,
                  receipt.componentKind
                    == (try columnText(statement, at: 0)),
                  receipt.componentDigest
                    == (try columnText(statement, at: 1)),
                  receipt.opaqueRecordNameDigest
                    == (try columnText(statement, at: 2)),
                  receipt.operationID == (try columnText(statement, at: 3)),
                  receipt.entryID == (try columnText(statement, at: 4)),
                  receipt.eventHash == columnOptionalText(statement, at: 5),
                  receipt.transportEntrySetDigest
                    == (try columnText(statement, at: 6)),
                  receipt.purgeID == (try columnText(statement, at: 7)),
                  receipt.receiveGeneration
                    == sqlite3_column_int64(statement, 9),
                  receipt.quarantinedAtMilliseconds
                    == sqlite3_column_int64(statement, 10),
                  try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*)
                    FROM readable_text_inbound_transport_entry_membership
                    WHERE namespace_id = ?
                      AND transport_entry_set_digest = ? AND entry_id = ?
                    """,
                    bindings: [
                        .text(namespaceID),
                        .text(receipt.transportEntrySetDigest),
                        .text(receipt.entryID),
                    ]
                  ) == 1,
                  try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*)
                    FROM readable_text_inbound_component_identity
                    WHERE namespace_id = ? AND component_kind = ?
                      AND component_digest = ?
                      AND opaque_record_name_digest = ?
                      AND operation_id = ?
                      AND transport_entry_set_digest = ?
                      AND first_receive_generation = ?
                      AND first_received_at_ms = ?
                    """,
                    bindings: [
                        .text(namespaceID),
                        .text(receipt.componentKind),
                        .text(receipt.componentDigest),
                        .text(receipt.opaqueRecordNameDigest),
                        .text(receipt.operationID),
                        .text(receipt.transportEntrySetDigest),
                        .integer(receipt.firstReceiveGeneration),
                        .integer(receipt.firstReceivedAtMilliseconds),
                    ]
                  ) == 1,
                  try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM purge_reachability
                    WHERE namespace_id = ? AND entry_id = ? AND purge_id = ?
                      AND copy_kind = 4 AND copy_digest = ?
                      AND component_kind = ? AND disposition = 0
                    """,
                    bindings: [
                        .text(namespaceID), .text(receipt.entryID),
                        .text(receipt.purgeID),
                        .text(receipt.componentDigest),
                        .text(receipt.componentKind),
                    ]
                  ) == 1 else {
                throw JournalManagedStoreError.integrityFailure(
                    .purgeRedactionEvidence
                )
            }
            if let eventHash = receipt.eventHash {
                guard try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM purge_reachability
                    WHERE namespace_id = ? AND entry_id = ? AND purge_id = ?
                      AND copy_kind = 4 AND copy_digest = ?
                      AND component_kind IS NULL AND disposition = 0
                    """,
                    bindings: [
                        .text(namespaceID), .text(receipt.entryID),
                        .text(receipt.purgeID), .text(eventHash),
                    ]
                ) == 1 else {
                    throw JournalManagedStoreError.integrityFailure(
                        .purgeRedactionEvidence
                    )
                }
            }
        }
    }

    private func verifyReadableTextInboundComponentIdentityIntegrity(
        namespaceID: String,
        database: OpaquePointer
    ) throws {
        let ledgerStatement = try prepare(
            database,
            sql: """
            SELECT component_kind, component_digest,
                   opaque_record_name_digest, operation_id,
                   transport_entry_set_digest, first_receive_generation,
                   first_received_at_ms
            FROM readable_text_inbound_component_identity
            WHERE namespace_id = ?
            ORDER BY component_kind, component_digest
            """
        )
        defer { sqlite3_finalize(ledgerStatement) }
        try bind(namespaceID, to: ledgerStatement, at: 1)
        var ledger = Set<ManagedReadableTextInboundComponentIdentity>()
        var ledgerAudits:
            [ManagedReadableTextInboundComponentIdentity:
                ManagedReadableTextInboundComponentIdentityAudit] = [:]
        while true {
            let result = sqlite3_step(ledgerStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let identity = ManagedReadableTextInboundComponentIdentity(
                componentKind: try columnText(ledgerStatement, at: 0),
                componentDigest: try columnText(ledgerStatement, at: 1),
                opaqueRecordNameDigest:
                    try columnText(ledgerStatement, at: 2),
                operationID: try columnText(ledgerStatement, at: 3),
                transportEntrySetDigest:
                    try columnText(ledgerStatement, at: 4)
            )
            let audit = ManagedReadableTextInboundComponentIdentityAudit(
                firstReceiveGeneration:
                    sqlite3_column_int64(ledgerStatement, 5),
                firstReceivedAtMilliseconds:
                    sqlite3_column_int64(ledgerStatement, 6)
            )
            guard SyncComponentKind(rawValue: identity.componentKind) != nil,
                  Self.isCanonicalDigest(identity.componentDigest),
                  Self.isCanonicalDigest(identity.opaqueRecordNameDigest),
                  Self.isCanonicalDigest(
                    identity.transportEntrySetDigest
                  ),
                  audit.firstReceiveGeneration > 0,
                  audit.firstReceivedAtMilliseconds >= 0,
                  ledger.insert(identity).inserted,
                  ledgerAudits.updateValue(
                    audit,
                    forKey: identity
                  ) == nil else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
        }

        let membershipStatement = try prepare(
            database,
            sql: """
            SELECT transport_entry_set_digest, entry_id
            FROM readable_text_inbound_transport_entry_membership
            WHERE namespace_id = ?
            ORDER BY transport_entry_set_digest, entry_id
            """
        )
        defer { sqlite3_finalize(membershipStatement) }
        try bind(namespaceID, to: membershipStatement, at: 1)
        var memberships: [String: [String]] = [:]
        while true {
            let result = sqlite3_step(membershipStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            memberships[
                try columnText(membershipStatement, at: 0),
                default: []
            ].append(try columnText(membershipStatement, at: 1))
        }
        for (digest, entries) in memberships {
            guard !entries.isEmpty,
                  entries == entries.sorted(),
                  Set(entries).count == entries.count,
                  digest == legacyDigest(
                    domain:
                        "LocalJournal.ManagedReadableTextInboundTransportEntrySet.v1",
                    data: try canonicalDraftPromotionJSON(entries)
                  ) else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
        }
        guard Set(memberships.keys)
                == Set(ledger.map(\.transportEntrySetDigest)) else {
            throw JournalManagedStoreError.integrityFailure(
                .operationOutboxCompleteness
            )
        }

        var observed = Set<ManagedReadableTextInboundComponentIdentity>()
        for row in try readableTextInboundComponents(
            database,
            namespaceID: namespaceID
        ) {
            let component = JournalManagedReadableTextInboundComponent(
                namespaceID: namespaceID,
                component: row.component,
                opaqueRecordName: row.opaqueRecordName,
                canonicalPayload: row.canonicalPayload,
                receiveGeneration: row.receiveGeneration,
                receivedAtMilliseconds: row.receivedAtMilliseconds
            )
            let metadata = try validateReadableTextInboundPayload(component)
            let identity = try readableTextInboundComponentIdentity(
                component,
                metadata: metadata
            )
            guard let audit = ledgerAudits[identity],
                  audit.firstReceiveGeneration <= row.receiveGeneration,
                  audit.firstReceivedAtMilliseconds
                    <= row.receivedAtMilliseconds else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
            observed.insert(identity)
        }

        let quarantine = try prepare(
            database,
            sql: """
            SELECT DISTINCT component_kind, component_digest,
                            opaque_record_name_digest, operation_id,
                            transport_entry_set_digest
            FROM readable_text_inbound_quarantine
            WHERE namespace_id = ?
            ORDER BY component_kind, component_digest
            """
        )
        defer { sqlite3_finalize(quarantine) }
        try bind(namespaceID, to: quarantine, at: 1)
        while true {
            let result = sqlite3_step(quarantine)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            observed.insert(
                ManagedReadableTextInboundComponentIdentity(
                    componentKind: try columnText(quarantine, at: 0),
                    componentDigest: try columnText(quarantine, at: 1),
                    opaqueRecordNameDigest:
                        try columnText(quarantine, at: 2),
                    operationID: try columnText(quarantine, at: 3),
                    transportEntrySetDigest:
                        try columnText(quarantine, at: 4)
                )
            )
        }

        let materializations = try prepare(
            database,
            sql: """
            SELECT operation_id, canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE namespace_id = ?
            ORDER BY operation_id
            """
        )
        defer { sqlite3_finalize(materializations) }
        try bind(namespaceID, to: materializations, at: 1)
        while true {
            let result = sqlite3_step(materializations)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let operationID = try columnText(materializations, at: 0)
            let receipt = try decodeReadableTextInboundPublicationReceipt(
                columnData(materializations, at: 1)
            )
            guard receipt.namespaceID == namespaceID,
                  receipt.operationID == operationID else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
            for component in receipt.components {
                let identity =
                    ManagedReadableTextInboundComponentIdentity(
                        componentKind: component.kind,
                        componentDigest: component.digest,
                        opaqueRecordNameDigest:
                            component.opaqueRecordNameDigest,
                        operationID: component.operationID,
                        transportEntrySetDigest:
                            component.transportEntrySetDigest
                    )
                guard ledgerAudits[identity]
                    == ManagedReadableTextInboundComponentIdentityAudit(
                        firstReceiveGeneration:
                            component.firstReceiveGeneration,
                        firstReceivedAtMilliseconds:
                            component.firstReceivedAtMilliseconds
                    ) else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
                observed.insert(identity)
            }
        }
        guard observed == ledger else {
            throw JournalManagedStoreError.integrityFailure(
                .operationOutboxCompleteness
            )
        }
    }

    private func verifyReadableTextInboundCurrentEntryState(
        entryID: String,
        namespaceID: String,
        database: OpaquePointer
    ) throws {
        let eventStatement = try prepare(
            database,
            sql: """
            SELECT event_hash, operation_id, schema_version, node_kind,
                   payload_kind, canonical_event
            FROM event_nodes
            WHERE namespace_id = ? AND entry_id = ?
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(eventStatement) }
        try bind(namespaceID, to: eventStatement, at: 1)
        try bind(entryID, to: eventStatement, at: 2)
        var events: [JournalManagedEventV1] = []
        while true {
            let result = sqlite3_step(eventStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  sqlite3_column_int64(eventStatement, 2) == 1,
                  sqlite3_column_int64(eventStatement, 3) == 0,
                  sqlite3_column_type(eventStatement, 5) != SQLITE_NULL else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            let canonical = columnData(eventStatement, at: 5)
            let event: JournalManagedEventV1
            do {
                event = try JournalManagedEventV1.decodeCanonicalJSONData(
                    canonical
                )
            } catch {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            let expectedPayloadKind: Int64
            switch event.payload {
            case .snapshot: expectedPayloadKind = 0
            case .tombstone: expectedPayloadKind = 1
            }
            guard event.journalNamespaceID == namespaceID,
                  event.entryID.description == entryID,
                  event.selfHash == (try columnText(eventStatement, at: 0)),
                  event.operationID.uuidString.lowercased()
                    == (try columnText(eventStatement, at: 1)),
                  sqlite3_column_int64(eventStatement, 4)
                    == expectedPayloadKind,
                  try readableTextInboundParentsMatch(
                    event,
                    namespaceID: namespaceID,
                    database: database
                  ) else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            events.append(event)
        }
        guard !events.isEmpty else {
            throw JournalManagedStoreError.integrityFailure(
                .operationCompleteness
            )
        }
        let eventHashes = Set(events.map(\.selfHash))
        let referencedParents = Set(events.flatMap(\.parentEventHashes))
        guard referencedParents.isSubset(of: eventHashes) else {
            throw JournalManagedStoreError.integrityFailure(
                .operationCompleteness
            )
        }
        let expectedHeads = eventHashes.subtracting(referencedParents).sorted()
        let headStatement = try prepare(
            database,
            sql: """
            SELECT event_hash, head_kind
            FROM entry_head_candidates
            WHERE namespace_id = ? AND entry_id = ?
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(headStatement) }
        try bind(namespaceID, to: headStatement, at: 1)
        try bind(entryID, to: headStatement, at: 2)
        var observedHeads: [String] = []
        while true {
            let result = sqlite3_step(headStatement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  sqlite3_column_int64(headStatement, 1) == 0 else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            observedHeads.append(try columnText(headStatement, at: 0))
        }
        guard observedHeads == expectedHeads else {
            throw JournalManagedStoreError.integrityFailure(
                .operationCompleteness
            )
        }

        let eventsByHash = Dictionary(
            uniqueKeysWithValues: events.map { ($0.selfHash, $0) }
        )
        let headEvents = try expectedHeads.map { hash -> JournalManagedEventV1 in
            guard let event = eventsByHash[hash] else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationCompleteness
                )
            }
            return event
        }
        let headDigest = managedHeadSetDigest(expectedHeads)
        let projection = try prepare(
            database,
            sql: """
            SELECT selected_event_hash, complete_head_set_digest,
                   journal_day, title, body, created_at_ms,
                   created_at_provenance, updated_at_ms, is_starred,
                   lifecycle_state, conflict_state, projection_generation
            FROM entry_projection
            WHERE namespace_id = ? AND entry_id = ?
            """
        )
        defer { sqlite3_finalize(projection) }
        try bind(namespaceID, to: projection, at: 1)
        try bind(entryID, to: projection, at: 2)
        guard sqlite3_step(projection) == SQLITE_ROW,
              try columnText(projection, at: 1) == headDigest,
              sqlite3_column_int64(projection, 11) > 0 else {
            throw JournalManagedStoreError.integrityFailure(
                .projectionReference
            )
        }
        if headEvents.count == 1, let event = headEvents.first {
            let material = legacyProjectionMaterial(event)
            guard columnOptionalText(projection, at: 0) == event.selfHash,
                  columnOptionalText(projection, at: 2)
                    == material.journalDay,
                  try columnText(projection, at: 3) == material.title,
                  try columnText(projection, at: 4) == material.body,
                  columnOptionalInteger(projection, at: 5)
                    == material.createdAtMilliseconds,
                  sqlite3_column_int64(projection, 6)
                    == provenanceCode(material.createdAtProvenance),
                  sqlite3_column_int64(projection, 7)
                    == material.updatedAtMilliseconds,
                  sqlite3_column_int64(projection, 8)
                    == (material.isStarred ? 1 : 0),
                  sqlite3_column_int64(projection, 9)
                    == material.lifecycleState,
                  sqlite3_column_int64(projection, 10) == 0,
                  sqlite3_step(projection) == SQLITE_DONE,
                  try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*) FROM conflicts
                    WHERE namespace_id = ? AND entry_id = ?
                    """,
                    bindings: [.text(namespaceID), .text(entryID)]
                  ) == 0 else {
                throw JournalManagedStoreError.integrityFailure(
                    .projectionReference
                )
            }
            return
        }

        let materials = headEvents.map(legacyProjectionMaterial)
        let days = Set(materials.compactMap(\.journalDay))
        guard columnOptionalText(projection, at: 0) == nil,
              columnOptionalText(projection, at: 2)
                == (days.count == 1 ? days.first : nil),
              try columnText(projection, at: 3) == "",
              try columnText(projection, at: 4) == "",
              columnOptionalInteger(projection, at: 5) == nil,
              sqlite3_column_int64(projection, 6)
                == provenanceCode(.unknown),
              sqlite3_column_int64(projection, 7)
                == (materials.map(\.updatedAtMilliseconds).max() ?? 0),
              sqlite3_column_int64(projection, 8) == 0,
              sqlite3_column_int64(projection, 9) == 3,
              sqlite3_column_int64(projection, 10) == 1,
              sqlite3_step(projection) == SQLITE_DONE else {
            throw JournalManagedStoreError.integrityFailure(
                .projectionReference
            )
        }
        let conflictBytes = Data(expectedHeads.joined(separator: "\n").utf8)
        let conflictDigest = legacyDigest(
            domain: "LocalJournal.ManagedReadableTextInboundConflict.v1",
            data: conflictBytes
        )
        let conflict = try prepare(
            database,
            sql: """
            SELECT conflict_digest, canonical_conflict, detected_at_ms
            FROM conflicts
            WHERE namespace_id = ? AND entry_id = ?
            """
        )
        defer { sqlite3_finalize(conflict) }
        try bind(namespaceID, to: conflict, at: 1)
        try bind(entryID, to: conflict, at: 2)
        guard sqlite3_step(conflict) == SQLITE_ROW,
              try columnText(conflict, at: 0) == conflictDigest,
              columnData(conflict, at: 1) == conflictBytes,
              sqlite3_column_int64(conflict, 2)
                == (materials.map(\.updatedAtMilliseconds).max() ?? 0),
              sqlite3_step(conflict) == SQLITE_DONE else {
            throw JournalManagedStoreError.integrityFailure(
                .projectionReference
            )
        }
    }

    private func verifyRemoteDeliveryIntegrity(
        _ database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT s.state, s.attempt_count, s.next_attempt_at_ms,
                   s.last_error_class, s.lease_account_scope_digest,
                   s.lease_engine_generation, s.lease_token,
                   s.lease_expires_at_ms, j.account_scope_digest,
                   (SELECT COUNT(*)
                      FROM remote_required_components r
                     WHERE r.namespace_id = s.namespace_id
                       AND r.operation_id = s.operation_id),
                   (SELECT COUNT(*)
                      FROM remote_required_components r
                     WHERE r.namespace_id = s.namespace_id
                       AND r.operation_id = s.operation_id
                       AND r.engine_generation = s.lease_engine_generation),
                   s.operation_id
            FROM sync_outbox s
            JOIN journal_scope j ON j.namespace_id = s.namespace_id
            ORDER BY s.namespace_id, s.change_id
            """
        )
        defer { sqlite3_finalize(statement) }

        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }

            let stateRawValue = Int(sqlite3_column_int64(statement, 0))
            let attemptCount = sqlite3_column_int64(statement, 1)
            let nextAttemptAtMilliseconds = columnOptionalInteger(
                statement,
                at: 2
            )
            let lastFailureRawValue = columnOptionalInteger(statement, at: 3)
                .map(Int.init)
            let leaseAccountScopeDigest = columnOptionalText(statement, at: 4)
            let leaseEngineGeneration = columnOptionalInteger(statement, at: 5)
            let leaseToken = columnOptionalText(statement, at: 6)
            let leaseExpiresAtMilliseconds = columnOptionalInteger(
                statement,
                at: 7
            )
            let scopeAccountScopeDigest = columnOptionalText(statement, at: 8)
            let requiredComponentCount = sqlite3_column_int64(statement, 9)
            let matchingGenerationCount = sqlite3_column_int64(statement, 10)
            let operationID = try columnText(statement, at: 11)

            guard let state = JournalManagedRemoteDeliveryState(
                rawValue: stateRawValue
            ),
            attemptCount >= 0,
            attemptCount <= Int64(UInt32.max),
            nextAttemptAtMilliseconds.map({ $0 >= 0 }) ?? true,
            lastFailureRawValue.map({
                JournalManagedRemoteFailureClass(rawValue: $0) != nil
            }) ?? true else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }

            let leasePresence = [
                leaseAccountScopeDigest != nil,
                leaseEngineGeneration != nil,
                leaseToken != nil,
                leaseExpiresAtMilliseconds != nil,
            ]
            guard leasePresence.allSatisfy({ $0 })
                    || leasePresence.allSatisfy({ !$0 }) else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }

            if leasePresence.allSatisfy({ $0 }) {
                guard let leaseAccountScopeDigest,
                      let leaseEngineGeneration,
                      let leaseToken,
                      let leaseExpiresAtMilliseconds,
                      Self.isCanonicalDigest(leaseAccountScopeDigest),
                      leaseAccountScopeDigest == scopeAccountScopeDigest,
                      leaseEngineGeneration > 0,
                      attemptCount > 0,
                      Self.isCanonicalUUID(leaseToken),
                      leaseExpiresAtMilliseconds >= 0,
                      requiredComponentCount > 0,
                      matchingGenerationCount == requiredComponentCount else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
            }

            guard requiredComponentCount > 0 else {
                guard state == .pending, attemptCount == 0,
                      nextAttemptAtMilliseconds == nil,
                      lastFailureRawValue == nil,
                      leasePresence.allSatisfy({ !$0 }) else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
                continue
            }

            let operationBindings: [SQLiteBinding] = [
                .text(try scopeNamespace(database)), .text(operationID),
            ]
            func deliveryStateCount(_ value: Int64) throws -> Int {
                try scalar(
                    database,
                    sql: """
                    SELECT COUNT(*)
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                      AND d.state = ?
                    """,
                    bindings: operationBindings + [.integer(value)]
                )
            }
            let pending = try deliveryStateCount(0)
            let leased = try deliveryStateCount(1)
            let acknowledged = try deliveryStateCount(2)
            let terminal = try deliveryStateCount(3)
            guard pending + leased + acknowledged + terminal
                    == Int(requiredComponentCount) else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
            let expectedState: JournalManagedRemoteDeliveryState
            if terminal > 0 {
                expectedState = .terminal
            } else if acknowledged == Int(requiredComponentCount) {
                expectedState = .acknowledged
            } else if leased > 0 {
                expectedState = .leased
            } else if pending > 0 {
                expectedState = .pending
            } else {
                expectedState = .terminal
            }
            let maximumComponentAttempt = try scalar(
                database,
                sql: """
                SELECT COALESCE(MAX(d.attempt_count), 0)
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                WHERE r.namespace_id = ? AND r.operation_id = ?
                """,
                bindings: operationBindings
            )
            let expectedAttempt = Int64(maximumComponentAttempt)
            var expectedNextAttempt: Int64?
            var expectedFailure: Int?
            var expectedLeaseAccount: String?
            var expectedLeaseGeneration: Int64?
            var expectedLeaseToken: String?
            var expectedLeaseExpiry: Int64?
            switch expectedState {
            case .pending:
                let next = try scalar(
                    database,
                    sql: """
                    SELECT COALESCE(MIN(COALESCE(d.next_attempt_at_ms, 0)), 0)
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                      AND d.state = 0
                    """,
                    bindings: operationBindings
                )
                expectedNextAttempt = next == 0 ? nil : Int64(next)
                let failure = try scalar(
                    database,
                    sql: """
                    SELECT COALESCE(MAX(d.last_error_class), -1)
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                      AND d.state = 0
                    """,
                    bindings: operationBindings
                )
                expectedFailure = failure < 0 ? nil : failure
            case .leased:
                break
            case .acknowledged:
                break
            case .terminal:
                let failure = try scalar(
                    database,
                    sql: """
                    SELECT COALESCE(MAX(d.last_error_class), -1)
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                      AND d.state = 3
                    """,
                    bindings: operationBindings
                )
                guard failure >= 0 else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
                expectedFailure = failure
            }
            if expectedState != .acknowledged {
                let order: String
                switch expectedState {
                case .pending:
                    order = "d.attempt_count DESC, COALESCE(d.next_attempt_at_ms, 0), d.enqueue_order"
                case .leased:
                    order = "d.attempt_count DESC, d.lease_expires_at_ms, d.enqueue_order"
                case .terminal:
                    order = "d.attempt_count DESC, d.enqueue_order"
                case .acknowledged:
                    preconditionFailure("acknowledged was excluded")
                }
                let representative = try prepare(
                    database,
                    sql: """
                    SELECT d.attempt_count, d.lease_account_scope_digest,
                           d.lease_engine_generation, d.lease_token,
                           d.lease_expires_at_ms
                    FROM remote_component_delivery d
                    JOIN remote_required_components r
                      ON r.namespace_id = d.namespace_id
                     AND r.owner_kind = d.owner_kind
                     AND r.owner_digest = d.owner_digest
                     AND r.component_digest = d.component_digest
                     AND r.record_type = d.record_type
                    WHERE r.namespace_id = ? AND r.operation_id = ?
                      AND d.state = ?
                    ORDER BY \(order) LIMIT 1
                    """
                )
                defer { sqlite3_finalize(representative) }
                try bind(operationBindings + [
                    .integer(Int64(expectedState.rawValue)),
                ], to: representative)
                guard sqlite3_step(representative) == SQLITE_ROW else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
                let representativeAttempt = sqlite3_column_int64(
                    representative, 0
                )
                expectedLeaseAccount = columnOptionalText(representative, at: 1)
                expectedLeaseGeneration = columnOptionalInteger(
                    representative, at: 2
                )
                expectedLeaseToken = columnOptionalText(representative, at: 3)
                expectedLeaseExpiry = columnOptionalInteger(
                    representative, at: 4
                )
                guard representativeAttempt >= 0,
                      representativeAttempt <= expectedAttempt,
                      sqlite3_step(representative) == SQLITE_DONE else {
                    throw JournalManagedStoreError.integrityFailure(
                        .operationOutboxCompleteness
                    )
                }
            }
            guard state == expectedState,
                  attemptCount == expectedAttempt,
                  nextAttemptAtMilliseconds == expectedNextAttempt,
                  lastFailureRawValue == expectedFailure,
                  leaseAccountScopeDigest == expectedLeaseAccount,
                  leaseEngineGeneration == expectedLeaseGeneration,
                  leaseToken == expectedLeaseToken,
                  leaseExpiresAtMilliseconds == expectedLeaseExpiry else {
                throw JournalManagedStoreError.integrityFailure(
                    .operationOutboxCompleteness
                )
            }
        }

        let requiredCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM remote_required_components"
        )
        let deliveryCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM remote_component_delivery"
        )
        let schedulerCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM remote_delivery_scheduler"
        )
        let scopeCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM journal_scope"
        )
        let invalidDeliveryCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM remote_component_delivery d
            JOIN remote_required_components r
              ON r.namespace_id = d.namespace_id
             AND r.owner_kind = d.owner_kind
             AND r.owner_digest = d.owner_digest
             AND r.component_digest = d.component_digest
             AND r.record_type = d.record_type
            JOIN sync_outbox s
              ON s.namespace_id = r.namespace_id
             AND s.operation_id = r.operation_id
            LEFT JOIN remote_component_ack a
              ON a.namespace_id = d.namespace_id
             AND a.owner_kind = d.owner_kind
             AND a.owner_digest = d.owner_digest
             AND a.logical_digest = d.component_digest
             AND a.record_type = d.record_type
            JOIN cloud_record_map m
              ON m.namespace_id = d.namespace_id
             AND m.logical_digest = d.component_digest
             AND m.record_type = d.record_type
            WHERE d.claim_count < d.retry_count
               OR d.cost_state NOT IN (0, 1)
               OR d.attempt_history_state NOT IN (0, 1)
               OR d.known_claim_count > d.claim_count
               OR d.known_retry_count > d.retry_count
               OR (d.attempt_history_state = 1 AND (
                    d.known_claim_count != d.claim_count
                    OR d.known_retry_count != d.retry_count
               ))
               OR (d.cost_state = 0 AND (
                    d.delivery_class != 0 OR d.encoded_byte_count != 1
                    OR d.media_byte_count != 0
               ))
               OR (d.cost_state = 1 AND (
                    d.encoded_byte_count <= 0
                    OR d.media_byte_count < 0
                    OR d.media_byte_count > d.encoded_byte_count
                    OR (d.delivery_class = 0 AND d.media_byte_count != 0)
                    OR (d.delivery_class = 1 AND d.media_byte_count <= 0)
               ))
               OR (d.claim_count = 0 AND (
                    d.attempt_count != 0 OR d.retry_count != 0
                    OR d.state NOT IN (0, 2)
                    OR (d.state = 0 AND d.lease_token IS NOT NULL)
                    OR (d.state = 2 AND a.logical_digest IS NULL)
               ))
               OR (d.claim_count > 0 AND (
                    d.attempt_count <= 0
                    OR (d.state != 2 AND (
                        d.lease_account_scope_digest IS NULL
                        OR d.lease_engine_generation IS NULL
                        OR d.lease_engine_generation != r.engine_generation
                        OR d.lease_token IS NULL
                        OR d.lease_expires_at_ms IS NULL
                    ))
               ))
               OR (d.state = 0 AND d.next_attempt_at_ms IS NOT NULL
                   AND d.last_error_class IS NULL)
               OR (d.state = 1 AND (
                    d.next_attempt_at_ms IS NOT NULL
                    OR d.last_error_class IS NOT NULL
               ))
               OR (d.state = 2 AND (
                    a.logical_digest IS NULL
                    OR d.next_attempt_at_ms IS NOT NULL
                    OR d.last_error_class IS NOT NULL
                    OR m.remote_state != 1
                    OR m.acknowledged_at_ms IS NULL
                    OR NOT (m.change_tag IS a.server_change_tag)
               ))
               OR (a.logical_digest IS NOT NULL AND d.state != 2)
               OR (d.state = 3 AND d.last_error_class IS NULL)
            """
        )
        guard requiredCount == deliveryCount,
              schedulerCount == scopeCount,
              invalidDeliveryCount == 0 else {
            throw JournalManagedStoreError.integrityFailure(
                .operationOutboxCompleteness
            )
        }
        let invalidSchedulerCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM remote_delivery_scheduler
            WHERE consecutive_text_records < 0
               OR consecutive_text_records > 4294967295
            """
        )
        guard invalidSchedulerCount == 0 else {
            throw JournalManagedStoreError.integrityFailure(
                .operationOutboxCompleteness
            )
        }
    }

    private func verifyDraftPromotionReceipts(
        _ database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT p.namespace_id, p.draft_id, p.generation, p.entry_id,
                   p.operation_id, p.event_hash, p.canonical_receipt,
                   p.promoted_at_ms, o.semantic_digest,
                   e.node_kind, e.canonical_event
            FROM draft_promotions p
            JOIN operations o
              ON o.namespace_id = p.namespace_id
             AND o.operation_id = p.operation_id
            JOIN event_nodes e
              ON e.namespace_id = p.namespace_id
             AND e.entry_id = p.entry_id
             AND e.event_hash = p.event_hash
             AND e.operation_id = p.operation_id
            ORDER BY p.namespace_id, p.draft_id, p.generation
            """
        )
        defer { sqlite3_finalize(statement) }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let namespaceID = try columnText(statement, at: 0)
            let draftID = try columnText(statement, at: 1)
            let generation = sqlite3_column_int64(statement, 2)
            let entryID = try columnText(statement, at: 3)
            let operationID = try columnText(statement, at: 4)
            let eventHash = try columnText(statement, at: 5)
            let receiptData = columnData(statement, at: 6)
            let promotedAt = sqlite3_column_int64(statement, 7)
            let semanticDigest = try columnText(statement, at: 8)
            let nodeKind = sqlite3_column_int64(statement, 9)
            let canonicalEvent = sqlite3_column_type(statement, 10) == SQLITE_NULL
                ? nil : columnData(statement, at: 10)
            let receipt: ManagedDraftPromotionReceiptPayload
            do {
                receipt = try decodeDraftPromotionReceipt(receiptData)
            } catch {
                throw JournalManagedStoreError.integrityFailure(
                    .draftPromotionEvidence
                )
            }
            guard receipt.namespaceID == namespaceID,
                  receipt.draftID == draftID,
                  receipt.generation == generation,
                  receipt.entryID == entryID,
                  receipt.operationID == operationID,
                  receipt.eventHash == eventHash,
                  receipt.semanticCommandDigest == semanticDigest,
                  receipt.promotedAtMilliseconds == promotedAt,
                  Self.isCanonicalDigest(receipt.canonicalPayloadDigest),
                  receipt.baseHeadSetDigest.map(Self.isCanonicalDigest) ?? true,
                  Self.isCanonicalDigest(receipt.exportTargetDigest) else {
                throw JournalManagedStoreError.integrityFailure(
                    .draftPromotionEvidence
                )
            }
            if nodeKind == 0 {
                guard let canonicalEvent,
                      let event = try? JournalManagedEventV1
                        .decodeCanonicalJSONData(canonicalEvent),
                      event.selfHash == eventHash,
                      event.entryID.description == entryID,
                      event.operationID.uuidString.lowercased() == operationID,
                      event.semanticCommandDigest == semanticDigest,
                      event.writerEvidence == receipt.writerEvidence else {
                    throw JournalManagedStoreError.integrityFailure(
                        .draftPromotionEvidence
                    )
                }
            } else if nodeKind != 1 {
                throw JournalManagedStoreError.integrityFailure(
                    .draftPromotionEvidence
                )
            }
        }
    }

    private func verifyLegacyImportIntegrity(
        _ database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT namespace_id, migration_epoch, legacy_root_fingerprint,
                   phase, cursor, source_snapshot_digest,
                   imported_event_count, imported_entry_count,
                   last_error_class, completed_at_ms,
                   supplemental_device_binding_count,
                   supplemental_device_binding_digest,
                   supplemental_draft_generation_count,
                   supplemental_draft_generation_digest
            FROM migration_ledger
            ORDER BY namespace_id, migration_epoch
            """
        )
        defer { sqlite3_finalize(statement) }
        var expectedMigrationOperationCount = 0
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let namespaceID = try columnText(statement, at: 0)
            let migrationEpoch = try columnText(statement, at: 1)
            let rootFingerprint = try columnText(statement, at: 2)
            let phase = sqlite3_column_int64(statement, 3)
            let cursorBytes = columnData(statement, at: 4)
            let sourceSnapshotDigest = columnOptionalText(statement, at: 5)
            let importedEventCount = sqlite3_column_int64(statement, 6)
            let importedEntryCount = sqlite3_column_int64(statement, 7)
            let lastError = columnOptionalInteger(statement, at: 8)
            let completedAt = columnOptionalInteger(statement, at: 9)
            let supplementalManifest = LegacySupplementalManifest(
                deviceBindingCount: Int(sqlite3_column_int64(statement, 10)),
                deviceBindingDigest: try columnText(statement, at: 11),
                draftGenerationCount: Int(sqlite3_column_int64(statement, 12)),
                draftGenerationDigest: try columnText(statement, at: 13)
            )
            let ledger: JournalLegacyShadowImportLedger
            do {
                ledger = try JournalLegacyShadowImportLedger
                    .decodeCanonicalJSONData(cursorBytes)
            } catch {
                throw JournalManagedStoreError.integrityFailure(
                    .legacyImportEvidence
                )
            }
            guard Self.isCanonicalDigest(namespaceID),
                  Self.isCanonicalDigest(migrationEpoch),
                  Self.isCanonicalDigest(rootFingerprint),
                  sourceSnapshotDigest == ledger.sourceFingerprint,
                  phase == (ledger.isComplete ? 1 : 0),
                  importedEventCount == Int64(ledger.mappings.count),
                  importedEntryCount == Int64(
                      Set(ledger.mappings.map(\.managedEventHash)).count
                  ),
                  lastError == nil,
                  (completedAt != nil) == ledger.isComplete,
                  cursorBytes == ledger.canonicalJSONData(),
                  supplementalManifest.deviceBindingCount >= 0,
                  supplementalManifest.draftGenerationCount >= 0,
                  Self.isCanonicalDigest(
                      supplementalManifest.deviceBindingDigest
                  ),
                  Self.isCanonicalDigest(
                      supplementalManifest.draftGenerationDigest
                  ) else {
                throw JournalManagedStoreError.integrityFailure(
                    .legacyImportEvidence
                )
            }

            let scopeEvidence: (migrationEpoch: String, fingerprint: String?) = try {
                let scope = try prepare(
                    database,
                    sql: """
                    SELECT migration_epoch, legacy_root_fingerprint
                    FROM journal_scope
                    WHERE namespace_id = ?
                    """
                )
                defer { sqlite3_finalize(scope) }
                try bind(namespaceID, to: scope, at: 1)
                guard sqlite3_step(scope) == SQLITE_ROW else {
                    throw JournalManagedStoreError.integrityFailure(
                        .legacyImportEvidence
                    )
                }
                return (
                    try columnText(scope, at: 0),
                    columnOptionalText(scope, at: 1)
                )
            }()
            guard scopeEvidence.migrationEpoch == migrationEpoch,
                  scopeEvidence.fingerprint == rootFingerprint else {
                throw JournalManagedStoreError.integrityFailure(
                    .legacyImportEvidence
                )
            }
            guard try actualLegacySupplementalManifest(
                namespaceID: namespaceID,
                database: database
            ) == supplementalManifest else {
                throw JournalManagedStoreError.integrityFailure(
                    .legacyImportEvidence
                )
            }
            let epochArtifactCount = try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM legacy_import_artifacts
                WHERE namespace_id = ? AND migration_epoch = ?
                """,
                bindings: [.text(namespaceID), .text(migrationEpoch)]
            )
            let allArtifactCount = try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM legacy_import_artifacts
                WHERE namespace_id = ?
                """,
                bindings: [.text(namespaceID)]
            )
            guard epochArtifactCount == ledger.mappings.count,
                  allArtifactCount == ledger.mappings.count else {
                throw JournalManagedStoreError.integrityFailure(
                    .legacyImportEvidence
                )
            }
            for mapping in ledger.mappings {
                try verifyLegacyImportMapping(
                    mapping,
                    namespaceID: namespaceID,
                    migrationEpoch: migrationEpoch,
                    migrationManifestDigest: ledger.migrationManifestDigest,
                    database: database
                )
            }
            expectedMigrationOperationCount += ledger.mappings.count
        }

        let migrationOperationCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM operations WHERE operation_kind = 1"
        )
        let migrationEventCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM event_nodes WHERE source_kind = 1"
        )
        let legacyArtifactCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM legacy_import_artifacts"
        )
        guard migrationOperationCount == expectedMigrationOperationCount,
              migrationEventCount == expectedMigrationOperationCount,
              legacyArtifactCount == expectedMigrationOperationCount else {
            throw JournalManagedStoreError.integrityFailure(
                .operationKindEvidence
            )
        }
    }

    private func verifyLegacyImportMapping(
        _ mapping: JournalLegacyShadowImportMapping,
        namespaceID: String,
        migrationEpoch: String,
        migrationManifestDigest: String,
        database: OpaquePointer
    ) throws {
        let statement = try prepare(
            database,
            sql: """
            SELECT e.entry_id, e.operation_id, e.canonical_event,
                   e.source_kind, o.operation_kind, o.canonical_manifest,
                   o.semantic_digest,
                   (SELECT COUNT(*) FROM operation_members m
                    WHERE m.namespace_id = e.namespace_id
                      AND m.operation_id = e.operation_id),
                   (SELECT COUNT(*) FROM sync_outbox s
                    WHERE s.namespace_id = e.namespace_id
                      AND s.operation_id = e.operation_id)
            FROM legacy_import_artifacts a
            JOIN event_nodes e
              ON e.namespace_id = a.namespace_id
             AND e.event_hash = a.managed_event_hash
            JOIN operations o
              ON o.namespace_id = e.namespace_id
             AND o.operation_id = e.operation_id
            WHERE a.namespace_id = ?
              AND a.migration_epoch = ?
              AND a.source_kind = ?
              AND a.source_digest = ?
              AND a.managed_event_hash = ?
              AND a.import_state = 1
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(
            [
                .text(namespaceID),
                .text(migrationEpoch),
                .integer(legacySourceKindCode(mapping.sourceKind)),
                .text(mapping.sourceDigest),
                .text(mapping.managedEventHash),
            ],
            to: statement
        )
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.integrityFailure(
                .legacyImportEvidence
            )
        }
        let entryID = try columnText(statement, at: 0)
        let operationID = try columnText(statement, at: 1)
        let canonicalEvent = columnData(statement, at: 2)
        let eventSourceKind = sqlite3_column_int64(statement, 3)
        let operationKind = sqlite3_column_int64(statement, 4)
        let canonicalManifest = columnData(statement, at: 5)
        let semanticDigest = try columnText(statement, at: 6)
        let memberCount = sqlite3_column_int64(statement, 7)
        let syncOutboxCount = sqlite3_column_int64(statement, 8)
        let event: JournalManagedEventV1
        do {
            event = try JournalManagedEventV1.decodeCanonicalJSONData(
                canonicalEvent
            )
        } catch {
            throw JournalManagedStoreError.integrityFailure(
                .legacyImportEvidence
            )
        }
        guard event.selfHash == mapping.managedEventHash,
              event.entryID.description == entryID,
              event.operationID.uuidString.lowercased() == operationID,
              event.legacySourceDigest == mapping.sourceDigest,
              eventSourceKind == 1,
              operationKind == 1,
              canonicalManifest == canonicalEvent,
              semanticDigest == event.semanticCommandDigest,
              memberCount == 1,
              syncOutboxCount == 0,
              event.parentEventHashes.isEmpty,
              event.operationEntryIDs == nil else {
            throw JournalManagedStoreError.integrityFailure(
                .legacyImportEvidence
            )
        }
        guard case .deterministicMigration(let writer) = event.writerEvidence,
              writer.migrationEpochDigest == migrationEpoch,
              writer.migrationManifestDigest == migrationManifestDigest else {
            throw JournalManagedStoreError.integrityFailure(
                .legacyImportEvidence
            )
        }
        let headCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM entry_head_candidates
            WHERE namespace_id = ? AND entry_id = ? AND event_hash = ?
            """,
            bindings: [
                .text(namespaceID),
                .text(entryID),
                .text(mapping.managedEventHash),
            ]
        )
        switch (mapping.sourceKind, event.migrationRole) {
        case (.draftBaseAnchor, .draftBaseAnchor):
            let selectedProjectionCount = try scalar(
                database,
                sql: """
                SELECT COUNT(*) FROM entry_projection
                WHERE namespace_id = ? AND entry_id = ?
                  AND selected_event_hash = ?
                """,
                bindings: [
                    .text(namespaceID),
                    .text(entryID),
                    .text(mapping.managedEventHash),
                ]
            )
            guard headCount == 0, selectedProjectionCount == 0 else {
                throw JournalManagedStoreError.integrityFailure(
                    .legacyAnchorVisibility
                )
            }
        case (.branchHead, .visibleRoot),
             (.conflictHead, .visibleRoot),
             (.exactPair, .visibleRoot):
            guard headCount == 1 else {
                throw JournalManagedStoreError.integrityFailure(
                    .legacyImportEvidence
                )
            }
        default:
            throw JournalManagedStoreError.integrityFailure(
                .legacyImportEvidence
            )
        }
    }

    public func close() {
        guard let database else { return }
        sqlite3_close_v2(database)
        self.database = nil
        namespaceID = nil
    }

    private func initializeNew(
        scope: JournalManagedStoreScope,
        failurePoint: JournalManagedSchemaMigrationPoint?
    ) throws {
        guard Self.isCanonicalDigest(scope.namespaceID),
              !scope.localStoreID.isEmpty,
              !scope.migrationEpoch.isEmpty,
              scope.createdAtMilliseconds >= 0,
              scope.accountScopeDigest.map(Self.isCanonicalDigest) ?? true else {
            throw JournalManagedStoreError.invalidMutation
        }
        guard !FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw JournalManagedStoreError.databaseAlreadyExists
        }

        let database = try openConnection(flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        self.database = database
        do {
            try JournalManagedStoreSchema.configure(database)
            try JournalManagedStoreSchema.bootstrap(
                database,
                scope: scope,
                failurePoint: failurePoint
            )
            namespaceID = scope.namespaceID
            _ = try verifyIntegrity()
        } catch {
            sqlite3_close_v2(database)
            self.database = nil
            namespaceID = nil
            throw error
        }
    }

    private func initializeExisting(
        failurePoint: JournalManagedSchemaMigrationPoint?
    ) throws {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw JournalManagedStoreError.databaseMissing
        }

        let database = try openConnection(flags: SQLITE_OPEN_READWRITE)
        self.database = database
        do {
            try JournalManagedStoreSchema.configure(database)
            try JournalManagedStoreSchema.migrateIfNeeded(
                database,
                failurePoint: failurePoint
            )
            _ = try verifyIntegrity()
            let openedNamespace = try scopeNamespace(database)
            guard Self.isCanonicalDigest(openedNamespace) else {
                throw JournalManagedStoreError.invalidStoreIdentity
            }
            namespaceID = openedNamespace
        } catch {
            sqlite3_close_v2(database)
            self.database = nil
            namespaceID = nil
            throw error
        }
    }

    private func openConnection(flags: Int32) throws -> OpaquePointer {
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(
            databaseURL.path,
            &opened,
            flags | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        )
        guard result == SQLITE_OK, let opened else {
            if let opened { sqlite3_close_v2(opened) }
            throw JournalManagedStoreError.sqlite(
                code: result,
                diagnostic: .openConnection
            )
        }
        return opened
    }

    private func requireDatabase() throws -> OpaquePointer {
        guard let database else { throw JournalManagedStoreError.closed }
        return database
    }

    func legacyParityDatabaseHandle() throws -> OpaquePointer {
        try requireDatabase()
    }

    private func scopeAccountScopeDigest(_ database: OpaquePointer) throws -> String? {
        let statement = try prepare(
            database,
            sql: "SELECT account_scope_digest FROM journal_scope WHERE singleton_key = 1"
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.invalidStoreIdentity
        }
        return columnOptionalText(statement, at: 0)
    }

    private func validateSyncEngineState(
        _ state: JournalManagedSyncEngineState,
        database: OpaquePointer
    ) throws {
        guard state.namespaceID == namespaceID,
              Self.isCanonicalDigest(state.accountScopeDigest),
              !state.zoneName.isEmpty,
              !state.stateSerialization.isEmpty,
              state.engineGeneration > 0,
              state.updatedAtMilliseconds >= 0,
              try scopeAccountScopeDigest(database)
                == state.accountScopeDigest else {
            throw JournalManagedStoreError.invalidMutation
        }
    }

    private func syncEngineState(
        _ database: OpaquePointer,
        accountScopeDigest: String,
        zoneName: String
    ) throws -> JournalManagedSyncEngineState? {
        let statement = try prepare(
            database,
            sql: """
            SELECT namespace_id, account_scope_digest, zone_name,
                   state_serialization, engine_generation, updated_at_ms
            FROM sync_engine_state
            WHERE namespace_id = ? AND account_scope_digest = ?
              AND zone_name = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        guard let namespaceID else {
            throw JournalManagedStoreError.closed
        }
        try bind(namespaceID, to: statement, at: 1)
        try bind(accountScopeDigest, to: statement, at: 2)
        try bind(zoneName, to: statement, at: 3)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        let state = JournalManagedSyncEngineState(
            namespaceID: try columnText(statement, at: 0),
            accountScopeDigest: try columnText(statement, at: 1),
            zoneName: try columnText(statement, at: 2),
            stateSerialization: columnData(statement, at: 3),
            engineGeneration: sqlite3_column_int64(statement, 4),
            updatedAtMilliseconds: sqlite3_column_int64(statement, 5)
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return state
    }

    private func upsertSyncEngineState(
        _ state: JournalManagedSyncEngineState,
        database: OpaquePointer
    ) throws -> Bool {
        let current = try syncEngineState(
            database,
            accountScopeDigest: state.accountScopeDigest,
            zoneName: state.zoneName
        )
        if current == state { return false }
        if let current {
            let isNewerGeneration = state.engineGeneration
                > current.engineGeneration
            let isNewerWithinGeneration = state.engineGeneration
                == current.engineGeneration
                && state.updatedAtMilliseconds
                    > current.updatedAtMilliseconds
            guard isNewerGeneration || isNewerWithinGeneration else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO sync_engine_state (
                namespace_id, account_scope_digest, zone_name,
                state_serialization, engine_generation, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(namespace_id, account_scope_digest, zone_name)
            DO UPDATE SET
                state_serialization = excluded.state_serialization,
                engine_generation = excluded.engine_generation,
                updated_at_ms = excluded.updated_at_ms
            """,
            bindings: [
                .text(state.namespaceID),
                .text(state.accountScopeDigest),
                .text(state.zoneName),
                .blob(state.stateSerialization),
                .integer(state.engineGeneration),
                .integer(state.updatedAtMilliseconds),
            ]
        )
        return true
    }

    private func prepareLegacyImportBatch(
        _ batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws -> PreparedLegacyImportBatch {
        let ledger = batch.result.ledger
        guard let validatedSourceFingerprint =
                batch.validatedInventorySourceFingerprint,
              let handoff = batch.importHandoff,
              Self.isCanonicalDigest(validatedSourceFingerprint) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        do {
            _ = try handoff.canonicalJSONData()
        } catch {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard handoff == batch.result.importHandoff,
              handoff.context.journalNamespaceID == batch.journalNamespaceID,
              handoff.context.migrationEpochDigest == batch.migrationEpochDigest,
              handoff.context.migrationManifestDigest
                == ledger.migrationManifestDigest,
              handoff.sourceFingerprint == ledger.sourceFingerprint,
              handoff.artifactDescriptors.count == ledger.totalArtifactCount,
              zip(ledger.mappings, handoff.artifactDescriptors).allSatisfy({ pair in
                  pair.0.sourceKind == pair.1.sourceKind
                    && pair.0.sourceDigest == pair.1.sourceDigest
              }) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard batch.journalNamespaceID == namespaceID,
              Self.isCanonicalDigest(batch.journalNamespaceID),
              Self.isCanonicalDigest(batch.migrationEpochDigest),
              batch.observedAtMilliseconds >= 0,
              ledger.schemaVersion == JournalLegacyShadowImportLedger.currentSchemaVersion,
              Self.isCanonicalDigest(ledger.migrationManifestDigest),
              Self.isCanonicalDigest(ledger.sourceFingerprint),
              ledger.totalArtifactCount >= 0,
              (0...ledger.totalArtifactCount).contains(ledger.nextCursor),
              ledger.mappings.count == ledger.nextCursor,
              batch.result.importedEvents.count <= ledger.nextCursor,
              batch.result.parityReport.sourceFingerprint == ledger.sourceFingerprint,
              batch.result.parityReport.totalArtifactCount == ledger.totalArtifactCount,
              batch.result.parityReport.mappedArtifactCount == ledger.nextCursor,
              batch.result.parityReport.unmappedArtifactCount
                == ledger.totalArtifactCount - ledger.nextCursor else {
            throw JournalManagedStoreError.invalidMutation
        }
        let bindingKeys = batch.deviceMediaBindings.map {
            "\($0.portableMediaID.rawValue)\u{0}\($0.bindingKind)"
        }
        guard Set(bindingKeys).count == bindingKeys.count,
              batch.deviceMediaBindings.allSatisfy({
                  $0.bindingKind >= 0
                    && $0.bindingState >= 0
                    && !$0.protectedLocalPayload.isEmpty
                    && $0.protectedLocalPayload.count <= 16 * 1_024 * 1_024
                    && $0.updatedAtMilliseconds >= 0
              }),
              batch.draftGenerations.allSatisfy({
                  !$0.canonicalPayload.isEmpty
                    && $0.canonicalPayload.count <= 16 * 1_024 * 1_024
                    && $0.createdAtMilliseconds >= 0
                    && $0.updatedAtMilliseconds >= $0.createdAtMilliseconds
                    && $0.baseSourceDigest.map(Self.isCanonicalDigest) ?? true
              }) else {
            throw JournalManagedStoreError.invalidMutation
        }
        let scopeStatement = try prepare(
            database,
            sql: """
            SELECT migration_epoch
            FROM journal_scope
            WHERE namespace_id = ? AND singleton_key = 1
            """
        )
        defer { sqlite3_finalize(scopeStatement) }
        try bind(batch.journalNamespaceID, to: scopeStatement, at: 1)
        guard sqlite3_step(scopeStatement) == SQLITE_ROW,
              try columnText(scopeStatement, at: 0) == batch.migrationEpochDigest else {
            throw JournalManagedStoreError.invalidStoreIdentity
        }

        let startCursor = ledger.nextCursor - batch.result.importedEvents.count
        let mappings = Array(ledger.mappings[startCursor..<ledger.nextCursor])
        guard mappings.count == batch.result.importedEvents.count else {
            throw JournalManagedStoreError.invalidMutation
        }
        var operationIDs = Set<UUID>()
        var items: [PreparedLegacyImportItem] = []
        items.reserveCapacity(mappings.count)
        for (event, mapping) in zip(batch.result.importedEvents, mappings) {
            let canonical = try event.canonicalJSONData()
            let roundTrip = try JournalManagedEventV1.decodeCanonicalJSONData(canonical)
            guard roundTrip == event,
                  event.journalNamespaceID == batch.journalNamespaceID,
                  event.parentEventHashes.isEmpty,
                  event.operationEntryIDs == nil,
                  event.selfHash == mapping.managedEventHash,
                  event.legacySourceDigest == mapping.sourceDigest,
                  operationIDs.insert(event.operationID).inserted,
                  Self.isCanonicalDigest(mapping.sourceDigest) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            guard case .deterministicMigration(let writer) = event.writerEvidence,
                  writer.migrationEpochDigest == batch.migrationEpochDigest,
                  writer.migrationManifestDigest == ledger.migrationManifestDigest else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            let visibleEntryID: String?
            switch (mapping.sourceKind, event.migrationRole) {
            case (.draftBaseAnchor, .draftBaseAnchor):
                visibleEntryID = nil
            case (.branchHead, .visibleRoot),
                 (.conflictHead, .visibleRoot),
                 (.exactPair, .visibleRoot):
                visibleEntryID = event.entryID.description
            default:
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            items.append(
                PreparedLegacyImportItem(
                    event: event,
                    canonicalEvent: canonical,
                    mapping: mapping,
                    visibleEntryID: visibleEntryID
                )
            )
        }
        return PreparedLegacyImportBatch(startCursor: startCursor, items: items)
    }

    private func bindLegacySourceIdentity(
        _ batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws {
        guard let validatedSourceFingerprint =
                batch.validatedInventorySourceFingerprint else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let statement = try prepare(
            database,
            sql: """
            SELECT legacy_root_fingerprint
            FROM journal_scope
            WHERE namespace_id = ? AND migration_epoch = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(batch.journalNamespaceID, to: statement, at: 1)
        try bind(batch.migrationEpochDigest, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.invalidStoreIdentity
        }
        let existing = columnOptionalText(statement, at: 0)
        guard existing == nil || existing == validatedSourceFingerprint else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        if existing == nil {
            try executePrepared(
                database,
                sql: """
                UPDATE journal_scope
                SET legacy_root_fingerprint = ?, updated_at_ms = ?
                WHERE namespace_id = ? AND migration_epoch = ?
                """,
                bindings: [
                    .text(validatedSourceFingerprint),
                    .integer(batch.observedAtMilliseconds),
                    .text(batch.journalNamespaceID),
                    .text(batch.migrationEpochDigest),
                ]
            )
        }
    }

    private func validateLegacyCommittedIdentity(
        _ batch: JournalManagedLegacyImportBatch,
        ledger: JournalLegacyShadowImportLedger,
        database: OpaquePointer
    ) throws {
        guard let validatedSourceFingerprint =
                batch.validatedInventorySourceFingerprint,
              let handoff = batch.importHandoff else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let statement = try prepare(
            database,
            sql: """
            SELECT j.legacy_root_fingerprint,
                   m.legacy_root_fingerprint,
                   m.source_snapshot_digest
            FROM journal_scope j
            JOIN migration_ledger m
              ON m.namespace_id = j.namespace_id
             AND m.migration_epoch = j.migration_epoch
            WHERE j.namespace_id = ? AND j.migration_epoch = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(batch.journalNamespaceID, to: statement, at: 1)
        try bind(batch.migrationEpochDigest, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW,
              columnOptionalText(statement, at: 0)
                == validatedSourceFingerprint,
              columnOptionalText(statement, at: 1)
                == validatedSourceFingerprint,
              columnOptionalText(statement, at: 2)
                == handoff.sourceFingerprint,
              ledger.sourceFingerprint == handoff.sourceFingerprint,
              ledger.migrationManifestDigest
                == handoff.context.migrationManifestDigest else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
    }

    private func insertLegacyDeviceMediaBinding(
        _ binding: JournalManagedLegacyDeviceMediaBinding,
        database: OpaquePointer
    ) throws {
        guard try portableMediaIDExists(
            binding.portableMediaID,
            database: database
        ),
        let bindingKind = Int64(exactly: binding.bindingKind),
        let bindingState = Int64(exactly: binding.bindingState) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let namespaceID = try scopeNamespace(database)
        try executePrepared(
            database,
            sql: """
            INSERT OR IGNORE INTO device_media_bindings (
                namespace_id, portable_media_id, binding_kind,
                protected_local_payload, binding_state, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(namespaceID),
                .text(binding.portableMediaID.rawValue),
                .integer(bindingKind),
                .blob(binding.protectedLocalPayload),
                .integer(bindingState),
                .integer(binding.updatedAtMilliseconds),
            ]
        )
        guard try legacyDeviceMediaBindingMatches(
            binding,
            database: database
        ) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
    }

    private func upsertManagedDeviceMediaBinding(
        _ binding: JournalManagedLegacyDeviceMediaBinding,
        database: OpaquePointer
    ) throws {
        guard try portableMediaIDExists(
            binding.portableMediaID,
            database: database
        ),
        let bindingKind = Int64(exactly: binding.bindingKind),
        let bindingState = Int64(exactly: binding.bindingState) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let namespaceID = try scopeNamespace(database)
        try executePrepared(
            database,
            sql: """
            INSERT INTO device_media_bindings (
                namespace_id, portable_media_id, binding_kind,
                protected_local_payload, binding_state, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(namespace_id, portable_media_id, binding_kind)
            DO UPDATE SET
                protected_local_payload = excluded.protected_local_payload,
                binding_state = excluded.binding_state,
                updated_at_ms = excluded.updated_at_ms
            """,
            bindings: [
                .text(namespaceID),
                .text(binding.portableMediaID.rawValue),
                .integer(bindingKind),
                .blob(binding.protectedLocalPayload),
                .integer(bindingState),
                .integer(binding.updatedAtMilliseconds),
            ]
        )
        guard try legacyDeviceMediaBindingMatches(
            binding,
            database: database
        ) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
    }

    private func portableMediaIDExists(
        _ portableMediaID: JournalPortableMediaID,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT canonical_event
            FROM event_nodes
            WHERE namespace_id = ? AND payload_kind = 0
            ORDER BY event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(try scopeNamespace(database), to: statement, at: 1)
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return false }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let event = try JournalManagedEventV1.decodeCanonicalJSONData(
                columnData(statement, at: 0)
            )
            if case .snapshot(let snapshot) = event.payload,
               snapshot.portableMediaReferences.contains(where: {
                   $0.portableMediaID == portableMediaID
               }) {
                return true
            }
        }
    }

    private func legacyDeviceMediaBindingMatches(
        _ binding: JournalManagedLegacyDeviceMediaBinding,
        database: OpaquePointer
    ) throws -> Bool {
        guard let bindingKind = Int64(exactly: binding.bindingKind),
              let bindingState = Int64(exactly: binding.bindingState) else {
            return false
        }
        let statement = try prepare(
            database,
            sql: """
            SELECT protected_local_payload, binding_state, updated_at_ms
            FROM device_media_bindings
            WHERE namespace_id = ?
              AND portable_media_id = ?
              AND binding_kind = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(
            [
                .text(try scopeNamespace(database)),
                .text(binding.portableMediaID.rawValue),
                .integer(bindingKind),
            ],
            to: statement
        )
        guard sqlite3_step(statement) == SQLITE_ROW else { return false }
        return columnData(statement, at: 0) == binding.protectedLocalPayload
            && sqlite3_column_int64(statement, 1) == bindingState
            && sqlite3_column_int64(statement, 2) == binding.updatedAtMilliseconds
    }

    private func insertLegacyDraftGeneration(
        _ draft: JournalManagedLegacyDraftGeneration,
        batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws {
        let prepared = try prepareLegacyDraftGeneration(
            draft,
            batch: batch,
            database: database
        )
        let namespaceID = try scopeNamespace(database)
        try executePrepared(
            database,
            sql: """
            INSERT OR IGNORE INTO protected_draft_generations (
                namespace_id, draft_id, generation, entry_id,
                base_head_set_digest, payload_state, canonical_payload,
                purge_id, created_at_ms, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, 0, ?, NULL, ?, ?)
            """,
            bindings: [
                .text(namespaceID),
                .text(prepared.draftID),
                .integer(prepared.generation),
                prepared.entryID.map(SQLiteBinding.text) ?? .null,
                prepared.baseHeadSetDigest.map(SQLiteBinding.text) ?? .null,
                .blob(prepared.canonicalPayload),
                .integer(prepared.createdAtMilliseconds),
                .integer(prepared.updatedAtMilliseconds),
            ]
        )
        guard try legacyDraftGenerationMatches(
            prepared,
            database: database
        ) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }

        let existingState = try prepare(
            database,
            sql: """
            SELECT discard_floor
            FROM protected_draft_state
            WHERE namespace_id = ? AND draft_id = ?
            """
        )
        defer { sqlite3_finalize(existingState) }
        try bind(namespaceID, to: existingState, at: 1)
        try bind(prepared.draftID, to: existingState, at: 2)
        if sqlite3_step(existingState) == SQLITE_ROW,
           sqlite3_column_int64(existingState, 0) >= prepared.generation {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO protected_draft_state (
                namespace_id, draft_id, current_generation,
                discard_floor, lifecycle_state, updated_at_ms
            ) VALUES (?, ?, ?, 0, ?, ?)
            ON CONFLICT(namespace_id, draft_id) DO UPDATE SET
                current_generation = CASE
                    WHEN excluded.current_generation
                         > COALESCE(protected_draft_state.current_generation, -1)
                    THEN excluded.current_generation
                    ELSE protected_draft_state.current_generation
                END,
                lifecycle_state = CASE
                    WHEN excluded.current_generation
                         >= COALESCE(protected_draft_state.current_generation, -1)
                    THEN excluded.lifecycle_state
                    ELSE protected_draft_state.lifecycle_state
                END,
                updated_at_ms = MAX(
                    protected_draft_state.updated_at_ms,
                    excluded.updated_at_ms
                )
            """,
            bindings: [
                .text(namespaceID),
                .text(prepared.draftID),
                .integer(prepared.generation),
                .integer(prepared.lifecycleState),
                .integer(prepared.updatedAtMilliseconds),
            ]
        )
    }

    private func prepareLegacyDraftGeneration(
        _ draft: JournalManagedLegacyDraftGeneration,
        batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws -> PreparedLegacyDraftGeneration {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let identity: String
        let generation: UInt64
        let entryID: String?
        do {
            switch draft.kind {
            case .firstInstall:
                let record = try JSONDecoder().decode(
                    JournalFirstInstallDraftRecord.self,
                    from: draft.canonicalPayload
                )
                try JournalFirstInstallDraftStore.validate(record)
                guard try encoder.encode(record) == draft.canonicalPayload else {
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
                identity = record.entryID.description
                generation = record.generation
                entryID = record.entryID.description
            case .editorRecovery:
                let record = try JSONDecoder().decode(
                    JournalDraftRecoveryRecord.self,
                    from: draft.canonicalPayload
                )
                guard record.generation > 0,
                      record.date.timeIntervalSinceReferenceDate.isFinite,
                      record.updatedAt.timeIntervalSinceReferenceDate.isFinite,
                      record.title.utf8.count <= 64 * 1_024,
                      record.body.utf8.count <= 1_024 * 1_024,
                      try encoder.encode(record) == draft.canonicalPayload else {
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
                switch (record.entryID, record.baseRevision) {
                case (nil, nil), (.some, nil):
                    break
                case let (.some(recordEntryID), .some(revision))
                    where revision.entryID == recordEntryID:
                    break
                default:
                    throw JournalManagedStoreError.operationEvidenceMismatch
                }
                identity = record.editorInstanceID.uuidString.lowercased()
                generation = record.generation
                entryID = record.entryID?.description
            }
        } catch let error as JournalManagedStoreError {
            throw error
        } catch {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard let storedGeneration = Int64(exactly: generation) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }

        let baseHeadSetDigest: String?
        let lifecycleState: Int64
        switch draft.baseDisposition {
        case .unbound:
            guard draft.baseSourceDigest == nil else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            baseHeadSetDigest = nil
            lifecycleState = 0
        case .manualRecoveryRequired:
            guard draft.baseSourceDigest == nil else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            baseHeadSetDigest = nil
            lifecycleState = 1
        case .visibleRoot, .draftBaseAnchor:
            guard let sourceDigest = draft.baseSourceDigest else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            let base = try resolveLegacyDraftBase(
                sourceDigest: sourceDigest,
                disposition: draft.baseDisposition,
                batch: batch,
                database: database
            )
            guard entryID == base.entryID else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            baseHeadSetDigest = base.headSetDigest
            lifecycleState = 0
        }
        return PreparedLegacyDraftGeneration(
            draftID: legacyDigest(
                domain: draft.kind == .firstInstall
                    ? "LocalJournal.ProtectedDraft.FirstInstall.v1"
                    : "LocalJournal.ProtectedDraft.EditorRecovery.v1",
                data: Data(identity.utf8)
            ),
            generation: storedGeneration,
            entryID: entryID,
            baseHeadSetDigest: baseHeadSetDigest,
            lifecycleState: lifecycleState,
            canonicalPayload: draft.canonicalPayload,
            createdAtMilliseconds: draft.createdAtMilliseconds,
            updatedAtMilliseconds: draft.updatedAtMilliseconds
        )
    }

    private func resolveLegacyDraftBase(
        sourceDigest: String,
        disposition: JournalManagedLegacyDraftBaseDisposition,
        batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws -> (entryID: String, headSetDigest: String) {
        let mappings = batch.result.ledger.mappings.filter {
            $0.sourceDigest == sourceDigest
        }
        guard mappings.count == 1, let mapping = mappings.first else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        switch (disposition, mapping.sourceKind) {
        case (.visibleRoot, .branchHead),
             (.visibleRoot, .conflictHead),
             (.visibleRoot, .exactPair),
             (.draftBaseAnchor, .draftBaseAnchor):
            break
        default:
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let namespaceID = try scopeNamespace(database)
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, canonical_event
            FROM event_nodes
            WHERE namespace_id = ? AND event_hash = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(mapping.managedEventHash, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let entryID = try columnText(statement, at: 0)
        let event = try JournalManagedEventV1.decodeCanonicalJSONData(
            columnData(statement, at: 1)
        )
        guard event.legacySourceDigest == sourceDigest,
              event.entryID.description == entryID else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let headCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM entry_head_candidates
            WHERE namespace_id = ? AND entry_id = ? AND event_hash = ?
            """,
            bindings: [
                .text(namespaceID),
                .text(entryID),
                .text(mapping.managedEventHash),
            ]
        )
        switch (disposition, event.migrationRole, headCount) {
        case (.visibleRoot, .visibleRoot, 1),
             (.draftBaseAnchor, .draftBaseAnchor, 0):
            break
        default:
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return (entryID, legacyHeadSetDigest([mapping.managedEventHash]))
    }

    private func legacyDraftGenerationMatches(
        _ prepared: PreparedLegacyDraftGeneration,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, base_head_set_digest, payload_state,
                   canonical_payload, purge_id, created_at_ms, updated_at_ms
            FROM protected_draft_generations
            WHERE namespace_id = ? AND draft_id = ? AND generation = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(
            [
                .text(try scopeNamespace(database)),
                .text(prepared.draftID),
                .integer(prepared.generation),
            ],
            to: statement
        )
        guard sqlite3_step(statement) == SQLITE_ROW else { return false }
        return columnOptionalText(statement, at: 0) == prepared.entryID
            && columnOptionalText(statement, at: 1) == prepared.baseHeadSetDigest
            && sqlite3_column_int64(statement, 2) == 0
            && columnData(statement, at: 3) == prepared.canonicalPayload
            && sqlite3_column_type(statement, 4) == SQLITE_NULL
            && sqlite3_column_int64(statement, 5) == prepared.createdAtMilliseconds
            && sqlite3_column_int64(statement, 6) == prepared.updatedAtMilliseconds
    }

    private func validateLegacySupplementalFixedPoint(
        _ batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws {
        let expected = try expectedLegacySupplementalManifest(
            batch,
            database: database
        )
        let bound = try boundLegacySupplementalManifest(
            namespaceID: batch.journalNamespaceID,
            migrationEpoch: batch.migrationEpochDigest,
            database: database
        )
        let actual = try actualLegacySupplementalManifest(
            namespaceID: batch.journalNamespaceID,
            database: database
        )
        guard expected == bound, actual == bound else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        for binding in batch.deviceMediaBindings {
            guard try portableMediaIDExists(
                binding.portableMediaID,
                database: database
            ),
            try legacyDeviceMediaBindingMatches(binding, database: database) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
        for draft in batch.draftGenerations {
            let prepared = try prepareLegacyDraftGeneration(
                draft,
                batch: batch,
                database: database
            )
            guard try legacyDraftGenerationMatches(
                prepared,
                database: database
            ) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            let state = try prepare(
                database,
                sql: """
                SELECT current_generation, discard_floor, lifecycle_state
                FROM protected_draft_state
                WHERE namespace_id = ? AND draft_id = ?
                """
            )
            defer { sqlite3_finalize(state) }
            try bind(try scopeNamespace(database), to: state, at: 1)
            try bind(prepared.draftID, to: state, at: 2)
            guard sqlite3_step(state) == SQLITE_ROW,
                  sqlite3_column_int64(state, 0) >= prepared.generation,
                  sqlite3_column_int64(state, 1) < prepared.generation,
                  sqlite3_column_int64(state, 0) != prepared.generation
                    || sqlite3_column_int64(state, 2) == prepared.lifecycleState else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
    }

    private func expectedLegacySupplementalManifest(
        _ batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws -> LegacySupplementalManifest {
        let deviceRecords = try batch.deviceMediaBindings.map { binding in
            guard let bindingKind = Int64(exactly: binding.bindingKind),
                  let bindingState = Int64(exactly: binding.bindingState) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            return [
                binding.portableMediaID.rawValue,
                String(bindingKind),
                legacyDigest(
                    domain: "LocalJournal.LegacySupplemental.ProtectedPayload.v1",
                    data: binding.protectedLocalPayload
                ),
                String(bindingState),
                String(binding.updatedAtMilliseconds),
            ].joined(separator: "|")
        }.sorted()

        let preparedDrafts = try batch.draftGenerations.map {
            try prepareLegacyDraftGeneration(
                $0,
                batch: batch,
                database: database
            )
        }
        let draftRecords = legacySupplementalDraftRecords(preparedDrafts)
        return LegacySupplementalManifest(
            deviceBindingCount: deviceRecords.count,
            deviceBindingDigest: legacySupplementalDigest(
                domain: "LocalJournal.LegacySupplemental.DeviceBindings.v1",
                records: deviceRecords
            ),
            draftGenerationCount: preparedDrafts.count,
            draftGenerationDigest: legacySupplementalDigest(
                domain: "LocalJournal.LegacySupplemental.Drafts.v1",
                records: draftRecords
            )
        )
    }

    private func actualLegacySupplementalManifest(
        namespaceID: String,
        database: OpaquePointer
    ) throws -> LegacySupplementalManifest {
        let deviceStatement = try prepare(
            database,
            sql: """
            SELECT portable_media_id, binding_kind, protected_local_payload,
                   binding_state, updated_at_ms
            FROM device_media_bindings
            WHERE namespace_id = ?
            ORDER BY portable_media_id, binding_kind
            """
        )
        defer { sqlite3_finalize(deviceStatement) }
        try bind(namespaceID, to: deviceStatement, at: 1)
        var deviceRecords: [String] = []
        while true {
            let step = sqlite3_step(deviceStatement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw sqliteError(step, diagnostic: .executeStatement)
            }
            deviceRecords.append(
                [
                    try columnText(deviceStatement, at: 0),
                    String(sqlite3_column_int64(deviceStatement, 1)),
                    legacyDigest(
                        domain: "LocalJournal.LegacySupplemental.ProtectedPayload.v1",
                        data: columnData(deviceStatement, at: 2)
                    ),
                    String(sqlite3_column_int64(deviceStatement, 3)),
                    String(sqlite3_column_int64(deviceStatement, 4)),
                ].joined(separator: "|")
            )
        }

        let draftStatement = try prepare(
            database,
            sql: """
            SELECT draft_id, generation, entry_id, base_head_set_digest,
                   payload_state, canonical_payload, purge_id,
                   created_at_ms, updated_at_ms
            FROM protected_draft_generations
            WHERE namespace_id = ?
            ORDER BY draft_id, generation
            """
        )
        defer { sqlite3_finalize(draftStatement) }
        try bind(namespaceID, to: draftStatement, at: 1)
        var draftGenerationRecords: [String] = []
        var draftGenerationCount = 0
        while true {
            let step = sqlite3_step(draftStatement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw sqliteError(step, diagnostic: .executeStatement)
            }
            draftGenerationCount += 1
            let payload = sqlite3_column_type(draftStatement, 5) == SQLITE_NULL
                ? "nil"
                : legacyDigest(
                    domain: "LocalJournal.LegacySupplemental.DraftPayload.v1",
                    data: columnData(draftStatement, at: 5)
                )
            draftGenerationRecords.append(
                [
                    "g",
                    try columnText(draftStatement, at: 0),
                    String(sqlite3_column_int64(draftStatement, 1)),
                    columnOptionalText(draftStatement, at: 2) ?? "nil",
                    columnOptionalText(draftStatement, at: 3) ?? "nil",
                    String(sqlite3_column_int64(draftStatement, 4)),
                    payload,
                    columnOptionalText(draftStatement, at: 6) ?? "nil",
                    String(sqlite3_column_int64(draftStatement, 7)),
                    String(sqlite3_column_int64(draftStatement, 8)),
                ].joined(separator: "|")
            )
        }

        let stateStatement = try prepare(
            database,
            sql: """
            SELECT draft_id, current_generation, discard_floor,
                   lifecycle_state, updated_at_ms
            FROM protected_draft_state
            WHERE namespace_id = ?
            ORDER BY draft_id
            """
        )
        defer { sqlite3_finalize(stateStatement) }
        try bind(namespaceID, to: stateStatement, at: 1)
        var stateRecords: [String] = []
        while true {
            let step = sqlite3_step(stateStatement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw sqliteError(step, diagnostic: .executeStatement)
            }
            stateRecords.append(
                [
                    "s",
                    try columnText(stateStatement, at: 0),
                    columnOptionalInteger(stateStatement, at: 1).map(String.init)
                        ?? "nil",
                    String(sqlite3_column_int64(stateStatement, 2)),
                    String(sqlite3_column_int64(stateStatement, 3)),
                    String(sqlite3_column_int64(stateStatement, 4)),
                ].joined(separator: "|")
            )
        }

        let draftRecords = (draftGenerationRecords + stateRecords).sorted()
        return LegacySupplementalManifest(
            deviceBindingCount: deviceRecords.count,
            deviceBindingDigest: legacySupplementalDigest(
                domain: "LocalJournal.LegacySupplemental.DeviceBindings.v1",
                records: deviceRecords.sorted()
            ),
            draftGenerationCount: draftGenerationCount,
            draftGenerationDigest: legacySupplementalDigest(
                domain: "LocalJournal.LegacySupplemental.Drafts.v1",
                records: draftRecords
            )
        )
    }

    private func boundLegacySupplementalManifest(
        namespaceID: String,
        migrationEpoch: String,
        database: OpaquePointer
    ) throws -> LegacySupplementalManifest {
        let statement = try prepare(
            database,
            sql: """
            SELECT supplemental_device_binding_count,
                   supplemental_device_binding_digest,
                   supplemental_draft_generation_count,
                   supplemental_draft_generation_digest
            FROM migration_ledger
            WHERE namespace_id = ? AND migration_epoch = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(migrationEpoch, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return LegacySupplementalManifest(
            deviceBindingCount: Int(sqlite3_column_int64(statement, 0)),
            deviceBindingDigest: try columnText(statement, at: 1),
            draftGenerationCount: Int(sqlite3_column_int64(statement, 2)),
            draftGenerationDigest: try columnText(statement, at: 3)
        )
    }

    private func legacySupplementalDraftRecords(
        _ drafts: [PreparedLegacyDraftGeneration]
    ) -> [String] {
        var records = drafts.map { draft in
            [
                "g",
                draft.draftID,
                String(draft.generation),
                draft.entryID ?? "nil",
                draft.baseHeadSetDigest ?? "nil",
                "0",
                legacyDigest(
                    domain: "LocalJournal.LegacySupplemental.DraftPayload.v1",
                    data: draft.canonicalPayload
                ),
                "nil",
                String(draft.createdAtMilliseconds),
                String(draft.updatedAtMilliseconds),
            ].joined(separator: "|")
        }
        for (draftID, generations) in Dictionary(
            grouping: drafts,
            by: \.draftID
        ) {
            guard let latest = generations.max(by: {
                if $0.generation != $1.generation {
                    return $0.generation < $1.generation
                }
                return $0.updatedAtMilliseconds < $1.updatedAtMilliseconds
            }) else { continue }
            records.append(
                [
                    "s",
                    draftID,
                    String(latest.generation),
                    "0",
                    String(latest.lifecycleState),
                    String(generations.map(\.updatedAtMilliseconds).max() ?? 0),
                ].joined(separator: "|")
            )
        }
        return records.sorted()
    }

    private func legacySupplementalDigest(
        domain: String,
        records: [String]
    ) -> String {
        legacyDigest(
            domain: domain,
            data: Data(records.joined(separator: "\n").utf8)
        )
    }

    private func insertLegacyImportEvent(
        _ item: PreparedLegacyImportItem,
        batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws {
        let operationID = item.event.operationID.uuidString.lowercased()
        guard try scalar(
            database,
            sql: "SELECT COUNT(*) FROM operations WHERE namespace_id = ? AND operation_id = ?",
            bindings: [.text(batch.journalNamespaceID), .text(operationID)]
        ) == 0 else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        guard !(try eventExists(
            database,
            namespaceID: batch.journalNamespaceID,
            eventHash: item.event.selfHash
        )) else {
            throw JournalManagedStoreError.eventHashCollision
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO operations (
                namespace_id, operation_id, expected_member_count,
                canonical_manifest, semantic_digest, completeness_state,
                first_seen_at_ms, completed_at_ms, operation_kind
            ) VALUES (?, ?, 1, ?, ?, 1, ?, ?, 1)
            """,
            bindings: [
                .text(batch.journalNamespaceID),
                .text(operationID),
                .blob(item.canonicalEvent),
                .text(item.event.semanticCommandDigest),
                .integer(batch.observedAtMilliseconds),
                .integer(batch.observedAtMilliseconds),
            ]
        )
        let payloadKind: Int64
        switch item.event.payload {
        case .snapshot: payloadKind = 0
        case .tombstone: payloadKind = 1
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO event_nodes (
                namespace_id, event_hash, entry_id, operation_id,
                schema_version, node_kind, payload_kind,
                canonical_event, source_kind, inserted_at_ms
            ) VALUES (?, ?, ?, ?, 1, 0, ?, ?, 1, ?)
            """,
            bindings: [
                .text(batch.journalNamespaceID),
                .text(item.event.selfHash),
                .text(item.event.entryID.description),
                .text(operationID),
                .integer(payloadKind),
                .blob(item.canonicalEvent),
                .integer(batch.observedAtMilliseconds),
            ]
        )
        try executePrepared(
            database,
            sql: """
            INSERT INTO operation_members (
                namespace_id, operation_id, entry_id, event_hash,
                complete_head_set_digest, ordinal
            ) VALUES (?, ?, ?, ?, ?, 0)
            """,
            bindings: [
                .text(batch.journalNamespaceID),
                .text(operationID),
                .text(item.event.entryID.description),
                .text(item.event.selfHash),
                .text(legacyHeadSetDigest([item.event.selfHash])),
            ]
        )
        if item.visibleEntryID != nil {
            try executePrepared(
                database,
                sql: """
                INSERT INTO entry_head_candidates (
                    namespace_id, entry_id, event_hash, head_kind
                ) VALUES (?, ?, ?, 0)
                """,
                bindings: [
                    .text(batch.journalNamespaceID),
                    .text(item.event.entryID.description),
                    .text(item.event.selfHash),
                ]
            )
        }
    }

    private func insertLegacyImportArtifact(
        _ item: PreparedLegacyImportItem,
        batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO legacy_import_artifacts (
                namespace_id, migration_epoch, source_kind,
                source_digest, managed_event_hash, import_state, observed_at_ms
            ) VALUES (?, ?, ?, ?, ?, 1, ?)
            """,
            bindings: [
                .text(batch.journalNamespaceID),
                .text(batch.migrationEpochDigest),
                .integer(legacySourceKindCode(item.mapping.sourceKind)),
                .text(item.mapping.sourceDigest),
                .text(item.mapping.managedEventHash),
                .integer(batch.observedAtMilliseconds),
            ]
        )
    }

    private func upsertLegacyImportLedger(
        _ batch: JournalManagedLegacyImportBatch,
        database: OpaquePointer
    ) throws {
        let ledger = batch.result.ledger
        guard let validatedSourceFingerprint =
                batch.validatedInventorySourceFingerprint else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let supplementalManifest = try expectedLegacySupplementalManifest(
            batch,
            database: database
        )
        guard try actualLegacySupplementalManifest(
            namespaceID: batch.journalNamespaceID,
            database: database
        ) == supplementalManifest else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO migration_ledger (
                namespace_id, migration_epoch, legacy_root_fingerprint,
                phase, cursor, source_snapshot_digest,
                imported_event_count, imported_entry_count,
                last_error_class, completed_at_ms,
                supplemental_device_binding_count,
                supplemental_device_binding_digest,
                supplemental_draft_generation_count,
                supplemental_draft_generation_digest
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?)
            ON CONFLICT(namespace_id, migration_epoch) DO UPDATE SET
                legacy_root_fingerprint = excluded.legacy_root_fingerprint,
                phase = excluded.phase,
                cursor = excluded.cursor,
                source_snapshot_digest = excluded.source_snapshot_digest,
                imported_event_count = excluded.imported_event_count,
                imported_entry_count = excluded.imported_entry_count,
                last_error_class = NULL,
                completed_at_ms = excluded.completed_at_ms,
                supplemental_device_binding_count =
                    excluded.supplemental_device_binding_count,
                supplemental_device_binding_digest =
                    excluded.supplemental_device_binding_digest,
                supplemental_draft_generation_count =
                    excluded.supplemental_draft_generation_count,
                supplemental_draft_generation_digest =
                    excluded.supplemental_draft_generation_digest
            """,
            bindings: [
                .text(batch.journalNamespaceID),
                .text(batch.migrationEpochDigest),
                .text(validatedSourceFingerprint),
                .integer(ledger.isComplete ? 1 : 0),
                .blob(ledger.canonicalJSONData()),
                .text(ledger.sourceFingerprint),
                .integer(Int64(ledger.importedArtifactCount)),
                .integer(Int64(Set(ledger.mappings.map(\.managedEventHash)).count)),
                ledger.isComplete ? .integer(batch.observedAtMilliseconds) : .null,
                .integer(Int64(supplementalManifest.deviceBindingCount)),
                .text(supplementalManifest.deviceBindingDigest),
                .integer(Int64(supplementalManifest.draftGenerationCount)),
                .text(supplementalManifest.draftGenerationDigest),
            ]
        )
    }

    private func markLegacySearchPending(
        sourceGeneration: Int64,
        observedAtMilliseconds: Int64,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO search_index_state (
                namespace_id, source_projection_generation,
                indexed_projection_generation, rebuild_generation,
                state, cursor_entry_id, updated_at_ms
            ) VALUES (?, ?, 0, 0, 0, NULL, ?)
            ON CONFLICT(namespace_id) DO UPDATE SET
                source_projection_generation = MAX(
                    search_index_state.source_projection_generation,
                    excluded.source_projection_generation
                ),
                state = CASE
                    WHEN search_index_state.indexed_projection_generation
                         = MAX(
                             search_index_state.source_projection_generation,
                             excluded.source_projection_generation
                         ) THEN 1
                    ELSE 0
                END,
                cursor_entry_id = NULL,
                updated_at_ms = excluded.updated_at_ms
            """,
            bindings: [
                .text(try scopeNamespace(database)),
                .integer(sourceGeneration),
                .integer(observedAtMilliseconds),
            ]
        )
    }

    private func rebuildLegacyProjection(
        entryID: String,
        generation: Int64,
        database: OpaquePointer
    ) throws {
        let namespaceID = try scopeNamespace(database)
        let statement = try prepare(
            database,
            sql: """
            SELECT e.canonical_event
            FROM entry_head_candidates h
            JOIN event_nodes e
              ON e.namespace_id = h.namespace_id
             AND e.event_hash = h.event_hash
             AND e.entry_id = h.entry_id
            WHERE h.namespace_id = ? AND h.entry_id = ?
            ORDER BY h.event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        try bind(entryID, to: statement, at: 2)
        var events: [JournalManagedEventV1] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            events.append(
                try JournalManagedEventV1.decodeCanonicalJSONData(
                    columnData(statement, at: 0)
                )
            )
        }
        guard !events.isEmpty else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let headDigest = legacyHeadSetDigest(events.map(\.selfHash))
        try executePrepared(
            database,
            sql: "DELETE FROM conflicts WHERE namespace_id = ? AND entry_id = ?",
            bindings: [.text(namespaceID), .text(entryID)]
        )
        if events.count == 1, let event = events.first {
            let projection = legacyProjectionMaterial(event)
            try upsertLegacyProjection(
                namespaceID: namespaceID,
                entryID: entryID,
                selectedEventHash: event.selfHash,
                headDigest: headDigest,
                material: projection,
                conflictState: 0,
                generation: generation,
                database: database
            )
            return
        }
        let conflictBytes = Data(events.map(\.selfHash).sorted().joined(separator: "\n").utf8)
        let conflictDigest = legacyDigest(
            domain: "LocalJournal.ManagedImportConflict.v1",
            data: conflictBytes
        )
        try executePrepared(
            database,
            sql: """
            INSERT INTO conflicts (
                namespace_id, entry_id, conflict_digest,
                canonical_conflict, detected_at_ms
            ) VALUES (?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(namespaceID),
                .text(entryID),
                .text(conflictDigest),
                .blob(conflictBytes),
                .integer(events.map(legacyProjectionMaterial).map(\.updatedAtMilliseconds).max() ?? 0),
            ]
        )
        try upsertLegacyProjection(
            namespaceID: namespaceID,
            entryID: entryID,
            selectedEventHash: nil,
            headDigest: headDigest,
            material: LegacyProjectionMaterial(
                journalDay: {
                    let days = Set(
                        events.compactMap {
                            legacyProjectionMaterial($0).journalDay
                        }
                    )
                    return days.count == 1 ? days.first : nil
                }(),
                title: "",
                body: "",
                createdAtMilliseconds: nil,
                createdAtProvenance: .unknown,
                updatedAtMilliseconds:
                    events.map(legacyProjectionMaterial).map(\.updatedAtMilliseconds).max() ?? 0,
                isStarred: false,
                lifecycleState: 3
            ),
            conflictState: 1,
            generation: generation,
            database: database
        )
    }

    private func upsertLegacyProjection(
        namespaceID: String,
        entryID: String,
        selectedEventHash: String?,
        headDigest: String,
        material: LegacyProjectionMaterial,
        conflictState: Int64,
        generation: Int64,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO entry_projection (
                namespace_id, entry_id, selected_event_hash,
                complete_head_set_digest, journal_day, title, body,
                created_at_ms, created_at_provenance,
                updated_at_ms, is_starred,
                lifecycle_state, conflict_state, projection_generation
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(namespace_id, entry_id) DO UPDATE SET
                selected_event_hash = excluded.selected_event_hash,
                complete_head_set_digest = excluded.complete_head_set_digest,
                journal_day = excluded.journal_day,
                title = excluded.title,
                body = excluded.body,
                created_at_ms = excluded.created_at_ms,
                created_at_provenance = excluded.created_at_provenance,
                updated_at_ms = excluded.updated_at_ms,
                is_starred = excluded.is_starred,
                lifecycle_state = excluded.lifecycle_state,
                conflict_state = excluded.conflict_state,
                projection_generation = excluded.projection_generation
            """,
            bindings: [
                .text(namespaceID),
                .text(entryID),
                selectedEventHash.map(SQLiteBinding.text) ?? .null,
                .text(headDigest),
                material.journalDay.map(SQLiteBinding.text) ?? .null,
                .text(material.title),
                .text(material.body),
                material.createdAtMilliseconds.map(SQLiteBinding.integer) ?? .null,
                .integer(provenanceCode(material.createdAtProvenance)),
                .integer(material.updatedAtMilliseconds),
                .integer(material.isStarred ? 1 : 0),
                .integer(material.lifecycleState),
                .integer(conflictState),
                .integer(generation),
            ]
        )
    }

    private func legacyProjectionMaterial(
        _ event: JournalManagedEventV1
    ) -> LegacyProjectionMaterial {
        switch event.payload {
        case .snapshot(let snapshot):
            return LegacyProjectionMaterial(
                journalDay: snapshot.journalDay,
                title: snapshot.title,
                body: snapshot.body,
                createdAtMilliseconds: snapshot.createdAtMilliseconds,
                createdAtProvenance: snapshot.createdAtProvenance,
                updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                isStarred: snapshot.isStarred,
                lifecycleState: snapshot.isTrashed ? 1 : 0
            )
        case .tombstone(let tombstone):
            return LegacyProjectionMaterial(
                journalDay: nil,
                title: "",
                body: "",
                createdAtMilliseconds: nil,
                createdAtProvenance: .unknown,
                updatedAtMilliseconds: 0,
                isStarred: false,
                lifecycleState: tombstone.deletionSemantic == .trash ? 1 : 2
            )
        }
    }

    private func rebuildLegacyPurgeFences(
        observedAtMilliseconds: Int64,
        database: OpaquePointer
    ) throws {
        let namespaceID = try scopeNamespace(database)
        let statement = try prepare(
            database,
            sql: """
            SELECT h.entry_id, e.event_hash, e.canonical_event
            FROM entry_head_candidates h
            JOIN event_nodes e
              ON e.namespace_id = h.namespace_id
             AND e.event_hash = h.event_hash
             AND e.entry_id = h.entry_id
            WHERE h.namespace_id = ?
            ORDER BY h.entry_id, h.event_hash
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        var byEntry: [String: [(String, JournalManagedEventV1)]] = [:]
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            let entryID = try columnText(statement, at: 0)
            let eventHash = try columnText(statement, at: 1)
            let event = try JournalManagedEventV1.decodeCanonicalJSONData(
                columnData(statement, at: 2)
            )
            byEntry[entryID, default: []].append((eventHash, event))
        }
        for (entryID, heads) in byEntry where heads.count == 1 {
            guard case .tombstone(let tombstone) = heads[0].1.payload,
                  tombstone.deletionSemantic == .permanent else { continue }
            let canonicalFence = Data(
                "LocalJournal.ManagedImportPurgeFence.v1\u{0}\(heads[0].0)".utf8
            )
            let digest = legacyDigest(
                domain: "LocalJournal.ManagedImportPurgeFenceDigest.v1",
                data: canonicalFence
            )
            try executePrepared(
                database,
                sql: """
                INSERT INTO purge_fences (
                    namespace_id, entry_id, purge_id,
                    canonical_fence, fence_digest, remote_state, created_at_ms
                ) VALUES (?, ?, ?, ?, ?, 0, ?)
                ON CONFLICT(namespace_id, entry_id) DO NOTHING
                """,
                bindings: [
                    .text(namespaceID),
                    .text(entryID),
                    .text(digest),
                    .blob(canonicalFence),
                    .text(digest),
                    .integer(observedAtMilliseconds),
                ]
            )
        }
    }

    private func rebuildLegacyImportSearchIndex(
        database: OpaquePointer,
        failurePoint: JournalManagedLegacyImportSearchPoint?
    ) throws -> Bool {
        let namespaceID = try scopeNamespace(database)
        let stateCount = try scalar(
            database,
            sql: "SELECT COUNT(*) FROM search_index_state WHERE namespace_id = ?",
            bindings: [.text(namespaceID)]
        )
        guard stateCount == 1 else { return true }
        let pendingCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM search_index_state
            WHERE namespace_id = ?
              AND (state != 1 OR indexed_projection_generation != source_projection_generation)
            """,
            bindings: [.text(namespaceID)]
        )
        guard pendingCount > 0 else { return true }
        try JournalManagedStoreSchema.execute(
            database,
            "BEGIN IMMEDIATE",
            diagnostic: .beginTransaction
        )
        do {
            try executePrepared(
                database,
                sql: "DELETE FROM managed_entry_fts WHERE namespace_id = ?",
                bindings: [.text(namespaceID)]
            )
            let select = try prepare(
                database,
                sql: """
                SELECT entry_id, projection_generation, title, body
                FROM entry_projection
                WHERE namespace_id = ? AND lifecycle_state = 0 AND conflict_state = 0
                ORDER BY entry_id
                """
            )
            defer { sqlite3_finalize(select) }
            try bind(namespaceID, to: select, at: 1)
            while true {
                let result = sqlite3_step(select)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else {
                    throw sqliteError(result, diagnostic: .executeStatement)
                }
                try executePrepared(
                    database,
                    sql: """
                    INSERT INTO managed_entry_fts (
                        namespace_id, entry_id, projection_generation, title, body
                    ) VALUES (?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .text(namespaceID),
                        .text(try columnText(select, at: 0)),
                        .integer(sqlite3_column_int64(select, 1)),
                        .text(try columnText(select, at: 2)),
                        .text(try columnText(select, at: 3)),
                    ]
                )
            }
            if failurePoint == .beforeSearchStateCommit {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
                return false
            }
            try executePrepared(
                database,
                sql: """
                UPDATE search_index_state
                SET indexed_projection_generation = source_projection_generation,
                    rebuild_generation = rebuild_generation + 1,
                    state = 1,
                    cursor_entry_id = NULL,
                    updated_at_ms = MAX(updated_at_ms, 0)
                WHERE namespace_id = ?
                """,
                bindings: [.text(namespaceID)]
            )
            try JournalManagedStoreSchema.execute(
                database,
                "COMMIT",
                diagnostic: .commitTransaction
            )
            return true
        } catch let transactionError {
            do {
                try JournalManagedStoreSchema.execute(
                    database,
                    "ROLLBACK",
                    diagnostic: .rollbackTransaction
                )
            } catch let rollbackError {
                throw rollbackError
            }
            throw transactionError
        }
    }

    private func validateLegacyImportFixedPoint(
        ledger: JournalLegacyShadowImportLedger,
        migrationEpochDigest: String,
        database: OpaquePointer
    ) throws {
        let namespaceID = try scopeNamespace(database)
        let count = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM legacy_import_artifacts
            WHERE namespace_id = ? AND migration_epoch = ?
            """,
            bindings: [.text(namespaceID), .text(migrationEpochDigest)]
        )
        guard count == ledger.mappings.count else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        for mapping in ledger.mappings {
            let matches = try scalar(
                database,
                sql: """
                SELECT COUNT(*)
                FROM legacy_import_artifacts a
                JOIN event_nodes e
                  ON e.namespace_id = a.namespace_id
                 AND e.event_hash = a.managed_event_hash
                WHERE a.namespace_id = ?
                  AND a.migration_epoch = ?
                  AND a.source_kind = ?
                  AND a.source_digest = ?
                  AND a.managed_event_hash = ?
                """,
                bindings: [
                    .text(namespaceID),
                    .text(migrationEpochDigest),
                    .integer(legacySourceKindCode(mapping.sourceKind)),
                    .text(mapping.sourceDigest),
                    .text(mapping.managedEventHash),
                ]
            )
            guard matches == 1 else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
    }

    private func legacyLedger(
        _ prefix: JournalLegacyShadowImportLedger,
        isExactPrefixFor ledger: JournalLegacyShadowImportLedger
    ) -> Bool {
        prefix.schemaVersion == ledger.schemaVersion
            && prefix.migrationManifestDigest == ledger.migrationManifestDigest
            && prefix.sourceFingerprint == ledger.sourceFingerprint
            && prefix.totalArtifactCount == ledger.totalArtifactCount
            && prefix.mappings == Array(ledger.mappings.prefix(prefix.nextCursor))
    }

    private func legacySourceKindCode(
        _ kind: JournalLegacyImportSourceKind
    ) -> Int64 {
        switch kind {
        case .branchHead: return 0
        case .conflictHead: return 1
        case .exactPair: return 2
        case .draftBaseAnchor: return 3
        }
    }

    private func legacyHeadSetDigest(_ hashes: [String]) -> String {
        legacyDigest(
            domain: "LocalJournal.ManagedHeadSet.v1",
            data: Data(hashes.sorted().joined(separator: "\n").utf8)
        )
    }

    private func legacyDigest(domain: String, data: Data) -> String {
        var scoped = Data(domain.utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func injectLegacy(
        _ point: JournalManagedLegacyImportTransactionPoint,
        requested: JournalManagedLegacyImportTransactionPoint?
    ) throws {
        guard point == requested else { return }
        throw JournalManagedStoreError.injectedLegacyImportFailure(point)
    }

    private func validate(_ mutation: JournalManagedStoreMutation) throws {
        guard mutation.namespaceID == namespaceID,
              Self.isCanonicalDigest(mutation.namespaceID),
              !mutation.operationID.isEmpty,
              UUID(uuidString: mutation.operationID) != nil,
              mutation.operationID == mutation.operationID.lowercased(),
              Self.isCanonicalDigest(mutation.semanticDigest),
              !mutation.canonicalManifest.isEmpty,
              !mutation.members.isEmpty,
              !mutation.syncChangeID.isEmpty,
              Self.isCanonicalDigest(mutation.syncLogicalDigest),
              mutation.createdAtMilliseconds >= 0 else {
            throw JournalManagedStoreError.invalidMutation
        }

        let entryIDs = Set(mutation.members.map(\.entryID))
        let eventHashes = Set(mutation.members.map(\.eventHash))
        let bindingKeys = mutation.deviceMediaBindings.map {
            "\($0.portableMediaID.rawValue)\u{0}\($0.bindingKind)"
        }
        let removalIDs = mutation.deviceMediaBindingRemovals
        guard entryIDs.count == mutation.members.count,
              eventHashes.count == mutation.members.count,
              Set(bindingKeys).count == bindingKeys.count,
              Set(removalIDs).count == removalIDs.count,
              mutation.deviceMediaBindings.allSatisfy({
                  $0.bindingKind >= 0
                    && $0.bindingState >= 0
                    && !$0.protectedLocalPayload.isEmpty
                    && $0.protectedLocalPayload.count <= 16 * 1_024 * 1_024
                    && $0.updatedAtMilliseconds >= 0
              }) else {
            throw JournalManagedStoreError.invalidMutation
        }
        for member in mutation.members {
            guard !member.entryID.isEmpty,
                  !member.eventHash.isEmpty,
                  Self.isCanonicalDigest(member.eventHash),
                  !member.canonicalEvent.isEmpty,
                  Self.isCanonicalDigest(member.completeHeadSetDigest),
                  Self.isCanonicalDigest(member.exportTargetDigest),
                  member.createdAtMilliseconds.map({ $0 >= 0 }) ?? true,
                  member.updatedAtMilliseconds >= 0,
                  member.projectionGeneration >= 0,
                  Set(member.parentHashes).count == member.parentHashes.count,
                  !member.parentHashes.contains(member.eventHash),
                  (member.createdAtProvenance == .unknown)
                    == (member.createdAtMilliseconds == nil) else {
                throw JournalManagedStoreError.invalidMutation
            }
        }
    }

    private static func isCanonicalDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private static func isCanonicalOperationID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value == value.lowercased()
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private static func isValidRemoteDisposition(
        _ disposition: JournalManagedRemoteRecordDisposition,
        observedAtMilliseconds: Int64
    ) -> Bool {
        switch disposition {
        case .success:
            return true
        case .retryable(_, let nextAttemptAtMilliseconds):
            return nextAttemptAtMilliseconds >= observedAtMilliseconds
        case .terminal:
            return true
        }
    }

    private static func remoteResultSort(
        _ lhs: JournalManagedRemoteRecordResult,
        _ rhs: JournalManagedRemoteRecordResult
    ) -> Bool {
        let left = [
            lhs.change.changeID,
            lhs.change.logicalDigest,
            lhs.change.recordType,
            String(lhs.change.ownerKind.rawValue),
            lhs.change.ownerDigest,
        ]
        let right = [
            rhs.change.changeID,
            rhs.change.logicalDigest,
            rhs.change.recordType,
            String(rhs.change.ownerKind.rawValue),
            rhs.change.ownerDigest,
        ]
        return left.lexicographicallyPrecedes(right)
    }

    private static let absentEventBindingDigest = String(repeating: "0", count: 64)

    private static func isValidRemoteOwnerBinding(
        ownerKind: JournalManagedRemoteOwnerKind,
        ownerDigest: String,
        operationID: String?,
        eventHash: String?
    ) -> Bool {
        guard let operationID, isCanonicalOperationID(operationID) else {
            return false
        }
        switch ownerKind {
        case .operation:
            return eventHash == nil
        case .event:
            return eventHash.map({ isCanonicalDigest($0) }) == true
                && eventHash == ownerDigest
        }
    }

    private func remoteMappingBindings(
        _ mapping: JournalManagedRemoteRecordMapping
    ) -> [SQLiteBinding] {
        [
            .text(mapping.namespaceID),
            .text(mapping.logicalDigest),
            .text(mapping.recordType),
            .text(mapping.recordName),
            .integer(mapping.engineGeneration),
        ]
    }

    private func remoteAcknowledgementTag(
        _ database: OpaquePointer,
        change: JournalManagedPendingRemoteChange
    ) throws -> (exists: Bool, serverChangeTag: String?) {
        let statement = try prepare(
            database,
            sql: """
            SELECT server_change_tag, record_name, engine_generation,
                   operation_id, event_binding_key
            FROM remote_component_ack
            WHERE namespace_id = ? AND owner_kind = ?
              AND owner_digest = ? AND logical_digest = ?
              AND record_type = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(
            [
                .text(change.namespaceID),
                .integer(Int64(change.ownerKind.rawValue)),
                .text(change.ownerDigest),
                .text(change.logicalDigest),
                .text(change.recordType),
            ],
            to: statement
        )
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return (false, nil) }
        guard result == SQLITE_ROW,
              try columnText(statement, at: 1) == change.recordName,
              sqlite3_column_int64(statement, 2) == change.lease.engineGeneration,
              try columnText(statement, at: 3) == change.operationID,
              try columnText(statement, at: 4)
                == (change.eventHash ?? Self.absentEventBindingDigest) else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let serverChangeTag = columnOptionalText(statement, at: 0)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        return (true, serverChangeTag)
    }

    private func remoteMappingState(
        _ database: OpaquePointer,
        change: JournalManagedPendingRemoteChange
    ) throws -> (
        remoteState: Int64,
        changeTag: String?,
        acknowledgedAtMilliseconds: Int64?
    ) {
        let statement = try prepare(
            database,
            sql: """
            SELECT remote_state, change_tag, acknowledged_at_ms
            FROM cloud_record_map
            WHERE namespace_id = ? AND logical_digest = ?
              AND record_type = ? AND record_name = ?
              AND engine_generation = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(
            [
                .text(change.namespaceID),
                .text(change.logicalDigest),
                .text(change.recordType),
                .text(change.recordName),
                .integer(change.lease.engineGeneration),
            ],
            to: statement
        )
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let value = (
            remoteState: sqlite3_column_int64(statement, 0),
            changeTag: columnOptionalText(statement, at: 1),
            acknowledgedAtMilliseconds: columnOptionalInteger(statement, at: 2)
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        return value
    }

    private func remoteDeliveryRow(
        _ database: OpaquePointer,
        changeID: String
    ) throws -> RemoteDeliveryRow {
        guard let row = try remoteDeliveryRow(
            database,
            changeID: changeID,
            optional: true
        ) else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        return row
    }

    private func remoteDeliveryRow(
        _ database: OpaquePointer,
        changeID: String,
        optional: Bool
    ) throws -> RemoteDeliveryRow? {
        let statement = try prepare(
            database,
            sql: """
            SELECT state, attempt_count, next_attempt_at_ms, last_error_class,
                   lease_account_scope_digest, lease_engine_generation,
                   lease_token, lease_expires_at_ms
            FROM sync_outbox
            WHERE namespace_id = ? AND change_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        try bind(namespaceID, to: statement, at: 1)
        try bind(changeID, to: statement, at: 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        let row = RemoteDeliveryRow(
            state: sqlite3_column_int64(statement, 0),
            attemptCount: sqlite3_column_int64(statement, 1),
            nextAttemptAtMilliseconds: columnOptionalInteger(statement, at: 2),
            lastFailureRawValue: columnOptionalInteger(statement, at: 3).map(Int.init),
            leaseAccountScopeDigest: columnOptionalText(statement, at: 4),
            leaseEngineGeneration: columnOptionalInteger(statement, at: 5),
            leaseToken: columnOptionalText(statement, at: 6),
            leaseExpiresAtMilliseconds: columnOptionalInteger(statement, at: 7)
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        return row
    }

    private func remoteDeliverySnapshot(
        _ database: OpaquePointer
    ) throws -> JournalManagedRemoteDeliverySnapshot {
        guard let namespaceID else { throw JournalManagedStoreError.closed }
        let statement = try prepare(
            database,
            sql: """
            SELECT
                COALESCE(SUM(CASE WHEN state = 0 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 1 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 2 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 3 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 0 AND cost_state = 1
                                  THEN encoded_byte_count ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 0 AND cost_state = 1
                                  THEN media_byte_count ELSE 0 END), 0),
                COALESCE(SUM(known_claim_count), 0),
                COALESCE(SUM(known_retry_count), 0),
                COALESCE(SUM(CASE WHEN attempt_history_state = 0
                                  THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 2 AND cost_state = 1
                                  THEN encoded_byte_count ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 2 AND cost_state = 1
                                  THEN media_byte_count ELSE 0 END), 0)
            FROM remote_component_delivery
            WHERE namespace_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(namespaceID, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let snapshot = JournalManagedRemoteDeliverySnapshot(
            pendingRecordCount: Int(sqlite3_column_int64(statement, 0)),
            leasedRecordCount: Int(sqlite3_column_int64(statement, 1)),
            acknowledgedRecordCount: Int(sqlite3_column_int64(statement, 2)),
            terminalRecordCount: Int(sqlite3_column_int64(statement, 3)),
            pendingEncodedBytes: sqlite3_column_int64(statement, 4),
            pendingMediaBytes: sqlite3_column_int64(statement, 5),
            totalClaimAttempts: sqlite3_column_int64(statement, 6),
            retryAttemptCount: sqlite3_column_int64(statement, 7),
            acknowledgedEncodedBytes: sqlite3_column_int64(statement, 9),
            acknowledgedMediaBytes: sqlite3_column_int64(statement, 10),
            unknownAttemptHistoryRecordCount: Int(
                sqlite3_column_int64(statement, 8)
            )
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        return snapshot
    }

    /// `remote_component_delivery` is the callback authority. The operation
    /// outbox row is only a durable aggregate projection and therefore must be
    /// recomputed from every component without borrowing one callback token as
    /// authorization for sibling transitions.
    private func reconcileRemoteOutboxAggregate(
        operationID: String,
        observedAtMilliseconds: Int64,
        database: OpaquePointer
    ) throws -> Bool {
        guard let namespaceID,
              Self.isCanonicalOperationID(operationID),
              observedAtMilliseconds >= 0 else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let changeStatement = try prepare(
            database,
            sql: """
            SELECT change_id FROM sync_outbox
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(changeStatement) }
        try bind(namespaceID, to: changeStatement, at: 1)
        try bind(operationID, to: changeStatement, at: 2)
        guard sqlite3_step(changeStatement) == SQLITE_ROW else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let changeID = try columnText(changeStatement, at: 0)
        guard sqlite3_step(changeStatement) == SQLITE_DONE else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let current = try remoteDeliveryRow(database, changeID: changeID)
        let operationBindings: [SQLiteBinding] = [
            .text(namespaceID), .text(operationID),
        ]
        let total = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM remote_component_delivery d
            JOIN remote_required_components r
              ON r.namespace_id = d.namespace_id
             AND r.owner_kind = d.owner_kind
             AND r.owner_digest = d.owner_digest
             AND r.component_digest = d.component_digest
             AND r.record_type = d.record_type
            WHERE r.namespace_id = ? AND r.operation_id = ?
            """,
            bindings: operationBindings
        )
        guard total > 0 else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        func stateCount(_ state: Int64) throws -> Int {
            try scalar(
                database,
                sql: """
                SELECT COUNT(*)
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                WHERE r.namespace_id = ? AND r.operation_id = ?
                  AND d.state = ?
                """,
                bindings: operationBindings + [.integer(state)]
            )
        }
        let pending = try stateCount(0)
        let leased = try stateCount(1)
        let acknowledged = try stateCount(2)
        let terminal = try stateCount(3)
        guard pending + leased + acknowledged + terminal == total else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        let maximumAttempt = try scalar(
            database,
            sql: """
            SELECT COALESCE(MAX(d.attempt_count), 0)
            FROM remote_component_delivery d
            JOIN remote_required_components r
              ON r.namespace_id = d.namespace_id
             AND r.owner_kind = d.owner_kind
             AND r.owner_digest = d.owner_digest
             AND r.component_digest = d.component_digest
             AND r.record_type = d.record_type
            WHERE r.namespace_id = ? AND r.operation_id = ?
            """,
            bindings: operationBindings
        )

        let state: Int64
        if terminal > 0 {
            state = 3
        } else if acknowledged == total {
            state = 2
        } else if leased > 0 {
            state = 1
        } else if pending > 0 {
            state = 0
        } else {
            state = 3
        }
        let nextAttempt: Int64?
        let lastFailure: Int64?
        if state == 0 {
            let next = try scalar(
                database,
                sql: """
                SELECT COALESCE(MIN(COALESCE(d.next_attempt_at_ms, 0)), 0)
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                WHERE r.namespace_id = ? AND r.operation_id = ?
                  AND d.state = 0
                """,
                bindings: operationBindings
            )
            nextAttempt = next == 0 ? nil : Int64(next)
            let failure = try scalar(
                database,
                sql: """
                SELECT COALESCE(MAX(d.last_error_class), -1)
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                WHERE r.namespace_id = ? AND r.operation_id = ?
                  AND d.state = 0
                """,
                bindings: operationBindings
            )
            lastFailure = failure < 0 ? nil : Int64(failure)
        } else if state == 3 {
            let failure = try scalar(
                database,
                sql: """
                SELECT COALESCE(MAX(d.last_error_class), -1)
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                WHERE r.namespace_id = ? AND r.operation_id = ?
                  AND d.state = 3
                """,
                bindings: operationBindings
            )
            guard failure >= 0 else {
                throw JournalManagedStoreError.remoteDeliveryResultMismatch
            }
            nextAttempt = nil
            lastFailure = Int64(failure)
        } else {
            nextAttempt = nil
            lastFailure = nil
        }

        var leaseAccount: String?
        var leaseGeneration: Int64?
        var leaseToken: String?
        var leaseExpiry: Int64?
        let desiredAttempt = Int64(maximumAttempt)
        if state != 2 {
            let order: String
            switch state {
            case 0:
                order = "d.attempt_count DESC, COALESCE(d.next_attempt_at_ms, 0), d.enqueue_order"
            case 1:
                order = "d.attempt_count DESC, d.lease_expires_at_ms, d.enqueue_order"
            case 3:
                order = "d.attempt_count DESC, d.enqueue_order"
            default:
                throw JournalManagedStoreError.remoteDeliveryResultMismatch
            }
            let representative = try prepare(
                database,
                sql: """
                SELECT d.attempt_count, d.lease_account_scope_digest,
                       d.lease_engine_generation, d.lease_token,
                       d.lease_expires_at_ms
                FROM remote_component_delivery d
                JOIN remote_required_components r
                  ON r.namespace_id = d.namespace_id
                 AND r.owner_kind = d.owner_kind
                 AND r.owner_digest = d.owner_digest
                 AND r.component_digest = d.component_digest
                 AND r.record_type = d.record_type
                WHERE r.namespace_id = ? AND r.operation_id = ?
                  AND d.state = ?
                ORDER BY \(order) LIMIT 1
                """
            )
            defer { sqlite3_finalize(representative) }
            try bind(namespaceID, to: representative, at: 1)
            try bind(operationID, to: representative, at: 2)
            try bind(state, to: representative, at: 3)
            guard sqlite3_step(representative) == SQLITE_ROW else {
                throw JournalManagedStoreError.remoteDeliveryResultMismatch
            }
            let representativeAttempt = sqlite3_column_int64(representative, 0)
            leaseAccount = columnOptionalText(representative, at: 1)
            leaseGeneration = columnOptionalInteger(representative, at: 2)
            leaseToken = columnOptionalText(representative, at: 3)
            leaseExpiry = columnOptionalInteger(representative, at: 4)
            let leasePresence = [
                leaseAccount != nil, leaseGeneration != nil,
                leaseToken != nil, leaseExpiry != nil,
            ]
            guard representativeAttempt >= 0,
                  representativeAttempt <= desiredAttempt,
                  desiredAttempt >= 0,
                  (leasePresence.allSatisfy({ $0 })
                    || leasePresence.allSatisfy({ !$0 })),
                  (state != 1 || leasePresence.allSatisfy({ $0 })),
                  sqlite3_step(representative) == SQLITE_DONE else {
                throw JournalManagedStoreError.remoteDeliveryResultMismatch
            }
        }
        let unchanged = current.state == state
            && current.attemptCount == desiredAttempt
            && current.nextAttemptAtMilliseconds == nextAttempt
            && current.lastFailureRawValue == lastFailure.map(Int.init)
            && current.leaseAccountScopeDigest == leaseAccount
            && current.leaseEngineGeneration == leaseGeneration
            && current.leaseToken == leaseToken
            && current.leaseExpiresAtMilliseconds == leaseExpiry
        if unchanged { return false }

        try executePrepared(
            database,
            sql: """
            UPDATE sync_outbox
            SET state = ?, attempt_count = ?, next_attempt_at_ms = ?,
                last_error_class = ?, lease_account_scope_digest = ?,
                lease_engine_generation = ?, lease_token = ?,
                lease_expires_at_ms = ?,
                updated_at_ms = MAX(updated_at_ms, ?)
            WHERE namespace_id = ? AND operation_id = ?
            """,
            bindings: [
                .integer(state),
                .integer(desiredAttempt),
                nextAttempt.map(SQLiteBinding.integer) ?? .null,
                lastFailure.map(SQLiteBinding.integer) ?? .null,
                leaseAccount.map(SQLiteBinding.text) ?? .null,
                leaseGeneration.map(SQLiteBinding.integer) ?? .null,
                leaseToken.map(SQLiteBinding.text) ?? .null,
                leaseExpiry.map(SQLiteBinding.integer) ?? .null,
                .integer(observedAtMilliseconds),
                .text(namespaceID), .text(operationID),
            ]
        )
        guard sqlite3_changes(database) == 1 else {
            throw JournalManagedStoreError.remoteDeliveryResultMismatch
        }
        return true
    }

    private func validateExistingOperationIfPresent(
        _ mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT semantic_digest, canonical_manifest, expected_member_count
            FROM operations
            WHERE namespace_id = ? AND operation_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(mutation.namespaceID, to: statement, at: 1)
        try bind(mutation.operationID, to: statement, at: 2)

        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        let semanticDigest = try columnText(statement, at: 0)
        guard semanticDigest == mutation.semanticDigest else {
            throw JournalManagedStoreError.operationSemanticDigestMismatch
        }
        let canonicalManifest = columnData(statement, at: 1)
        let expectedCount = Int(sqlite3_column_int64(statement, 2))
        guard canonicalManifest == mutation.canonicalManifest,
              expectedCount == mutation.members.count else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }

        for (ordinal, member) in mutation.members.enumerated() {
            guard try existingEventMatches(
                member,
                mutation: mutation,
                database: database
            ), try existingMemberMatches(
                member,
                ordinal: ordinal,
                mutation: mutation,
                database: database
            ), try existingParentsMatch(
                member,
                mutation: mutation,
                database: database
            ) else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
        }
        let outboxMatches = try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM sync_outbox
            WHERE namespace_id = ?
              AND operation_id = ?
              AND change_id = ?
              AND logical_kind = ?
              AND logical_digest = ?
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(mutation.operationID),
                .text(mutation.syncChangeID),
                .integer(Int64(mutation.syncLogicalKind)),
                .text(mutation.syncLogicalDigest),
            ]
        ) == 1
        guard outboxMatches else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return true
    }

    private func existingMemberMatches(
        _ member: JournalManagedStoreMutation.Member,
        ordinal: Int,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws -> Bool {
        try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM operation_members
            WHERE namespace_id = ?
              AND operation_id = ?
              AND entry_id = ?
              AND event_hash = ?
              AND complete_head_set_digest = ?
              AND ordinal = ?
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(mutation.operationID),
                .text(member.entryID),
                .text(member.eventHash),
                .text(member.completeHeadSetDigest),
                .integer(Int64(ordinal)),
            ]
        ) == 1
    }

    private func existingParentsMatch(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT parent_hash
            FROM event_parents
            WHERE namespace_id = ? AND event_hash = ? AND entry_id = ?
            ORDER BY ordinal
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(mutation.namespaceID, to: statement, at: 1)
        try bind(member.eventHash, to: statement, at: 2)
        try bind(member.entryID, to: statement, at: 3)

        var parents: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw sqliteError(result, diagnostic: .executeStatement)
            }
            parents.append(try columnText(statement, at: 0))
        }
        return parents == member.parentHashes
    }

    private func existingProjectionMatches(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT selected_event_hash, complete_head_set_digest,
                   title, body, created_at_ms, created_at_provenance,
                   updated_at_ms, is_starred, lifecycle_state, conflict_state,
                   projection_generation
            FROM entry_projection
            WHERE namespace_id = ? AND entry_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(mutation.namespaceID, to: statement, at: 1)
        try bind(member.entryID, to: statement, at: 2)
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            if result == SQLITE_DONE { return false }
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return try columnText(statement, at: 0) == member.eventHash
            && columnText(statement, at: 1) == member.completeHeadSetDigest
            && columnText(statement, at: 2) == member.title
            && columnText(statement, at: 3) == member.body
            && columnOptionalInteger(statement, at: 4) == member.createdAtMilliseconds
            && sqlite3_column_int64(statement, 5) == provenanceCode(member.createdAtProvenance)
            && sqlite3_column_int64(statement, 6) == member.updatedAtMilliseconds
            && sqlite3_column_int64(statement, 7) == (member.isStarred ? 1 : 0)
            && sqlite3_column_int64(statement, 8) == Int64(member.lifecycleState)
            && sqlite3_column_int64(statement, 9) == Int64(member.conflictState)
            && sqlite3_column_int64(statement, 10) == member.projectionGeneration
    }

    private func existingExportOutboxMatches(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws -> Bool {
        try scalar(
            database,
            sql: """
            SELECT COUNT(*)
            FROM export_outbox
            WHERE namespace_id = ?
              AND entry_id = ?
              AND complete_head_set_digest = ?
              AND export_target_digest = ?
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(member.entryID),
                .text(member.completeHeadSetDigest),
                .text(member.exportTargetDigest),
            ]
        ) == 1
    }

    private func existingEventMatches(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws -> Bool {
        let statement = try prepare(
            database,
            sql: """
            SELECT entry_id, operation_id, canonical_event
            FROM event_nodes
            WHERE namespace_id = ? AND event_hash = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(mutation.namespaceID, to: statement, at: 1)
        try bind(member.eventHash, to: statement, at: 2)
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            if result == SQLITE_DONE { return false }
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return try columnText(statement, at: 0) == member.entryID
            && columnText(statement, at: 1) == mutation.operationID
            && columnData(statement, at: 2) == member.canonicalEvent
    }

    private func insertOperation(
        _ mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO operations (
                namespace_id, operation_id, expected_member_count,
                canonical_manifest, semantic_digest, completeness_state,
                first_seen_at_ms, completed_at_ms
            ) VALUES (?, ?, ?, ?, ?, 0, ?, NULL)
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(mutation.operationID),
                .integer(Int64(mutation.members.count)),
                .blob(mutation.canonicalManifest),
                .text(mutation.semanticDigest),
                .integer(mutation.createdAtMilliseconds),
            ]
        )
    }

    private func insertEvent(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        if try eventExists(database, namespaceID: mutation.namespaceID, eventHash: member.eventHash) {
            if try existingEventMatches(member, mutation: mutation, database: database) {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            throw JournalManagedStoreError.eventHashCollision
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO event_nodes (
                namespace_id, event_hash, entry_id, operation_id,
                schema_version, node_kind, payload_kind,
                canonical_event, source_kind, inserted_at_ms
            ) VALUES (?, ?, ?, ?, 1, 0, 0, ?, 0, ?)
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(member.eventHash),
                .text(member.entryID),
                .text(mutation.operationID),
                .blob(member.canonicalEvent),
                .integer(mutation.createdAtMilliseconds),
            ]
        )
    }

    private func insertParents(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        for (ordinal, parentHash) in member.parentHashes.enumerated() {
            try executePrepared(
                database,
                sql: """
                INSERT INTO event_parents (
                    namespace_id, event_hash, entry_id, parent_hash, ordinal
                ) VALUES (?, ?, ?, ?, ?)
                """,
                bindings: [
                    .text(mutation.namespaceID),
                    .text(member.eventHash),
                    .text(member.entryID),
                    .text(parentHash),
                    .integer(Int64(ordinal)),
                ]
            )
        }
    }

    private func insertOperationMember(
        _ member: JournalManagedStoreMutation.Member,
        ordinal: Int,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO operation_members (
                namespace_id, operation_id, entry_id, event_hash,
                complete_head_set_digest, ordinal
            ) VALUES (?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(mutation.operationID),
                .text(member.entryID),
                .text(member.eventHash),
                .text(member.completeHeadSetDigest),
                .integer(Int64(ordinal)),
            ]
        )
    }

    private func completeOperation(
        _ mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        let memberCount = try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM operation_members
            WHERE namespace_id = ? AND operation_id = ?
            """,
            bindings: [.text(mutation.namespaceID), .text(mutation.operationID)]
        )
        guard memberCount == mutation.members.count else {
            throw JournalManagedStoreError.integrityFailure(.operationCompleteness)
        }
        try executePrepared(
            database,
            sql: """
            UPDATE operations
            SET completeness_state = 1, completed_at_ms = ?
            WHERE namespace_id = ? AND operation_id = ?
            """,
            bindings: [
                .integer(mutation.createdAtMilliseconds),
                .text(mutation.namespaceID),
                .text(mutation.operationID),
            ]
        )
    }

    private func updateHeadCandidates(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        for parentHash in member.parentHashes {
            try executePrepared(
                database,
                sql: """
                DELETE FROM entry_head_candidates
                WHERE namespace_id = ? AND entry_id = ? AND event_hash = ?
                """,
                bindings: [
                    .text(mutation.namespaceID),
                    .text(member.entryID),
                    .text(parentHash),
                ]
            )
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO entry_head_candidates (
                namespace_id, entry_id, event_hash, head_kind
            ) VALUES (?, ?, ?, 0)
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(member.entryID),
                .text(member.eventHash),
            ]
        )
    }

    private func upsertProjection(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        let event = try JournalManagedEventV1.decodeCanonicalJSONData(
            member.canonicalEvent
        )
        let journalDay: String?
        switch event.payload {
        case .snapshot(let snapshot): journalDay = snapshot.journalDay
        case .tombstone: journalDay = nil
        }
        try executePrepared(
            database,
            sql: """
            INSERT INTO entry_projection (
                namespace_id, entry_id, selected_event_hash,
                complete_head_set_digest, journal_day, title, body,
                created_at_ms, created_at_provenance,
                updated_at_ms, is_starred,
                lifecycle_state, conflict_state, projection_generation
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(namespace_id, entry_id) DO UPDATE SET
                selected_event_hash = excluded.selected_event_hash,
                complete_head_set_digest = excluded.complete_head_set_digest,
                journal_day = excluded.journal_day,
                title = excluded.title,
                body = excluded.body,
                created_at_ms = excluded.created_at_ms,
                created_at_provenance = excluded.created_at_provenance,
                updated_at_ms = excluded.updated_at_ms,
                is_starred = excluded.is_starred,
                lifecycle_state = excluded.lifecycle_state,
                conflict_state = excluded.conflict_state,
                projection_generation = excluded.projection_generation
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(member.entryID),
                .text(member.eventHash),
                .text(member.completeHeadSetDigest),
                journalDay.map(SQLiteBinding.text) ?? .null,
                .text(member.title),
                .text(member.body),
                member.createdAtMilliseconds.map(SQLiteBinding.integer) ?? .null,
                .integer(provenanceCode(member.createdAtProvenance)),
                .integer(member.updatedAtMilliseconds),
                .integer(member.isStarred ? 1 : 0),
                .integer(Int64(member.lifecycleState)),
                .integer(Int64(member.conflictState)),
                .integer(member.projectionGeneration),
            ]
        )
    }

    private func insertSyncOutbox(
        _ mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO sync_outbox (
                namespace_id, change_id, operation_id,
                logical_kind, logical_digest, state, attempt_count,
                next_attempt_at_ms, last_error_class,
                created_at_ms, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, 0, 0, NULL, NULL, ?, ?)
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(mutation.syncChangeID),
                .text(mutation.operationID),
                .integer(Int64(mutation.syncLogicalKind)),
                .text(mutation.syncLogicalDigest),
                .integer(mutation.createdAtMilliseconds),
                .integer(mutation.createdAtMilliseconds),
            ]
        )
    }

    private func insertExportOutbox(
        _ member: JournalManagedStoreMutation.Member,
        mutation: JournalManagedStoreMutation,
        database: OpaquePointer
    ) throws {
        try executePrepared(
            database,
            sql: """
            INSERT INTO export_outbox (
                namespace_id, entry_id, complete_head_set_digest,
                export_target_digest, state, attempt_count,
                next_attempt_at_ms, created_at_ms
            ) VALUES (?, ?, ?, ?, 0, 0, NULL, ?)
            ON CONFLICT(
                namespace_id, entry_id,
                complete_head_set_digest, export_target_digest
            ) DO NOTHING
            """,
            bindings: [
                .text(mutation.namespaceID),
                .text(member.entryID),
                .text(member.completeHeadSetDigest),
                .text(member.exportTargetDigest),
                .integer(mutation.createdAtMilliseconds),
            ]
        )
    }

    private func eventExists(
        _ database: OpaquePointer,
        namespaceID: String,
        eventHash: String
    ) throws -> Bool {
        try scalar(
            database,
            sql: """
            SELECT COUNT(*) FROM event_nodes
            WHERE namespace_id = ? AND event_hash = ?
            """,
            bindings: [.text(namespaceID), .text(eventHash)]
        ) > 0
    }

    private func scopeNamespace(_ database: OpaquePointer) throws -> String {
        let statement = try prepare(database, sql: "SELECT namespace_id FROM journal_scope")
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return try columnText(statement, at: 0)
    }

    private func requireQuickCheck(_ database: OpaquePointer) throws {
        let statement = try prepare(database, sql: "PRAGMA quick_check")
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW,
              try columnText(statement, at: 0).lowercased() == "ok",
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedStoreError.integrityFailure(.quickCheck)
        }
    }

    private func requireNoForeignKeyViolations(_ database: OpaquePointer) throws {
        let statement = try prepare(database, sql: "PRAGMA foreign_key_check")
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            if result == SQLITE_ROW {
                throw JournalManagedStoreError.integrityFailure(.foreignKeyViolation)
            }
            throw sqliteError(result, diagnostic: .foreignKeyCheck)
        }
    }

    private func count(_ database: OpaquePointer, table: String) throws -> Int {
        try scalar(database, sql: "SELECT COUNT(*) FROM \(table)")
    }

    private func scalar(
        _ database: OpaquePointer,
        sql: String,
        bindings: [SQLiteBinding] = []
    ) throws -> Int {
        let statement = try prepare(database, sql: sql)
        defer { sqlite3_finalize(statement) }
        try bind(bindings, to: statement)
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func optionalScalar(
        _ database: OpaquePointer,
        sql: String,
        bindings: [SQLiteBinding] = []
    ) throws -> Int64? {
        let statement = try prepare(database, sql: sql)
        defer { sqlite3_finalize(statement) }
        try bind(bindings, to: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func executePrepared(
        _ database: OpaquePointer,
        sql: String,
        bindings: [SQLiteBinding]
    ) throws {
        let statement = try prepare(database, sql: sql)
        defer { sqlite3_finalize(statement) }
        try bind(bindings, to: statement)
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw sqliteError(result, diagnostic: .executeStatement)
        }
    }

    private func prepare(_ database: OpaquePointer, sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw sqliteError(result, diagnostic: .prepareStatement)
        }
        return statement
    }

    private func bind(_ bindings: [SQLiteBinding], to statement: OpaquePointer) throws {
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case let .text(value):
                try bind(value, to: statement, at: index)
            case let .integer(value):
                let result = sqlite3_bind_int64(statement, index, value)
                guard result == SQLITE_OK else {
                    throw sqliteError(result, diagnostic: .bindValue)
                }
            case let .blob(value):
                let result = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(
                        statement,
                        index,
                        bytes.baseAddress,
                        Int32(bytes.count),
                        SQLITE_TRANSIENT_MANAGED_STORE
                    )
                }
                guard result == SQLITE_OK else {
                    throw sqliteError(result, diagnostic: .bindValue)
                }
            case .null:
                let result = sqlite3_bind_null(statement, index)
                guard result == SQLITE_OK else {
                    throw sqliteError(result, diagnostic: .bindValue)
                }
            }
        }
    }

    private func bind(_ value: String, to statement: OpaquePointer, at index: Int32) throws {
        let result = value.withCString {
            sqlite3_bind_text(statement, index, $0, -1, SQLITE_TRANSIENT_MANAGED_STORE)
        }
        guard result == SQLITE_OK else {
            throw sqliteError(result, diagnostic: .bindValue)
        }
    }

    private func bind(_ value: Int64, to statement: OpaquePointer, at index: Int32) throws {
        let result = sqlite3_bind_int64(statement, index, value)
        guard result == SQLITE_OK else {
            throw sqliteError(result, diagnostic: .bindValue)
        }
    }

    private func columnText(_ statement: OpaquePointer, at index: Int32) throws -> String {
        guard let value = sqlite3_column_text(statement, index) else {
            throw JournalManagedStoreError.sqlite(
                code: SQLITE_CORRUPT,
                diagnostic: .executeStatement
            )
        }
        return String(cString: value)
    }

    private func columnOptionalText(_ statement: OpaquePointer, at index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let value = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: value)
    }

    private func columnOptionalInteger(
        _ statement: OpaquePointer,
        at index: Int32
    ) -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_int64(statement, index)
    }

    private func provenanceCode(
        _ provenance: JournalManagedCreatedAtProvenance
    ) -> Int64 {
        switch provenance {
        case .unknown: return 0
        case .nativeManagedCreate: return 1
        case .protectedDraftOrigin: return 2
        case .verifiedLegacyRootCreate: return 3
        }
    }

    private func provenance(
        code: Int64
    ) throws -> JournalManagedCreatedAtProvenance {
        switch code {
        case 0: return .unknown
        case 1: return .nativeManagedCreate
        case 2: return .protectedDraftOrigin
        case 3: return .verifiedLegacyRootCreate
        default:
            throw JournalManagedStoreError.integrityFailure(.projectionReference)
        }
    }

    private func columnData(_ statement: OpaquePointer, at index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0, let bytes = sqlite3_column_blob(statement, index) else {
            return Data()
        }
        return Data(bytes: bytes, count: count)
    }

    private func inject(
        _ point: JournalManagedTransactionPoint,
        requested: JournalManagedTransactionPoint?
    ) throws {
        guard point == requested else { return }
        throw JournalManagedStoreError.injectedTransactionFailure(point)
    }

    private func injectInbound(
        _ point: JournalManagedInboundTransactionPoint,
        requested: JournalManagedInboundTransactionPoint?
    ) throws {
        guard point == requested else { return }
        throw JournalManagedStoreError.injectedInboundFailure(point)
    }

    private func injectSyncEngineState(
        _ point: JournalManagedSyncEngineStateTransactionPoint,
        requested: JournalManagedSyncEngineStateTransactionPoint?
    ) throws {
        guard point == requested else { return }
        throw JournalManagedStoreError.injectedSyncEngineStateFailure(point)
    }

    private func injectRemoteDeliveryClaim(
        _ point: JournalManagedRemoteDeliveryClaimTransactionPoint,
        requested: JournalManagedRemoteDeliveryClaimTransactionPoint?
    ) throws {
        guard point == requested else { return }
        throw JournalManagedStoreError.injectedRemoteDeliveryClaimFailure(point)
    }

    private func injectRemoteDeliveryResult(
        _ point: JournalManagedRemoteDeliveryResultTransactionPoint,
        requested: JournalManagedRemoteDeliveryResultTransactionPoint?
    ) throws {
        guard point == requested else { return }
        throw JournalManagedStoreError.injectedRemoteDeliveryResultFailure(point)
    }

    private func sqliteError(
        _ code: Int32,
        diagnostic: JournalManagedSQLiteDiagnostic
    ) -> JournalManagedStoreError {
        JournalManagedStoreError.sqlite(code: code, diagnostic: diagnostic)
    }
}

public struct JournalManagedConnectionConfiguration: Equatable, Sendable {
    public let foreignKeys: Bool
    public let journalMode: String
    public let synchronous: Int
    public let trustedSchema: Bool
    public let tempStore: Int
    public let busyTimeoutMilliseconds: Int
}

public struct JournalManagedIntegrityReport: Equatable, Sendable {
    public let journalScopeCount: Int
    public let operationCount: Int
    public let eventCount: Int
}

public struct JournalManagedProjectionSummary: Equatable, Sendable {
    public let entryID: String
    public let selectedEventHash: String?
    public let completeHeadSetDigest: String
    public let title: String
    public let createdAtMilliseconds: Int64?
    public let createdAtProvenance: JournalManagedCreatedAtProvenance
    public let updatedAtMilliseconds: Int64
    public let isStarred: Bool
    public let lifecycleState: Int
    public let conflictState: Int
    public let projectionGeneration: Int64
}

public struct JournalManagedProjectionWindow: Equatable, Sendable {
    public let summaries: [JournalManagedProjectionSummary]
    public let totalMatchingCount: Int
    /// This query intentionally selects projection summary columns only. The
    /// value is inspectable evidence that no body column was materialized.
    public let bodyBytesLoaded: Int
}

public enum JournalManagedStoredOperationStatus: Equatable, Sendable {
    case unknown
    case incomplete(expectedMembers: Int, actualMembers: Int)
    case complete(expectedMembers: Int, actualMembers: Int)
}

public enum JournalManagedAckInboxIntegrity: Equatable, Sendable {
    case invalidRequiredComponentClosure(count: Int)
    case invalidRemoteOwnerClosure(count: Int)
    case invalidExactRecordAcknowledgements(count: Int)
    case invalidEngineScopeClosure(count: Int)
    case verified(
        mappingCount: Int,
        requiredComponentCount: Int,
        inboxCount: Int,
        acknowledgementCount: Int,
        engineStateCount: Int
    )
}

public enum JournalManagedRemoteOwnerKind: Int, Equatable, Sendable {
    case operation = 0
    case event = 1
}

public enum JournalManagedRemoteOwnerStatus: Equatable, Sendable {
    case unknown
    case pending(required: Int, acknowledged: Int)
    case acknowledged(required: Int)
}

public enum JournalManagedRemoteDeliveryState: Int, Equatable, Sendable {
    case pending = 0
    case leased = 1
    case acknowledged = 2
    case terminal = 3
}

public enum JournalManagedRemoteFailureClass: Int, CaseIterable, Equatable, Sendable {
    case networkUnavailable = 0
    case networkFailure = 1
    case serviceUnavailable = 2
    case rateLimited = 3
    case zoneBusy = 4
    case partialFailure = 5
    case changeTokenExpired = 6
    case serverRecordChanged = 7
    case quotaExceeded = 8
    case notAuthenticated = 9
    case accountTemporarilyUnavailable = 10
    case restrictedOrPermissionFailure = 11
    case zoneNotFound = 12
    case limitExceeded = 13
    case assetUnavailable = 14
    case missingLocalAsset = 15
    case unknown = 16
}

public struct JournalManagedRemoteDeliveryLease: Equatable, Sendable {
    public let accountScopeDigest: String
    public let engineGeneration: Int64
    public let attemptCount: Int64
    public let token: String
    public let expiresAtMilliseconds: Int64

    public init(
        accountScopeDigest: String,
        engineGeneration: Int64,
        attemptCount: Int64,
        token: String,
        expiresAtMilliseconds: Int64
    ) {
        self.accountScopeDigest = accountScopeDigest
        self.engineGeneration = engineGeneration
        self.attemptCount = attemptCount
        self.token = token
        self.expiresAtMilliseconds = expiresAtMilliseconds
    }
}

/// Transport-neutral durable work. LocalJournalCloudKit is responsible for
/// converting the allowlisted `recordType` into its CloudKit component kind.
public struct JournalManagedPendingRemoteChange: Equatable, Sendable {
    public let namespaceID: String
    public let changeID: String
    public let operationID: String
    public let operationLogicalKind: Int
    public let operationLogicalDigest: String
    public let operationSemanticDigest: String
    public let ownerKind: JournalManagedRemoteOwnerKind
    public let ownerDigest: String
    public let logicalDigest: String
    public let recordType: String
    public let recordName: String
    public let eventHash: String?
    public let deliveryClass: JournalManagedRemoteDeliveryClass
    public let encodedByteCount: Int64
    public let mediaByteCount: Int64
    public let lease: JournalManagedRemoteDeliveryLease

    public init(
        namespaceID: String,
        changeID: String,
        operationID: String,
        operationLogicalKind: Int,
        operationLogicalDigest: String,
        operationSemanticDigest: String,
        ownerKind: JournalManagedRemoteOwnerKind,
        ownerDigest: String,
        logicalDigest: String,
        recordType: String,
        recordName: String,
        eventHash: String?,
        deliveryClass: JournalManagedRemoteDeliveryClass = .text,
        encodedByteCount: Int64 = 1,
        mediaByteCount: Int64 = 0,
        lease: JournalManagedRemoteDeliveryLease
    ) {
        self.namespaceID = namespaceID
        self.changeID = changeID
        self.operationID = operationID
        self.operationLogicalKind = operationLogicalKind
        self.operationLogicalDigest = operationLogicalDigest
        self.operationSemanticDigest = operationSemanticDigest
        self.ownerKind = ownerKind
        self.ownerDigest = ownerDigest
        self.logicalDigest = logicalDigest
        self.recordType = recordType
        self.recordName = recordName
        self.eventHash = eventHash
        self.deliveryClass = deliveryClass
        self.encodedByteCount = encodedByteCount
        self.mediaByteCount = mediaByteCount
        self.lease = lease
    }
}

public enum JournalManagedRemoteRecordDisposition: Equatable, Sendable {
    case success(serverChangeTag: String?)
    case retryable(
        failure: JournalManagedRemoteFailureClass,
        nextAttemptAtMilliseconds: Int64
    )
    case terminal(failure: JournalManagedRemoteFailureClass)
}

public struct JournalManagedRemoteRecordResult: Equatable, Sendable {
    public let change: JournalManagedPendingRemoteChange
    public let disposition: JournalManagedRemoteRecordDisposition
    public let observedAtMilliseconds: Int64

    public init(
        change: JournalManagedPendingRemoteChange,
        disposition: JournalManagedRemoteRecordDisposition,
        observedAtMilliseconds: Int64
    ) {
        self.change = change
        self.disposition = disposition
        self.observedAtMilliseconds = observedAtMilliseconds
    }
}

public struct JournalManagedRemoteDeliveryStatus: Equatable, Sendable {
    public let state: JournalManagedRemoteDeliveryState
    public let attemptCount: Int64
    public let nextAttemptAtMilliseconds: Int64?
    public let lastFailure: JournalManagedRemoteFailureClass?
    public let lease: JournalManagedRemoteDeliveryLease?

    public init(
        state: JournalManagedRemoteDeliveryState,
        attemptCount: Int64,
        nextAttemptAtMilliseconds: Int64?,
        lastFailure: JournalManagedRemoteFailureClass?,
        lease: JournalManagedRemoteDeliveryLease?
    ) {
        self.state = state
        self.attemptCount = attemptCount
        self.nextAttemptAtMilliseconds = nextAttemptAtMilliseconds
        self.lastFailure = lastFailure
        self.lease = lease
    }
}

public struct JournalManagedRemoteRecordMapping: Equatable, Sendable {
    public let namespaceID: String
    public let logicalDigest: String
    public let recordType: String
    public let recordName: String
    public let engineGeneration: Int64
}

public struct JournalManagedRemoteRequiredComponent: Equatable, Sendable {
    public let namespaceID: String
    public let ownerKind: JournalManagedRemoteOwnerKind
    public let ownerDigest: String
    public let logicalDigest: String
    public let recordType: String
    public let recordName: String
    public let engineGeneration: Int64
    public let operationID: String?
    public let eventHash: String?
    public let deliveryClass: JournalManagedRemoteDeliveryClass
    public let encodedByteCount: Int64
    public let mediaByteCount: Int64

    public init(
        namespaceID: String,
        ownerKind: JournalManagedRemoteOwnerKind,
        ownerDigest: String,
        logicalDigest: String,
        recordType: String,
        recordName: String,
        engineGeneration: Int64,
        operationID: String? = nil,
        eventHash: String? = nil,
        deliveryClass: JournalManagedRemoteDeliveryClass = .text,
        encodedByteCount: Int64 = 1,
        mediaByteCount: Int64 = 0
    ) {
        self.namespaceID = namespaceID
        self.ownerKind = ownerKind
        self.ownerDigest = ownerDigest
        self.logicalDigest = logicalDigest
        self.recordType = recordType
        self.recordName = recordName
        self.engineGeneration = engineGeneration
        self.operationID = operationID
        self.eventHash = eventHash
        self.deliveryClass = deliveryClass
        self.encodedByteCount = encodedByteCount
        self.mediaByteCount = mediaByteCount
    }
}

public struct JournalManagedRemoteAcknowledgement: Equatable, Sendable {
    public let namespaceID: String
    public let ownerKind: JournalManagedRemoteOwnerKind
    public let ownerDigest: String
    public let logicalDigest: String
    public let recordType: String
    public let recordName: String
    public let engineGeneration: Int64
    public let operationID: String?
    public let eventHash: String?
    public let serverChangeTag: String?
    public let acknowledgedAtMilliseconds: Int64

    public init(
        namespaceID: String,
        ownerKind: JournalManagedRemoteOwnerKind,
        ownerDigest: String,
        logicalDigest: String,
        recordType: String,
        recordName: String,
        engineGeneration: Int64,
        operationID: String? = nil,
        eventHash: String? = nil,
        serverChangeTag: String? = nil,
        acknowledgedAtMilliseconds: Int64
    ) {
        self.namespaceID = namespaceID
        self.ownerKind = ownerKind
        self.ownerDigest = ownerDigest
        self.logicalDigest = logicalDigest
        self.recordType = recordType
        self.recordName = recordName
        self.engineGeneration = engineGeneration
        self.operationID = operationID
        self.eventHash = eventHash
        self.serverChangeTag = serverChangeTag
        self.acknowledgedAtMilliseconds = acknowledgedAtMilliseconds
    }
}

public struct JournalManagedInboundStateCounts: Equatable, Sendable {
    public let inboxCount: Int
    public let engineStateCount: Int
}

public struct JournalManagedInboxEnvelope: Equatable, Sendable {
    public let namespaceID: String
    public let recordName: String
    public let recordType: String
    public let encodedTransport: Data
    public let receiveGeneration: Int64
    public let validationState: Int
    public let receivedAtMilliseconds: Int64

    public init(
        namespaceID: String,
        recordName: String,
        recordType: String,
        encodedTransport: Data,
        receiveGeneration: Int64,
        validationState: Int,
        receivedAtMilliseconds: Int64
    ) {
        self.namespaceID = namespaceID
        self.recordName = recordName
        self.recordType = recordType
        self.encodedTransport = encodedTransport
        self.receiveGeneration = receiveGeneration
        self.validationState = validationState
        self.receivedAtMilliseconds = receivedAtMilliseconds
    }
}

public struct JournalManagedSyncEngineState: Equatable, Sendable {
    public let namespaceID: String
    public let accountScopeDigest: String
    public let zoneName: String
    public let stateSerialization: Data
    public let engineGeneration: Int64
    public let updatedAtMilliseconds: Int64

    public init(
        namespaceID: String,
        accountScopeDigest: String,
        zoneName: String,
        stateSerialization: Data,
        engineGeneration: Int64,
        updatedAtMilliseconds: Int64
    ) {
        self.namespaceID = namespaceID
        self.accountScopeDigest = accountScopeDigest
        self.zoneName = zoneName
        self.stateSerialization = stateSerialization
        self.engineGeneration = engineGeneration
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }
}

struct JournalManagedPendingExportItem: Equatable, Hashable, Sendable {
    let entryID: String
    let completeHeadSetDigest: String
}

struct JournalManagedPendingExportWork: Equatable, Sendable {
    let exportTargetDigest: String
    let items: [JournalManagedPendingExportItem]
}

public struct JournalManagedStoreCounts: Codable, Equatable, Sendable {
    public let events: Int
    public let operations: Int
    public let operationMembers: Int
    public let headCandidates: Int
    public let projections: Int
    public let syncOutboxItems: Int
    public let exportOutboxItems: Int

    public static let zero = JournalManagedStoreCounts(
        events: 0,
        operations: 0,
        operationMembers: 0,
        headCandidates: 0,
        projections: 0,
        syncOutboxItems: 0,
        exportOutboxItems: 0
    )

    public init(
        events: Int,
        operations: Int,
        operationMembers: Int,
        headCandidates: Int,
        projections: Int,
        syncOutboxItems: Int,
        exportOutboxItems: Int
    ) {
        self.events = events
        self.operations = operations
        self.operationMembers = operationMembers
        self.headCandidates = headCandidates
        self.projections = projections
        self.syncOutboxItems = syncOutboxItems
        self.exportOutboxItems = exportOutboxItems
    }
}

public enum JournalManagedMutationOutcome: Equatable, Sendable {
    case committed
    case alreadyCommitted
}

package struct JournalManagedPurgeRequest: Equatable, Sendable {
    package let namespaceID: String
    package let entryID: EntryID
    package let operationID: UUID
    package let purgeID: String
    package let tombstoneEventHash: String

    package init(
        namespaceID: String,
        entryID: EntryID,
        operationID: UUID,
        purgeID: String,
        tombstoneEventHash: String
    ) {
        self.namespaceID = namespaceID
        self.entryID = entryID
        self.operationID = operationID
        self.purgeID = purgeID
        self.tombstoneEventHash = tombstoneEventHash
    }
}

struct JournalManagedDraftPromotionRequest: Equatable, Sendable {
    let namespaceID: String
    let draftID: String
    let generation: Int64
    let entryID: EntryID
    let operationID: UUID
    let eventHash: String
    let canonicalPayloadDigest: String
    let baseHeadSetDigest: String?
    let canonicalReceipt: Data
    let promotedAtMilliseconds: Int64
}

public struct JournalManagedLegacyImportBatch: Equatable, Sendable {
    public let journalNamespaceID: String
    public let migrationEpochDigest: String
    public let validatedInventorySourceFingerprint: String?
    public let importHandoff: JournalLegacyShadowImportHandoff?
    public let result: JournalLegacyShadowImportBatchResult
    public let observedAtMilliseconds: Int64
    public let deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding]
    public let draftGenerations: [JournalManagedLegacyDraftGeneration]

    public init(
        journalNamespaceID: String,
        migrationEpochDigest: String,
        validatedInventorySourceFingerprint: String? = nil,
        importHandoff: JournalLegacyShadowImportHandoff? = nil,
        result: JournalLegacyShadowImportBatchResult,
        observedAtMilliseconds: Int64,
        deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding] = [],
        draftGenerations: [JournalManagedLegacyDraftGeneration] = []
    ) {
        self.journalNamespaceID = journalNamespaceID
        self.migrationEpochDigest = migrationEpochDigest
        self.validatedInventorySourceFingerprint =
            validatedInventorySourceFingerprint
        self.importHandoff = importHandoff
        self.result = result
        self.observedAtMilliseconds = observedAtMilliseconds
        self.deviceMediaBindings = deviceMediaBindings
        self.draftGenerations = draftGenerations
    }
}

public struct JournalManagedLegacyDeviceMediaBinding: Equatable, Sendable {
    public let portableMediaID: JournalPortableMediaID
    public let bindingKind: Int
    public let protectedLocalPayload: Data
    public let bindingState: Int
    public let updatedAtMilliseconds: Int64

    public init(
        portableMediaID: JournalPortableMediaID,
        bindingKind: Int,
        protectedLocalPayload: Data,
        bindingState: Int,
        updatedAtMilliseconds: Int64
    ) {
        self.portableMediaID = portableMediaID
        self.bindingKind = bindingKind
        self.protectedLocalPayload = protectedLocalPayload
        self.bindingState = bindingState
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }
}

public enum JournalManagedLegacyDraftKind: Int, Equatable, Sendable {
    case firstInstall = 0
    case editorRecovery = 1
}

public enum JournalManagedLegacyDraftBaseDisposition: Int, Equatable, Sendable {
    case unbound = 0
    case visibleRoot = 1
    case draftBaseAnchor = 2
    case manualRecoveryRequired = 3
}

public struct JournalManagedLegacyDraftGeneration: Equatable, Sendable {
    public let kind: JournalManagedLegacyDraftKind
    public let canonicalPayload: Data
    public let baseDisposition: JournalManagedLegacyDraftBaseDisposition
    public let baseSourceDigest: String?
    public let createdAtMilliseconds: Int64
    public let updatedAtMilliseconds: Int64

    public init(
        kind: JournalManagedLegacyDraftKind,
        canonicalPayload: Data,
        baseDisposition: JournalManagedLegacyDraftBaseDisposition,
        baseSourceDigest: String?,
        createdAtMilliseconds: Int64,
        updatedAtMilliseconds: Int64
    ) {
        self.kind = kind
        self.canonicalPayload = canonicalPayload
        self.baseDisposition = baseDisposition
        self.baseSourceDigest = baseSourceDigest
        self.createdAtMilliseconds = createdAtMilliseconds
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }
}

public enum JournalManagedLegacyImportOutcome: Equatable, Sendable {
    case committed(searchIndexed: Bool)
    case alreadyCommitted(searchIndexed: Bool)
}

public struct JournalManagedStoreMutation: Equatable, Sendable {
    public struct Member: Equatable, Sendable {
        public var entryID: String
        public var eventHash: String
        public var canonicalEvent: Data
        public var parentHashes: [String]
        public var enforceExpectedHeadCAS: Bool
        public var expectedHeadHashes: [String]
        public var expectedHeadSetDigest: String?
        public var completeHeadSetDigest: String
        public var title: String
        public var body: String
        public var createdAtMilliseconds: Int64?
        public var createdAtProvenance: JournalManagedCreatedAtProvenance
        public var updatedAtMilliseconds: Int64
        public var isStarred: Bool
        public var lifecycleState: Int
        public var conflictState: Int
        public var projectionGeneration: Int64
        public var exportTargetDigest: String

        public init(
            entryID: String,
            eventHash: String,
            canonicalEvent: Data,
            parentHashes: [String],
            enforceExpectedHeadCAS: Bool = false,
            expectedHeadHashes: [String] = [],
            expectedHeadSetDigest: String? = nil,
            completeHeadSetDigest: String,
            title: String,
            body: String,
            createdAtMilliseconds: Int64?,
            createdAtProvenance: JournalManagedCreatedAtProvenance = .nativeManagedCreate,
            updatedAtMilliseconds: Int64,
            isStarred: Bool,
            lifecycleState: Int,
            conflictState: Int,
            projectionGeneration: Int64,
            exportTargetDigest: String
        ) {
            self.entryID = entryID
            self.eventHash = eventHash
            self.canonicalEvent = canonicalEvent
            self.parentHashes = parentHashes
            self.enforceExpectedHeadCAS = enforceExpectedHeadCAS
            self.expectedHeadHashes = expectedHeadHashes.sorted()
            self.expectedHeadSetDigest = expectedHeadSetDigest
            self.completeHeadSetDigest = completeHeadSetDigest
            self.title = title
            self.body = body
            self.createdAtMilliseconds = createdAtMilliseconds
            self.createdAtProvenance = createdAtProvenance
            self.updatedAtMilliseconds = updatedAtMilliseconds
            self.isStarred = isStarred
            self.lifecycleState = lifecycleState
            self.conflictState = conflictState
            self.projectionGeneration = projectionGeneration
            self.exportTargetDigest = exportTargetDigest
        }
    }

    public var namespaceID: String
    public var operationID: String
    public var semanticDigest: String
    public var canonicalManifest: Data
    public var members: [Member]
    public var syncChangeID: String
    public var syncLogicalKind: Int
    public var syncLogicalDigest: String
    public var createdAtMilliseconds: Int64
    public var deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding]
    public var deviceMediaBindingRemovals: [JournalPortableMediaID]

    public init(
        namespaceID: String,
        operationID: String,
        semanticDigest: String,
        canonicalManifest: Data,
        members: [Member],
        syncChangeID: String,
        syncLogicalKind: Int,
        syncLogicalDigest: String,
        createdAtMilliseconds: Int64,
        deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding] = [],
        deviceMediaBindingRemovals: [JournalPortableMediaID] = []
    ) {
        self.namespaceID = namespaceID
        self.operationID = operationID
        self.semanticDigest = semanticDigest
        self.canonicalManifest = canonicalManifest
        self.members = members
        self.syncChangeID = syncChangeID
        self.syncLogicalKind = syncLogicalKind
        self.syncLogicalDigest = syncLogicalDigest
        self.createdAtMilliseconds = createdAtMilliseconds
        self.deviceMediaBindings = deviceMediaBindings
        self.deviceMediaBindingRemovals = deviceMediaBindingRemovals.sorted()
    }
}

private struct PreparedLegacyImportBatch {
    let startCursor: Int
    let items: [PreparedLegacyImportItem]
}

private struct PreparedManagedDraftPromotion {
    let mutation: JournalManagedStoreMutation
    let request: JournalManagedDraftPromotionRequest
}

private struct ManagedDraftPromotionReceiptPayload: Codable, Equatable {
    let schemaVersion: Int
    let namespaceID: String
    let draftID: String
    let generation: Int64
    let entryID: String
    let operationID: String
    let eventHash: String
    let canonicalPayloadDigest: String
    let baseHeadSetDigest: String?
    let semanticCommandDigest: String
    let writerEvidence: JournalManagedWriterEvidence
    let exportTargetDigest: String
    let promotedAtMilliseconds: Int64
    let completeHeadSetDigest: String
    let syncChangeID: String
    let syncLogicalKind: Int
    let syncLogicalDigest: String
}

private struct ManagedDraftPromotionReceipt: Codable, Equatable {
    let payload: ManagedDraftPromotionReceiptPayload
    let receiptDigest: String
}

private struct ManagedPromotedDraftPurgeEvidence {
    let draftID: String
    let generation: Int64
    let eventHash: String
    let payloadDigest: String
}

private struct ManagedReadableTextInboundReceiptMember:
    Codable, Equatable {
    let entryID: String
    let eventHash: String
    let completeHeadSetDigest: String
    let wireOrdinal: Int64
    let storedOrdinal: Int64
    let canonicalEventDigest: String
    let parentVectorDigest: String
}

private struct ManagedReadableTextInboundReceiptComponent:
    Codable, Equatable {
    let kind: String
    let digest: String
    let opaqueRecordNameDigest: String
    let operationID: String
    let transportEntrySetDigest: String
    let firstReceiveGeneration: Int64
    let firstReceivedAtMilliseconds: Int64
}

private struct ManagedReadableTextInboundReceiptEvent:
    Codable, Equatable {
    let entryID: String
    let operationID: String
    let eventHash: String
    let canonicalEventDigest: String
    let parentVectorDigest: String
}

private struct ManagedReadableTextInboundReceiptEntryEvidence:
    Codable, Equatable {
    let entryID: String
    let initialHeadSetDigest: String
    let projectionDigest: String
    let conflictDigest: String?
}

private struct ManagedReadableTextInboundProjectionDigestMaterial:
    Codable, Equatable {
    let selectedEventHash: String?
    let completeHeadSetDigest: String
    let journalDay: String?
    let title: String
    let body: String
    let createdAtMilliseconds: Int64?
    let createdAtProvenance: Int64
    let updatedAtMilliseconds: Int64
    let isStarred: Int64
    let lifecycleState: Int64
    let conflictState: Int64
    let projectionGeneration: Int64
}

private struct ManagedReadableTextInboundComponentMetadata {
    let operationID: String
    let entryID: String?
    let operationEntryIDs: [String]
    let eventHash: String?
}

private struct ManagedReadableTextInboundComponentIdentity: Hashable {
    let componentKind: String
    let componentDigest: String
    let opaqueRecordNameDigest: String
    let operationID: String
    let transportEntrySetDigest: String
}

private struct ManagedReadableTextInboundComponentIdentityAudit: Equatable {
    let firstReceiveGeneration: Int64
    let firstReceivedAtMilliseconds: Int64
}

private struct ManagedReadableTextInboundQuarantineFence: Hashable {
    let entryID: String
    let purgeID: String
}

private struct ManagedReadableTextInboundQuarantineProvenance {
    let componentKind: String
    let componentDigest: String
    let opaqueRecordNameDigest: String
    let operationID: String
    let eventHash: String?
    let transportEntrySetDigest: String
    let receiveGeneration: Int64
    let quarantinedAtMilliseconds: Int64
}

private struct ManagedReadableTextInboundPublicationReceiptPayload:
    Codable, Equatable {
    let schemaVersion: Int
    let namespaceID: String
    let operationID: String
    let rootComponentDigest: String
    let semanticCommandDigest: String
    let materializedAtMilliseconds: Int64
    let publicationMode: String
    let outboundDisposition: Int
    let wireSchemaVersion: Int
    let initialHeadEventHashes: [String]
    let initialHeadSetDigest: String
    let componentCount: Int
    let componentInventoryDigest: String
    let components: [ManagedReadableTextInboundReceiptComponent]
    let members: [ManagedReadableTextInboundReceiptMember]
    let closureEvents: [ManagedReadableTextInboundReceiptEvent]
    let entryEvidence: [ManagedReadableTextInboundReceiptEntryEvidence]
}

private struct ManagedReadableTextInboundPublicationReceipt:
    Codable, Equatable {
    let payload: ManagedReadableTextInboundPublicationReceiptPayload
    let receiptDigest: String
}

private struct ManagedReadableTextInboundRedactionReceiptPayload:
    Codable, Equatable {
    let schemaVersion: Int
    let namespaceID: String
    let operationID: String
    let rootComponentDigest: String
    let entryID: String
    let eventOperationID: String
    let eventHash: String
    let purgeID: String
    let publicationReceiptDigest: String
    let canonicalEventDigest: String
    let parentVectorDigest: String
    let redactionManifestDigest: String
}

private struct ManagedReadableTextInboundRedactionReceipt:
    Codable, Equatable {
    let payload: ManagedReadableTextInboundRedactionReceiptPayload
    let receiptDigest: String
}

private struct ManagedReadableTextInboundQuarantineReceiptPayload:
    Codable, Equatable {
    let schemaVersion: Int
    let namespaceID: String
    let componentKind: String
    let componentDigest: String
    let opaqueRecordNameDigest: String
    let operationID: String
    let entryID: String
    let eventHash: String?
    let transportEntrySetDigest: String
    let purgeID: String
    let firstReceiveGeneration: Int64
    let firstReceivedAtMilliseconds: Int64
    let receiveGeneration: Int64
    let quarantinedAtMilliseconds: Int64
}

private struct ManagedReadableTextInboundQuarantineReceipt:
    Codable, Equatable {
    let payload: ManagedReadableTextInboundQuarantineReceiptPayload
    let receiptDigest: String
}

private struct ManagedDraftPromotionPayload {
    let entryID: EntryID
    let journalDay: String
    let title: String
    let body: String
    let isStarred: Bool
    let isTrashed: Bool
    let createdAtMilliseconds: Int64?
    let updatedAtMilliseconds: Int64
}

private enum JournalManagedDraftPromotionPreparationError: Error {
    case baseUnavailable
}

private struct PreparedLegacyImportItem {
    let event: JournalManagedEventV1
    let canonicalEvent: Data
    let mapping: JournalLegacyShadowImportMapping
    let visibleEntryID: String?
}

private struct PreparedLegacyDraftGeneration {
    let draftID: String
    let generation: Int64
    let entryID: String?
    let baseHeadSetDigest: String?
    let lifecycleState: Int64
    let canonicalPayload: Data
    let createdAtMilliseconds: Int64
    let updatedAtMilliseconds: Int64
}

private struct LegacySupplementalManifest: Equatable {
    let deviceBindingCount: Int
    let deviceBindingDigest: String
    let draftGenerationCount: Int
    let draftGenerationDigest: String
}

private struct LegacyProjectionMaterial {
    let journalDay: String?
    let title: String
    let body: String
    let createdAtMilliseconds: Int64?
    let createdAtProvenance: JournalManagedCreatedAtProvenance
    let updatedAtMilliseconds: Int64
    let isStarred: Bool
    let lifecycleState: Int64
}

private struct RemoteDeliveryCandidate {
    let changeID: String
    let operationID: String
    let logicalKind: Int
    let logicalDigest: String
    let state: Int64
    let attemptCount: Int64
    let createdAtMilliseconds: Int64
    let semanticDigest: String
}

private struct RemoteDeliveryComponent {
    let ownerKind: JournalManagedRemoteOwnerKind
    let ownerDigest: String
    let logicalDigest: String
    let recordType: String
    let recordName: String
    let eventHash: String?
    let deliveryClass: JournalManagedRemoteDeliveryClass
    let encodedByteCount: Int64
    let mediaByteCount: Int64
    let priorState: Int64
    let claimCount: Int64
    let retryCount: Int64
}

private struct RemoteBudgetCandidate {
    let changeID: String
    let operationID: String
    let operationLogicalKind: Int
    let operationLogicalDigest: String
    let operationSemanticDigest: String
    let ownerKind: JournalManagedRemoteOwnerKind
    let ownerDigest: String
    let logicalDigest: String
    let recordType: String
    let recordName: String
    let eventHash: String?
    let deliveryClass: JournalManagedRemoteDeliveryClass
    let encodedByteCount: Int64
    let mediaByteCount: Int64
    let priorState: Int64
    let claimCount: Int64
    let retryCount: Int64
    let attemptCount: Int64
    let enqueueOrder: Int64
}

private struct RemoteDeliveryRow {
    let state: Int64
    let attemptCount: Int64
    let nextAttemptAtMilliseconds: Int64?
    let lastFailureRawValue: Int?
    let leaseAccountScopeDigest: String?
    let leaseEngineGeneration: Int64?
    let leaseToken: String?
    let leaseExpiresAtMilliseconds: Int64?
}

private struct RemoteDeliveryTransition {
    let state: Int64
    let nextAttemptAtMilliseconds: Int64?
    let lastFailureRawValue: Int?
}

private enum SQLiteBinding {
    case text(String)
    case integer(Int64)
    case blob(Data)
    case null
}

private let SQLITE_TRANSIENT_MANAGED_STORE = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
