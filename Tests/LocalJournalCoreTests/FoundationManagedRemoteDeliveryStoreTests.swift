import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationManagedRemoteDeliveryStoreTests: XCTestCase {
    func testClaimIsAtomicUsesUUIDAttemptAndSurvivesRestartExpiry() async throws {
        let fixture = try RemoteDeliveryFixture(label: "claim-restart")
        defer { fixture.remove() }
        var store = try await fixture.seed()

        do {
            _ = try await store.claimDueRemoteChanges(
                accountScopeDigest: fixture.accountDigest,
                engineGeneration: 7,
                nowMilliseconds: 100,
                leaseDurationMilliseconds: 50,
                maximumOperationCount: 1,
                failurePoint: .beforeCommit
            )
            XCTFail("The injected claim must roll back before publishing a lease")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .injectedRemoteDeliveryClaimFailure(.beforeCommit)
            )
        }

        let first = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: 7,
            nowMilliseconds: 100,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(Set(first.map(\.logicalDigest)), Set(fixture.componentDigests))
        XCTAssertEqual(Set(first.map(\.lease.attemptCount)), [1])
        XCTAssertEqual(Set(first.map(\.lease.expiresAtMilliseconds)), [150])
        XCTAssertEqual(Set(first.map(\.lease.token)).count, 1)
        XCTAssertEqual(
            UUID(uuidString: first[0].lease.token)?.uuidString.lowercased(),
            first[0].lease.token
        )

        let beforeExpiry = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: 7,
            nowMilliseconds: 149,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertTrue(beforeExpiry.isEmpty)
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let afterRestartAndExpiry = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: 7,
            nowMilliseconds: 150,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertEqual(afterRestartAndExpiry.count, 2)
        XCTAssertEqual(Set(afterRestartAndExpiry.map(\.lease.attemptCount)), [2])
        XCTAssertNotEqual(afterRestartAndExpiry[0].lease.token, first[0].lease.token)
        do {
            _ = try await store.applyRemoteDeliveryResults([
                .init(
                    change: first[0],
                    disposition: .success(serverChangeTag: "stale-attempt"),
                    observedAtMilliseconds: 151
                ),
            ])
            XCTFail("An expired attempt must remain stale after a new claim")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .remoteDeliveryResultMismatch
            )
        }
        await store.close()
    }

    func testPartialResultsPersistSuccessAndRetryOnlyUnacknowledgedComponent() async throws {
        let fixture = try RemoteDeliveryFixture(label: "partial-results")
        defer { fixture.remove() }
        var store = try await fixture.seed()
        let claimed = try await fixture.claim(store: store, now: 100)
        let ordered = claimed.sorted { $0.logicalDigest < $1.logicalDigest }

        let outcome = try await store.applyRemoteDeliveryResults([
            .init(
                change: ordered[0],
                disposition: .success(serverChangeTag: "server-tag-one"),
                observedAtMilliseconds: 110
            ),
            .init(
                change: ordered[1],
                disposition: .retryable(
                    failure: .networkUnavailable,
                    nextAttemptAtMilliseconds: 250
                ),
                observedAtMilliseconds: 111
            ),
        ])
        XCTAssertEqual(outcome, .committed)
        let partialOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: fixture.operationDigest
        )
        XCTAssertEqual(
            partialOwnerStatus,
            .pending(required: 2, acknowledged: 1)
        )
        let pendingStatus = try await store.remoteDeliveryStatus(
            changeID: fixture.changeID
        )
        XCTAssertEqual(
            pendingStatus,
            .init(
                state: .pending,
                attemptCount: 1,
                nextAttemptAtMilliseconds: 250,
                lastFailure: .networkUnavailable,
                lease: ordered[0].lease
            )
        )

        let duplicateSuccess = try await store.applyRemoteDeliveryResults([
            .init(
                change: ordered[0],
                disposition: .success(serverChangeTag: "server-tag-one"),
                observedAtMilliseconds: 112
            ),
        ])
        XCTAssertEqual(duplicateSuccess, .alreadyCommitted)

        await store.close()
        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let restartedPending = try await store.remoteDeliveryStatus(
            changeID: fixture.changeID
        )
        XCTAssertEqual(restartedPending, pendingStatus)

        let beforeRetry = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: 7,
            nowMilliseconds: 249,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertTrue(beforeRetry.isEmpty)
        let retry = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: 7,
            nowMilliseconds: 250,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertEqual(retry.count, 1)
        XCTAssertEqual(retry[0].logicalDigest, ordered[1].logicalDigest)
        XCTAssertEqual(retry[0].lease.attemptCount, 2)

        let retrySuccess = try await store.applyRemoteDeliveryResults([
            .init(
                change: retry[0],
                disposition: .success(serverChangeTag: "server-tag-two"),
                observedAtMilliseconds: 260
            ),
        ])
        XCTAssertEqual(retrySuccess, .committed)
        let completeOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: fixture.operationDigest
        )
        XCTAssertEqual(
            completeOwnerStatus,
            .acknowledged(required: 2)
        )
        let completedStatus = try await store.remoteDeliveryStatus(
            changeID: fixture.changeID
        )
        XCTAssertEqual(
            completedStatus?.state,
            .acknowledged
        )
        let duplicateFinalSuccess = try await store.applyRemoteDeliveryResults([
            .init(
                change: retry[0],
                disposition: .success(serverChangeTag: "server-tag-two"),
                observedAtMilliseconds: 261
            ),
        ])
        XCTAssertEqual(
            duplicateFinalSuccess,
            .alreadyCommitted
        )
        await store.close()
    }

    func testServerSuccessLocalACKFaultRollsBackMapACKAndOutboxTransition() async throws {
        let fixture = try RemoteDeliveryFixture(label: "ack-rollback")
        defer { fixture.remove() }
        let store = try await fixture.seed()
        let claimed = try await fixture.claim(store: store, now: 100)
        let success = JournalManagedRemoteRecordResult(
            change: claimed[0],
            disposition: .success(serverChangeTag: "server-tag"),
            observedAtMilliseconds: 120
        )

        do {
            _ = try await store.applyRemoteDeliveryResults(
                [success],
                failurePoint: .afterAcknowledgementBeforeOutboxTransition
            )
            XCTFail("ACK fault injection must roll back the whole local transaction")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .injectedRemoteDeliveryResultFailure(
                    .afterAcknowledgementBeforeOutboxTransition
                )
            )
        }
        let rolledBackOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: fixture.operationDigest
        )
        XCTAssertEqual(
            rolledBackOwnerStatus,
            .pending(required: 2, acknowledged: 0)
        )
        let rolledBackDeliveryStatus = try await store.remoteDeliveryStatus(
            changeID: fixture.changeID
        )
        XCTAssertEqual(
            rolledBackDeliveryStatus?.state,
            .leased
        )

        let successOutcome = try await store.applyRemoteDeliveryResults([success])
        XCTAssertEqual(successOutcome, .committed)
        let oneACKStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: fixture.operationDigest
        )
        XCTAssertEqual(
            oneACKStatus,
            .pending(required: 2, acknowledged: 1)
        )
        await store.close()
    }

    func testExactAccountGenerationAttemptTokenAndRecordBindingsRejectStaleCallbacks() async throws {
        let fixture = try RemoteDeliveryFixture(label: "strict-fences")
        defer { fixture.remove() }
        let store = try await fixture.seed()

        do {
            _ = try await store.claimDueRemoteChanges(
                accountScopeDigest: String(repeating: "9", count: 64),
                engineGeneration: 7,
                nowMilliseconds: 100,
                leaseDurationMilliseconds: 50,
                maximumOperationCount: 1
            )
            XCTFail("Wrong account claim must fail closed")
        } catch {
            XCTAssertEqual(error as? JournalManagedStoreError, .remoteDeliveryFenceMismatch)
        }
        do {
            _ = try await store.claimDueRemoteChanges(
                accountScopeDigest: fixture.accountDigest,
                engineGeneration: 8,
                nowMilliseconds: 100,
                leaseDurationMilliseconds: 50,
                maximumOperationCount: 1
            )
            XCTFail("Wrong generation claim must fail closed")
        } catch {
            XCTAssertEqual(error as? JournalManagedStoreError, .remoteDeliveryFenceMismatch)
        }

        let change = try await fixture.claim(store: store, now: 100)[0]
        let wrongLeaseResults = [
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    lease: .init(
                        accountScopeDigest: change.lease.accountScopeDigest,
                        engineGeneration: change.lease.engineGeneration,
                        attemptCount: change.lease.attemptCount + 1,
                        token: change.lease.token,
                        expiresAtMilliseconds: change.lease.expiresAtMilliseconds
                    )
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    lease: .init(
                        accountScopeDigest: change.lease.accountScopeDigest,
                        engineGeneration: change.lease.engineGeneration + 1,
                        attemptCount: change.lease.attemptCount,
                        token: change.lease.token,
                        expiresAtMilliseconds: change.lease.expiresAtMilliseconds
                    )
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    lease: .init(
                        accountScopeDigest: change.lease.accountScopeDigest,
                        engineGeneration: change.lease.engineGeneration,
                        attemptCount: change.lease.attemptCount,
                        token: UUID().uuidString.lowercased(),
                        expiresAtMilliseconds: change.lease.expiresAtMilliseconds
                    )
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    lease: .init(
                        accountScopeDigest: String(repeating: "9", count: 64),
                        engineGeneration: change.lease.engineGeneration,
                        attemptCount: change.lease.attemptCount,
                        token: change.lease.token,
                        expiresAtMilliseconds: change.lease.expiresAtMilliseconds
                    )
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(change, recordName: "wrong-record-name"),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(change, recordType: "LJWrongTypeV1"),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    logicalDigest: String(repeating: "8", count: 64)
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    ownerDigest: String(repeating: "7", count: 64)
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    operationID: "a1000000-0000-4000-8000-000000000099"
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
            JournalManagedRemoteRecordResult(
                change: fixture.replacing(
                    change,
                    operationSemanticDigest: String(repeating: "6", count: 64)
                ),
                disposition: .success(serverChangeTag: "tag"),
                observedAtMilliseconds: 110
            ),
        ]
        for result in wrongLeaseResults {
            do {
                _ = try await store.applyRemoteDeliveryResults([result])
                XCTFail("Every stale or mismatched callback must fail closed")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .remoteDeliveryResultMismatch
                )
            }
        }
        let unchangedOwnerStatus = try await store.remoteOwnerStatus(
            ownerKind: .operation,
            ownerDigest: fixture.operationDigest
        )
        XCTAssertEqual(
            unchangedOwnerStatus,
            .pending(required: 2, acknowledged: 0)
        )
        await store.close()
    }

    func testTerminalFailureIsDurableUserVisibleAndNeverDropsOrReclaimsOutbox() async throws {
        let fixture = try RemoteDeliveryFixture(label: "terminal")
        defer { fixture.remove() }
        var store = try await fixture.seed()
        let change = try await fixture.claim(store: store, now: 100)[0]

        let terminalOutcome = try await store.applyRemoteDeliveryResults([
            .init(
                change: change,
                disposition: .terminal(failure: .notAuthenticated),
                observedAtMilliseconds: 120
            ),
        ])
        XCTAssertEqual(terminalOutcome, .committed)
        let loadedTerminal = try await store.remoteDeliveryStatus(
            changeID: fixture.changeID
        )
        let terminal = try XCTUnwrap(loadedTerminal)
        XCTAssertEqual(terminal.state, .terminal)
        XCTAssertEqual(terminal.attemptCount, 1)
        XCTAssertEqual(terminal.lastFailure, .notAuthenticated)
        XCTAssertEqual(terminal.lease, change.lease)
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let reopenedTerminal = try await store.remoteDeliveryStatus(
            changeID: fixture.changeID
        )
        XCTAssertEqual(reopenedTerminal, terminal)
        let reclaimed = try await store.claimDueRemoteChanges(
            accountScopeDigest: fixture.accountDigest,
            engineGeneration: 7,
            nowMilliseconds: 10_000,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
        XCTAssertTrue(reclaimed.isEmpty)
        let counts = try await store.counts()
        XCTAssertEqual(counts.syncOutboxItems, 1)
        await store.close()
    }

    func testVerifyIntegrityRejectsEveryInvalidDeliveryStateAndLeaseTuple() async throws {
        let tamperStatements = [
            "UPDATE sync_outbox SET state = 99",
            "UPDATE sync_outbox SET lease_account_scope_digest = NULL",
            "UPDATE sync_outbox SET lease_expires_at_ms = NULL",
            "UPDATE sync_outbox SET attempt_count = 0",
            "UPDATE sync_outbox SET lease_token = 'not-a-canonical-uuid'",
            "UPDATE sync_outbox SET lease_engine_generation = 8",
            "UPDATE sync_outbox SET lease_account_scope_digest = '\(String(repeating: "9", count: 64))'",
        ]

        for (index, statement) in tamperStatements.enumerated() {
            let fixture = try RemoteDeliveryFixture(
                label: "integrity-tamper-\(index)"
            )
            defer { fixture.remove() }
            let store = try await fixture.seed()
            _ = try await fixture.claim(store: store, now: 100)
            await store.close()
            try executeRemoteDeliveryTamper(
                at: fixture.databaseURL,
                sql: statement
            )

            do {
                let unexpected = try await JournalManagedStore.open(
                    at: fixture.databaseURL
                )
                await unexpected.close()
                XCTFail("Delivery integrity tamper \(index) must fail closed")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedStoreError,
                    .integrityFailure(.operationOutboxCompleteness)
                )
            }
        }
    }
}

private func executeRemoteDeliveryTamper(at url: URL, sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil)
            == SQLITE_OK,
          let database else {
        throw NSError(domain: "FoundationManagedRemoteDeliveryStoreTests", code: 20)
    }
    defer { sqlite3_close(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(
            domain: "FoundationManagedRemoteDeliveryStoreTests",
            code: Int(sqlite3_extended_errcode(database))
        )
    }
}

private struct RemoteDeliveryFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let accountDigest = String(repeating: "b", count: 64)
    let operationDigest = String(repeating: "c", count: 64)
    let componentDigests = [
        String(repeating: "d", count: 64),
        String(repeating: "e", count: 64),
    ]
    let changeID = "remote-delivery-change"
    let operationID = UUID(uuidString: "a1000000-0000-4000-8000-000000000001")!
    let entryID = EntryID(
        rawValue: UUID(uuidString: "a2000000-0000-4000-8000-000000000001")!
    )

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-RemoteDelivery-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    func seed() async throws -> JournalManagedStore {
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: .init(
                namespaceID: namespaceID,
                localStoreID: "task-owned-remote-delivery",
                migrationEpoch: "task-owned-phase6",
                createdAtMilliseconds: 1,
                accountScopeDigest: accountDigest
            )
        )
        _ = try await store.apply(makeMutation())
        _ = try await store.registerRequiredRemoteComponents(
            componentDigests.enumerated().map { index, digest in
                JournalManagedRemoteRequiredComponent(
                    namespaceID: namespaceID,
                    ownerKind: .operation,
                    ownerDigest: operationDigest,
                    logicalDigest: digest,
                    recordType: index == 0 ? "LJEventEnvelopeV1" : "LJOperationV1",
                    recordName: "record-\(index)",
                    engineGeneration: 7,
                    operationID: operationID.uuidString.lowercased()
                )
            }
        )
        return store
    }

    func claim(
        store: JournalManagedStore,
        now: Int64
    ) async throws -> [JournalManagedPendingRemoteChange] {
        try await store.claimDueRemoteChanges(
            accountScopeDigest: accountDigest,
            engineGeneration: 7,
            nowMilliseconds: now,
            leaseDurationMilliseconds: 50,
            maximumOperationCount: 1
        )
    }

    func replacing(
        _ change: JournalManagedPendingRemoteChange,
        operationID: String? = nil,
        operationSemanticDigest: String? = nil,
        ownerDigest: String? = nil,
        logicalDigest: String? = nil,
        recordType: String? = nil,
        recordName: String? = nil,
        lease: JournalManagedRemoteDeliveryLease? = nil
    ) -> JournalManagedPendingRemoteChange {
        .init(
            namespaceID: change.namespaceID,
            changeID: change.changeID,
            operationID: operationID ?? change.operationID,
            operationLogicalKind: change.operationLogicalKind,
            operationLogicalDigest: change.operationLogicalDigest,
            operationSemanticDigest:
                operationSemanticDigest ?? change.operationSemanticDigest,
            ownerKind: change.ownerKind,
            ownerDigest: ownerDigest ?? change.ownerDigest,
            logicalDigest: logicalDigest ?? change.logicalDigest,
            recordType: recordType ?? change.recordType,
            recordName: recordName ?? change.recordName,
            eventHash: change.eventHash,
            lease: lease ?? change.lease
        )
    }

    func makeMutation() throws -> JournalManagedStoreMutation {
        let semanticDigest = String(repeating: "f", count: 64)
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Task-owned remote delivery",
            body: "Task-owned fixture",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 2,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: [],
            writerEvidence: .managedWriter(
                .init(
                    managedLineageID: String(repeating: "1", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(repeating: "2", count: 64),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: snapshot
        )
        return .init(
            namespaceID: namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: Data("task-owned-operation".utf8),
            members: [
                .init(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: try event.canonicalJSONData(),
                    parentHashes: [],
                    completeHeadSetDigest: String(repeating: "3", count: 64),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: String(repeating: "4", count: 64)
                ),
            ],
            syncChangeID: changeID,
            syncLogicalKind: 0,
            syncLogicalDigest: operationDigest,
            createdAtMilliseconds: 3
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}
