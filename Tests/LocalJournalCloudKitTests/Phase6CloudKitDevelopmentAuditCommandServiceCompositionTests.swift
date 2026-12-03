import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitDevelopmentAuditCommandServiceCompositionTests:
    XCTestCase
{
    private let runID = UUID(
        uuidString: "6A000000-0000-4000-8000-000000000006"
    )!
    private let manifestDigest = String(repeating: "a", count: 64)
    private let now = Date(timeIntervalSince1970: 2_100_000_000)

    func testTemporaryWorkflowUsesSeparateDeviceRootsAndExactCompletions()
        async throws
    {
        let fixture = try makeFixture(lane: .temporary)
        defer { fixture.remove() }

        let macLaunch = try await fixture.mac.perform(
            invocation: fixture.invocation(.macLaunch)
        )
        XCTAssertEqual(
            macLaunch,
            expectedCompletion(
                fixture.invocation(.macLaunch),
                confirmation: .temporaryZoneOwnershipMarkerRefetched,
                transition: .temporaryZoneOwnershipPersisted,
                cleanup: .required
            )
        )

        let iPhoneLaunch = try await fixture.iPhone.perform(
            invocation: fixture.invocation(.iPhoneLaunch)
        )
        XCTAssertEqual(
            iPhoneLaunch,
            expectedCompletion(
                fixture.invocation(.iPhoneLaunch),
                confirmation: .temporaryZoneOwnershipMarkerRefetched,
                transition: .temporaryZoneOwnershipObserved,
                cleanup: .required
            )
        )

        let cleanup = try await fixture.mac.perform(
            invocation: fixture.invocation(.cleanup)
        )
        XCTAssertEqual(
            cleanup,
            expectedCompletion(
                fixture.invocation(.cleanup),
                confirmation: .temporaryZoneAbsenceRefetched,
                transition: .temporaryZoneDeletionConfirmed,
                cleanup: .confirmed
            )
        )

        let postCleanup = try await fixture.iPhone.perform(
            invocation: fixture.invocation(.postCleanup)
        )
        XCTAssertEqual(
            postCleanup,
            expectedCompletion(
                fixture.invocation(.postCleanup),
                confirmation: .temporaryZoneAbsenceRefetched,
                transition: .temporaryZoneDeletionObserved,
                cleanup: .independentlyVerified
            )
        )

        XCTAssertNotEqual(fixture.macRoot, fixture.iPhoneRoot)
        let macInventory = try await fixture.macStore.recoveryInventory()
        let iPhoneInventory =
            try await fixture.iPhoneStore.recoveryInventory()
        XCTAssertEqual(macInventory?.state, .cleanupCompleted)
        XCTAssertEqual(
            iPhoneInventory?.state,
            .cleanupIndependentlyVerified
        )
        let snapshot = await fixture.transport.snapshot()
        XCTAssertEqual(snapshot.temporaryCreateCount, 1)
        XCTAssertEqual(snapshot.temporaryDeleteCount, 1)
        XCTAssertGreaterThanOrEqual(snapshot.temporaryAbsentObservationCount, 3)
    }

    func testFixedWorkflowSavesDeterministicFreshFixturesAndNeverDeletesNamespace()
        async throws
    {
        let fixture = try makeFixture(lane: .fixed)
        defer { fixture.remove() }
        let expectedFixtures =
            try CloudKitDevelopmentAuditCommandServiceComposition
                .fixedRunFixtures(
                    authorization: fixture.macAuthorization,
                    fixtureManifestDigest: manifestDigest
                )

        _ = try await fixture.mac.perform(
            invocation: fixture.invocation(.macLaunch)
        )
        _ = try await fixture.iPhone.perform(
            invocation: fixture.invocation(.iPhoneLaunch)
        )
        let cleanup = try await fixture.mac.perform(
            invocation: fixture.invocation(.cleanup)
        )
        let postCleanup = try await fixture.iPhone.perform(
            invocation: fixture.invocation(.postCleanup)
        )

        XCTAssertEqual(
            cleanup,
            expectedCompletion(
                fixture.invocation(.cleanup),
                confirmation: .fixedRunRecordsAbsentNamespacePreserved,
                transition: .fixedRecordDeletionsConfirmed,
                cleanup: .confirmed
            )
        )
        XCTAssertEqual(
            postCleanup,
            expectedCompletion(
                fixture.invocation(.postCleanup),
                confirmation: .fixedRunRecordsAbsentNamespacePreserved,
                transition: .fixedRecordDeletionsObserved,
                cleanup: .independentlyVerified
            )
        )

        let snapshot = await fixture.transport.snapshot()
        XCTAssertEqual(snapshot.savedFixtures.sorted(), expectedFixtures.sorted())
        XCTAssertEqual(
            snapshot.deletedRecordNames,
            expectedFixtures.map(\.recordName).sorted()
        )
        XCTAssertFalse(
            snapshot.deletedRecordNames.contains(
                CloudKitDevelopmentAuditZoneCoordinator
                    .fixedNamespaceRecordName
            )
        )
        XCTAssertTrue(snapshot.namespacePresent)
        XCTAssertGreaterThanOrEqual(snapshot.fixedAbsentObservationCount, 3)
    }

    func testMutationIntentIsDurableBeforeLiveCreateAndRestartRecoversExactResult()
        async throws
    {
        let fixture = try makeFixture(lane: .temporary)
        defer { fixture.remove() }
        await fixture.transport.failFirstPresentObservationAfterCreate()

        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(
                invocation: fixture.invocation(.macLaunch)
            )
        }
        let pending = try await fixture.macStore.recoveryInventory()
        let pendingReceipts =
            try await fixture.macStore.zoneOwnershipReceipts(
                zoneName: fixture.macAuthorization.zoneName
            )
        XCTAssertEqual(pending?.state, .mutationIntentPersisted)
        XCTAssertTrue(pendingReceipts.isEmpty)

        let reopenedStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: fixture.macRoot,
            authorization: fixture.macAuthorization
        )
        let restarted = CloudKitDevelopmentAuditCommandServiceComposition(
            authorization: fixture.macAuthorization,
            receiptStore: reopenedStore,
            transport: fixture.transport,
            now: now
        )
        _ = try await restarted.perform(
            invocation: fixture.invocation(.macLaunch)
        )

        let recovered = try await reopenedStore.recoveryInventory()
        let recoveredRemote = await fixture.transport.snapshot()
        XCTAssertEqual(recovered?.state, .mutationServerConfirmed)
        XCTAssertEqual(recoveredRemote.temporaryCreateCount, 1)
    }

    func testRestartAfterDurableReceiptDoesNotDuplicateTemporaryMutation()
        async throws
    {
        let fixture = try makeFixture(lane: .temporary)
        defer { fixture.remove() }
        let authorization = fixture.macAuthorization
        let marker =
            CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                for: authorization
            )
        _ = try await fixture.macStore.persistPreMutationIntent(
            fixtureManifestDigest: manifestDigest,
            recordNames: []
        )
        _ = try await fixture.transport.createTemporaryZone(
            named: authorization.zoneName
        )
        try await fixture.macStore.persistZoneOwnershipReceipt(.init(
            containerIdentifier: authorization.containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: authorization.accountAlias,
            teamIdentifier: authorization.teamIdentifier,
            deviceIdentifier: authorization.deviceIdentifier,
            runID: authorization.runID,
            zoneName: authorization.zoneName,
            taskOwnershipMarker: authorization.taskOwnershipMarker,
            serverCreationIdentifier: marker,
            createdAt: now,
            expiresAt: now.addingTimeInterval(86_400)
        ))

        _ = try await fixture.mac.perform(
            invocation: fixture.invocation(.macLaunch)
        )

        let inventory = try await fixture.macStore.recoveryInventory()
        let remote = await fixture.transport.snapshot()
        XCTAssertEqual(inventory?.state, .mutationServerConfirmed)
        XCTAssertEqual(remote.temporaryCreateCount, 1)
    }

    func testFixedPartialSaveRestartPersistsExactProgressAndOnlySavesMissingRecord()
        async throws
    {
        let fixture = try makeFixture(lane: .fixed)
        defer { fixture.remove() }
        let expected = try CloudKitDevelopmentAuditCommandServiceComposition
            .fixedRunFixtures(
                authorization: fixture.macAuthorization,
                fixtureManifestDigest: manifestDigest
            )
        await fixture.transport.failSecondFixedSaveOnce()

        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(
                invocation: fixture.invocation(.macLaunch)
            )
        }

        let pending = try await fixture.macStore.recoveryInventory()
        let pendingReceipts = try await fixture.macStore
            .recordOwnershipReceipts(
                zoneName: fixture.macAuthorization.zoneName,
                recordNames: expected.map(\.recordName)
            )
        let beforeRestart = await fixture.transport.snapshot()
        XCTAssertEqual(pending?.state, .mutationIntentPersisted)
        XCTAssertEqual(
            pendingReceipts.map(\.recordName),
            [expected[0].recordName]
        )
        XCTAssertEqual(beforeRestart.savedFixtures, [expected[0]])

        let reopenedStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: fixture.macRoot,
            authorization: fixture.macAuthorization
        )
        let restarted = CloudKitDevelopmentAuditCommandServiceComposition(
            authorization: fixture.macAuthorization,
            receiptStore: reopenedStore,
            transport: fixture.transport,
            now: now
        )
        _ = try await restarted.perform(
            invocation: fixture.invocation(.macLaunch)
        )

        let recovered = try await reopenedStore.recoveryInventory()
        let recoveredReceipts = try await reopenedStore
            .recordOwnershipReceipts(
                zoneName: fixture.macAuthorization.zoneName,
                recordNames: expected.map(\.recordName)
            )
        let afterRestart = await fixture.transport.snapshot()
        XCTAssertEqual(recovered?.state, .mutationServerConfirmed)
        XCTAssertEqual(
            recoveredReceipts.map(\.recordName),
            expected.map(\.recordName).sorted()
        )
        XCTAssertEqual(afterRestart.savedFixtures.sorted(), expected.sorted())
        XCTAssertEqual(
            Set(afterRestart.savedFixtures.map(\.recordName)).count,
            expected.count,
            "restart must not repeat the already confirmed first save"
        )
    }

    func testFixedPartialDeleteRestartDeletesOnlyRemainingOwnedRecordThenVerifies()
        async throws
    {
        let fixture = try makeFixture(lane: .fixed)
        defer { fixture.remove() }
        let expected = try CloudKitDevelopmentAuditCommandServiceComposition
            .fixedRunFixtures(
                authorization: fixture.macAuthorization,
                fixtureManifestDigest: manifestDigest
            )
        let allNames = expected.map(\.recordName)
        _ = try await fixture.mac.perform(
            invocation: fixture.invocation(.macLaunch)
        )
        _ = try await fixture.iPhone.perform(
            invocation: fixture.invocation(.iPhoneLaunch)
        )
        await fixture.transport.partiallyDeleteFirstFixedRecordOnce()

        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(
                invocation: fixture.invocation(.cleanup)
            )
        }
        let pending = try await fixture.macStore.recoveryInventory()
        let afterPartial = await fixture.transport.snapshot()
        XCTAssertEqual(pending?.state, .cleanupIntentPersisted)
        XCTAssertEqual(
            afterPartial.currentFixedRecordNames,
            Array(allNames.dropFirst())
        )
        XCTAssertEqual(afterPartial.fixedDeleteRequests, [allNames])
        XCTAssertTrue(afterPartial.namespacePresent)

        let reopenedStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: fixture.macRoot,
            authorization: fixture.macAuthorization
        )
        let restarted = CloudKitDevelopmentAuditCommandServiceComposition(
            authorization: fixture.macAuthorization,
            receiptStore: reopenedStore,
            transport: fixture.transport,
            now: now
        )
        _ = try await restarted.perform(
            invocation: fixture.invocation(.cleanup)
        )
        _ = try await fixture.iPhone.perform(
            invocation: fixture.invocation(.postCleanup)
        )

        let completed = try await reopenedStore.recoveryInventory()
        let independentlyVerified =
            try await fixture.iPhoneStore.recoveryInventory()
        let final = await fixture.transport.snapshot()
        XCTAssertEqual(completed?.state, .cleanupCompleted)
        XCTAssertEqual(
            independentlyVerified?.state,
            .cleanupIndependentlyVerified
        )
        XCTAssertEqual(
            final.fixedDeleteRequests,
            [allNames, Array(allNames.dropFirst())]
        )
        XCTAssertTrue(final.currentFixedRecordNames.isEmpty)
        XCTAssertTrue(final.namespacePresent)
        XCTAssertEqual(final.temporaryDeleteCount, 0)
    }

    func testFixedForeignMixedObservationFailsClosedBeforeSaveOrReceipt()
        async throws
    {
        let fixture = try makeFixture(lane: .fixed)
        defer { fixture.remove() }
        let expected = try CloudKitDevelopmentAuditCommandServiceComposition
            .fixedRunFixtures(
                authorization: fixture.macAuthorization,
                fixtureManifestDigest: manifestDigest
            )
        await fixture.transport.corruptNextFixedAbsentZone()

        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(
                invocation: fixture.invocation(.macLaunch)
            )
        }

        let pending = try await fixture.macStore.recoveryInventory()
        let receipts = try await fixture.macStore.recordOwnershipReceipts(
            zoneName: fixture.macAuthorization.zoneName,
            recordNames: expected.map(\.recordName)
        )
        let snapshot = await fixture.transport.snapshot()
        XCTAssertEqual(pending?.state, .mutationIntentPersisted)
        XCTAssertTrue(receipts.isEmpty)
        XCTAssertTrue(snapshot.savedFixtures.isEmpty)
        XCTAssertTrue(snapshot.currentFixedRecordNames.isEmpty)
        XCTAssertTrue(snapshot.fixedDeleteRequests.isEmpty)
    }

    func testFixedPartialUnknownDeletionLeavesCleanupIntentAndPreservesNamespace()
        async throws
    {
        let fixture = try makeFixture(lane: .fixed)
        defer { fixture.remove() }
        _ = try await fixture.mac.perform(
            invocation: fixture.invocation(.macLaunch)
        )
        await fixture.transport.returnUnknownFixedDeletion()

        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(
                invocation: fixture.invocation(.cleanup)
            )
        }
        let pendingCleanup = try await fixture.macStore.recoveryInventory()
        XCTAssertEqual(pendingCleanup?.state, .cleanupIntentPersisted)
        let snapshot = await fixture.transport.snapshot()
        XCTAssertTrue(snapshot.namespacePresent)
        XCTAssertTrue(snapshot.deletedRecordNames.isEmpty)
    }

    func testFixedObservationMismatchDoesNotConfirmOrPersistOwnership()
        async throws
    {
        let fixture = try makeFixture(lane: .fixed)
        defer { fixture.remove() }
        _ = try await fixture.mac.perform(
            invocation: fixture.invocation(.macLaunch)
        )
        await fixture.transport.corruptNextPresentRecordType()

        await XCTAssertThrowsErrorAsync {
            try await fixture.iPhone.perform(
                invocation: fixture.invocation(.iPhoneLaunch)
            )
        }
        let pendingObservation =
            try await fixture.iPhoneStore.recoveryInventory()
        XCTAssertEqual(
            pendingObservation?.state,
            .mutationIntentPersisted
        )
        let names = try CloudKitDevelopmentAuditCommandServiceComposition
            .fixedRunFixtures(
                authorization: fixture.iPhoneAuthorization,
                fixtureManifestDigest: manifestDigest
            ).map(\.recordName)
        let receipts =
            try await fixture.iPhoneStore.recordOwnershipReceipts(
                zoneName: fixture.iPhoneAuthorization.zoneName,
                recordNames: names
            )
        XCTAssertTrue(receipts.isEmpty)
    }

    func testInvocationMismatchFailsBeforeReceiptOrTransportAccess() async throws {
        let fixture = try makeFixture(lane: .temporary)
        defer { fixture.remove() }
        let valid = fixture.invocation(.macLaunch)
        let mismatched = CloudKitDevelopmentAuditCommandInvocation(
            authorization: valid.authorization,
            action: valid.action,
            platform: .iPhone,
            cleanupMode: valid.cleanupMode,
            fixtureManifestDigest: valid.fixtureManifestDigest
        )

        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(invocation: mismatched)
        }
        let inventory = try await fixture.macStore.recoveryInventory()
        let snapshot = await fixture.transport.snapshot()
        XCTAssertNil(inventory)
        XCTAssertEqual(snapshot.operationCount, 0)
    }

    func testRestartWithChangedManifestFailsClosedWithoutRemoteAccess()
        async throws
    {
        let fixture = try makeFixture(lane: .temporary)
        defer { fixture.remove() }
        await fixture.transport.failFirstPresentObservationAfterCreate()
        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(
                invocation: fixture.invocation(.macLaunch)
            )
        }
        let beforeSnapshot = await fixture.transport.snapshot()
        let before = beforeSnapshot.operationCount
        let changed = CloudKitDevelopmentAuditCommandInvocation(
            authorization: fixture.macAuthorization,
            action: .macLaunch,
            platform: .macOS,
            cleanupMode: .deleteZone,
            fixtureManifestDigest: String(repeating: "b", count: 64)
        )

        await XCTAssertThrowsErrorAsync {
            try await fixture.mac.perform(invocation: changed)
        }
        let afterSnapshot = await fixture.transport.snapshot()
        let after = afterSnapshot.operationCount
        XCTAssertEqual(after, before)
    }

    private func makeFixture(lane: Lane) throws -> CompositionFixture {
        let fixtureBasePath = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_TASK_FIXTURE_ROOT"
        ] ?? "/private/tmp/daypost-tests/phase6-command-composition-fixtures"
        let parent = URL(
            fileURLWithPath: fixtureBasePath,
            isDirectory: true
        )
            .appendingPathComponent(
                "LocalJournal-command-composition-\(UUID().uuidString)",
                isDirectory: true
            )
        let macAuthorization = try authorization(
            lane: lane,
            deviceIdentifier: "qa-mac"
        )
        let iPhoneAuthorization = try authorization(
            lane: lane,
            deviceIdentifier: "qa-iphone"
        )
        let suffix = lane == .temporary ? "temporary" : "fixed"
        let leaf = "LocalJournalCloudKitAudit-\(runID.uuidString)-\(suffix)"
        let macRoot = parent.appendingPathComponent("mac", isDirectory: true)
            .appendingPathComponent(leaf, isDirectory: true)
        let iPhoneRoot = parent
            .appendingPathComponent("iphone", isDirectory: true)
            .appendingPathComponent(leaf, isDirectory: true)
        try FileManager.default.createDirectory(
            at: macRoot.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: iPhoneRoot.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let transport = RecordingCommandTransport(
            temporaryMarkerIdentifier:
                CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
                    for: macAuthorization
                )
        )
        let macStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: macRoot,
            authorization: macAuthorization
        )
        let iPhoneStore = try CloudKitDevelopmentAuditFileReceiptStore(
            rootURL: iPhoneRoot,
            authorization: iPhoneAuthorization
        )
        return CompositionFixture(
            parent: parent,
            macRoot: macRoot,
            iPhoneRoot: iPhoneRoot,
            macAuthorization: macAuthorization,
            iPhoneAuthorization: iPhoneAuthorization,
            macStore: macStore,
            iPhoneStore: iPhoneStore,
            transport: transport,
            mac: .init(
                authorization: macAuthorization,
                receiptStore: macStore,
                transport: transport,
                now: now
            ),
            iPhone: .init(
                authorization: iPhoneAuthorization,
                receiptStore: iPhoneStore,
                transport: transport,
                now: now
            ),
            fixtureManifestDigest: manifestDigest
        )
    }

    private func authorization(
        lane: Lane,
        deviceIdentifier: String
    ) throws -> CloudKitDevelopmentAuditAuthorization {
        let owner = "localjournal.task-owned.\(runID.uuidString)"
        return try CloudKitDevelopmentAuditGuard.authorize(.init(
            allowRealDevelopmentAudit: true,
            authorizedContainerIdentifier:
                CloudKitDevelopmentAuditZoneCoordinator
                    .expectedContainerIdentifier,
            containerIdentifier:
                CloudKitDevelopmentAuditZoneCoordinator
                    .expectedContainerIdentifier,
            authorizedTaskOwnershipMarker: owner,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: "qa-account",
            teamIdentifier: "QA-TEAM",
            deviceIdentifier: deviceIdentifier,
            runID: runID,
            zoneName: lane == .temporary
                ? "LocalJournalAuditV1-\(runID.uuidString)"
                : CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName,
            taskOwnershipMarker: owner
        ))
    }

    private func expectedCompletion(
        _ invocation: CloudKitDevelopmentAuditCommandInvocation,
        confirmation: CloudKitDevelopmentAuditServerConfirmation,
        transition: CloudKitDevelopmentAuditReceiptTransition,
        cleanup: CloudKitDevelopmentAuditCleanupState
    ) -> CloudKitDevelopmentAuditCommandCompletion {
        .init(
            invocation: invocation,
            serverConfirmation: confirmation,
            receiptTransition: transition,
            cleanupState: cleanup
        )
    }
}

private enum Lane {
    case temporary
    case fixed
}

private struct CompositionFixture {
    let parent: URL
    let macRoot: URL
    let iPhoneRoot: URL
    let macAuthorization: CloudKitDevelopmentAuditAuthorization
    let iPhoneAuthorization: CloudKitDevelopmentAuditAuthorization
    let macStore: CloudKitDevelopmentAuditFileReceiptStore
    let iPhoneStore: CloudKitDevelopmentAuditFileReceiptStore
    let transport: RecordingCommandTransport
    let mac: CloudKitDevelopmentAuditCommandServiceComposition
    let iPhone: CloudKitDevelopmentAuditCommandServiceComposition
    let fixtureManifestDigest: String

    func invocation(
        _ action: CloudKitDevelopmentAuditCommandAction
    ) -> CloudKitDevelopmentAuditCommandInvocation {
        let authorization: CloudKitDevelopmentAuditAuthorization
        let platform: CloudKitDevelopmentAuditPlatform
        switch action {
        case .macLaunch, .cleanup:
            authorization = macAuthorization
            platform = .macOS
        case .iPhoneLaunch, .postCleanup:
            authorization = iPhoneAuthorization
            platform = .iPhone
        }
        return .init(
            authorization: authorization,
            action: action,
            platform: platform,
            cleanupMode: authorization.isPerRunZone
                ? .deleteZone
                : .deleteRecords,
            fixtureManifestDigest: fixtureManifestDigest
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: parent)
    }
}

private enum RecordingCommandTransportError: Error {
    case injected
}

private struct RecordingCommandTransportSnapshot: Sendable {
    let operationCount: Int
    let temporaryCreateCount: Int
    let temporaryDeleteCount: Int
    let temporaryAbsentObservationCount: Int
    let fixedAbsentObservationCount: Int
    let savedFixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    let deletedRecordNames: [String]
    let currentFixedRecordNames: [String]
    let fixedDeleteRequests: [[String]]
    let namespacePresent: Bool
}

private actor RecordingCommandTransport:
    CloudKitDevelopmentAuditCommandTransport
{
    private let temporaryMarkerIdentifier: String
    private var operationCount = 0
    private var temporaryZoneName: String?
    private var temporaryCreateCount = 0
    private var temporaryDeleteCount = 0
    private var temporaryAbsentObservationCount = 0
    private var fixedAbsentObservationCount = 0
    private var records: [
        String: CloudKitDevelopmentAuditFixedRunFixture
    ] = [:]
    private var savedFixtures: [CloudKitDevelopmentAuditFixedRunFixture] = []
    private var deletedRecordNames: [String] = []
    private var fixedDeleteRequests: [[String]] = []
    private var namespacePresent = true
    private var shouldFailFirstPresentObservationAfterCreate = false
    private var didFailPresentObservation = false
    private var shouldFailSecondFixedSave = false
    private var shouldPartiallyDeleteFirstFixedRecord = false
    private var shouldReturnUnknownFixedDeletion = false
    private var shouldCorruptNextPresentRecordType = false
    private var shouldCorruptNextFixedAbsentZone = false

    init(temporaryMarkerIdentifier: String) {
        self.temporaryMarkerIdentifier = temporaryMarkerIdentifier
    }

    func failFirstPresentObservationAfterCreate() {
        shouldFailFirstPresentObservationAfterCreate = true
    }

    func returnUnknownFixedDeletion() {
        shouldReturnUnknownFixedDeletion = true
    }

    func failSecondFixedSaveOnce() {
        shouldFailSecondFixedSave = true
    }

    func partiallyDeleteFirstFixedRecordOnce() {
        shouldPartiallyDeleteFirstFixedRecord = true
    }

    func corruptNextPresentRecordType() {
        shouldCorruptNextPresentRecordType = true
    }

    func corruptNextFixedAbsentZone() {
        shouldCorruptNextFixedAbsentZone = true
    }

    func snapshot() -> RecordingCommandTransportSnapshot {
        .init(
            operationCount: operationCount,
            temporaryCreateCount: temporaryCreateCount,
            temporaryDeleteCount: temporaryDeleteCount,
            temporaryAbsentObservationCount:
                temporaryAbsentObservationCount,
            fixedAbsentObservationCount: fixedAbsentObservationCount,
            savedFixtures: savedFixtures,
            deletedRecordNames: deletedRecordNames,
            currentFixedRecordNames: records.keys.sorted(),
            fixedDeleteRequests: fixedDeleteRequests,
            namespacePresent: namespacePresent
        )
    }

    func createTemporaryZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditCreatedZoneEvidence {
        operationCount += 1
        temporaryCreateCount += 1
        temporaryZoneName = zoneName
        return .init(
            zoneName: zoneName,
            serverCreationIdentifier: temporaryMarkerIdentifier
        )
    }

    func observeTemporaryZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditZoneObservation {
        operationCount += 1
        guard temporaryZoneName == zoneName else {
            temporaryAbsentObservationCount += 1
            return .absent(zoneName: zoneName)
        }
        if shouldFailFirstPresentObservationAfterCreate,
           !didFailPresentObservation {
            didFailPresentObservation = true
            throw RecordingCommandTransportError.injected
        }
        return .present(
            zoneName: zoneName,
            serverCreationIdentifier: temporaryMarkerIdentifier
        )
    }

    func deleteTemporaryZone(named zoneName: String) async throws {
        operationCount += 1
        temporaryDeleteCount += 1
        guard temporaryZoneName == zoneName else {
            throw RecordingCommandTransportError.injected
        }
        temporaryZoneName = nil
    }

    func saveFixedRunOwnedRecord(
        _ fixture: CloudKitDevelopmentAuditFixedRunFixture,
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordObservation {
        operationCount += 1
        if shouldFailSecondFixedSave, savedFixtures.count == 1 {
            shouldFailSecondFixedSave = false
            throw RecordingCommandTransportError.injected
        }
        guard zoneName
                == CloudKitDevelopmentAuditZoneCoordinator
                    .fixedManagedZoneName,
              records[fixture.recordName] == nil else {
            throw RecordingCommandTransportError.injected
        }
        records[fixture.recordName] = fixture
        savedFixtures.append(fixture)
        return .present(.init(
            zoneName: zoneName,
            recordName: fixture.recordName,
            recordType: fixture.recordType,
            syntheticOwnerMarker: fixture.syntheticOwnerMarker
        ))
    }

    func observeFixedRunRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation] {
        operationCount += 1
        var observations: [CloudKitDevelopmentAuditRecordObservation] = []
        for name in recordNames {
            guard let fixture = records[name] else {
                fixedAbsentObservationCount += 1
                let observedZone: String
                if shouldCorruptNextFixedAbsentZone {
                    shouldCorruptNextFixedAbsentZone = false
                    observedZone = "foreign-zone"
                } else {
                    observedZone = zoneName
                }
                observations.append(.absent(
                    zoneName: observedZone,
                    recordName: name
                ))
                continue
            }
            let type: String
            if shouldCorruptNextPresentRecordType {
                shouldCorruptNextPresentRecordType = false
                type = "UnknownV1"
            } else {
                type = fixture.recordType
            }
            observations.append(.present(.init(
                zoneName: zoneName,
                recordName: name,
                recordType: type,
                syntheticOwnerMarker: fixture.syntheticOwnerMarker
            )))
        }
        return observations
    }

    func deleteFixedRunRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordDeletionOutcome {
        operationCount += 1
        fixedDeleteRequests.append(recordNames)
        if shouldPartiallyDeleteFirstFixedRecord,
           let first = recordNames.first {
            shouldPartiallyDeleteFirstFixedRecord = false
            records.removeValue(forKey: first)
            deletedRecordNames = Array(
                Set(deletedRecordNames + [first])
            ).sorted()
            return .init(
                zoneName: zoneName,
                requestedRecordNames: recordNames,
                deletedRecordNames: [first],
                failedRecordNames: Array(recordNames.dropFirst()),
                unknownRecordNames: []
            )
        }
        if shouldReturnUnknownFixedDeletion {
            shouldReturnUnknownFixedDeletion = false
            return .init(
                zoneName: zoneName,
                requestedRecordNames: recordNames,
                deletedRecordNames: [],
                failedRecordNames: [],
                unknownRecordNames: [recordNames[0]]
            )
        }
        for name in recordNames {
            records.removeValue(forKey: name)
        }
        deletedRecordNames = Array(
            Set(deletedRecordNames + recordNames)
        ).sorted()
        return .init(
            zoneName: zoneName,
            requestedRecordNames: recordNames,
            deletedRecordNames: recordNames,
            failedRecordNames: [],
            unknownRecordNames: []
        )
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {
        // Expected.
    }
}
