import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitDevelopmentAuditZoneCoordinatorTests: XCTestCase {
    private let containerIdentifier = "iCloud.com.example.daypost"
    private let runID = UUID(
        uuidString: "68000000-0000-4000-8000-000000000008"
    )!
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testRejectedPreflightConstructsNoServiceAndPerformsNoProbe() async {
        var preflight = makePreflight(zoneName: temporaryZoneName)
        preflight.environment = .production
        let log = CommandLog()
        let store = FakeReceiptStore(log: log)
        let factory = FactoryProbe(
            service: FakeZoneService(log: log),
            log: log
        )

        let error = await captureError {
            try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                preflight: preflight,
                action: .cleanupTemporaryZone,
                now: now,
                receiptStore: store,
                makeService: factory.make
            )
        }

        XCTAssertEqual(error, .authorizationRejected)
        XCTAssertEqual(factory.callCount, 0)
        XCTAssertEqual(log.snapshot(), [])
    }

    func testExactFrozenContainerAndTrimmedIdentityAreRequiredBeforeService() async {
        let mutations: [(inout CloudKitDevelopmentAuditPreflight) -> Void] = [
            { $0.authorizedContainerIdentifier = "iCloud.other.container" },
            { $0.accountAlias = " qa-account-a" },
            { $0.teamIdentifier = "LOCALJOURNALTEAM\n" },
            { $0.deviceIdentifier = "" },
            { $0.taskOwnershipMarker = " owner" },
            {
                $0.authorizedTaskOwnershipMarker =
                    "localjournal.task-owned.not-the-run"
                $0.taskOwnershipMarker =
                    "localjournal.task-owned.not-the-run"
            },
        ]

        for mutate in mutations {
            var preflight = makePreflight(zoneName: temporaryZoneName)
            mutate(&preflight)
            let log = CommandLog()
            let factory = FactoryProbe(
                service: FakeZoneService(log: log),
                log: log
            )

            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: preflight,
                    action: .createTemporaryZone(
                        receiptExpiresAt: receiptExpiry
                    ),
                    now: now,
                    receiptStore: FakeReceiptStore(log: log),
                    makeService: factory.make
                )
            }

            XCTAssertEqual(error, .authorizationRejected)
            XCTAssertEqual(factory.callCount, 0)
            XCTAssertEqual(log.snapshot(), [])
        }
    }

    func testTemporaryZoneCreationPersistsAndReloadsExactServerReceipt() async throws {
        let log = CommandLog()
        let service = FakeZoneService(log: log)
        await service.setCreatedZoneEvidence(
            .init(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            )
        )
        let store = FakeReceiptStore(log: log)
        let factory = FactoryProbe(service: service, log: log)

        let result = try await CloudKitDevelopmentAuditZoneCoordinator.execute(
            preflight: makePreflight(zoneName: temporaryZoneName),
            action: .createTemporaryZone(receiptExpiresAt: receiptExpiry),
            now: now,
            receiptStore: store,
            makeService: factory.make
        )

        XCTAssertEqual(result, .temporaryZoneOwnershipPersisted)
        XCTAssertEqual(factory.callCount, 1)
        XCTAssertEqual(
            log.snapshot(),
            [
                "store.load-zone",
                "factory.make-service",
                "service.create-zone",
                "store.persist-zone",
                "store.load-zone",
            ]
        )
        let receipts = await store.zoneReceiptsSnapshot()
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(receipts[0], exactZoneReceipt)
    }

    func testTemporaryZoneCreationFailsClosedWhenDurableReloadIsMissing() async {
        let log = CommandLog()
        let service = FakeZoneService(log: log)
        await service.setCreatedZoneEvidence(
            .init(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            )
        )
        let store = FakeReceiptStore(log: log)
        await store.setDropPersistedZoneReceipt(true)

        let error = await captureError {
            try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                preflight: makePreflight(zoneName: temporaryZoneName),
                action: .createTemporaryZone(receiptExpiresAt: receiptExpiry),
                now: now,
                receiptStore: store,
                makeService: FactoryProbe(
                    service: service,
                    log: log
                ).make
            )
        }

        XCTAssertEqual(error, .receiptPersistenceNotConfirmed)
        XCTAssertFalse(log.snapshot().contains("service.delete-zone"))
    }

    func testTemporaryCleanupRequiresOneExactFreshDurableReceiptBeforeService() async {
        let invalidReceiptSets: [[CloudKitDevelopmentAuditZoneOwnershipReceipt]] = [
            [],
            [exactZoneReceipt, exactZoneReceipt],
            [zoneReceipt(accountAlias: "wrong-account")],
            [zoneReceipt(runID: UUID())],
            [zoneReceipt(taskOwnershipMarker: "wrong-owner")],
            [zoneReceipt(zoneName: "LocalJournalAuditV1-wrong")],
            [zoneReceipt(expiresAt: now)],
        ]

        for receipts in invalidReceiptSets {
            let log = CommandLog()
            let store = FakeReceiptStore(
                zoneReceipts: receipts,
                log: log
            )
            let factory = FactoryProbe(
                service: FakeZoneService(log: log),
                log: log
            )

            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: temporaryZoneName),
                    action: .cleanupTemporaryZone,
                    now: now,
                    receiptStore: store,
                    makeService: factory.make
                )
            }

            XCTAssertNotNil(error)
            XCTAssertEqual(factory.callCount, 0)
            XCTAssertEqual(log.snapshot(), ["store.load-zone"])
        }
    }

    func testTemporaryCleanupFetchesDeletesRefetchesAndOnlyThenMarksReceipt() async throws {
        let log = CommandLog()
        let service = FakeZoneService(log: log)
        await service.setZoneObservations([
            .present(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            ),
            .absent(zoneName: temporaryZoneName),
        ])
        let store = FakeReceiptStore(
            zoneReceipts: [exactZoneReceipt],
            log: log
        )

        let result = try await CloudKitDevelopmentAuditZoneCoordinator.execute(
            preflight: makePreflight(zoneName: temporaryZoneName),
            action: .cleanupTemporaryZone,
            now: now,
            receiptStore: store,
            makeService: FactoryProbe(service: service, log: log).make
        )

        XCTAssertEqual(result, .temporaryZoneDeletionConfirmed)
        XCTAssertEqual(
            log.snapshot(),
            [
                "store.load-zone",
                "factory.make-service",
                "service.fetch-zone",
                "service.delete-zone",
                "service.fetch-zone",
                "store.mark-zone-deleted",
            ]
        )
        let markedZoneDeletions = await store.markedZoneDeletionCount()
        XCTAssertEqual(markedZoneDeletions, 1)
    }

    func testTemporaryCleanupNeverDeletesOnWrongServerEvidence() async {
        let observations: [CloudKitDevelopmentAuditZoneObservation] = [
            .absent(zoneName: temporaryZoneName),
            .present(
                zoneName: "LocalJournalAuditV1-wrong",
                serverCreationIdentifier: serverCreationIdentifier
            ),
            .present(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: "wrong-server-creation"
            ),
        ]

        for observation in observations {
            let log = CommandLog()
            let service = FakeZoneService(log: log)
            await service.setZoneObservations([observation])
            let store = FakeReceiptStore(
                zoneReceipts: [exactZoneReceipt],
                log: log
            )

            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: temporaryZoneName),
                    action: .cleanupTemporaryZone,
                    now: now,
                    receiptStore: store,
                    makeService: FactoryProbe(
                        service: service,
                        log: log
                    ).make
                )
            }

            XCTAssertNotNil(error)
            XCTAssertFalse(log.snapshot().contains("service.delete-zone"))
            let markedZoneDeletions = await store.markedZoneDeletionCount()
            XCTAssertEqual(markedZoneDeletions, 0)
        }
    }

    func testTemporaryCleanupRequiresPostDeleteRefetchToProveAbsence() async {
        let log = CommandLog()
        let service = FakeZoneService(log: log)
        await service.setZoneObservations([
            .present(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            ),
            .present(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            ),
        ])
        let store = FakeReceiptStore(
            zoneReceipts: [exactZoneReceipt],
            log: log
        )

        let error = await captureError {
            try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                preflight: makePreflight(zoneName: temporaryZoneName),
                action: .cleanupTemporaryZone,
                now: now,
                receiptStore: store,
                makeService: FactoryProbe(service: service, log: log).make
            )
        }

        XCTAssertEqual(error, .cleanupNotConfirmed)
        XCTAssertTrue(log.snapshot().contains("service.delete-zone"))
        let markedZoneDeletions = await store.markedZoneDeletionCount()
        XCTAssertEqual(markedZoneDeletions, 0)
    }

    func testFixedManagedZoneNeverUsesCreateOrWholeZoneDelete() async {
        for action: CloudKitDevelopmentAuditZoneCoordinatorAction in [
            .createTemporaryZone(receiptExpiresAt: receiptExpiry),
            .cleanupTemporaryZone,
        ] {
            let log = CommandLog()
            let factory = FactoryProbe(
                service: FakeZoneService(log: log),
                log: log
            )

            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: fixedZoneName),
                    action: action,
                    now: now,
                    receiptStore: FakeReceiptStore(log: log),
                    makeService: factory.make
                )
            }

            XCTAssertEqual(error, .temporaryZoneRequired)
            XCTAssertEqual(factory.callCount, 0)
            XCTAssertFalse(log.snapshot().contains("service.create-zone"))
            XCTAssertFalse(log.snapshot().contains("service.delete-zone"))
        }
    }

    func testFixedCleanupRejectsDuplicateNamesAndPreservesNamespaceBeforeService() async {
        let cases = [
            ["audit-record-a", "audit-record-a"],
            ["LJNamespaceV1"],
            [],
        ]

        for recordNames in cases {
            let log = CommandLog()
            let factory = FactoryProbe(
                service: FakeZoneService(log: log),
                log: log
            )
            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: fixedZoneName),
                    action: .cleanupFixedManagedZone(
                        recordNames: recordNames,
                        policy: cleanupPolicy
                    ),
                    now: now,
                    receiptStore: FakeReceiptStore(log: log),
                    makeService: factory.make
                )
            }

            XCTAssertNotNil(error)
            XCTAssertEqual(factory.callCount, 0)
            XCTAssertEqual(log.snapshot(), [])
        }
    }

    func testFixedCleanupUsesCallerMeasuredBoundAndVersionedTypeAllowlist() async {
        let invalidPolicies = [
            CloudKitDevelopmentAuditFixedZoneCleanupPolicy(
                policyVersion: 1,
                maximumRecordCount: 0,
                allowedRecordTypes: cleanupPolicy.allowedRecordTypes
            ),
            CloudKitDevelopmentAuditFixedZoneCleanupPolicy(
                policyVersion: 2,
                maximumRecordCount: 1,
                allowedRecordTypes: cleanupPolicy.allowedRecordTypes
            ),
            CloudKitDevelopmentAuditFixedZoneCleanupPolicy(
                policyVersion: 1,
                maximumRecordCount: 1,
                allowedRecordTypes: ["LJNamespaceV1"]
            ),
            CloudKitDevelopmentAuditFixedZoneCleanupPolicy(
                policyVersion: 1,
                maximumRecordCount: 1,
                allowedRecordTypes:
                    cleanupPolicy.allowedRecordTypes.union(["UnknownV1"])
            ),
        ]

        for policy in invalidPolicies {
            let log = CommandLog()
            let factory = FactoryProbe(
                service: FakeZoneService(log: log),
                log: log
            )
            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: fixedZoneName),
                    action: .cleanupFixedManagedZone(
                        recordNames: ["audit-record-a"],
                        policy: policy
                    ),
                    now: now,
                    receiptStore: FakeReceiptStore(log: log),
                    makeService: factory.make
                )
            }

            XCTAssertEqual(error, .invalidCleanupPolicy)
            XCTAssertEqual(factory.callCount, 0)
            XCTAssertEqual(log.snapshot(), [])
        }

        let tinyPolicy = CloudKitDevelopmentAuditFixedZoneCleanupPolicy(
            policyVersion: 1,
            maximumRecordCount: 1,
            allowedRecordTypes: cleanupPolicy.allowedRecordTypes
        )
        let log = CommandLog()
        let factory = FactoryProbe(
            service: FakeZoneService(log: log),
            log: log
        )
        let error = await captureError {
            try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                preflight: makePreflight(zoneName: fixedZoneName),
                action: .cleanupFixedManagedZone(
                    recordNames: ["audit-record-a", "audit-record-b"],
                    policy: tinyPolicy
                ),
                now: now,
                receiptStore: FakeReceiptStore(log: log),
                makeService: factory.make
            )
        }

        XCTAssertEqual(error, .invalidRecordSet)
        XCTAssertEqual(factory.callCount, 0)
        XCTAssertEqual(log.snapshot(), [])
    }

    func testInjectedAllowlistExactlyMatchesCodecAndExcludesUnknownTypes() async throws {
        XCTAssertEqual(
            cleanupPolicy.allowedRecordTypes,
            try CloudKitDevelopmentAuditZoneCoordinator
                .currentCodecCleanupRecordTypes()
        )
        XCTAssertFalse(cleanupPolicy.allowedRecordTypes.contains("UnknownV1"))
        XCTAssertFalse(
            cleanupPolicy.allowedRecordTypes.contains("LJCheckpointV1")
        )
        XCTAssertFalse(
            cleanupPolicy.allowedRecordTypes.contains("LJNamespaceV1")
        )

        for recordType in ["UnknownV1", "LJCheckpointV1", "LJNamespaceV1"] {
            let log = CommandLog()
            let factory = FactoryProbe(
                service: FakeZoneService(log: log),
                log: log
            )
            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: fixedZoneName),
                    action: .cleanupFixedManagedZone(
                        recordNames: ["audit-record-a"],
                        policy: cleanupPolicy
                    ),
                    now: now,
                    receiptStore: FakeReceiptStore(
                        recordReceipts: [
                            recordReceipt(
                                name: "audit-record-a",
                                recordType: recordType
                            ),
                        ],
                        log: log
                    ),
                    makeService: factory.make
                )
            }

            XCTAssertNotNil(error)
            XCTAssertEqual(factory.callCount, 0)
            XCTAssertEqual(log.snapshot(), ["store.load-records"])
        }
    }

    func testFixedCleanupRequiresExactFreshOneToOneDurableReceipts() async {
        let recordNames = ["audit-record-a", "audit-record-b"]
        let invalidReceiptSets: [[CloudKitDevelopmentAuditRecordOwnershipReceipt]] = [
            [],
            [recordReceipt(name: recordNames[0])],
            [
                recordReceipt(name: recordNames[0]),
                recordReceipt(name: recordNames[0]),
                recordReceipt(name: recordNames[1]),
            ],
            [
                recordReceipt(name: recordNames[0], accountAlias: "wrong"),
                recordReceipt(name: recordNames[1]),
            ],
            [
                recordReceipt(name: recordNames[0], expiresAt: now),
                recordReceipt(name: recordNames[1]),
            ],
            [
                recordReceipt(name: recordNames[0]),
                recordReceipt(name: recordNames[1], recordType: "UnknownV1"),
            ],
            [
                recordReceipt(name: recordNames[0]),
                recordReceipt(name: recordNames[1], recordType: "LJNamespaceV1"),
            ],
        ]

        for receipts in invalidReceiptSets {
            let log = CommandLog()
            let factory = FactoryProbe(
                service: FakeZoneService(log: log),
                log: log
            )
            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: fixedZoneName),
                    action: .cleanupFixedManagedZone(
                        recordNames: recordNames,
                        policy: cleanupPolicy
                    ),
                    now: now,
                    receiptStore: FakeReceiptStore(
                        recordReceipts: receipts,
                        log: log
                    ),
                    makeService: factory.make
                )
            }

            XCTAssertNotNil(error)
            XCTAssertEqual(factory.callCount, 0)
            XCTAssertEqual(log.snapshot(), ["store.load-records"])
        }
    }

    func testFixedCleanupRequiresFetchedDecodedOwnerAndTypeMatch() async {
        let receipt = recordReceipt(name: "audit-record-a")
        let mismatches: [[CloudKitDevelopmentAuditRecordObservation]] = [
            [],
            [.absent(zoneName: fixedZoneName, recordName: receipt.recordName)],
            [
                .present(
                    fetchedRecord(
                        name: receipt.recordName,
                        owner: "wrong-owner"
                    )
                ),
            ],
            [
                .present(
                    fetchedRecord(
                        name: receipt.recordName,
                        type: "LJEventChunkV1"
                    )
                ),
            ],
            [
                .present(
                    fetchedRecord(
                        name: receipt.recordName,
                        zone: "LocalJournalAuditV1-wrong"
                    )
                ),
            ],
            [
                .present(fetchedRecord(name: receipt.recordName)),
                .present(fetchedRecord(name: receipt.recordName)),
            ],
        ]

        for observations in mismatches {
            let log = CommandLog()
            let service = FakeZoneService(log: log)
            await service.setRecordObservationBatches([observations])
            let store = FakeReceiptStore(
                recordReceipts: [receipt],
                log: log
            )

            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: fixedZoneName),
                    action: .cleanupFixedManagedZone(
                        recordNames: [receipt.recordName],
                        policy: cleanupPolicy
                    ),
                    now: now,
                    receiptStore: store,
                    makeService: FactoryProbe(
                        service: service,
                        log: log
                    ).make
                )
            }

            XCTAssertNotNil(error)
            XCTAssertFalse(log.snapshot().contains("service.delete-records"))
            let markedRecordDeletions =
                await store.markedRecordDeletionCount()
            XCTAssertEqual(markedRecordDeletions, 0)
        }
    }

    func testFixedCleanupSortsCommandsAndConfirmsEveryDeletion() async throws {
        let requested = ["audit-record-b", "audit-record-a"]
        let sorted = requested.sorted()
        let receipts = sorted.map { recordReceipt(name: $0) }
        let log = CommandLog()
        let service = FakeZoneService(log: log)
        await service.setRecordObservationBatches([
            sorted.map { .present(fetchedRecord(name: $0)) },
            sorted.map {
                .absent(zoneName: fixedZoneName, recordName: $0)
            },
        ])
        await service.setDeletionOutcome(
            .init(
                zoneName: fixedZoneName,
                requestedRecordNames: sorted,
                deletedRecordNames: sorted,
                failedRecordNames: [],
                unknownRecordNames: []
            )
        )
        let store = FakeReceiptStore(
            recordReceipts: receipts,
            log: log
        )

        let result = try await CloudKitDevelopmentAuditZoneCoordinator.execute(
            preflight: makePreflight(zoneName: fixedZoneName),
            action: .cleanupFixedManagedZone(
                recordNames: requested,
                policy: cleanupPolicy
            ),
            now: now,
            receiptStore: store,
            makeService: FactoryProbe(service: service, log: log).make
        )

        XCTAssertEqual(result, .fixedRecordDeletionConfirmed(count: 2))
        XCTAssertEqual(
            log.snapshot(),
            [
                "store.load-records",
                "factory.make-service",
                "service.fetch-records:audit-record-a,audit-record-b",
                "service.delete-records:audit-record-a,audit-record-b",
                "service.fetch-records:audit-record-a,audit-record-b",
                "store.mark-records-deleted:audit-record-a,audit-record-b",
            ]
        )
        let markedRecordDeletions = await store.markedRecordDeletionCount()
        XCTAssertEqual(markedRecordDeletions, 2)
        XCTAssertFalse(
            log.snapshot().contains { $0.contains("LJNamespaceV1") }
        )
    }

    func testPartialFailedOrUnknownFixedDeletionFailsClosedWithoutMarking() async {
        let recordNames = ["audit-record-a", "audit-record-b"]
        let outcomes = [
            CloudKitDevelopmentAuditRecordDeletionOutcome(
                zoneName: fixedZoneName,
                requestedRecordNames: recordNames,
                deletedRecordNames: [recordNames[0]],
                failedRecordNames: [recordNames[1]],
                unknownRecordNames: []
            ),
            CloudKitDevelopmentAuditRecordDeletionOutcome(
                zoneName: fixedZoneName,
                requestedRecordNames: recordNames,
                deletedRecordNames: [recordNames[0]],
                failedRecordNames: [],
                unknownRecordNames: [recordNames[1]]
            ),
        ]

        for outcome in outcomes {
            let log = CommandLog()
            let service = FakeZoneService(log: log)
            await service.setRecordObservationBatches([
                recordNames.map { .present(fetchedRecord(name: $0)) },
            ])
            await service.setDeletionOutcome(outcome)
            let store = FakeReceiptStore(
                recordReceipts: recordNames.map { recordReceipt(name: $0) },
                log: log
            )

            let error = await captureError {
                try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                    preflight: makePreflight(zoneName: fixedZoneName),
                    action: .cleanupFixedManagedZone(
                        recordNames: recordNames,
                        policy: cleanupPolicy
                    ),
                    now: now,
                    receiptStore: store,
                    makeService: FactoryProbe(
                        service: service,
                        log: log
                    ).make
                )
            }

            XCTAssertEqual(error, .partialOrUnknownDeletion)
            let markedRecordDeletions =
                await store.markedRecordDeletionCount()
            XCTAssertEqual(markedRecordDeletions, 0)
            XCTAssertEqual(
                log.snapshot().filter {
                    $0.hasPrefix("service.fetch-records")
                }.count,
                1
            )
        }
    }

    func testFixedCleanupRequiresPostDeleteAbsenceBeforeMarking() async {
        let name = "audit-record-a"
        let log = CommandLog()
        let service = FakeZoneService(log: log)
        await service.setRecordObservationBatches([
            [.present(fetchedRecord(name: name))],
            [.present(fetchedRecord(name: name))],
        ])
        await service.setDeletionOutcome(
            .init(
                zoneName: fixedZoneName,
                requestedRecordNames: [name],
                deletedRecordNames: [name],
                failedRecordNames: [],
                unknownRecordNames: []
            )
        )
        let store = FakeReceiptStore(
            recordReceipts: [recordReceipt(name: name)],
            log: log
        )

        let error = await captureError {
            try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                preflight: makePreflight(zoneName: fixedZoneName),
                action: .cleanupFixedManagedZone(
                    recordNames: [name],
                    policy: cleanupPolicy
                ),
                now: now,
                receiptStore: store,
                makeService: FactoryProbe(service: service, log: log).make
            )
        }

        XCTAssertEqual(error, .cleanupNotConfirmed)
        let markedRecordDeletions = await store.markedRecordDeletionCount()
        XCTAssertEqual(markedRecordDeletions, 0)
    }

    func testServiceTimeoutIsMappedToContentFreeFailureAndNeverMarksCleanup() async {
        let log = CommandLog()
        let service = FakeZoneService(log: log)
        await service.setZoneObservations([
            .present(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            ),
        ])
        await service.setDeleteZoneFailure(
            RawFakeError("secret-account-and-zone-timeout")
        )
        let store = FakeReceiptStore(
            zoneReceipts: [exactZoneReceipt],
            log: log
        )

        let error = await captureError {
            try await CloudKitDevelopmentAuditZoneCoordinator.execute(
                preflight: makePreflight(zoneName: temporaryZoneName),
                action: .cleanupTemporaryZone,
                now: now,
                receiptStore: store,
                makeService: FactoryProbe(service: service, log: log).make
            )
        }

        XCTAssertEqual(error, .serviceOperationFailed)
        XCTAssertFalse(String(describing: error).contains("secret-account"))
        XCTAssertFalse(String(reflecting: error).contains("secret-account"))
        let markedZoneDeletions = await store.markedZoneDeletionCount()
        XCTAssertEqual(markedZoneDeletions, 0)
    }

    func testDescriptionsAndReflectionsAreContentFree() {
        let rawValues = [
            "qa-account-a",
            "LOCALJOURNALTEAM",
            "qa-device-udid",
            temporaryZoneName,
            taskOwnershipMarker,
            serverCreationIdentifier,
            "audit-record-a",
            "LJEventEnvelopeV1",
        ]
        let values: [Any] = [
            cleanupPolicy,
            CloudKitDevelopmentAuditZoneCoordinatorAction
                .cleanupFixedManagedZone(
                    recordNames: ["audit-record-a"],
                    policy: cleanupPolicy
                ),
            exactZoneReceipt,
            recordReceipt(name: "audit-record-a"),
            CloudKitDevelopmentAuditCreatedZoneEvidence(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            ),
            CloudKitDevelopmentAuditZoneObservation.present(
                zoneName: temporaryZoneName,
                serverCreationIdentifier: serverCreationIdentifier
            ),
            fetchedRecord(name: "audit-record-a"),
            CloudKitDevelopmentAuditRecordObservation.present(
                fetchedRecord(name: "audit-record-a")
            ),
            CloudKitDevelopmentAuditRecordDeletionOutcome(
                zoneName: fixedZoneName,
                requestedRecordNames: ["audit-record-a"],
                deletedRecordNames: ["audit-record-a"],
                failedRecordNames: [],
                unknownRecordNames: []
            ),
            CloudKitDevelopmentAuditZoneCoordinatorResult
                .fixedRecordDeletionConfirmed(count: 1),
            CloudKitDevelopmentAuditZoneCoordinatorError
                .recordOwnershipMismatch,
        ]

        for value in values {
            let rendered = [String(describing: value), String(reflecting: value)]
            for raw in rawValues {
                XCTAssertFalse(
                    rendered.contains { $0.contains(raw) },
                    "description leaked raw value"
                )
            }
        }
    }

    private var fixedZoneName: String { "LocalJournalManagedV1" }

    private var temporaryZoneName: String {
        "LocalJournalAuditV1-\(runID.uuidString)"
    }

    private var taskOwnershipMarker: String {
        "localjournal.task-owned.\(runID.uuidString)"
    }

    private var serverCreationIdentifier: String {
        "server-created-zone-receipt-68000000"
    }

    private var receiptExpiry: Date {
        now.addingTimeInterval(3_600)
    }

    private var cleanupPolicy: CloudKitDevelopmentAuditFixedZoneCleanupPolicy {
        CloudKitDevelopmentAuditFixedZoneCleanupPolicy(
            policyVersion: 1,
            maximumRecordCount: 2,
            allowedRecordTypes: [
                "LJOperationV1",
                "LJOperationPageV1",
                "LJEventEnvelopeV1",
                "LJEventChunkV1",
                "LJRedactedEventStubV1",
                "LJPurgeFenceV1",
                "LJPurgeFencePageV1",
                "LJRedactionManifestV1",
                "LJMediaManifestV1",
                "LJMediaBlobV1",
            ]
        )
    }

    private var exactZoneReceipt: CloudKitDevelopmentAuditZoneOwnershipReceipt {
        zoneReceipt()
    }

    private func makePreflight(
        zoneName: String
    ) -> CloudKitDevelopmentAuditPreflight {
        CloudKitDevelopmentAuditPreflight(
            allowRealDevelopmentAudit: true,
            authorizedContainerIdentifier: containerIdentifier,
            containerIdentifier: containerIdentifier,
            authorizedTaskOwnershipMarker: taskOwnershipMarker,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: "qa-account-a",
            teamIdentifier: "LOCALJOURNALTEAM",
            deviceIdentifier: "qa-device-udid",
            runID: runID,
            zoneName: zoneName,
            taskOwnershipMarker: taskOwnershipMarker
        )
    }

    private func zoneReceipt(
        accountAlias: String = "qa-account-a",
        runID: UUID? = nil,
        zoneName: String? = nil,
        taskOwnershipMarker: String? = nil,
        expiresAt: Date? = nil
    ) -> CloudKitDevelopmentAuditZoneOwnershipReceipt {
        CloudKitDevelopmentAuditZoneOwnershipReceipt(
            containerIdentifier: containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: accountAlias,
            teamIdentifier: "LOCALJOURNALTEAM",
            deviceIdentifier: "qa-device-udid",
            runID: runID ?? self.runID,
            zoneName: zoneName ?? temporaryZoneName,
            taskOwnershipMarker:
                taskOwnershipMarker ?? self.taskOwnershipMarker,
            serverCreationIdentifier: serverCreationIdentifier,
            createdAt: now,
            expiresAt: expiresAt ?? receiptExpiry
        )
    }

    private func recordReceipt(
        name: String,
        accountAlias: String = "qa-account-a",
        recordType: String = "LJEventEnvelopeV1",
        expiresAt: Date? = nil
    ) -> CloudKitDevelopmentAuditRecordOwnershipReceipt {
        CloudKitDevelopmentAuditRecordOwnershipReceipt(
            containerIdentifier: containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: accountAlias,
            teamIdentifier: "LOCALJOURNALTEAM",
            deviceIdentifier: "qa-device-udid",
            runID: runID,
            zoneName: fixedZoneName,
            taskOwnershipMarker: taskOwnershipMarker,
            recordName: name,
            recordType: recordType,
            createdAt: now,
            expiresAt: expiresAt ?? receiptExpiry
        )
    }

    private func fetchedRecord(
        name: String,
        type: String = "LJEventEnvelopeV1",
        owner: String? = nil,
        zone: String? = nil
    ) -> CloudKitDevelopmentAuditFetchedRecordOwnership {
        CloudKitDevelopmentAuditFetchedRecordOwnership(
            zoneName: zone ?? fixedZoneName,
            recordName: name,
            recordType: type,
            syntheticOwnerMarker: owner ?? taskOwnershipMarker
        )
    }

    private func captureError<T>(
        _ operation: () async throws -> T
    ) async -> CloudKitDevelopmentAuditZoneCoordinatorError? {
        do {
            _ = try await operation()
            return nil
        } catch let error as CloudKitDevelopmentAuditZoneCoordinatorError {
            return error
        } catch {
            XCTFail("unexpected error type: \(String(describing: type(of: error)))")
            return nil
        }
    }
}

private final class CommandLog: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [String] = []

    func append(_ command: String) {
        lock.lock()
        commands.append(command)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return commands
    }
}

private final class FactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let service: any CloudKitDevelopmentAuditZoneService
    private let log: CommandLog
    private var calls = 0

    init(
        service: any CloudKitDevelopmentAuditZoneService,
        log: CommandLog
    ) {
        self.service = service
        self.log = log
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func make(
        _: CloudKitDevelopmentAuditAuthorization
    ) throws -> any CloudKitDevelopmentAuditZoneService {
        lock.lock()
        calls += 1
        lock.unlock()
        log.append("factory.make-service")
        return service
    }
}

private actor FakeReceiptStore: CloudKitDevelopmentAuditReceiptStore {
    private var zoneReceipts: [CloudKitDevelopmentAuditZoneOwnershipReceipt]
    private var recordReceipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
    private var dropPersistedZoneReceipt = false
    private var markedZoneDeletions = 0
    private var markedRecordDeletions = 0
    private let log: CommandLog

    init(
        zoneReceipts: [CloudKitDevelopmentAuditZoneOwnershipReceipt] = [],
        recordReceipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt] = [],
        log: CommandLog
    ) {
        self.zoneReceipts = zoneReceipts
        self.recordReceipts = recordReceipts
        self.log = log
    }

    func setDropPersistedZoneReceipt(_ value: Bool) {
        dropPersistedZoneReceipt = value
    }

    func zoneOwnershipReceipts(
        zoneName _: String
    ) async throws -> [CloudKitDevelopmentAuditZoneOwnershipReceipt] {
        log.append("store.load-zone")
        return zoneReceipts
    }

    func persistZoneOwnershipReceipt(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt
    ) async throws {
        log.append("store.persist-zone")
        if !dropPersistedZoneReceipt {
            zoneReceipts.append(receipt)
        }
    }

    func markZoneDeletionConfirmed(
        _: CloudKitDevelopmentAuditZoneOwnershipReceipt
    ) async throws {
        log.append("store.mark-zone-deleted")
        markedZoneDeletions += 1
    }

    func recordOwnershipReceipts(
        zoneName _: String,
        recordNames _: [String]
    ) async throws -> [CloudKitDevelopmentAuditRecordOwnershipReceipt] {
        log.append("store.load-records")
        return recordReceipts
    }

    func markRecordDeletionsConfirmed(
        _ receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
    ) async throws {
        let names = receipts.map(\.recordName).sorted().joined(separator: ",")
        log.append("store.mark-records-deleted:\(names)")
        markedRecordDeletions += receipts.count
    }

    func zoneReceiptsSnapshot() -> [CloudKitDevelopmentAuditZoneOwnershipReceipt] {
        zoneReceipts
    }

    func markedZoneDeletionCount() -> Int { markedZoneDeletions }
    func markedRecordDeletionCount() -> Int { markedRecordDeletions }
}

private actor FakeZoneService: CloudKitDevelopmentAuditZoneService {
    private var createdZoneEvidence: CloudKitDevelopmentAuditCreatedZoneEvidence?
    private var zoneObservations: [CloudKitDevelopmentAuditZoneObservation] = []
    private var recordObservationBatches: [[CloudKitDevelopmentAuditRecordObservation]] = []
    private var deletionOutcome: CloudKitDevelopmentAuditRecordDeletionOutcome?
    private var deleteZoneFailure: Error?
    private let log: CommandLog

    init(log: CommandLog) {
        self.log = log
    }

    func setCreatedZoneEvidence(
        _ evidence: CloudKitDevelopmentAuditCreatedZoneEvidence
    ) {
        createdZoneEvidence = evidence
    }

    func setZoneObservations(
        _ observations: [CloudKitDevelopmentAuditZoneObservation]
    ) {
        zoneObservations = observations
    }

    func setRecordObservationBatches(
        _ batches: [[CloudKitDevelopmentAuditRecordObservation]]
    ) {
        recordObservationBatches = batches
    }

    func setDeletionOutcome(
        _ outcome: CloudKitDevelopmentAuditRecordDeletionOutcome
    ) {
        deletionOutcome = outcome
    }

    func setDeleteZoneFailure(_ error: Error) {
        deleteZoneFailure = error
    }

    func createZone(
        named _: String
    ) async throws -> CloudKitDevelopmentAuditCreatedZoneEvidence {
        log.append("service.create-zone")
        guard let createdZoneEvidence else { throw RawFakeError("missing") }
        return createdZoneEvidence
    }

    func fetchZone(
        named _: String
    ) async throws -> CloudKitDevelopmentAuditZoneObservation {
        log.append("service.fetch-zone")
        guard !zoneObservations.isEmpty else { throw RawFakeError("missing") }
        return zoneObservations.removeFirst()
    }

    func deleteZone(named _: String) async throws {
        log.append("service.delete-zone")
        if let deleteZoneFailure { throw deleteZoneFailure }
    }

    func fetchRecords(
        named recordNames: [String],
        inZone _: String
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation] {
        log.append(
            "service.fetch-records:\(recordNames.joined(separator: ","))"
        )
        guard !recordObservationBatches.isEmpty else {
            throw RawFakeError("missing")
        }
        return recordObservationBatches.removeFirst()
    }

    func deleteRecords(
        named recordNames: [String],
        inZone _: String
    ) async throws -> CloudKitDevelopmentAuditRecordDeletionOutcome {
        log.append(
            "service.delete-records:\(recordNames.joined(separator: ","))"
        )
        guard let deletionOutcome else { throw RawFakeError("missing") }
        return deletionOutcome
    }
}

private struct RawFakeError: Error {
    let raw: String

    init(_ raw: String) {
        self.raw = raw
    }
}
