import CloudKit
import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitDevelopmentAuditSDKZoneServiceTests: XCTestCase {
    private let containerIdentifier =
        CloudKitDevelopmentAuditZoneCoordinator.expectedContainerIdentifier
    private let runID = UUID(
        uuidString: "69000000-0000-4000-8000-000000000009"
    )!

    func testFactoryReauthorizesBeforeConstructingBackend() throws {
        let valid = try makeAuthorization()
        let backend = OfflineBackend(authorization: valid)
        let probe = BackendFactoryProbe(backend: backend)
        let factory = CloudKitDevelopmentAuditSDKZoneService.factory(
            makeBackend: probe.make
        )

        _ = try factory(valid)
        XCTAssertEqual(probe.callCount, 1)

        let forged = CloudKitDevelopmentAuditAuthorization(
            containerIdentifier: "iCloud.invalid",
            accountAlias: valid.accountAlias,
            teamIdentifier: valid.teamIdentifier,
            deviceIdentifier: valid.deviceIdentifier,
            runID: valid.runID,
            zoneName: valid.zoneName,
            taskOwnershipMarker: valid.taskOwnershipMarker,
            isPerRunZone: true
        )

        XCTAssertThrowsError(try factory(forged))
        XCTAssertEqual(
            probe.callCount,
            1,
            "rejected authorization must not construct CKContainer/backend"
        )
    }

    func testProductionBridgeIsPrivateExactIDOnlyAndConstructsAfterGuard()
        throws
    {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let shippingSourceURL = repository
            .appendingPathComponent("Sources")
            .appendingPathComponent("LocalJournalCloudKit")
            .appendingPathComponent(
                "CloudKitDevelopmentAuditSDKZoneService.swift"
            )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: shippingSourceURL.path)
        )
        let source = try String(
            contentsOf: repository
                .appendingPathComponent("Sources")
                .appendingPathComponent("LocalJournalCloudKitInternalSupport")
                .appendingPathComponent(
                    "CloudKitDevelopmentAuditSDKZoneService.swift"
                ),
            encoding: .utf8
        )

        let authorizationIndex = try XCTUnwrap(
            source.range(of: "let guarded = try reauthorizeExactly(supplied)")
        ).lowerBound
        let backendIndex = try XCTUnwrap(
            source.range(of: "let backend = try makeBackend(guarded)")
        ).lowerBound
        XCTAssertLessThan(authorizationIndex, backendIndex)
        XCTAssertTrue(source.contains("CKContainer("))
        XCTAssertTrue(source.contains("container.privateCloudDatabase"))
        XCTAssertTrue(source.contains("database.records(for: recordIDs)"))
        XCTAssertFalse(source.contains("CKQuery"))
        XCTAssertFalse(source.contains("records(matching:"))
        XCTAssertFalse(source.contains("publicCloudDatabase"))
        XCTAssertFalse(source.contains("sharedCloudDatabase"))
    }

    func testCreateTemporaryZoneSavesOpaqueMarkerAndRefetchesBeforeEvidence()
        async throws
    {
        let authorization = try makeAuthorization()
        let backend = OfflineBackend(authorization: authorization)
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        let evidence = try await service.createZone(
            named: authorization.zoneName
        )

        let markerName = CloudKitDevelopmentAuditSDKZoneService
            .markerRecordName(for: authorization)
        XCTAssertEqual(evidence.zoneName, authorization.zoneName)
        XCTAssertEqual(evidence.serverCreationIdentifier, markerName)
        XCTAssertFalse(markerName.contains(authorization.zoneName))
        XCTAssertFalse(markerName.contains(authorization.runID.uuidString))
        XCTAssertFalse(markerName.contains(authorization.taskOwnershipMarker))
        let calls = await backend.callsSnapshot()
        XCTAssertEqual(
            calls,
            [
                .saveZone(authorization.zoneName),
                .saveRecord(
                    markerName,
                    CloudKitDevelopmentAuditSDKZoneService.markerRecordType,
                    authorization.taskOwnershipMarker
                ),
                .fetchRecords([markerName]),
            ]
        )
    }

    func testTemporaryMarkerRecordIdentityIsStableAcrossExactRunDevices()
        throws
    {
        let macAuthorization = try makeAuthorization(
            deviceIdentifier: "physical-mac-a"
        )
        let iPhoneAuthorization = try makeAuthorization(
            deviceIdentifier: "physical-iphone-a"
        )

        XCTAssertNotEqual(
            macAuthorization.deviceIdentifier,
            iPhoneAuthorization.deviceIdentifier
        )
        XCTAssertEqual(macAuthorization.runID, iPhoneAuthorization.runID)
        XCTAssertEqual(
            CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                for: macAuthorization
            ),
            CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                for: iPhoneAuthorization
            ),
            "device identity is local attester/receipt evidence, not server record identity"
        )
    }

    func testCreateTemporaryZoneFailsClosedForUnconfirmedMarkerEvidence()
        async throws
    {
        for plan in OfflineBackend.RecordFetchPlan.invalidMarkerPlans {
            let authorization = try makeAuthorization()
            let backend = OfflineBackend(
                authorization: authorization,
                recordFetchPlans: [plan]
            )
            let service = try makeService(
                authorization: authorization,
                backend: backend
            )

            await XCTAssertThrowsErrorAsync {
                _ = try await service.createZone(
                    named: authorization.zoneName
                )
            }
            let calls = await backend.callsSnapshot()
            XCTAssertEqual(
                Array(calls.suffix(3)),
                [
                    .fetchRecords([
                        CloudKitDevelopmentAuditSDKZoneService
                            .markerRecordName(for: authorization)
                    ]),
                    .deleteZone(authorization.zoneName),
                    .fetchZone(authorization.zoneName),
                ]
            )
        }
    }

    func testCreateMarkerSaveFailureAttemptsExactZoneDeleteAndAbsenceRefetch()
        async throws
    {
        let authorization = try makeAuthorization()
        let backend = OfflineBackend(
            authorization: authorization,
            zoneFetchPlans: [.absent],
            saveRecordPlan: .failed
        )
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        await XCTAssertThrowsErrorAsync {
            _ = try await service.createZone(named: authorization.zoneName)
        }

        let calls = await backend.callsSnapshot()
        XCTAssertEqual(
            calls,
            [
                .saveZone(authorization.zoneName),
                .saveRecord(
                    CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                        for: authorization
                    ),
                    CloudKitDevelopmentAuditSDKZoneService.markerRecordType,
                    authorization.taskOwnershipMarker
                ),
                .deleteZone(authorization.zoneName),
                .fetchZone(authorization.zoneName),
            ]
        )
    }

    func testFetchZoneRequiresExactZoneAndRefetchedOwnershipMarker()
        async throws
    {
        let authorization = try makeAuthorization()
        let backend = OfflineBackend(
            authorization: authorization,
            zoneFetchPlans: [.exact, .absent]
        )
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        let present = try await service.fetchZone(
            named: authorization.zoneName
        )
        XCTAssertEqual(
            present,
            .present(
                zoneName: authorization.zoneName,
                serverCreationIdentifier:
                    CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                        for: authorization
                    )
            )
        )
        let absent = try await service.fetchZone(
            named: authorization.zoneName
        )
        XCTAssertEqual(absent, .absent(zoneName: authorization.zoneName))

        let calls = await backend.callsSnapshot()
        XCTAssertEqual(
            calls,
            [
                .fetchZone(authorization.zoneName),
                .fetchRecords([
                    CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                        for: authorization
                    )
                ]),
                .fetchZone(authorization.zoneName),
            ]
        )
    }

    func testDeleteZoneFetchesOwnershipDeletesExactZoneAndRefetchesAbsence()
        async throws
    {
        let authorization = try makeAuthorization()
        let backend = OfflineBackend(
            authorization: authorization,
            zoneFetchPlans: [.exact, .absent]
        )
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        try await service.deleteZone(named: authorization.zoneName)

        let markerName = CloudKitDevelopmentAuditSDKZoneService
            .markerRecordName(for: authorization)
        let calls = await backend.callsSnapshot()
        XCTAssertEqual(
            calls,
            [
                .fetchZone(authorization.zoneName),
                .fetchRecords([markerName]),
                .deleteZone(authorization.zoneName),
                .fetchZone(authorization.zoneName),
            ]
        )
    }

    func testDeleteZoneFailsWhenPostDeleteRefetchStillFindsZone()
        async throws
    {
        let authorization = try makeAuthorization()
        let backend = OfflineBackend(
            authorization: authorization,
            zoneFetchPlans: [.exact, .exact]
        )
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        await XCTAssertThrowsErrorAsync {
            try await service.deleteZone(named: authorization.zoneName)
        }
    }

    func testEveryOperationRejectsForeignZoneBeforeBackendCall() async throws {
        let authorization = try makeAuthorization()
        let backend = OfflineBackend(authorization: authorization)
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )
        let foreign = "LocalJournalAuditV1-foreign"

        await XCTAssertThrowsErrorAsync {
            _ = try await service.createZone(named: foreign)
        }
        await XCTAssertThrowsErrorAsync {
            _ = try await service.fetchZone(named: foreign)
        }
        await XCTAssertThrowsErrorAsync {
            try await service.deleteZone(named: foreign)
        }
        await XCTAssertThrowsErrorAsync {
            _ = try await service.fetchRecords(
                named: ["record-a"],
                inZone: foreign
            )
        }
        await XCTAssertThrowsErrorAsync {
            _ = try await service.deleteRecords(
                named: ["record-a"],
                inZone: foreign
            )
        }

        let calls = await backend.callsSnapshot()
        XCTAssertEqual(calls, [])
    }

    func testFixedLaneFetchesOnlyExplicitIDsAndDecodesOwnership()
        async throws
    {
        let authorization = try makeAuthorization(fixedZone: true)
        let backend = OfflineBackend(authorization: authorization)
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        let observations = try await service.fetchRecords(
            named: ["record-b", "record-a"],
            inZone: authorization.zoneName
        )

        XCTAssertEqual(
            observations,
            [
                .present(.init(
                    zoneName: authorization.zoneName,
                    recordName: "record-b",
                    recordType: "LJEntryV1",
                    syntheticOwnerMarker: authorization.taskOwnershipMarker
                )),
                .present(.init(
                    zoneName: authorization.zoneName,
                    recordName: "record-a",
                    recordType: "LJEntryV1",
                    syntheticOwnerMarker: authorization.taskOwnershipMarker
                )),
            ]
        )
        let calls = await backend.callsSnapshot()
        XCTAssertEqual(
            calls,
            [.fetchRecords(["record-b", "record-a"])]
        )
    }

    func testFixedAuditOwnedSaveInjectsOwnerAndRequiresExactServerRefetch()
        async throws
    {
        let authorization = try makeAuthorization(fixedZone: true)
        let backend = OfflineBackend(authorization: authorization)
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )
        let record = makeRecord(
            authorization: authorization,
            name: "run-owned-record-a",
            type: "LJEntryV1"
        )

        let evidence = try await service.saveRunOwnedFixedRecord(
            record,
            inZone: authorization.zoneName
        )

        XCTAssertEqual(
            evidence,
            .present(.init(
                zoneName: authorization.zoneName,
                recordName: "run-owned-record-a",
                recordType: "LJEntryV1",
                syntheticOwnerMarker: authorization.taskOwnershipMarker
            ))
        )
        XCTAssertEqual(
            record[
                CloudKitDevelopmentAuditSDKZoneService.ownerMarkerFieldName
            ] as? String,
            authorization.taskOwnershipMarker
        )
        let calls = await backend.callsSnapshot()
        XCTAssertEqual(
            calls,
            [
                .saveRecord(
                    "run-owned-record-a",
                    "LJEntryV1",
                    authorization.taskOwnershipMarker
                ),
                .fetchRecords(["run-owned-record-a"]),
            ]
        )
    }

    func testFixedAuditOwnedSaveRejectsNamespaceAndUnscopedRecordsBeforeBackend()
        async throws
    {
        let fixedAuthorization = try makeAuthorization(fixedZone: true)
        let backend = OfflineBackend(authorization: fixedAuthorization)
        let service = try makeService(
            authorization: fixedAuthorization,
            backend: backend
        )
        let namespaceType = makeRecord(
            authorization: fixedAuthorization,
            name: "run-owned-namespace-type",
            type: "LJNamespaceV1"
        )
        let namespaceName = makeRecord(
            authorization: fixedAuthorization,
            name: CloudKitDevelopmentAuditZoneCoordinator
                .fixedNamespaceRecordName,
            type: "LJEntryV1"
        )
        let foreignZoneID = CKRecordZone.ID(
            zoneName: "foreign-zone",
            ownerName: CKCurrentUserDefaultName
        )
        let foreignZoneRecord = CKRecord(
            recordType: "LJEntryV1",
            recordID: .init(
                recordName: "run-owned-foreign-zone",
                zoneID: foreignZoneID
            )
        )

        for record in [namespaceType, namespaceName, foreignZoneRecord] {
            await XCTAssertThrowsErrorAsync {
                _ = try await service.saveRunOwnedFixedRecord(
                    record,
                    inZone: fixedAuthorization.zoneName
                )
            }
        }

        let temporaryAuthorization = try makeAuthorization()
        let temporaryBackend = OfflineBackend(
            authorization: temporaryAuthorization
        )
        let temporaryService = try makeService(
            authorization: temporaryAuthorization,
            backend: temporaryBackend
        )
        let temporaryRecord = makeRecord(
            authorization: temporaryAuthorization,
            name: "temporary-zone-record",
            type: "LJEntryV1"
        )
        await XCTAssertThrowsErrorAsync {
            _ = try await temporaryService.saveRunOwnedFixedRecord(
                temporaryRecord,
                inZone: temporaryAuthorization.zoneName
            )
        }

        let fixedCalls = await backend.callsSnapshot()
        let temporaryCalls = await temporaryBackend.callsSnapshot()
        XCTAssertEqual(fixedCalls, [])
        XCTAssertEqual(temporaryCalls, [])
    }

    func testFixedAuditOwnedSaveRejectsMismatchedSaveAndRefetchEvidence()
        async throws
    {
        for savePlan in OfflineBackend.SaveRecordPlan.invalidEvidencePlans {
            let authorization = try makeAuthorization(fixedZone: true)
            let backend = OfflineBackend(
                authorization: authorization,
                saveRecordPlan: savePlan
            )
            let service = try makeService(
                authorization: authorization,
                backend: backend
            )
            let record = makeRecord(
                authorization: authorization,
                name: "run-owned-save-mismatch",
                type: "LJEntryV1"
            )

            await XCTAssertThrowsErrorAsync {
                _ = try await service.saveRunOwnedFixedRecord(
                    record,
                    inZone: authorization.zoneName
                )
            }
            let calls = await backend.callsSnapshot()
            XCTAssertEqual(calls.count, 1)
        }

        for fetchPlan in OfflineBackend.RecordFetchPlan
            .invalidFixedSaveRefetchPlans {
            let authorization = try makeAuthorization(fixedZone: true)
            let backend = OfflineBackend(
                authorization: authorization,
                recordFetchPlans: [fetchPlan]
            )
            let service = try makeService(
                authorization: authorization,
                backend: backend
            )
            let record = makeRecord(
                authorization: authorization,
                name: "run-owned-refetch-mismatch",
                type: "LJEntryV1"
            )

            await XCTAssertThrowsErrorAsync {
                _ = try await service.saveRunOwnedFixedRecord(
                    record,
                    inZone: authorization.zoneName
                )
            }
            let calls = await backend.callsSnapshot()
            XCTAssertEqual(calls.count, 2)
        }
    }

    func testFixedFetchFailsClosedForPartialUnknownForeignAndInvalidOwner()
        async throws
    {
        for plan in OfflineBackend.RecordFetchPlan.invalidGeneralPlans {
            let authorization = try makeAuthorization(fixedZone: true)
            let backend = OfflineBackend(
                authorization: authorization,
                recordFetchPlans: [plan]
            )
            let service = try makeService(
                authorization: authorization,
                backend: backend
            )

            await XCTAssertThrowsErrorAsync {
                _ = try await service.fetchRecords(
                    named: ["record-a"],
                    inZone: authorization.zoneName
                )
            }
        }
    }

    func testFixedDeletePreservesNamespaceAndConfirmsExactIDsByRefetch()
        async throws
    {
        let authorization = try makeAuthorization(fixedZone: true)
        let namespaceBackend = OfflineBackend(authorization: authorization)
        let namespaceService = try makeService(
            authorization: authorization,
            backend: namespaceBackend
        )
        await XCTAssertThrowsErrorAsync {
            _ = try await namespaceService.deleteRecords(
                named: [
                    CloudKitDevelopmentAuditZoneCoordinator
                        .fixedNamespaceRecordName
                ],
                inZone: authorization.zoneName
            )
        }
        let namespaceCalls = await namespaceBackend.callsSnapshot()
        XCTAssertEqual(namespaceCalls, [])

        let backend = OfflineBackend(
            authorization: authorization,
            recordFetchPlans: [.allFound, .allMissing]
        )
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )
        let outcome = try await service.deleteRecords(
            named: ["record-b", "record-a"],
            inZone: authorization.zoneName
        )

        XCTAssertEqual(outcome.requestedRecordNames, ["record-b", "record-a"])
        XCTAssertEqual(outcome.deletedRecordNames, ["record-b", "record-a"])
        XCTAssertEqual(outcome.failedRecordNames, [])
        XCTAssertEqual(outcome.unknownRecordNames, [])
        let calls = await backend.callsSnapshot()
        XCTAssertEqual(
            calls,
            [
                .fetchRecords(["record-b", "record-a"]),
                .deleteRecords(["record-b", "record-a"]),
                .fetchRecords(["record-b", "record-a"]),
            ]
        )
    }

    func testFixedDeleteRefusesShippingRecordWithoutAuditOwnerMarker()
        async throws
    {
        let authorization = try makeAuthorization(fixedZone: true)
        let backend = OfflineBackend(
            authorization: authorization,
            recordFetchPlans: [.missingOwner]
        )
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        await XCTAssertThrowsErrorAsync {
            _ = try await service.deleteRecords(
                named: ["shipping-codec-record"],
                inZone: authorization.zoneName
            )
        }

        let calls = await backend.callsSnapshot()
        XCTAssertEqual(calls, [.fetchRecords(["shipping-codec-record"])])
        XCTAssertFalse(calls.contains(.deleteRecords([
            "shipping-codec-record"
        ])))
    }

    func testDeletePartialFailureAndUnknownNeverBecomeConfirmedDeleted()
        async throws
    {
        let authorization = try makeAuthorization(fixedZone: true)
        let backend = OfflineBackend(
            authorization: authorization,
            recordFetchPlans: [.allFound, .allMissing],
            deletePlan: .mixed
        )
        let service = try makeService(
            authorization: authorization,
            backend: backend
        )

        let outcome = try await service.deleteRecords(
            named: ["record-a", "record-b", "record-c"],
            inZone: authorization.zoneName
        )

        XCTAssertEqual(outcome.deletedRecordNames, ["record-a"])
        XCTAssertEqual(outcome.failedRecordNames, ["record-b"])
        XCTAssertEqual(outcome.unknownRecordNames, ["record-c"])
    }

    func testSDKServiceDescriptionsDoNotExposeScopeOrOwnershipContent()
        throws
    {
        let authorization = try makeAuthorization()
        let zoneID = CKRecordZone.ID(
            zoneName: authorization.zoneName,
            ownerName: CKCurrentUserDefaultName
        )
        let recordID = CKRecord.ID(
            recordName: "sensitive-record-name",
            zoneID: zoneID
        )
        let record = CKRecord(recordType: "SensitiveType", recordID: recordID)
        let values = [
            String(describing: CloudKitDevelopmentAuditSDKZoneServiceError
                .authorizationRejected),
            String(describing: CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence),
            String(describing: CloudKitDevelopmentAuditSDKZoneServiceError
                .operationFailed),
            String(describing: CloudKitDevelopmentAuditSDKRecordFetchState
                .found(record)),
            String(describing: CloudKitDevelopmentAuditSDKRecordFetchItem(
                recordID: recordID,
                state: .found(record)
            )),
            String(describing: CloudKitDevelopmentAuditSDKRecordDeletionItem(
                recordID: recordID,
                state: .failed
            )),
        ]

        for value in values {
            XCTAssertFalse(value.contains(authorization.zoneName))
            XCTAssertFalse(value.contains(authorization.taskOwnershipMarker))
            XCTAssertFalse(value.contains(authorization.accountAlias))
            XCTAssertFalse(value.contains(authorization.deviceIdentifier))
            XCTAssertFalse(value.contains("sensitive-record-name"))
            XCTAssertFalse(value.contains("SensitiveType"))
        }
    }

    private func makeAuthorization(
        fixedZone: Bool = false,
        deviceIdentifier: String = "physical-device-a"
    ) throws -> CloudKitDevelopmentAuditAuthorization {
        let zoneName = fixedZone
            ? CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName
            : "LocalJournalAuditV1-\(runID.uuidString)"
        return try CloudKitDevelopmentAuditGuard.authorize(
            .init(
                allowRealDevelopmentAudit: true,
                authorizedContainerIdentifier: containerIdentifier,
                containerIdentifier: containerIdentifier,
                authorizedTaskOwnershipMarker:
                    "localjournal.task-owned.\(runID.uuidString)",
                environment: .development,
                databaseScope: .privateDatabase,
                accountAlias: "qa-account-a",
                teamIdentifier: "LOCALJOURNALTEAM",
                deviceIdentifier: deviceIdentifier,
                runID: runID,
                zoneName: zoneName,
                taskOwnershipMarker:
                    "localjournal.task-owned.\(runID.uuidString)"
            )
        )
    }

    private func makeService(
        authorization: CloudKitDevelopmentAuditAuthorization,
        backend: OfflineBackend
    ) throws -> CloudKitDevelopmentAuditSDKZoneService {
        let service = try CloudKitDevelopmentAuditSDKZoneService.factory {
            _ in backend
        }(
            authorization
        )
        return try XCTUnwrap(
            service as? CloudKitDevelopmentAuditSDKZoneService
        )
    }

    private func makeRecord(
        authorization: CloudKitDevelopmentAuditAuthorization,
        name: String,
        type: String
    ) -> CKRecord {
        CKRecord(
            recordType: type,
            recordID: .init(
                recordName: name,
                zoneID: .init(
                    zoneName: authorization.zoneName,
                    ownerName: CKCurrentUserDefaultName
                )
            )
        )
    }
}

private enum OfflineBackendFailure: Error {
    case failed
}

private actor OfflineBackend: CloudKitDevelopmentAuditSDKZoneBackend {
    enum Call: Equatable {
        case saveZone(String)
        case fetchZone(String)
        case deleteZone(String)
        case saveRecord(String, String, String)
        case fetchRecords([String])
        case deleteRecords([String])
    }

    enum ZoneFetchPlan: Sendable {
        case exact
        case absent
        case wrong
    }

    enum RecordFetchPlan: Equatable, Sendable {
        case allFound
        case allMissing
        case allFailed
        case omitted
        case foreign
        case duplicate
        case wrongMarkerType
        case wrongRecordType
        case wrongOwner
        case missingOwner

        static let invalidMarkerPlans: [Self] = [
            .allMissing, .allFailed, .omitted, .foreign, .duplicate,
            .wrongMarkerType, .wrongOwner, .missingOwner,
        ]
        static let invalidGeneralPlans: [Self] = [
            .allFailed, .omitted, .foreign, .duplicate, .wrongOwner,
            .missingOwner,
        ]
        static let invalidFixedSaveRefetchPlans: [Self] = [
            .allMissing, .allFailed, .omitted, .foreign, .duplicate,
            .wrongRecordType, .wrongOwner, .missingOwner,
        ]
    }

    enum SaveRecordPlan: Equatable, Sendable {
        case exact
        case failed
        case wrongID
        case wrongType
        case wrongOwner

        static let invalidEvidencePlans: [Self] = [
            .wrongID, .wrongType, .wrongOwner,
        ]
    }

    enum DeletePlan: Sendable {
        case allDeleted
        case mixed
    }

    private let authorization: CloudKitDevelopmentAuditAuthorization
    private var calls: [Call] = []
    private var zoneFetchPlans: [ZoneFetchPlan]
    private var recordFetchPlans: [RecordFetchPlan]
    private let saveRecordPlan: SaveRecordPlan
    private let deletePlan: DeletePlan

    init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        zoneFetchPlans: [ZoneFetchPlan] = [],
        recordFetchPlans: [RecordFetchPlan] = [],
        saveRecordPlan: SaveRecordPlan = .exact,
        deletePlan: DeletePlan = .allDeleted
    ) {
        self.authorization = authorization
        self.zoneFetchPlans = zoneFetchPlans
        self.recordFetchPlans = recordFetchPlans
        self.saveRecordPlan = saveRecordPlan
        self.deletePlan = deletePlan
    }

    func saveZone(_ zone: CKRecordZone) async throws -> CKRecordZone {
        calls.append(.saveZone(zone.zoneID.zoneName))
        return zone
    }

    func fetchZone(
        _ zoneID: CKRecordZone.ID
    ) async throws -> CKRecordZone? {
        calls.append(.fetchZone(zoneID.zoneName))
        let plan = zoneFetchPlans.isEmpty
            ? ZoneFetchPlan.exact
            : zoneFetchPlans.removeFirst()
        switch plan {
        case .exact:
            return CKRecordZone(zoneID: zoneID)
        case .absent:
            return nil
        case .wrong:
            return CKRecordZone(zoneName: "foreign-zone")
        }
    }

    func deleteZone(_ zoneID: CKRecordZone.ID) async throws {
        calls.append(.deleteZone(zoneID.zoneName))
    }

    func saveRecord(_ record: CKRecord) async throws -> CKRecord {
        calls.append(.saveRecord(
            record.recordID.recordName,
            record.recordType,
            record[
                CloudKitDevelopmentAuditSDKZoneService.ownerMarkerFieldName
            ] as? String ?? ""
        ))
        switch saveRecordPlan {
        case .exact:
            return record
        case .failed:
            throw OfflineBackendFailure.failed
        case .wrongID, .wrongType, .wrongOwner:
            let returnedID: CKRecord.ID
            if saveRecordPlan == .wrongID {
                returnedID = .init(
                    recordName: "foreign-record",
                    zoneID: record.recordID.zoneID
                )
            } else {
                returnedID = record.recordID
            }
            let returned = CKRecord(
                recordType: saveRecordPlan == .wrongType
                    ? "LJAssetManifestV1"
                    : record.recordType,
                recordID: returnedID
            )
            returned[
                CloudKitDevelopmentAuditSDKZoneService.ownerMarkerFieldName
            ] = (saveRecordPlan == .wrongOwner
                ? "wrong-owner"
                : authorization.taskOwnershipMarker) as CKRecordValue
            return returned
        }
    }

    func fetchRecords(
        _ recordIDs: [CKRecord.ID]
    ) async throws -> [CloudKitDevelopmentAuditSDKRecordFetchItem] {
        calls.append(.fetchRecords(recordIDs.map(\.recordName)))
        let plan = recordFetchPlans.isEmpty
            ? RecordFetchPlan.allFound
            : recordFetchPlans.removeFirst()
        switch plan {
        case .omitted:
            return []
        case .foreign:
            let foreign = CKRecord.ID(
                recordName: "foreign-record",
                zoneID: recordIDs[0].zoneID
            )
            return [fetchItem(for: foreign, plan: .allFound)]
        case .duplicate:
            let item = fetchItem(for: recordIDs[0], plan: .allFound)
            return [item, item]
        default:
            return recordIDs.map { fetchItem(for: $0, plan: plan) }
        }
    }

    func deleteRecords(
        _ recordIDs: [CKRecord.ID]
    ) async throws -> [CloudKitDevelopmentAuditSDKRecordDeletionItem] {
        calls.append(.deleteRecords(recordIDs.map(\.recordName)))
        switch deletePlan {
        case .allDeleted:
            return recordIDs.map {
                .init(recordID: $0, state: .deleted)
            }
        case .mixed:
            return [
                .init(recordID: recordIDs[0], state: .deleted),
                .init(recordID: recordIDs[1], state: .failed),
            ]
        }
    }

    func callsSnapshot() -> [Call] { calls }

    private func fetchItem(
        for recordID: CKRecord.ID,
        plan: RecordFetchPlan
    ) -> CloudKitDevelopmentAuditSDKRecordFetchItem {
        switch plan {
        case .allMissing:
            return .init(recordID: recordID, state: .missing)
        case .allFailed:
            return .init(recordID: recordID, state: .failed)
        default:
            let isMarker = recordID.recordName
                == CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                    for: authorization
                )
            let recordType: String
            if plan == .wrongMarkerType {
                recordType = "LJEntryV1"
            } else if plan == .wrongRecordType {
                recordType = "LJAssetManifestV1"
            } else {
                recordType = isMarker
                    ? CloudKitDevelopmentAuditSDKZoneService.markerRecordType
                    : "LJEntryV1"
            }
            let record = CKRecord(
                recordType: recordType,
                recordID: recordID
            )
            if plan != .missingOwner {
                record[
                    CloudKitDevelopmentAuditSDKZoneService
                        .ownerMarkerFieldName
                ] = (plan == .wrongOwner
                    ? "wrong-owner"
                    : authorization.taskOwnershipMarker) as CKRecordValue
            }
            if isMarker {
                record[
                    CloudKitDevelopmentAuditSDKZoneService
                        .markerVersionFieldName
                ] = NSNumber(value: 1)
            }
            return .init(recordID: recordID, state: .found(record))
        }
    }
}

private final class BackendFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let backend: OfflineBackend
    private var mutableCallCount = 0

    init(backend: OfflineBackend) {
        self.backend = backend
    }

    var callCount: Int {
        lock.withLock { mutableCallCount }
    }

    func make(
        _ authorization: CloudKitDevelopmentAuditAuthorization
    ) throws -> any CloudKitDevelopmentAuditSDKZoneBackend {
        lock.withLock { mutableCallCount += 1 }
        return backend
    }
}

private extension XCTestCase {
    func XCTAssertThrowsErrorAsync(
        _ expression: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await expression()
            XCTFail("Expected error", file: file, line: line)
        } catch {
            // Expected. Error descriptions are intentionally static/redacted.
        }
    }
}
