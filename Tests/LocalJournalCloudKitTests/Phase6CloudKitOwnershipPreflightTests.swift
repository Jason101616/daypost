import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitOwnershipPreflightTests: XCTestCase {
    private let containerIdentifier = "iCloud.com.example.daypost"
    private let runID = UUID(
        uuidString: "61000000-0000-4000-8000-000000000001"
    )!

    func testExactDevelopmentPrivatePerRunScopeAllowsExactOwnedZoneDeletion() throws {
        let preflight = makePreflight(zoneName: perRunZoneName)
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(preflight)
        let cleanup = CloudKitDevelopmentCleanupGuard(
            authorization: authorization
        )

        XCTAssertNoThrow(
            try cleanup.validate(
                .deleteWholeZone(
                    zoneName: perRunZoneName,
                    taskOwnershipMarker: taskOwnershipMarker
                )
            )
        )
    }

    func testContainerMustMatchExplicitAuthorizationExactly() throws {
        var wrongContainer = makePreflight(zoneName: perRunZoneName)
        wrongContainer.containerIdentifier =
            "iCloud.com.example.DAYPOST"

        assertRejected(wrongContainer, as: .containerMismatch)
    }

    func testTaskOwnershipMarkerMustMatchExplicitAuthorizationExactly() throws {
        var wrongOwnership = makePreflight(zoneName: perRunZoneName)
        wrongOwnership.taskOwnershipMarker =
            "localjournal.task-owned.foreign-run"

        assertRejected(wrongOwnership, as: .taskOwnershipMismatch)
    }

    func testRealServiceOptInIsRequired() throws {
        var missingOptIn = makePreflight(zoneName: perRunZoneName)
        missingOptIn.allowRealDevelopmentAudit = false

        assertRejected(missingOptIn, as: .realServiceOptInRequired)
    }

    func testProductionAndNonPrivateDatabaseAreRejected() throws {
        var production = makePreflight(zoneName: perRunZoneName)
        production.environment = .production
        assertRejected(production, as: .developmentEnvironmentRequired)

        for scope: CloudKitAuditDatabaseScope in [
            .publicDatabase,
            .sharedDatabase,
        ] {
            var nonPrivate = makePreflight(zoneName: perRunZoneName)
            nonPrivate.databaseScope = scope
            assertRejected(nonPrivate, as: .privateDatabaseRequired)
        }
    }

    func testMissingAccountTeamDeviceRunAndOwnershipIdentityAreRejected() throws {
        var missingAccount = makePreflight(zoneName: perRunZoneName)
        missingAccount.accountAlias = nil
        assertRejected(missingAccount, as: .missingAccountAlias)

        var missingTeam = makePreflight(zoneName: perRunZoneName)
        missingTeam.teamIdentifier = nil
        assertRejected(missingTeam, as: .missingTeamIdentifier)

        var missingDevice = makePreflight(zoneName: perRunZoneName)
        missingDevice.deviceIdentifier = nil
        assertRejected(missingDevice, as: .missingDeviceIdentifier)

        var missingRun = makePreflight(zoneName: perRunZoneName)
        missingRun.runID = nil
        assertRejected(missingRun, as: .missingRunID)

        var missingOwnership = makePreflight(zoneName: perRunZoneName)
        missingOwnership.taskOwnershipMarker = nil
        assertRejected(missingOwnership, as: .missingTaskOwnershipMarker)
    }

    func testPerRunZoneMustContainTheExactAuthorizedRunUUID() throws {
        var wrongRunZone = makePreflight(
            zoneName: "LocalJournalAuditV1-62000000-0000-4000-8000-000000000002"
        )
        assertRejected(wrongRunZone, as: .zoneDoesNotMatchRun)

        wrongRunZone.zoneName = "LocalJournalAuditV1"
        assertRejected(wrongRunZone, as: .ambiguousZoneOwnership)

        wrongRunZone.zoneName = "UnownedZone"
        assertRejected(wrongRunZone, as: .ambiguousZoneOwnership)
    }

    func testPerRunWholeZoneDeletionRejectsWrongZoneOrOwnerMarker() throws {
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(
            makePreflight(zoneName: perRunZoneName)
        )
        let cleanup = CloudKitDevelopmentCleanupGuard(
            authorization: authorization
        )

        assertCleanupRejected(
            cleanup,
            action: .deleteWholeZone(
                zoneName: "LocalJournalAuditV1-62000000-0000-4000-8000-000000000002",
                taskOwnershipMarker: taskOwnershipMarker
            ),
            as: .cleanupScopeMismatch
        )
        assertCleanupRejected(
            cleanup,
            action: .deleteWholeZone(
                zoneName: perRunZoneName,
                taskOwnershipMarker: "localjournal.task-owned.wrong-run"
            ),
            as: .cleanupScopeMismatch
        )
    }

    func testFixedManagedZoneNeverAllowsWholeZoneDeletion() throws {
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(
            makePreflight(zoneName: "LocalJournalManagedV1")
        )
        let cleanup = CloudKitDevelopmentCleanupGuard(
            authorization: authorization
        )

        assertCleanupRejected(
            cleanup,
            action: .deleteWholeZone(
                zoneName: "LocalJournalManagedV1",
                taskOwnershipMarker: taskOwnershipMarker
            ),
            as: .wholeZoneDeletionForbidden
        )
    }

    func testFixedManagedZoneDeletesOnlyExactRunOwnedRecords() throws {
        let authorization = try CloudKitDevelopmentAuditGuard.authorize(
            makePreflight(zoneName: "LocalJournalManagedV1")
        )
        let cleanup = CloudKitDevelopmentCleanupGuard(
            authorization: authorization
        )

        XCTAssertNoThrow(
            try cleanup.validate(
                .deleteRecords(
                    zoneName: "LocalJournalManagedV1",
                    recordOwnershipMarkers: [
                        taskOwnershipMarker,
                        taskOwnershipMarker,
                    ]
                )
            )
        )

        assertCleanupRejected(
            cleanup,
            action: .deleteRecords(
                zoneName: "LocalJournalManagedV1",
                recordOwnershipMarkers: [
                    taskOwnershipMarker,
                    "localjournal.task-owned.foreign-run",
                ]
            ),
            as: .recordOwnershipMismatch
        )
        assertCleanupRejected(
            cleanup,
            action: .deleteRecords(
                zoneName: perRunZoneName,
                recordOwnershipMarkers: [taskOwnershipMarker]
            ),
            as: .cleanupScopeMismatch
        )
    }

    private var perRunZoneName: String {
        "LocalJournalAuditV1-\(runID.uuidString)"
    }

    private var taskOwnershipMarker: String {
        "localjournal.task-owned.\(runID.uuidString)"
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

    private func assertRejected(
        _ preflight: CloudKitDevelopmentAuditPreflight,
        as expected: CloudKitDevelopmentAuditGuardError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try CloudKitDevelopmentAuditGuard.authorize(preflight),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditGuardError,
                expected,
                file: file,
                line: line
            )
        }
    }

    private func assertCleanupRejected(
        _ cleanup: CloudKitDevelopmentCleanupGuard,
        action: CloudKitDevelopmentCleanupAction,
        as expected: CloudKitDevelopmentAuditGuardError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try cleanup.validate(action),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditGuardError,
                expected,
                file: file,
                line: line
            )
        }
    }
}
