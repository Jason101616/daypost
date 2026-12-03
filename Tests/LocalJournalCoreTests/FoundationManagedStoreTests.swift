import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationManagedStoreTests: XCTestCase {
    func testMutationCommitsEventOperationProjectionAndOutboxesAtomically() async throws {
        let fixture = try StoreFixture(label: "atomic-commit")
        defer { fixture.remove() }
        let store = try await fixture.createStore()

        let outcome = try await store.apply(try fixture.twoEntryMutation())
        let counts = try await store.counts()
        let integrity = try await store.verifyIntegrity()

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(
            counts,
            JournalManagedStoreCounts(
                events: 2,
                operations: 1,
                operationMembers: 2,
                headCandidates: 2,
                projections: 2,
                syncOutboxItems: 1,
                exportOutboxItems: 2
            )
        )
        XCTAssertEqual(integrity.journalScopeCount, 1)
        await store.close()
    }

    func testEveryInjectedTransactionFailureLeavesExactPreState() async throws {
        for point in JournalManagedTransactionPoint.allCases {
            let fixture = try StoreFixture(label: "rollback-\(point.rawValue)")
            defer { fixture.remove() }
            let store = try await fixture.createStore()

            do {
                _ = try await store.apply(try fixture.twoEntryMutation(), failurePoint: point)
                XCTFail("Expected injected failure at \(point)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .injectedTransactionFailure(point)
                )
            }

            let counts = try await store.counts()
            let integrity = try await store.verifyIntegrity()
            XCTAssertEqual(counts, .zero)
            XCTAssertEqual(integrity.journalScopeCount, 1)
            await store.close()
        }
    }

    func testIdenticalRetryIsIdempotentAndMismatchedOperationFailsClosed() async throws {
        let fixture = try StoreFixture(label: "idempotency")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let mutation = try fixture.twoEntryMutation()

        let firstOutcome = try await store.apply(mutation)
        let retryOutcome = try await store.apply(mutation)
        XCTAssertEqual(firstOutcome, .committed)
        XCTAssertEqual(retryOutcome, .alreadyCommitted)
        let committedCounts = try await store.counts()

        let mismatchedDigest = try fixture.twoEntryMutation(
            semanticDigest: String(repeating: "7", count: 64)
        )
        do {
            _ = try await store.apply(mismatchedDigest)
            XCTFail("Expected semantic digest mismatch")
        } catch {
            XCTAssertEqual(error as? JournalManagedStoreError, .operationSemanticDigestMismatch)
        }

        var mismatchedBytes = mutation
        mismatchedBytes.canonicalManifest = Data("different-manifest".utf8)
        do {
            _ = try await store.apply(mismatchedBytes)
            XCTFail("Expected operation evidence mismatch")
        } catch {
            XCTAssertEqual(error as? JournalManagedStoreError, .operationEvidenceMismatch)
        }

        var mismatchedProjection = mutation
        mismatchedProjection.members[0].title = "Projection not derived from committed bytes"
        do {
            _ = try await store.apply(mismatchedProjection)
            XCTFail("Expected projection evidence mismatch")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedEventError,
                .operationPayloadMismatch
            )
        }

        let finalCounts = try await store.counts()
        XCTAssertEqual(finalCounts, committedCounts)
        await store.close()
    }

    func testCompositeForeignKeysRejectCrossNamespaceEntryAndOperationReferences() async throws {
        let fixture = try StoreFixture(label: "composite-fks")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let mutation = try fixture.twoEntryMutation()
        _ = try await store.apply(mutation)
        await store.close()

        let raw = try RawManagedDatabase(url: fixture.databaseURL)
        defer { raw.close() }

        let eventCountBeforeCrossNamespace = try raw.integer(
            "SELECT COUNT(*) FROM event_nodes"
        )
        XCTAssertThrowsError(
            try raw.execute(
                """
                INSERT INTO journal_scope (
                    namespace_id, singleton_key, local_store_id,
                    account_binding_state, account_scope_digest,
                    pending_account_scope_digest, authority_mode,
                    migration_epoch, legacy_root_fingerprint,
                    created_at_ms, updated_at_ms
                ) VALUES (
                    'second-namespace', 1, 'second-store',
                    0, NULL, NULL, 0, 'fixture-epoch', NULL, 1, 1
                )
                """
            )
        )

        XCTAssertThrowsError(
            try raw.execute(
                """
                INSERT INTO event_nodes (
                    namespace_id, event_hash, entry_id, operation_id,
                    schema_version, node_kind, payload_kind,
                    canonical_event, source_kind, inserted_at_ms
                ) VALUES (
                    '\(String(repeating: "9", count: 64))',
                    '\(String(repeating: "8", count: 64))',
                    '\(fixture.entryIDs[0].description)',
                    '\(mutation.operationID)',
                    1, 0, 0, X'01', 0, 1
                )
                """
            )
        ) { error in
            let foreignKeyConstraintCode = Int(SQLITE_CONSTRAINT) | (3 << 8)
            XCTAssertEqual((error as NSError).code, foreignKeyConstraintCode)
        }
        XCTAssertEqual(
            try raw.integer("SELECT COUNT(*) FROM event_nodes"),
            eventCountBeforeCrossNamespace
        )

        XCTAssertThrowsError(
            try raw.execute(
                """
                INSERT INTO event_parents (
                    namespace_id, event_hash, entry_id, parent_hash, ordinal
                ) VALUES (
                    '\(fixture.scope.namespaceID)',
                    '\(mutation.members[0].eventHash)',
                    '\(mutation.members[0].entryID)',
                    '\(mutation.members[1].eventHash)', 0
                )
                """
            )
        )

        try raw.execute(
            """
            INSERT INTO operations (
                namespace_id, operation_id, expected_member_count,
                canonical_manifest, semantic_digest, completeness_state,
                first_seen_at_ms, completed_at_ms
            ) VALUES (
                '\(fixture.scope.namespaceID)',
                '\(fixture.operationID(9).uuidString.lowercased())', 1,
                X'01', '\(String(repeating: "6", count: 64))', 0, 1, NULL
            )
            """
        )
        XCTAssertThrowsError(
            try raw.execute(
                """
                INSERT INTO operation_members (
                    namespace_id, operation_id, entry_id, event_hash,
                    complete_head_set_digest, ordinal
                ) VALUES (
                    '\(fixture.scope.namespaceID)',
                    '\(fixture.operationID(9).uuidString.lowercased())',
                    '\(mutation.members[0].entryID)',
                    '\(mutation.members[0].eventHash)',
                    '\(mutation.members[0].completeHeadSetDigest)', 0
                )
                """
            )
        )
    }

    func testIntegrityFailurePreservesCanonicalEventBytes() async throws {
        let fixture = try StoreFixture(label: "preserve-corruption")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let mutation = try fixture.twoEntryMutation()
        _ = try await store.apply(mutation)
        await store.close()

        let raw = try RawManagedDatabase(url: fixture.databaseURL)
        try raw.execute(
            "DELETE FROM sync_outbox WHERE operation_id = '\(mutation.operationID)'"
        )
        raw.close()

        do {
            _ = try await JournalManagedStore.open(at: fixture.databaseURL)
            XCTFail("Expected missing-outbox integrity rejection")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .integrityFailure(.operationOutboxCompleteness)
            )
        }

        let inspection = try RawManagedDatabase(url: fixture.databaseURL, readOnly: true)
        defer { inspection.close() }
        XCTAssertEqual(try inspection.integer("SELECT COUNT(*) FROM event_nodes"), 2)
        XCTAssertEqual(
            try inspection.blob(
                "SELECT canonical_event FROM event_nodes WHERE event_hash = '\(mutation.members[0].eventHash)'"
            ),
            mutation.members[0].canonicalEvent
        )
    }

    func testRemoteACKRequiresExactOwnerComponentRecordGenerationAndBinding() async throws {
        let fixture = try StoreFixture(label: "remote-ack-closure")
        defer { fixture.remove() }
        var store = try await fixture.createStore()
        let structurallyInvalid = JournalManagedRemoteRequiredComponent(
            namespaceID: fixture.scope.namespaceID,
            ownerKind: .operation,
            ownerDigest: String(repeating: "3", count: 64),
            logicalDigest: String(repeating: "4", count: 64),
            recordType: "LJEvent",
            recordName: "missing-operation-binding",
            engineGeneration: 11
        )
        do {
            _ = try await store.registerRequiredRemoteComponents([structurallyInvalid])
            XCTFail("Expected missing owner binding to fail closed")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .invalidRemoteOwnerBinding
            )
        }
        let orphanRequirement = JournalManagedRemoteRequiredComponent(
            namespaceID: fixture.scope.namespaceID,
            ownerKind: .operation,
            ownerDigest: String(repeating: "3", count: 64),
            logicalDigest: String(repeating: "4", count: 64),
            recordType: "LJEvent",
            recordName: "orphan-event",
            engineGeneration: 11,
            operationID: fixture.operationID(7).uuidString.lowercased()
        )
        do {
            _ = try await store.registerRequiredRemoteComponents([orphanRequirement])
            XCTFail("Expected orphan operation owner to fail closed")
        } catch {
            XCTAssertEqual(error as? JournalManagedStoreError, .remoteOwnerMissing)
        }
        let orphanEventHash = String(repeating: "7", count: 64)
        let orphanEventRequirement = JournalManagedRemoteRequiredComponent(
            namespaceID: fixture.scope.namespaceID,
            ownerKind: .event,
            ownerDigest: orphanEventHash,
            logicalDigest: String(repeating: "8", count: 64),
            recordType: "LJEvent",
            recordName: "orphan-event-owner",
            engineGeneration: 11,
            operationID: fixture.operationID(8).uuidString.lowercased(),
            eventHash: orphanEventHash
        )
        do {
            _ = try await store.registerRequiredRemoteComponents([orphanEventRequirement])
            XCTFail("Expected orphan event owner to fail closed")
        } catch {
            XCTAssertEqual(error as? JournalManagedStoreError, .remoteOwnerMissing)
        }
        let afterOrphan = try await store.ackInboxIntegrity()
        XCTAssertEqual(
            afterOrphan,
            .verified(
                mappingCount: 0,
                requiredComponentCount: 0,
                inboxCount: 0,
                acknowledgementCount: 0,
                engineStateCount: 0
            )
        )

        let ownerMutation = try fixture.twoEntryMutation()
        _ = try await store.apply(ownerMutation)
        let ownerDigest = ownerMutation.syncLogicalDigest
        let operationID = ownerMutation.operationID
        let requirements = [
            JournalManagedRemoteRequiredComponent(
                namespaceID: fixture.scope.namespaceID,
                ownerKind: .operation,
                ownerDigest: ownerDigest,
                logicalDigest: String(repeating: "4", count: 64),
                recordType: "LJEvent",
                recordName: "event-4",
                engineGeneration: 11,
                operationID: operationID
            ),
            JournalManagedRemoteRequiredComponent(
                namespaceID: fixture.scope.namespaceID,
                ownerKind: .operation,
                ownerDigest: ownerDigest,
                logicalDigest: String(repeating: "5", count: 64),
                recordType: "LJManifest",
                recordName: "manifest-5",
                engineGeneration: 11,
                operationID: operationID
            ),
        ]

        let registration = try await store.registerRequiredRemoteComponents(requirements)
        XCTAssertEqual(registration, .committed)
        let registrationRetry = try await store.registerRequiredRemoteComponents(requirements)
        XCTAssertEqual(registrationRetry, .alreadyCommitted)
        let initialOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: ownerDigest
        )
        XCTAssertEqual(initialOwnerStatus, .pending(required: 2, acknowledged: 0))

        let first = JournalManagedRemoteAcknowledgement(
            namespaceID: fixture.scope.namespaceID,
            ownerKind: .operation,
            ownerDigest: ownerDigest,
            logicalDigest: requirements[0].logicalDigest,
            recordType: requirements[0].recordType,
            recordName: requirements[0].recordName,
            engineGeneration: requirements[0].engineGeneration,
            operationID: operationID,
            serverChangeTag: "tag-1",
            acknowledgedAtMilliseconds: 100
        )
        for invalid in [
            JournalManagedRemoteAcknowledgement(
                namespaceID: first.namespaceID,
                ownerKind: first.ownerKind,
                ownerDigest: first.ownerDigest,
                logicalDigest: first.logicalDigest,
                recordType: first.recordType,
                recordName: "wrong-record",
                engineGeneration: first.engineGeneration,
                operationID: first.operationID,
                acknowledgedAtMilliseconds: 100
            ),
            JournalManagedRemoteAcknowledgement(
                namespaceID: first.namespaceID,
                ownerKind: first.ownerKind,
                ownerDigest: first.ownerDigest,
                logicalDigest: first.logicalDigest,
                recordType: first.recordType,
                recordName: first.recordName,
                engineGeneration: first.engineGeneration + 1,
                operationID: first.operationID,
                acknowledgedAtMilliseconds: 100
            ),
            JournalManagedRemoteAcknowledgement(
                namespaceID: first.namespaceID,
                ownerKind: first.ownerKind,
                ownerDigest: String(repeating: "6", count: 64),
                logicalDigest: first.logicalDigest,
                recordType: first.recordType,
                recordName: first.recordName,
                engineGeneration: first.engineGeneration,
                operationID: first.operationID,
                acknowledgedAtMilliseconds: 100
            ),
        ] {
            do {
                _ = try await store.acknowledgeRemoteComponent(invalid)
                XCTFail("Expected exact remote requirement mismatch")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .remoteRequirementMismatch
                )
            }
        }
        let preACKIntegrity = try await store.ackInboxIntegrity()
        XCTAssertEqual(
            preACKIntegrity,
            JournalManagedAckInboxIntegrity.verified(
                mappingCount: 2,
                requiredComponentCount: 2,
                inboxCount: 0,
                acknowledgementCount: 0,
                engineStateCount: 0
            )
        )

        let firstACK = try await store.acknowledgeRemoteComponent(first)
        XCTAssertEqual(firstACK, .committed)
        let partialOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: ownerDigest
        )
        XCTAssertEqual(partialOwnerStatus, .pending(required: 2, acknowledged: 1))
        let second = JournalManagedRemoteAcknowledgement(
            namespaceID: fixture.scope.namespaceID,
            ownerKind: .operation,
            ownerDigest: ownerDigest,
            logicalDigest: requirements[1].logicalDigest,
            recordType: requirements[1].recordType,
            recordName: requirements[1].recordName,
            engineGeneration: requirements[1].engineGeneration,
            operationID: operationID,
            serverChangeTag: "tag-2",
            acknowledgedAtMilliseconds: 101
        )
        let secondACK = try await store.acknowledgeRemoteComponent(second)
        XCTAssertEqual(secondACK, .committed)
        let completeOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: ownerDigest
        )
        XCTAssertEqual(completeOwnerStatus, .acknowledged(required: 2))
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let reopenedIntegrity = try await store.ackInboxIntegrity()
        XCTAssertEqual(
            reopenedIntegrity,
            JournalManagedAckInboxIntegrity.verified(
                mappingCount: 2,
                requiredComponentCount: 2,
                inboxCount: 0,
                acknowledgementCount: 2,
                engineStateCount: 0
            )
        )
        let reopenedOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: ownerDigest
        )
        XCTAssertEqual(reopenedOwnerStatus, .acknowledged(required: 2))
        await store.close()
    }

    func testInboxAndEngineStateCommitAtomicallyAndSurviveRestart() async throws {
        let accountDigest = String(repeating: "9", count: 64)
        for point in JournalManagedInboundTransactionPoint.allCases {
            let fixture = try StoreFixture(
                label: "inbound-rollback-\(point.rawValue)",
                accountScopeDigest: accountDigest
            )
            defer { fixture.remove() }
            let store = try await fixture.createStore()
            do {
                _ = try await store.applyInboundBatch(
                    envelopes: fixture.inboxEnvelopes(generation: 1),
                    engineState: fixture.engineState(
                        accountDigest: accountDigest,
                        generation: 1
                    ),
                    failurePoint: point
                )
                XCTFail("Expected inbound failure at \(point)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .injectedInboundFailure(point)
                )
            }
            let rolledBackCounts = try await store.inboundStateCounts()
            XCTAssertEqual(
                rolledBackCounts,
                JournalManagedInboundStateCounts(inboxCount: 0, engineStateCount: 0)
            )
            await store.close()
        }

        let fixture = try StoreFixture(
            label: "inbound-restart",
            accountScopeDigest: accountDigest
        )
        defer { fixture.remove() }
        var store = try await fixture.createStore()
        let envelopes = fixture.inboxEnvelopes(generation: 1)
        let engineState = fixture.engineState(
            accountDigest: accountDigest,
            generation: 1
        )
        let inboundOutcome = try await store.applyInboundBatch(
            envelopes: envelopes,
            engineState: engineState
        )
        XCTAssertEqual(inboundOutcome, .committed)
        let inboundRetry = try await store.applyInboundBatch(
            envelopes: envelopes,
            engineState: engineState
        )
        XCTAssertEqual(inboundRetry, .alreadyCommitted)
        let beforeWrongAccount = try await store.inboundStateCounts()
        do {
            _ = try await store.applyInboundBatch(
                envelopes: fixture.inboxEnvelopes(generation: 2),
                engineState: fixture.engineState(
                    accountDigest: String(repeating: "8", count: 64),
                    generation: 2
                )
            )
            XCTFail("Expected account scope mismatch")
        } catch {
            XCTAssertEqual(error as? JournalManagedStoreError, .invalidMutation)
        }
        let afterWrongAccount = try await store.inboundStateCounts()
        XCTAssertEqual(afterWrongAccount, beforeWrongAccount)
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let reopenedInboundCounts = try await store.inboundStateCounts()
        XCTAssertEqual(
            reopenedInboundCounts,
            JournalManagedInboundStateCounts(inboxCount: 2, engineStateCount: 1)
        )
        let reopenedInboundIntegrity = try await store.ackInboxIntegrity()
        XCTAssertEqual(
            reopenedInboundIntegrity,
            JournalManagedAckInboxIntegrity.verified(
                mappingCount: 0,
                requiredComponentCount: 0,
                inboxCount: 2,
                acknowledgementCount: 0,
                engineStateCount: 1
            )
        )
        await store.close()
    }

    func testEmptyFetchStatePersistsAndSameGenerationStateAdvancesMonotonically() async throws {
        let accountDigest = String(repeating: "7", count: 64)
        let fixture = try StoreFixture(
            label: "empty-fetch-state",
            accountScopeDigest: accountDigest
        )
        defer { fixture.remove() }
        var store = try await fixture.createStore()
        let first = fixture.engineState(
            accountDigest: accountDigest,
            generation: 4,
            serialization: Data("opaque-state-first".utf8),
            updatedAtMilliseconds: 10
        )
        let second = fixture.engineState(
            accountDigest: accountDigest,
            generation: 4,
            serialization: Data("opaque-state-second".utf8),
            updatedAtMilliseconds: 11
        )

        let missingState = try await store.loadSyncEngineState(
            accountScopeDigest: accountDigest,
            zoneName: first.zoneName
        )
        XCTAssertNil(missingState)
        do {
            _ = try await store.persistSyncEngineState(
                first,
                failurePoint: .beforeCommit
            )
            XCTFail("Injected state-only failure must roll back")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .injectedSyncEngineStateFailure(.beforeCommit)
            )
        }
        let afterInjectedFailure = try await store.loadSyncEngineState(
            accountScopeDigest: accountDigest,
            zoneName: first.zoneName
        )
        XCTAssertNil(afterInjectedFailure)
        let firstOutcome = try await store.persistSyncEngineState(first)
        XCTAssertEqual(firstOutcome, .committed)
        let secondOutcome = try await store.persistSyncEngineState(second)
        XCTAssertEqual(secondOutcome, .committed)
        let retryOutcome = try await store.persistSyncEngineState(second)
        XCTAssertEqual(retryOutcome, .alreadyCommitted)
        let loadedSecond = try await store.loadSyncEngineState(
            accountScopeDigest: accountDigest,
            zoneName: first.zoneName
        )
        XCTAssertEqual(loadedSecond, second)

        let laterEnvelope = JournalManagedInboxEnvelope(
            namespaceID: fixture.scope.namespaceID,
            recordName: "remote-after-empty-fetch",
            recordType: "LJEventEnvelopeV1",
            encodedTransport: Data("inbound-after-empty-fetch".utf8),
            receiveGeneration: 4,
            validationState: 1,
            receivedAtMilliseconds: 12
        )
        let third = fixture.engineState(
            accountDigest: accountDigest,
            generation: 4,
            serialization: Data("opaque-state-third".utf8),
            updatedAtMilliseconds: 12
        )
        let inboundOutcome = try await store.applyInboundBatch(
            envelopes: [laterEnvelope],
            engineState: third
        )
        XCTAssertEqual(inboundOutcome, .committed)
        let loadedThird = try await store.loadSyncEngineState(
            accountScopeDigest: accountDigest,
            zoneName: first.zoneName
        )
        XCTAssertEqual(loadedThird, third)

        do {
            _ = try await store.persistSyncEngineState(first)
            XCTFail("Older same-generation state must not replace newer state")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let reopenedState = try await store.loadSyncEngineState(
            accountScopeDigest: accountDigest,
            zoneName: first.zoneName
        )
        XCTAssertEqual(reopenedState, third)
        await store.close()
    }
}

private struct StoreFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let entryIDs: [EntryID]

    init(label: String, accountScopeDigest: String? = nil) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-store-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite", isDirectory: false)
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "store-\(UUID().uuidString)",
            migrationEpoch: "epoch-fixture",
            createdAtMilliseconds: 1_700_000_000_000,
            accountScopeDigest: accountScopeDigest
        )
        entryIDs = [
            try EntryID("61000000-0000-4000-8000-000000000001"),
            try EntryID("61000000-0000-4000-8000-000000000002"),
        ]
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func operationID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "62000000-0000-4000-8000-%012d", value))!
    }

    func twoEntryMutation(
        semanticDigest: String = String(repeating: "d", count: 64)
    ) throws -> JournalManagedStoreMutation {
        let operationID = operationID(1)
        let membership = entryIDs.sorted { $0.description < $1.description }
        let writer = JournalManagedWriterEvidence.managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "c", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
        let firstSnapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "A",
            body: "Body A",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1_700_000_000_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1_700_000_000_001,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let secondSnapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "B",
            body: "Body B",
            isStarred: true,
            isTrashed: false,
            createdAtMilliseconds: 1_700_000_000_000,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 1_700_000_000_002,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let events = try [firstSnapshot, secondSnapshot].enumerated().map { index, snapshot in
            try JournalManagedEventV1.snapshot(
                journalNamespaceID: scope.namespaceID,
                entryID: entryIDs[index],
                operationID: operationID,
                semanticCommandDigest: semanticDigest,
                parentEventHashes: [],
                operationEntryIDs: membership,
                writerEvidence: writer,
                snapshot: snapshot
            )
        }
        let canonicalEvents = try events.map { try $0.canonicalJSONData() }
        return JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonicalEvents.reduce(into: Data(), { $0.append($1) }),
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryIDs[0].description,
                    eventHash: events[0].selfHash,
                    canonicalEvent: canonicalEvents[0],
                    parentHashes: [],
                    completeHeadSetDigest: String(repeating: "e", count: 64),
                    title: "A",
                    body: "Body A",
                    createdAtMilliseconds: 1_700_000_000_000,
                    createdAtProvenance: .nativeManagedCreate,
                    updatedAtMilliseconds: 1_700_000_000_001,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "2", count: 64)
                ),
                JournalManagedStoreMutation.Member(
                    entryID: entryIDs[1].description,
                    eventHash: events[1].selfHash,
                    canonicalEvent: canonicalEvents[1],
                    parentHashes: [],
                    completeHeadSetDigest: String(repeating: "f", count: 64),
                    title: "B",
                    body: "Body B",
                    createdAtMilliseconds: 1_700_000_000_000,
                    createdAtProvenance: .nativeManagedCreate,
                    updatedAtMilliseconds: 1_700_000_000_002,
                    isStarred: true,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "2", count: 64)
                ),
            ],
            syncChangeID: "change-1",
            syncLogicalKind: 0,
            syncLogicalDigest: String(repeating: "1", count: 64),
            createdAtMilliseconds: 1_700_000_000_003
        )
    }

    func inboxEnvelopes(generation: Int64) -> [JournalManagedInboxEnvelope] {
        [
            JournalManagedInboxEnvelope(
                namespaceID: scope.namespaceID,
                recordName: "remote-event-\(generation)",
                recordType: "LJEvent",
                encodedTransport: Data("event-\(generation)".utf8),
                receiveGeneration: generation,
                validationState: 1,
                receivedAtMilliseconds: generation
            ),
            JournalManagedInboxEnvelope(
                namespaceID: scope.namespaceID,
                recordName: "remote-manifest-\(generation)",
                recordType: "LJManifest",
                encodedTransport: Data("manifest-\(generation)".utf8),
                receiveGeneration: generation,
                validationState: 1,
                receivedAtMilliseconds: generation
            ),
        ]
    }

    func engineState(
        accountDigest: String,
        generation: Int64,
        serialization: Data? = nil,
        updatedAtMilliseconds: Int64? = nil
    ) -> JournalManagedSyncEngineState {
        JournalManagedSyncEngineState(
            namespaceID: scope.namespaceID,
            accountScopeDigest: accountDigest,
            zoneName: "LocalJournalZone",
            stateSerialization: serialization
                ?? Data("state-\(generation)".utf8),
            engineGeneration: generation,
            updatedAtMilliseconds: updatedAtMilliseconds ?? generation
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class RawManagedDatabase {
    private var database: OpaquePointer?

    init(url: URL, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            throw NSError(domain: "FoundationManagedStoreTests", code: 1)
        }
        if !readOnly {
            sqlite3_extended_result_codes(database, 1)
            guard sqlite3_exec(database, "PRAGMA foreign_keys = ON", nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "FoundationManagedStoreTests", code: 2)
            }
        }
    }

    func execute(_ sql: String) throws {
        guard let database,
              sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "FoundationManagedStoreTests",
                code: Int(database.map(sqlite3_extended_errcode) ?? SQLITE_MISUSE)
            )
        }
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedStoreTests", code: 3)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationManagedStoreTests", code: 4)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func blob(_ sql: String) throws -> Data {
        var statement: OpaquePointer?
        guard let database,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "FoundationManagedStoreTests", code: 5)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "FoundationManagedStoreTests", code: 6)
        }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else {
            return Data()
        }
        return Data(bytes: bytes, count: count)
    }

    func close() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }

    deinit {
        close()
    }
}
