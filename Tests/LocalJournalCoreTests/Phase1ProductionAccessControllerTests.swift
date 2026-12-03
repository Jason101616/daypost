import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1ProductionAccessControllerTests: XCTestCase {
    func testBackupGatedIncompleteConflictArchivePreservesExactBytesAndUnblocks()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let entry = try await fixture.seed(date: "2026-08-25")
        try fixture.installConflictCopy(of: entry)
        let conflictMarkdown = fixture.conflictComponentURL(
            for: entry,
            extension: "md"
        )
        let conflictSidecar = fixture.conflictComponentURL(
            for: entry,
            extension: "json"
        )
        let originalSidecar = try Data(contentsOf: conflictSidecar)
        try FileManager.default.removeItem(at: conflictMarkdown)

        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let approval = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let activated = try await controller.activate(approval)
        XCTAssertEqual(activated.phase, .conflictRemediation)

        let inbox = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        let artifact = try XCTUnwrap(inbox.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        XCTAssertEqual(artifact.state, .incompletePair)
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: inbox.generation
        )

        let blocked = try fixture.controller(
            backupProvider: FixedBackupProvider(mode: .blocked(.notReady))
        )
        let blockedOutcome = await blocked.archiveConflictDiagnostics([selection])
        XCTAssertEqual(blockedOutcome, .blocked(.backup(.notReady)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: conflictSidecar.path))

        let archiveOutcome = await controller.archiveConflictDiagnostics([selection])
        XCTAssertEqual(archiveOutcome, .archived(count: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: conflictSidecar.path))
        let archivedFiles = try regularFiles(
            below: fixture.root.appendingPathComponent(
                "conflict-diagnostic-archive/v1",
                isDirectory: true
            )
        )
        XCTAssertEqual(archivedFiles.count, 2)
        let payload = try XCTUnwrap(archivedFiles.first(where: {
            $0.pathExtension == "json"
                && !$0.lastPathComponent.hasSuffix(".manifest.json")
        }))
        XCTAssertEqual(try Data(contentsOf: payload), originalSidecar)
        let manifestURL = try XCTUnwrap(archivedFiles.first(where: {
            $0.lastPathComponent.hasSuffix(".manifest.json")
        }))
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
                as? [String: Any]
        )
        XCTAssertEqual(manifest["schemaVersion"] as? Int, 1)
        XCTAssertEqual(manifest["issueState"] as? String, "incompletePair")
        let components = try XCTUnwrap(manifest["components"] as? [[String: Any]])
        XCTAssertEqual(components.count, 1)
        XCTAssertEqual(components[0]["sourceByteCount"] as? Int, originalSidecar.count)
        let finalSnapshot = await controller.inspect()
        XCTAssertTrue(finalSnapshot.isWritable)
    }

    func testIncompleteConflictArchiveCrashRollsForwardExactlyOnce()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let entry = try await fixture.seed(date: "2026-08-24")
        try fixture.installConflictCopy(of: entry)
        let conflictMarkdown = fixture.conflictComponentURL(
            for: entry,
            extension: "md"
        )
        let conflictSidecar = fixture.conflictComponentURL(
            for: entry,
            extension: "json"
        )
        let originalSidecar = try Data(contentsOf: conflictSidecar)
        try FileManager.default.removeItem(at: conflictMarkdown)

        let scanner = try JournalConflictInboxScanner(rootURL: fixture.root)
        let inbox = try scanner.scan()
        let artifact = try XCTUnwrap(inbox.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: inbox.generation
        )
        let fault = OneShotCanonicalArchiveFault { point in
            guard case .beforeCanonicalDelete(let relativePath) = point else {
                return false
            }
            return relativePath.hasSuffix(".json")
        }
        let crashTransaction = JournalTransactionEngine(
            rootURL: fixture.root,
            recoveryRootURL: fixture.support.recoveryRootURL,
            canonicalFileSystem: fixture.composition.canonicalFileSystem,
            recoveryFileSystem: fixture.composition.recoveryFileSystem,
            faultInjector: fault.inject
        )
        let interrupted = JournalConflictDiagnosticArchiveService(
            rootURL: fixture.root,
            scanner: scanner,
            fileSystem: fixture.composition.canonicalFileSystem,
            transaction: crashTransaction,
            repositoryLock: fixture.composition.repositoryLock,
            coordinator: fixture.composition.canonicalAccessCoordinator
        )
        do {
            _ = try await interrupted.archive([selection])
            XCTFail("A post-decision conflict archive fault reported success")
        } catch {
            XCTAssertEqual(
                error as? JournalConflictDiagnosticArchiveError,
                .outcomePending
            )
        }

        let relaunched = JournalConflictDiagnosticArchiveService(
            rootURL: fixture.root,
            scanner: scanner,
            fileSystem: fixture.composition.canonicalFileSystem,
            transaction: fixture.composition.transactionEngine,
            repositoryLock: fixture.composition.repositoryLock,
            coordinator: fixture.composition.canonicalAccessCoordinator
        )
        let resumed = try await relaunched.archive([selection])
        XCTAssertEqual(resumed, .alreadyArchived)
        XCTAssertFalse(FileManager.default.fileExists(atPath: conflictSidecar.path))
        let payload = try XCTUnwrap(
            try regularFiles(
                below: fixture.root.appendingPathComponent(
                    "conflict-diagnostic-archive/v1",
                    isDirectory: true
                )
            ).first(where: {
                $0.pathExtension == "json"
                    && !$0.lastPathComponent.hasSuffix(".manifest.json")
            })
        )
        XCTAssertEqual(try Data(contentsOf: payload), originalSidecar)
    }

    func testBackupGatedCanonicalOrphanArchivePreservesExactBytesAndUnblocksActivation()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-08-30")
        let orphan = try await fixture.seed(date: "2026-08-31")
        let orphanSidecar = fixture.componentURL(for: orphan, extension: "json")
        let originalSidecar = try Data(contentsOf: orphanSidecar)
        try FileManager.default.removeItem(
            at: fixture.componentURL(for: orphan, extension: "md")
        )

        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        // Just written: its partner may still be arriving from another
        // device, so the half stays where it is.
        let young = try await controller.canonicalDiagnosticInbox()
        XCTAssertFalse(young.coverageComplete)
        XCTAssertEqual(young.artifacts.first?.state, .blocked)
        let youngOutcome = await controller.archiveCanonicalDiagnostics([
            JournalCanonicalDiagnosticRemediationSelection(
                artifactID: try XCTUnwrap(young.artifacts.first).id,
                scanGeneration: try XCTUnwrap(young.scanGeneration)
            ),
        ])
        XCTAssertEqual(youngOutcome, .blocked(.canonicalDiagnostics))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanSidecar.path))

        // Alone for longer than the grace period: it is an orphan.
        let later = try fixture.controller(
            build: fixture.build,
            clock: FixedProductionAccessClock(
                date: Date().addingTimeInterval(
                    JournalProductionAccessController
                        .canonicalDiagnosticArchiveGracePeriod + 60
                )
            )
        )
        let inbox = try await later.canonicalDiagnosticInbox()
        let generation = try XCTUnwrap(inbox.scanGeneration)
        XCTAssertTrue(inbox.coverageComplete)
        XCTAssertEqual(inbox.artifacts.count, 1)
        XCTAssertEqual(inbox.artifacts.first?.kind, .missingMarkdown)
        XCTAssertEqual(inbox.artifacts.first?.state, .ready)
        XCTAssertFalse(inbox.description.contains(orphan.locator.storageBasename))
        XCTAssertFalse(inbox.description.contains(fixture.root.path))

        let artifact = try XCTUnwrap(inbox.artifacts.first)
        let outcome = await later.archiveCanonicalDiagnostics([
            JournalCanonicalDiagnosticRemediationSelection(
                artifactID: artifact.id,
                scanGeneration: generation
            ),
        ])
        XCTAssertEqual(outcome, .archived(count: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanSidecar.path))

        let archiveRoot = fixture.root.appendingPathComponent(
            "diagnostic-archive/v1",
            isDirectory: true
        )
        let archivedFiles = try regularFiles(below: archiveRoot)
        XCTAssertEqual(archivedFiles.count, 2)
        let payload = try XCTUnwrap(archivedFiles.first(where: {
            $0.pathExtension == "json"
                && !$0.lastPathComponent.hasSuffix(".manifest.json")
        }))
        XCTAssertEqual(try Data(contentsOf: payload), originalSidecar)
        let manifestURL = try XCTUnwrap(archivedFiles.first(where: {
            $0.lastPathComponent.hasSuffix(".manifest.json")
        }))
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
                as? [String: Any]
        )
        XCTAssertEqual(manifest["schemaVersion"] as? Int, 1)
        XCTAssertEqual(manifest["issueKind"] as? String, "missingMarkdown")
        XCTAssertEqual(manifest["sourceByteCount"] as? Int, originalSidecar.count)

        let repaired = try await later.makeReadOnlyRepository().snapshot()
        XCTAssertFalse(repaired.issues.contains(where: {
            $0.kind == .missingMarkdown
        }))
        XCTAssertEqual(repaired.active.count, 1)
        let ticket = try await later.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let activated = try await later.activate(ticket)
        XCTAssertTrue(activated.isWritable)
    }

    func testCanonicalOrphanArchiveRejectsStaleSelectionAndMissingBackup()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-08-28")
        let orphan = try await fixture.seed(date: "2026-08-29")
        let markdown = fixture.componentURL(for: orphan, extension: "md")
        let sidecar = fixture.componentURL(for: orphan, extension: "json")
        try FileManager.default.removeItem(at: markdown)

        let blocked = try fixture.controller(
            backupProvider: FixedBackupProvider(mode: .blocked(.notReady))
        )
        _ = try await fixture.register(blocked)
        let blockedInbox = try await blocked.canonicalDiagnosticInbox()
        let blockedArtifact = try XCTUnwrap(blockedInbox.artifacts.first)
        let blockedGeneration = try XCTUnwrap(blockedInbox.scanGeneration)
        let blockedOutcome = await blocked.archiveCanonicalDiagnostics([
            JournalCanonicalDiagnosticRemediationSelection(
                artifactID: blockedArtifact.id,
                scanGeneration: blockedGeneration
            ),
        ])
        XCTAssertEqual(
            blockedOutcome,
            .blocked(.backup(.notReady))
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))

        let ready = try fixture.controller()
        _ = try await fixture.seed(date: "2026-08-27")
        let staleOutcome = await ready.archiveCanonicalDiagnostics([
            JournalCanonicalDiagnosticRemediationSelection(
                artifactID: blockedArtifact.id,
                scanGeneration: blockedGeneration
            ),
        ])
        XCTAssertEqual(
            staleOutcome,
            .staleSelection
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(
                    "diagnostic-archive",
                    isDirectory: true
                ).path
            )
        )
    }

    func testCanonicalOrphanArchiveCrashRollsForwardExactlyOnce() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let orphan = try await fixture.seed(date: "2026-08-26")
        let markdown = fixture.componentURL(for: orphan, extension: "md")
        let sidecar = fixture.componentURL(for: orphan, extension: "json")
        let originalSidecar = try Data(contentsOf: sidecar)
        try FileManager.default.removeItem(at: markdown)

        let scanner = try JournalCanonicalDiagnosticScanner(
            rootURL: fixture.root,
            fileSystem: fixture.composition.canonicalFileSystem
        )
        let scan = try scanner.scan()
        let artifact = try XCTUnwrap(scan.artifacts.first)
        let generation = JournalProductionScanGeneration(
            rawValue: String(repeating: "1", count: 64)
        )
        let selection = JournalCanonicalDiagnosticRemediationSelection(
            artifactID: artifact.id,
            scanGeneration: generation
        )
        let fault = OneShotCanonicalArchiveFault { point in
            guard case .beforeCanonicalDelete(let relativePath) = point else {
                return false
            }
            return relativePath.hasSuffix(".json")
        }
        let crashTransaction = JournalTransactionEngine(
            rootURL: fixture.root,
            recoveryRootURL: fixture.support.recoveryRootURL,
            canonicalFileSystem: fixture.composition.canonicalFileSystem,
            recoveryFileSystem: fixture.composition.recoveryFileSystem,
            faultInjector: fault.inject
        )
        let interrupted = JournalCanonicalDiagnosticArchiveService(
            rootURL: fixture.root,
            scanner: scanner,
            fileSystem: fixture.composition.canonicalFileSystem,
            transaction: crashTransaction,
            repositoryLock: fixture.composition.repositoryLock,
            coordinator: fixture.composition.canonicalAccessCoordinator
        )

        do {
            _ = try await interrupted.archive([selection])
            XCTFail("A post-decision archive fault reported success")
        } catch {
            XCTAssertEqual(
                error as? JournalCanonicalDiagnosticArchiveError,
                .outcomePending
            )
        }

        let relaunched = JournalCanonicalDiagnosticArchiveService(
            rootURL: fixture.root,
            scanner: scanner,
            fileSystem: fixture.composition.canonicalFileSystem,
            transaction: fixture.composition.transactionEngine,
            repositoryLock: fixture.composition.repositoryLock,
            coordinator: fixture.composition.canonicalAccessCoordinator
        )
        let resumedOutcome = try await relaunched.archive([selection])
        XCTAssertEqual(resumedOutcome, .alreadyArchived)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        let archivedFiles = try regularFiles(
            below: fixture.root.appendingPathComponent(
                "diagnostic-archive/v1",
                isDirectory: true
            )
        )
        XCTAssertEqual(archivedFiles.count, 2)
        let payload = try XCTUnwrap(archivedFiles.first(where: {
            $0.pathExtension == "json"
                && !$0.lastPathComponent.hasSuffix(".manifest.json")
        }))
        XCTAssertEqual(try Data(contentsOf: payload), originalSidecar)
    }

    func testInspectionIsZeroWriteAndRegistrationIsExplicit() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-01")
        let controller = try fixture.controller()
        let sharedBefore = try treeSnapshot(fixture.root)
        let supportBefore = try treeSnapshot(fixture.support.recoveryRootURL)

        let first = await controller.inspect()
        let second = await controller.inspect()
        let reader = await controller.makeReadOnlyRepository()
        let readerSnapshot = try await reader.snapshot()
        XCTAssertEqual(readerSnapshot.active.count, 1)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.phase, .prepareDevices)
        XCTAssertEqual(try treeSnapshot(fixture.root), sharedBefore)
        XCTAssertEqual(
            try treeSnapshot(fixture.support.recoveryRootURL),
            supportBefore,
            "Inspection must not create a registry witness or activation intent."
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".localjournal").path
            )
        )

        _ = try await fixture.register(controller)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".localjournal").path
            )
        )
    }

    func testEmptyJournalCanRegisterWithoutCreatingAnEntryFirst() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let controller = try fixture.controller()

        let initial = await controller.inspect()
        XCTAssertEqual(initial.phase, .prepareDevices)
        XCTAssertEqual(initial.canonicalEntryCount, 0)
        XCTAssertEqual(initial.baselineEntryCount, 0)

        let registered = try await fixture.register(controller)
        XCTAssertEqual(registered.phase, .approvalRequired)
        XCTAssertEqual(registered.canonicalEntryCount, 0)
        XCTAssertFalse(
            registered.blockers.contains(.registrySnapshotUnavailable)
        )
    }

    func testNewDeviceApprovalPreservesExistingActiveDeviceSet() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-02")

        let firstController = try fixture.controller()
        _ = try await fixture.register(firstController)
        let firstTicket = try await firstController.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let firstActivation = try await firstController.activate(firstTicket)
        XCTAssertTrue(firstActivation.isWritable)

        let secondDevice = String(repeating: "b", count: 64)
        let secondController = try fixture.controller(
            deviceIdentityDigest: secondDevice
        )
        let secondRegistration = try await fixture.register(secondController)
        XCTAssertEqual(secondRegistration.phase, .approvalRequired)

        let secondTicket = try await secondController.issueApprovalTicket(
            JournalProductionApprovalRequest(
                requiredDeviceIdentityDigests: [secondDevice],
                minimumCompatibleBuild: fixture.build
            )
        )
        XCTAssertEqual(
            secondTicket.requiredDeviceIdentityDigests,
            [fixture.device, secondDevice]
        )

        let secondActivation = try await secondController.activate(secondTicket)
        XCTAssertTrue(secondActivation.isWritable)
        let refreshedFirstActivation = await firstController.inspect()
        XCTAssertTrue(refreshedFirstActivation.isWritable)
    }

    func testAutomaticNewDeviceApprovalDoesNotRequireOfflineDevicesToMatchNewestBuild()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-21")

        // Model an older compatible Mac which activated the shared journal and
        // is now offline while a newer iPhone installation joins it.
        let olderMac = try fixture.controller()
        _ = try await fixture.register(olderMac)
        let firstTicket = try await olderMac.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let firstActivation = try await olderMac.activate(firstTicket)
        XCTAssertTrue(firstActivation.isWritable)

        let phoneDevice = String(repeating: "b", count: 64)
        let newestBuild = fixture.build + 19
        let newerPhone = try fixture.controller(
            deviceIdentityDigest: phoneDevice,
            build: newestBuild
        )
        let phoneRegistration = try await fixture.register(newerPhone)
        XCTAssertEqual(phoneRegistration.phase, .approvalRequired)

        // The old product request incorrectly raised the capability floor to
        // the phone's build and therefore rejected the still-compatible Mac.
        do {
            _ = try await newerPhone.issueApprovalTicket(
                JournalProductionApprovalRequest(
                    requiredDeviceIdentityDigests: [phoneDevice],
                    minimumCompatibleBuild: newestBuild
                )
            )
            XCTFail("A lockstep build requirement unexpectedly accepted the offline Mac")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .blocked(.requiredDeviceIncompatible)
            )
        }

        let compatibleTicket = try await newerPhone
            .issueAutomaticApprovalTicketForCurrentDevice()
        XCTAssertEqual(
            compatibleTicket.requiredDeviceIdentityDigests,
            [fixture.device, phoneDevice]
        )
        XCTAssertEqual(compatibleTicket.minimumCompatibleBuild, fixture.build)
        let phoneActivation = try await newerPhone.activate(compatibleTicket)
        XCTAssertTrue(phoneActivation.isWritable)
        let refreshedMac = await olderMac.inspect()
        XCTAssertTrue(refreshedMac.isWritable)
    }

    func testMonotonicBuildUpgradeRetainsLiveMutationService() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-20")

        let original = try fixture.controller()
        _ = try await fixture.register(original)
        let ticket = try await original.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let originalActivation = try await original.activate(ticket)
        XCTAssertTrue(originalActivation.isWritable)

        let upgraded = try fixture.controller(
            build: fixture.build + 1,
            clock: FixedProductionAccessClock(
                date: fixture.clock.date.addingTimeInterval(1)
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".localjournal").path
            )
        )
        let registration = try await upgraded.issueRegistrationTicket(
            replacingCurrentRegistration: true
        )
        let upgradedRegistration = try await upgraded.registerDevice(registration)
        XCTAssertTrue(upgradedRegistration.isWritable)
        let upgradedInspection = await upgraded.inspect()
        XCTAssertTrue(upgradedInspection.isWritable)
        let service = try await upgraded.makeMutationService()

        // The approval still names the original build. The newer build's
        // first write must leave history readable, not fail every reader.
        guard case .committed = await service.create(
            dateString: "2026-09-21",
            title: "after update",
            body: "after update"
        ) else {
            return XCTFail("The upgraded writer did not commit")
        }
        let afterWrite = await upgraded.inspect()
        XCTAssertTrue(afterWrite.isWritable, "\(afterWrite.blockers)")
        XCTAssertEqual(afterWrite.canonicalEntryCount, 2)
        let otherReader = await original.inspect()
        XCTAssertTrue(otherReader.blockers.isEmpty, "\(otherReader.blockers)")
    }

    func testFreshControllerRecoversAfterEmptyRootRematerialization()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let staleController = try fixture.controller()
        let initialInspection = await staleController.inspect()
        XCTAssertEqual(initialInspection.phase, .prepareDevices)

        let displacedRoot = fixture.container.appendingPathComponent(
            "displaced-empty-root",
            isDirectory: true
        )
        try FileManager.default.moveItem(
            at: fixture.root,
            to: displacedRoot
        )
        try FileManager.default.createDirectory(
            at: fixture.root,
            withIntermediateDirectories: true
        )

        let staleInspection = await staleController.inspect()
        XCTAssertEqual(staleInspection.phase, .blocked)
        XCTAssertNil(staleInspection.registryGeneration)

        let reboundRootID = try JournalRootID.descriptorAnchored(
            at: fixture.root
        )
        let reboundRepositories = fixture.container.appendingPathComponent(
            "rebound-repositories",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: reboundRepositories,
            withIntermediateDirectories: true
        )
        let reboundSupport = try JournalRepositorySupportLocation(
            rootID: reboundRootID,
            repositoriesRootURL: reboundRepositories
        )
        let reboundComposition = try JournalRepositoryComposition(
            journalRootURL: fixture.root,
            supportLocation: reboundSupport,
            requiredRootID: reboundRootID,
            canonicalAccessCoordinator: nil
        )
        let reboundContext = JournalRepositoryWriterContext(
            writerID: "fixture-writer",
            currentBuild: fixture.build,
            deviceIdentityDigest: fixture.device,
            rootIdentityDigest: reboundRootID.opaqueValue,
            clock: fixture.clock
        )
        let reboundController = try JournalProductionAccessController(
            composition: reboundComposition,
            writerContext: reboundContext,
            backupProvider: FixedBackupProvider(mode: .ready),
            clock: fixture.clock,
            faultInjector: nil
        )

        let reboundInspection = await reboundController.inspect()
        XCTAssertEqual(reboundInspection.phase, .prepareDevices)
        let ticket = try await reboundController.issueRegistrationTicket()
        let registered = try await reboundController.registerDevice(ticket)
        XCTAssertEqual(registered.phase, .approvalRequired)
    }

    func testRegistrationTicketsRejectWrongRootStaleSnapshotAndReplay()
        async throws
    {
        do {
            let fixtureA = try ProductionAccessFixture()
            let fixtureB = try ProductionAccessFixture()
            defer { fixtureA.remove() }
            defer { fixtureB.remove() }
            let controllerA = try fixtureA.controller()
            let controllerB = try fixtureB.controller()
            let ticketA = try await controllerA.issueRegistrationTicket()
            _ = try await controllerB.issueRegistrationTicket()
            do {
                _ = try await controllerB.registerDevice(ticketA)
                XCTFail("A registration ticket crossed roots")
            } catch {
                XCTAssertEqual(
                    error as? JournalProductionAccessError,
                    .staleTicket
                )
            }
        }

        do {
            let fixture = try ProductionAccessFixture()
            defer { fixture.remove() }
            let controller = try fixture.controller()
            let ticket = try await controller.issueRegistrationTicket()
            let registry = try fixture.composition.makeProductionWriterRegistry()
            let other = String(repeating: "b", count: 64)
            try await registry.register(
                JournalWriterDeviceRegistration(
                    acknowledgement: JournalWriterDeviceAcknowledgement(
                        deviceIdentityDigest: other,
                        appBuild: fixture.build,
                        protocolVersion: .branchSnapshotV4
                    ),
                    registrationID: UUID(),
                    registeredAt: Date(timeIntervalSince1970: 101)
                )
            )
            do {
                _ = try await controller.registerDevice(ticket)
                XCTFail("A stale registry generation accepted registration")
            } catch {
                XCTAssertEqual(
                    error as? JournalProductionAccessError,
                    .staleTicket
                )
            }
        }

        do {
            let fixture = try ProductionAccessFixture()
            defer { fixture.remove() }
            let controller = try fixture.controller()
            let ticket = try await controller.issueRegistrationTicket()
            _ = try await controller.registerDevice(ticket)
            do {
                _ = try await controller.registerDevice(ticket)
                XCTFail("A consumed registration ticket replayed")
            } catch {
                XCTAssertEqual(
                    error as? JournalProductionAccessError,
                    .replayedTicket
                )
            }
        }
    }

    func testApprovalRequiresCurrentRegistrationBoundToRetainedRoot()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let original = try fixture.controller()
        _ = try await fixture.register(original)

        // Model File Provider rematerializing the same logical shared tree at
        // a new local descriptor identity between registration and approval.
        let replacementRoot = fixture.container.appendingPathComponent(
            "rematerialized-journal",
            isDirectory: true
        )
        let replacementRepositories = fixture.container.appendingPathComponent(
            "rematerialized-repositories",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: replacementRoot,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: replacementRepositories,
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(
            at: fixture.root.appendingPathComponent(
                ".localjournal",
                isDirectory: true
            ),
            to: replacementRoot.appendingPathComponent(
                ".localjournal",
                isDirectory: true
            )
        )

        let replacementRootID = try JournalRootID.descriptorAnchored(
            at: replacementRoot
        )
        let replacementSupport = try JournalRepositorySupportLocation(
            rootID: replacementRootID,
            repositoriesRootURL: replacementRepositories
        )
        let replacementComposition = try JournalRepositoryComposition(
            journalRootURL: replacementRoot,
            supportLocation: replacementSupport,
            requiredRootID: replacementRootID,
            canonicalAccessCoordinator: nil
        )
        let replacementContext = JournalRepositoryWriterContext(
            writerID: "fixture-writer",
            currentBuild: fixture.build,
            deviceIdentityDigest: fixture.device,
            rootIdentityDigest: replacementRootID.opaqueValue,
            clock: fixture.clock
        )
        let replacement = try JournalProductionAccessController(
            composition: replacementComposition,
            writerContext: replacementContext,
            backupProvider: FixedBackupProvider(mode: .ready),
            clock: fixture.clock,
            faultInjector: nil
        )

        let replacementInspection = await replacement.inspect()
        XCTAssertEqual(replacementInspection.phase, .blocked)
        XCTAssertTrue(
            replacementInspection.blockers.contains(
                .currentDeviceRegistrationRequired
            )
        )

        do {
            _ = try await replacement.issueApprovalTicket(
                fixture.approvalRequest()
            )
            XCTFail("Approval accepted a registration bound to an old root")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .blocked(.currentDeviceRegistrationRequired)
            )
        }

        let registration = try await replacement.issueRegistrationTicket(
            replacingCurrentRegistration: true
        )
        _ = try await replacement.registerDevice(registration)
        let approval = try await replacement.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let activated = try await replacement.activate(approval)
        XCTAssertTrue(activated.isWritable)
    }

    func testDurableRegistrationSubmissionResumesExactRequestAfterRelaunch()
        async throws
    {
        for stage in [
            JournalProductionAccessFaultPoint.afterRegistrationIntentPersist,
            .afterRegistryRegistration,
        ] {
            let fixture = try ProductionAccessFixture()
            defer { fixture.remove() }
            let fault = OneShotProductionAccessFault(stage)
            let interrupted = try fixture.controller(
                faultInjector: fault.inject
            )
            let ticket = try await interrupted.issueRegistrationTicket()
            do {
                _ = try await interrupted.registerDevice(ticket)
                XCTFail("Registration fault \(stage) did not interrupt")
            } catch {
                XCTAssertEqual(error as? ProductionAccessTestError, .interrupted)
            }

            let relaunched = try fixture.controller()
            let resumed = try await relaunched.resumeRegistration()
            XCTAssertEqual(resumed.phase, .approvalRequired)
            guard case .available(let status) = resumed.registry.status else {
                return XCTFail("Registry unavailable after \(stage)")
            }
            XCTAssertEqual(
                status.registrations.map(\.deviceIdentityDigest),
                [fixture.device]
            )
        }
    }

    func testIssuedRegistrationTicketCrashDoesNotAutoRegister() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let fault = OneShotProductionAccessFault(
            .afterRegistrationTicketPersist
        )
        let interrupted = try fixture.controller(faultInjector: fault.inject)
        do {
            _ = try await interrupted.issueRegistrationTicket()
            XCTFail("Registration ticket fault did not interrupt")
        } catch {
            XCTAssertEqual(error as? ProductionAccessTestError, .interrupted)
        }

        let relaunched = try fixture.controller()
        let resumed = try await relaunched.resumeRegistration()
        XCTAssertEqual(resumed.phase, .prepareDevices)
        guard case .available(let status) = resumed.registry.status else {
            return XCTFail("Registry unavailable")
        }
        XCTAssertTrue(status.registrations.isEmpty)
    }

    func testHappyPathEagerlyBaselinesEveryEntryThenExposesLiveService()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-02")
        _ = try await fixture.seed(date: "2026-09-03")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )

        let activated = try await controller.activate(ticket)

        XCTAssertEqual(activated.phase, .writable)
        XCTAssertTrue(activated.isWritable)
        XCTAssertEqual(activated.canonicalEntryCount, 2)
        XCTAssertEqual(activated.baselineEntryCount, 2)
        let branches = try fixture.composition.branchLog.load()
        XCTAssertEqual(branches.events.count, 2)
        XCTAssertTrue(branches.events.allSatisfy { $0.projection == nil })

        let service = try await controller.makeMutationService()
        let created = await service.create(
            dateString: "2026-09-04",
            title: "new",
            body: "new"
        )
        guard case .committed = created else {
            return XCTFail("The fully gated live service did not write: \(created)")
        }
        do {
            _ = try await controller.activate(ticket)
            XCTFail("A consumed ticket was replayed")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .replayedTicket
            )
        }
    }

    func testTicketRequiresEveryNamedV4DeviceAndExactRegistrySnapshot()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-05")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let missing = String(repeating: "b", count: 64)

        do {
            _ = try await controller.issueApprovalTicket(
                JournalProductionApprovalRequest(
                    requiredDeviceIdentityDigests: [fixture.device, missing],
                    minimumCompatibleBuild: fixture.build
                )
            )
            XCTFail("A missing required device produced a ticket")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .blocked(.requiredDeviceRegistrationMissing)
            )
        }

        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let externalRegistry = try fixture.composition.makeProductionWriterRegistry()
        try await externalRegistry.register(
            fixture.registration(
                registrationID: UUID(),
                registeredAt: Date(timeIntervalSince1970: 400),
                explicitReplacementID: UUID()
            )
        )
        do {
            _ = try await controller.activate(ticket)
            XCTFail("A changed registration snapshot accepted a stale ticket")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .staleTicket
            )
        }
    }

    func testCanonicalInventoryChangeStalesTicketBeforeApprovalWrite()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-06")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )

        _ = try await fixture.seed(date: "2026-09-07")

        do {
            _ = try await controller.activate(ticket)
            XCTFail("A changed canonical inventory accepted a stale ticket")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .staleTicket
            )
        }
        let registryActor = try fixture.composition.makeProductionWriterRegistry()
        guard case .available(let registry) = await registryActor.status() else {
            return XCTFail("Registry became unavailable")
        }
        XCTAssertEqual(registry.activationState, .notActivated)
    }

    func testBackupEvidenceMustBindExactRootAndScanGeneration() async throws {
        for readiness in [
            FixedBackupProvider.Mode.blocked(.notReady),
            .wrongRoot,
            .staleGeneration,
        ] {
            let fixture = try ProductionAccessFixture()
            defer { fixture.remove() }
            _ = try await fixture.seed(date: "2026-09-08")
            let controller = try fixture.controller(
                backupProvider: FixedBackupProvider(mode: readiness)
            )
            _ = try await fixture.register(controller)

            do {
                _ = try await controller.issueApprovalTicket(
                    fixture.approvalRequest()
                )
                XCTFail("Unbound backup evidence produced a ticket")
            } catch {
                guard case .blocked(.backup) = error as? JournalProductionAccessError else {
                    return XCTFail("Unexpected backup gate error: \(error)")
                }
            }
        }
    }

    func testBackupGatesActivationAndLateBaselineButNotEveryV4Write()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-14")
        let activating = try fixture.controller()
        _ = try await fixture.register(activating)
        let ticket = try await activating.issueApprovalTicket(
            fixture.approvalRequest()
        )
        _ = try await activating.activate(ticket)

        let noLocalBackup = try fixture.controller(
            backupProvider: FixedBackupProvider(
                mode: .blocked(.notConfigured)
            )
        )
        let crossDevice = await noLocalBackup.inspect()
        XCTAssertEqual(crossDevice.phase, .writable)
        let service = try await noLocalBackup.makeMutationService()
        guard case .committed = await service.create(
            dateString: "2026-09-15",
            title: "v4",
            body: "v4"
        ) else {
            return XCTFail("A normal v4 write required a new external backup")
        }
        let postWrite = await noLocalBackup.inspect()
        XCTAssertEqual(postWrite.phase, .writable)

        // An out-of-band/late canonical entry has no branch head. It expands
        // bootstrap coverage and therefore requires fresh exact backup
        // evidence before the controller may resume.
        _ = try await fixture.seed(date: "2026-09-16")
        let late = await noLocalBackup.inspect()
        XCTAssertEqual(late.phase, .baselineBootstrap)
        XCTAssertTrue(late.blockers.contains(.baselineIncomplete))
        XCTAssertTrue(late.blockers.contains(.backup(.notConfigured)))
        do {
            _ = try await noLocalBackup.resumeActivation()
            XCTFail("Late baseline expansion bypassed backup readiness")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .blocked(.backup(.notConfigured))
            )
        }
    }

    func testHealthyWriterChecksSkipUnrequiredBackupValidation() async throws {
        // Backup readiness re-hashes the whole automatic backup. Once the
        // journal is activated with complete coverage nothing consumes it, so
        // launch and foreground checks must not pay for it on every pass.
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-17")
        let provider = CountingBackupProvider()
        let controller = try fixture.controller(backupProvider: provider)
        _ = try await fixture.register(controller)
        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )
        let activation = try await controller.activate(ticket)
        XCTAssertTrue(activation.isWritable)
        let afterActivation = provider.count
        XCTAssertGreaterThan(afterActivation, 0)

        let inspected = await controller.inspect()
        XCTAssertTrue(inspected.isWritable)
        let resumed = try await controller.resumeActivation()
        XCTAssertTrue(resumed.isWritable)
        _ = try await controller.makeMutationRepository()
        XCTAssertEqual(provider.count, afterActivation)

        // A late untracked entry requires fresh evidence again.
        _ = try await fixture.seed(date: "2026-09-18")
        let late = await controller.inspect()
        XCTAssertEqual(late.phase, .baselineBootstrap)
        XCTAssertGreaterThan(provider.count, afterActivation)
    }

    func testUnverifiedBranchHistoryIsExplainedAndStillLetsANewDeviceRegister()
        async throws
    {
        // The July stall: another device's revision failed this device's
        // history check. Inspection reported a readable registry as
        // "temporarily unavailable", so the new install never registered and
        // the app said iCloud was still downloading.
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let initial = try await fixture.seed(date: "2026-09-22")
        let writer = try fixture.controller()
        _ = try await fixture.register(writer)
        let ticket = try await writer.issueApprovalTicket(
            fixture.approvalRequest()
        )
        _ = try await writer.activate(ticket)
        let service = try await writer.makeMutationService()
        guard case .committed(let changes) = await service.saveText(
            base: initial,
            title: "Edited",
            body: "Edited body"
        ), let edited = changes.upserts.first else {
            return XCTFail("The approved writer did not commit")
        }
        let editEvent = try XCTUnwrap(
            try fixture.composition.branchLog.load().events.first {
                $0.operationID == edited.revision.operationID
            }
        )
        _ = try fixture.installOfflineSibling(
            base: edited,
            parentHash: editEvent.selfHash,
            authorizationWitness: editEvent,
            writerAcknowledgement: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: String(repeating: "c", count: 64),
                appBuild: fixture.build,
                protocolVersion: .branchSnapshotV4
            ),
            body: "Unapproved writer"
        )

        let newDevice = String(repeating: "b", count: 64)
        let newInstall = try fixture.controller(deviceIdentityDigest: newDevice)
        let blocked = await newInstall.inspect()
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertEqual(blocked.blockers, [.branchHistoryUnverified])
        XCTAssertNotNil(blocked.registryGeneration)
        guard case .available(let before) = blocked.registry.status else {
            return XCTFail("A readable registry was reported unavailable")
        }
        XCTAssertFalse(before.registrations.contains {
            $0.deviceIdentityDigest == newDevice
        })

        let registered = try await fixture.register(newInstall)
        XCTAssertEqual(registered.blockers, [.branchHistoryUnverified])
        guard case .available(let after) = registered.registry.status else {
            return XCTFail("Registration lost the registry read")
        }
        XCTAssertTrue(after.registrations.contains {
            $0.deviceIdentityDigest == newDevice
        })
    }

    func testDamagedRegistryIsNotReportedAsAnICloudWait() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-23")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )
        _ = try await controller.activate(ticket)
        try Data("{not-json".utf8).write(
            to: fixture.root.appendingPathComponent(
                ".localjournal/writer-capabilities/v2/events/\(String(repeating: "d", count: 64)).json"
            )
        )

        let damaged = await controller.inspect()
        XCTAssertEqual(damaged.phase, .blocked)
        XCTAssertTrue(damaged.blockers.contains(.registry(.malformedRegistry)))
        XCTAssertFalse(
            damaged.blockers.contains(.registrySnapshotUnavailable),
            "A wait-like blocker next to a damaged registry read as syncing forever"
        )
    }

    func testConflictArtifactsExposeOnlyImportAndArchiveThenRestoreWriting()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let entry = try await fixture.seed(date: "2026-09-09")
        try fixture.installConflictCopy(of: entry)
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )

        let result = try await controller.activate(ticket)

        XCTAssertEqual(result.phase, .conflictRemediation)
        XCTAssertEqual(result.baselineEntryCount, 1)
        XCTAssertTrue(result.blockers.contains(.conflictsPresent))
        do {
            _ = try await controller.makeMutationService()
            XCTFail("Conflict artifacts exposed an ordinary mutation service")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .blocked(.conflictsPresent)
            )
        }
        let inbox = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        let artifact = try XCTUnwrap(inbox.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: inbox.generation
        )
        let independentScanner = try JournalConflictInboxScanner(rootURL: fixture.root)
        XCTAssertEqual(try independentScanner.scan().generation, inbox.generation)
        XCTAssertNotNil(independentScanner.importMaterial(for: selection))
        let conflictResolution = await controller.importAndArchiveConflict(selection)
        guard case .resolved(let changes, sourceArchived: true) = conflictResolution else {
            return XCTFail(
                "Conflict import and archive did not resolve: \(conflictResolution)"
            )
        }
        XCTAssertEqual(changes.upserts.count, 1)
        let afterImport = await controller.inspect()
        XCTAssertEqual(afterImport.phase, .writable)
        XCTAssertEqual(afterImport.conflictArtifactCount, 0)
        XCTAssertTrue(afterImport.blockers.isEmpty)
        _ = try await controller.makeMutationService()
        XCTAssertEqual(
            try JournalConflictInboxScanner(rootURL: fixture.root).scan().artifacts.count,
            0
        )
        let rootTree = try treeSnapshot(fixture.root)
        let archived = rootTree.keys.filter {
            $0.contains("conflict-archive/v1/")
        }
        XCTAssertEqual(archived.count, 2, "Unexpected tree: \(rootTree.keys.sorted())")
    }

    func testExistingBranchConflictFailsClosedBeforeApproval() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let initial = try await fixture.seed(date: "2026-09-10")
        _ = try fixture.composition.branchLog.append(
            JournalEntryBranchEvent.deterministicBaseline(for: initial)
        )
        let changed = try await fixture.legacySave(
            initial,
            title: "changed",
            body: "changed"
        )
        _ = try fixture.composition.branchLog.append(
            JournalEntryBranchEvent.deterministicBaseline(for: changed)
        )
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)

        do {
            _ = try await controller.issueApprovalTicket(
                fixture.approvalRequest()
            )
            XCTFail("A divergent branch produced an approval ticket")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .blocked(.branchConflict)
            )
        }
    }

    func testActivatedBranchConflictExposesOnlyNarrowResolverThenRestoresWriting()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let initial = try await fixture.seed(date: "2026-09-19")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )
        _ = try await controller.activate(ticket)
        let ordinary = try await controller.makeMutationService()
        let localResolution = await ordinary.saveText(
            base: initial,
            title: "Local offline",
            body: "Local offline body"
        )
        guard case .committed(let localChanges) = localResolution,
              let local = localChanges.upserts.first else {
            return XCTFail("Local V4 edit did not commit: \(localResolution)")
        }
        let afterLocal = try fixture.composition.branchLog.load()
        let localEvent = try XCTUnwrap(
            afterLocal.events.first {
                $0.operationID == local.revision.operationID
            }
        )
        let parentHash = try XCTUnwrap(localEvent.parentEventHashes.first)
        let remoteEvent = try fixture.installOfflineSibling(
            base: initial,
            parentHash: parentHash,
            authorizationWitness: localEvent,
            body: "Remote offline body"
        )

        // The fork holds only its entry: the journal stays writable, the
        // forked entry refuses ordinary writes until it is merged.
        let held = await controller.inspect()
        XCTAssertEqual(held.phase, .writable)
        XCTAssertTrue(held.blockers.isEmpty)
        XCTAssertEqual(
            held.entryHolds,
            [JournalProductionEntryHold(entryID: initial.id, reason: .branchConflict)]
        )
        let beside = try await controller.makeMutationService()
        let forkedSave = await beside.saveText(
            base: local,
            title: "Must wait for the merge",
            body: "Must wait for the merge"
        )
        guard case .rejected(let forkRejection) = forkedSave else {
            return XCTFail("A forked entry accepted an ordinary save: \(forkedSave)")
        }
        XCTAssertEqual(forkRejection.code, .branchConflict)
        let created = await beside.create(
            dateString: "2026-09-22",
            title: "Beside a fork",
            body: "Beside a fork"
        )
        guard case .committed = created else {
            return XCTFail("A fork on another entry blocked a create: \(created)")
        }

        let resolver = try await controller.makeBranchConflictResolutionService()
        let branches = try fixture.composition.branchLog.load()
        let conflict = try XCTUnwrap(branches.conflicts.first)
        let mergedBody = "Local offline body\n\nRemote offline body"
        let resolution = JournalBranchResolution.snapshot(
            JournalBranchResolutionContent(
                locator: initial.locator,
                title: "Merged offline",
                body: mergedBody,
                isStarred: true,
                pinnedMedia: [],
                hiddenMedia: [],
                mediaRefs: [],
                isTrashed: false
            )
        )
        let outcome = await resolver.resolve(
            entryID: initial.id,
            expectedHeadHashes: conflict.heads.map(\.eventHash).sorted(),
            expectedLocators: branches.historicalLocators(for: initial.id),
            resolution: resolution
        )
        guard case .committed(let changes) = outcome,
              let merged = changes.upserts.first else {
            return XCTFail("The narrow branch resolver did not commit: \(outcome)")
        }
        XCTAssertEqual(merged.entry.body, mergedBody)
        XCTAssertTrue(merged.entry.sidecar.isStarred)

        let completed = try fixture.composition.branchLog.load()
        XCTAssertTrue(completed.conflicts.isEmpty)
        let merge = try XCTUnwrap(
            completed.heads(for: initial.id).first?.event
        )
        XCTAssertEqual(
            merge.parentEventHashes,
            [localEvent.selfHash, remoteEvent.selfHash].sorted()
        )
        let restored = await controller.inspect()
        XCTAssertTrue(restored.isWritable)
        _ = try await controller.makeMutationService()
    }

    func testActivatedMultipleBranchConflictsResolveOneAtATime()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let first = try await fixture.seed(date: "2026-09-20")
        let second = try await fixture.seed(date: "2026-09-21")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        let ticket = try await controller.issueApprovalTicket(
            fixture.approvalRequest()
        )
        _ = try await controller.activate(ticket)
        let ordinary = try await controller.makeMutationService()

        let firstLocalResult = await ordinary.saveText(
            base: first,
            title: "First local",
            body: "First local body"
        )
        guard case .committed(let firstChanges) = firstLocalResult,
              let firstLocal = firstChanges.upserts.first else {
            return XCTFail("First local edit did not commit: \(firstLocalResult)")
        }
        let secondLocalResult = await ordinary.saveText(
            base: second,
            title: "Second local",
            body: "Second local body"
        )
        guard case .committed(let secondChanges) = secondLocalResult,
              let secondLocal = secondChanges.upserts.first else {
            return XCTFail("Second local edit did not commit: \(secondLocalResult)")
        }

        let localBranches = try fixture.composition.branchLog.load()
        let firstLocalEvent = try XCTUnwrap(
            localBranches.events.first {
                $0.operationID == firstLocal.revision.operationID
            }
        )
        let secondLocalEvent = try XCTUnwrap(
            localBranches.events.first {
                $0.operationID == secondLocal.revision.operationID
            }
        )
        _ = try fixture.installOfflineSibling(
            base: first,
            parentHash: try XCTUnwrap(
                firstLocalEvent.parentEventHashes.first
            ),
            authorizationWitness: firstLocalEvent,
            body: "First remote body"
        )
        _ = try fixture.installOfflineSibling(
            base: second,
            parentHash: try XCTUnwrap(
                secondLocalEvent.parentEventHashes.first
            ),
            authorizationWitness: secondLocalEvent,
            body: "Second remote body"
        )

        var branches = try fixture.composition.branchLog.load()
        XCTAssertEqual(branches.conflicts.count, 2)
        let firstConflict = try XCTUnwrap(
            branches.conflicts.first { $0.entryID == first.id }
        )
        let firstResolver = try await controller
            .makeBranchConflictResolutionService()
        let firstOutcome = await firstResolver.resolve(
            entryID: first.id,
            expectedHeadHashes: firstConflict.heads.map(\.eventHash).sorted(),
            expectedLocators: branches.historicalLocators(for: first.id),
            resolution: .snapshot(
                JournalBranchResolutionContent(
                    locator: first.locator,
                    title: "First merged",
                    body: "First local body\n\nFirst remote body",
                    isStarred: false,
                    pinnedMedia: [],
                    hiddenMedia: [],
                    mediaRefs: [],
                    isTrashed: false
                )
            )
        )
        guard case .committed = firstOutcome else {
            return XCTFail("First conflict did not resolve: \(firstOutcome)")
        }

        let stillHeld = await controller.inspect()
        XCTAssertEqual(stillHeld.phase, .writable)
        XCTAssertTrue(stillHeld.blockers.isEmpty)
        XCTAssertEqual(
            stillHeld.entryHolds,
            [JournalProductionEntryHold(entryID: second.id, reason: .branchConflict)]
        )
        branches = try fixture.composition.branchLog.load()
        XCTAssertEqual(branches.conflicts.map(\.entryID), [second.id])

        let secondConflict = try XCTUnwrap(branches.conflicts.first)
        let secondResolver = try await controller
            .makeBranchConflictResolutionService()
        let secondOutcome = await secondResolver.resolve(
            entryID: second.id,
            expectedHeadHashes: secondConflict.heads.map(\.eventHash).sorted(),
            expectedLocators: branches.historicalLocators(for: second.id),
            resolution: .snapshot(
                JournalBranchResolutionContent(
                    locator: second.locator,
                    title: "Second merged",
                    body: "Second local body\n\nSecond remote body",
                    isStarred: false,
                    pinnedMedia: [],
                    hiddenMedia: [],
                    mediaRefs: [],
                    isTrashed: false
                )
            )
        )
        guard case .committed = secondOutcome else {
            return XCTFail("Second conflict did not resolve: \(secondOutcome)")
        }

        XCTAssertTrue(try fixture.composition.branchLog.load().conflicts.isEmpty)
        let restored = await controller.inspect()
        XCTAssertTrue(restored.isWritable)
        _ = try await controller.makeMutationService()
    }

    func testForkWhoseFilesMatchNeitherVersionCanStillBeMerged()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let initial = try await fixture.seed(date: "2026-09-23")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        _ = try await controller.activate(
            try await controller.issueApprovalTicket(fixture.approvalRequest())
        )
        let ordinary = try await controller.makeMutationService()
        guard case .committed(let localChanges) = await ordinary.saveText(
            base: initial,
            title: "Local",
            body: "Local body"
        ), let local = localChanges.upserts.first else {
            return XCTFail("Local V4 edit did not commit")
        }
        let localEvent = try XCTUnwrap(
            try fixture.composition.branchLog.load().events.first {
                $0.operationID == local.revision.operationID
            }
        )
        let remoteEvent = try fixture.installOfflineSibling(
            base: initial,
            parentHash: try XCTUnwrap(localEvent.parentEventHashes.first),
            authorizationWitness: localEvent,
            body: "Remote body"
        )
        // Each half of the pair came from a different device.
        let remoteMarkdown = try XCTUnwrap(
            remoteEvent.projection?.mutations.first {
                $0.relativePath.hasSuffix(".md")
            }?.newData
        )
        try remoteMarkdown.write(
            to: fixture.componentURL(for: initial, extension: "md")
        )

        let held = await controller.inspect()
        XCTAssertTrue(held.isWritable)
        XCTAssertEqual(
            held.entryHolds,
            [JournalProductionEntryHold(entryID: initial.id, reason: .branchConflict)]
        )
        let resolver = try await controller.makeBranchConflictResolutionService()
        let branches = try fixture.composition.branchLog.load()
        let conflict = try XCTUnwrap(branches.conflicts.first)
        let outcome = await resolver.resolve(
            entryID: initial.id,
            expectedHeadHashes: conflict.heads.map(\.eventHash).sorted(),
            expectedLocators: branches.historicalLocators(for: initial.id),
            resolution: .snapshot(
                JournalBranchResolutionContent(
                    locator: initial.locator,
                    title: "Merged",
                    body: JournalBranchTextMerge.merge(["Remote body", "Local body"]),
                    isStarred: false,
                    pinnedMedia: [],
                    hiddenMedia: [],
                    mediaRefs: [],
                    isTrashed: false
                )
            )
        )
        guard case .committed(let changes) = outcome,
              let merged = changes.upserts.first else {
            return XCTFail("The mixed-file fork could not be merged: \(outcome)")
        }
        XCTAssertEqual(merged.entry.body, "Local body\n\nRemote body")
        let restored = await controller.inspect()
        XCTAssertTrue(restored.isWritable)
        XCTAssertTrue(restored.entryHolds.isEmpty)
    }

    func testHalfDeliveredPairHoldsOnlyItsEntry() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let arriving = try await fixture.seed(date: "2026-09-24")
        let neighbor = try await fixture.seed(date: "2026-09-25")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        _ = try await controller.activate(
            try await controller.issueApprovalTicket(fixture.approvalRequest())
        )
        try FileManager.default.removeItem(
            at: fixture.componentURL(for: arriving, extension: "md")
        )

        let access = await controller.inspect()
        XCTAssertTrue(access.isWritable)
        XCTAssertTrue(access.blockers.isEmpty)
        // One hold, on the entry itself (not also on the half's storage ID).
        XCTAssertEqual(
            access.entryHolds,
            [JournalProductionEntryHold(entryID: arriving.id, reason: .arriving)]
        )
        let mutations = try await controller.makeMutationService()
        guard case .committed = await mutations.saveText(
            base: neighbor,
            title: "Neighbor",
            body: "Edited while another entry arrives"
        ) else {
            return XCTFail("A half-delivered pair blocked another entry")
        }
        guard case .rejected = await mutations.saveText(
            base: arriving,
            title: "Must wait",
            body: "Must wait"
        ) else {
            return XCTFail("A half-delivered pair accepted a write")
        }
        // The steady state never archives a branch-managed entry's half.
        let inbox = try await controller.canonicalDiagnosticInbox()
        XCTAssertFalse(inbox.artifacts.isEmpty)
        XCTAssertTrue(inbox.artifacts.allSatisfy { $0.state == .blocked })
    }

    func testInterruptedBatchOutboxIsReplayedOnResumeInsteadOfBlocking()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let first = try await fixture.seed(date: "2026-09-26")
        let second = try await fixture.seed(date: "2026-09-27")
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)
        _ = try await controller.activate(
            try await controller.issueApprovalTicket(fixture.approvalRequest())
        )

        // The app is killed after the outbox record and the first batch
        // member are durable, before the second member is appended.
        let live = await (try fixture.composition.makeProductionWriterRegistry())
            .inspect(
                for: JournalWriterDeviceAcknowledgement(
                    deviceIdentityDigest: fixture.device,
                    appBuild: fixture.build,
                    protocolVersion: .branchSnapshotV4
                )
            )
        guard case .activated(let activation) = live.resolution else {
            return XCTFail("The fixture journal was not activated")
        }
        let latch = ProductionBranchFaultLatch()
        let interrupted = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: fixture.composition.canonicalFileSystem,
            writerPolicy: .activated(activation),
            writerContext: fixture.context,
            writerCapabilityBinding: .isolatedTestingWithoutFence,
            transactionCoordinator: fixture.composition.transactionEngine,
            exclusiveLock: fixture.composition.repositoryLock,
            branchLog: try JournalEntryBranchLog(
                testingRootURL: fixture.root,
                faultInjector: { point in
                    if point == .afterParentDirectorySync, latch.takeOnce() {
                        throw ProductionAccessTestError.interrupted
                    }
                }
            ),
            branchOutbox: fixture.composition.branchOutbox,
            branchHistoryValidator: fixture.composition.branchHistoryValidator,
            canonicalAccessCoordinator: fixture.composition.canonicalAccessCoordinator
        )
        let batch = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [first, second].map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: .moveToTrash
        )
        guard case .pending = await interrupted.batch(batch) else {
            return XCTFail("The injected crash did not interrupt the batch")
        }
        XCTAssertEqual(try fixture.composition.branchOutbox.load().count, 1)

        let blocked = await controller.inspect()
        XCTAssertEqual(blocked.blockers, [.branchOutboxPending])

        let resumed = try await controller.resumeActivation()
        XCTAssertTrue(resumed.isWritable)
        XCTAssertTrue(resumed.entryHolds.isEmpty)
        XCTAssertTrue(try fixture.composition.branchOutbox.load().isEmpty)
        let snapshot = try await controller.makeReadOnlyRepository().snapshot()
        XCTAssertEqual(
            Set(snapshot.trash.map(\.id)),
            Set([first.id, second.id])
        )
        XCTAssertTrue(snapshot.active.isEmpty)
    }

    func testExistingCanonicalDivergenceFailsClosedBeforeApproval()
        async throws
    {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        let initial = try await fixture.seed(date: "2026-09-18")
        _ = try fixture.composition.branchLog.append(
            JournalEntryBranchEvent.deterministicBaseline(for: initial)
        )
        _ = try await fixture.legacySave(
            initial,
            title: "external",
            body: "external"
        )
        let controller = try fixture.controller()
        _ = try await fixture.register(controller)

        let inspection = await controller.inspect()
        XCTAssertTrue(inspection.blockers.contains(.canonicalDivergence))
        do {
            _ = try await controller.issueApprovalTicket(
                fixture.approvalRequest()
            )
            XCTFail("Canonical divergence produced an approval ticket")
        } catch {
            XCTAssertEqual(
                error as? JournalProductionAccessError,
                .blocked(.canonicalDivergence)
            )
        }
    }

    func testEveryDurableActivationStageResumesAfterRelaunch() async throws {
        let stages: [JournalProductionAccessFaultPoint] = [
            .afterApprovalIntentPersist,
            .afterRegistryApproval,
            .afterBootstrapIntentPersist,
            .afterTransactionRecovery,
            .afterBaselineAppend(1),
            .beforeBaselineCompletePersist,
        ]
        for stage in stages {
            let fixture = try ProductionAccessFixture()
            defer { fixture.remove() }
            _ = try await fixture.seed(date: "2026-09-11")
            _ = try await fixture.seed(date: "2026-09-12")
            let fault = OneShotProductionAccessFault(stage)
            let interrupted = try fixture.controller(
                faultInjector: fault.inject
            )
            _ = try await fixture.register(interrupted)
            let ticket = try await interrupted.issueApprovalTicket(
                fixture.approvalRequest()
            )

            do {
                _ = try await interrupted.activate(ticket)
                XCTFail("Fault \(stage) did not interrupt activation")
            } catch {
                XCTAssertEqual(error as? ProductionAccessTestError, .interrupted)
            }

            let relaunched = try fixture.controller()
            let resumed = try await relaunched.resumeActivation()
            XCTAssertEqual(resumed.phase, .writable, "Failed stage: \(stage)")
            XCTAssertEqual(resumed.baselineEntryCount, 2, "Failed stage: \(stage)")
            XCTAssertEqual(
                try fixture.composition.branchLog.load().events.count,
                2,
                "Resume must not duplicate deterministic baselines: \(stage)"
            )
        }
    }

    func testIssuedTicketCrashNeverAutoApprovesOnRelaunch() async throws {
        let fixture = try ProductionAccessFixture()
        defer { fixture.remove() }
        _ = try await fixture.seed(date: "2026-09-13")
        let fault = OneShotProductionAccessFault(.afterTicketPersist)
        let controller = try fixture.controller(faultInjector: fault.inject)
        _ = try await fixture.register(controller)
        do {
            _ = try await controller.issueApprovalTicket(
                fixture.approvalRequest()
            )
            XCTFail("Ticket persistence fault did not interrupt")
        } catch {
            XCTAssertEqual(error as? ProductionAccessTestError, .interrupted)
        }

        let relaunched = try fixture.controller()
        let resumed = try await relaunched.resumeActivation()
        XCTAssertEqual(resumed.phase, .approvalRequired)
        guard case .available(let registry) = resumed.registry.status else {
            return XCTFail("Registry unavailable")
        }
        XCTAssertEqual(registry.activationState, .notActivated)
        XCTAssertTrue(try fixture.composition.branchLog.load().events.isEmpty)
    }
}

private final class ProductionAccessFixture: @unchecked Sendable {
    let container: URL
    let root: URL
    let repositories: URL
    let rootID: JournalRootID
    let support: JournalRepositorySupportLocation
    let composition: JournalRepositoryComposition
    let context: JournalRepositoryWriterContext
    let device = String(repeating: "a", count: 64)
    let build = 100
    let clock = FixedProductionAccessClock(
        date: Date(timeIntervalSince1970: 300)
    )

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalProductionAccess-\(UUID().uuidString)",
            isDirectory: true
        )
        root = container.appendingPathComponent("journal", isDirectory: true)
        repositories = container.appendingPathComponent(
            "repositories",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: repositories,
            withIntermediateDirectories: true
        )
        rootID = try JournalRootID.descriptorAnchored(at: root)
        support = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )
        composition = try JournalRepositoryComposition(
            journalRootURL: root,
            supportLocation: support,
            requiredRootID: rootID,
            canonicalAccessCoordinator: nil
        )
        context = JournalRepositoryWriterContext(
            writerID: "fixture-writer",
            currentBuild: build,
            deviceIdentityDigest: device,
            rootIdentityDigest: rootID.opaqueValue,
            clock: clock
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }

    func controller(
        backupProvider: any JournalProductionBackupReadinessProviding =
            FixedBackupProvider(mode: .ready),
        faultInjector: JournalProductionAccessFaultInjector? = nil
    ) throws -> JournalProductionAccessController {
        try JournalProductionAccessController(
            composition: composition,
            writerContext: context,
            backupProvider: backupProvider,
            clock: clock,
            faultInjector: faultInjector
        )
    }

    func controller(
        build: Int,
        clock upgradedClock: any JournalRepositoryClock,
        backupProvider: any JournalProductionBackupReadinessProviding =
            FixedBackupProvider(mode: .ready)
    ) throws -> JournalProductionAccessController {
        let upgradedContext = JournalRepositoryWriterContext(
            writerID: "fixture-writer",
            currentBuild: build,
            deviceIdentityDigest: device,
            rootIdentityDigest: rootID.opaqueValue,
            clock: upgradedClock
        )
        return try JournalProductionAccessController(
            composition: composition,
            writerContext: upgradedContext,
            backupProvider: backupProvider,
            clock: upgradedClock,
            faultInjector: nil
        )
    }

    func controller(
        deviceIdentityDigest: String
    ) throws -> JournalProductionAccessController {
        try controller(
            deviceIdentityDigest: deviceIdentityDigest,
            build: build
        )
    }

    func controller(
        deviceIdentityDigest: String,
        build: Int
    ) throws -> JournalProductionAccessController {
        let deviceContext = JournalRepositoryWriterContext(
            writerID: "fixture-writer-\(deviceIdentityDigest.prefix(8))",
            currentBuild: build,
            deviceIdentityDigest: deviceIdentityDigest,
            rootIdentityDigest: rootID.opaqueValue,
            clock: clock
        )
        return try JournalProductionAccessController(
            composition: composition,
            writerContext: deviceContext,
            backupProvider: FixedBackupProvider(mode: .ready),
            clock: clock,
            faultInjector: nil
        )
    }

    func registration(
        registrationID: UUID = UUID(),
        registeredAt: Date = Date(timeIntervalSince1970: 100),
        explicitReplacementID: UUID? = nil
    ) -> JournalWriterDeviceRegistration {
        JournalWriterDeviceRegistration(
            acknowledgement: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: device,
                appBuild: build,
                protocolVersion: .branchSnapshotV4
            ),
            registrationID: registrationID,
            registeredAt: registeredAt,
            explicitReplacementID: explicitReplacementID
        )
    }

    func approvalRequest() -> JournalProductionApprovalRequest {
        JournalProductionApprovalRequest(
            requiredDeviceIdentityDigests: [device],
            minimumCompatibleBuild: build
        )
    }

    func register(
        _ controller: JournalProductionAccessController
    ) async throws -> JournalProductionAccessSnapshot {
        let ticket = try await controller.issueRegistrationTicket()
        return try await controller.registerDevice(ticket)
    }

    func seed(date: String) async throws -> VersionedEntry {
        let entryID = EntryID()
        return try appliedValue(
            await legacyRepository().create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: try StorageLocator.current(
                        entryID: entryID,
                        dateString: date
                    ),
                    title: "fixture",
                    body: "fixture"
                )
            )
        )
    }

    func legacySave(
        _ entry: VersionedEntry,
        title: String,
        body: String
    ) async throws -> VersionedEntry {
        try appliedValue(
            await legacyRepository().save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: entry.id,
                    expectedRevision: entry.revision,
                    title: title,
                    body: body
                )
            )
        )
    }

    func installConflictCopy(of entry: VersionedEntry) throws {
        let dateParts = entry.locator.dateString.split(separator: "-")
        guard dateParts.count == 3 else {
            throw ProductionAccessTestError.unexpectedResult
        }
        let sourceDirectory = root.appendingPathComponent(
            "entries/\(dateParts[0])/\(dateParts[1])",
            isDirectory: true
        )
        let sourceStem = sourceDirectory.appendingPathComponent(
            entry.locator.storageBasename
        )
        let conflictStem = sourceDirectory.appendingPathComponent(
            "\(entry.locator.storageBasename) 2"
        )
        try FileManager.default.copyItem(
            at: sourceStem.appendingPathExtension("md"),
            to: conflictStem.appendingPathExtension("md")
        )
        try FileManager.default.copyItem(
            at: sourceStem.appendingPathExtension("json"),
            to: conflictStem.appendingPathExtension("json")
        )
    }

    func installOfflineSibling(
        base: VersionedEntry,
        parentHash: String,
        authorizationWitness: JournalEntryBranchEvent,
        writerAcknowledgement: JournalWriterDeviceAcknowledgement? = nil,
        body: String
    ) throws -> JournalEntryBranchEvent {
        let operationID = UUID()
        let bodyDigest = JournalMarkdownCodec.bodyDigest(for: body)
        let persistedRevision = try base.entry.sidecar.revision.successor(
            writerID: "remote-offline-writer",
            operationID: operationID,
            observedDigest: bodyDigest
        )
        var sidecar = base.entry.sidecar
        sidecar.schemaVersion = JournalSidecar.latestSupportedSchemaVersion
        sidecar.title = "Remote offline"
        sidecar.lastEditedDevice = "remote-offline-writer"
        sidecar.updatedAt = Date(timeIntervalSince1970: 301)
        sidecar.logicalEntryID = base.id
        sidecar.revision = persistedRevision
        sidecar.markdownBodyDigest = bodyDigest
        let markdown = try JournalMarkdownCodec.encode(
            body: body,
            entryID: base.id,
            revision: persistedRevision
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let sidecarData = try encoder.encode(sidecar)
        var pair = Data("LocalJournalPairDigestV1\0".utf8)
        appendProductionPairLength(markdown.count, to: &pair)
        pair.append(markdown)
        appendProductionPairLength(sidecarData.count, to: &pair)
        pair.append(sidecarData)
        let revision = try Revision(
            entryID: base.id,
            locator: base.locator,
            persistedRevision: persistedRevision,
            observedDigest: JournalMarkdownCodec.bodyDigest(for: pair)
        )
        let versioned = VersionedEntry(
            id: base.id,
            entry: JournalEntry(
                date: base.entry.date,
                body: body,
                sidecar: sidecar,
                entryID: base.locator.storageBasename
            ),
            revision: revision,
            locator: base.locator
        )
        let parts = base.locator.dateString.split(separator: "-")
        let path = "entries/\(parts[0])/\(parts[1])/\(base.locator.storageBasename)"
        let projection = try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: "\(path).md",
                    newData: markdown
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: "\(path).json",
                    newData: sidecarData
                ),
            ]
        )
        let event = try JournalEntryBranchEvent.snapshot(
            operationID: operationID,
            semanticCommandDigest: JournalMarkdownCodec.bodyDigest(
                for: "remote-offline-semantic-\(operationID.uuidString)"
            ),
            entryID: base.id,
            parentEventHashes: [parentHash],
            authorizationLineage: authorizationWitness.authorizationLineage,
            writerAcknowledgement: writerAcknowledgement
                ?? authorizationWitness.writerAcknowledgement,
            projection: projection,
            content: try JournalEntryBranchContent(versionedEntry: versioned)
        )
        _ = try composition.branchLog.append(event)
        _ = try composition.branchLog.recordProjectionComplete(events: [event])
        return event
    }

    func componentURL(
        for entry: VersionedEntry,
        extension pathExtension: String
    ) -> URL {
        let parts = entry.locator.dateString.split(separator: "-")
        return root.appendingPathComponent(
            "entries/\(parts[0])/\(parts[1])/\(entry.locator.storageBasename).\(pathExtension)"
        )
    }

    func conflictComponentURL(
        for entry: VersionedEntry,
        extension pathExtension: String
    ) -> URL {
        let parts = entry.locator.dateString.split(separator: "-")
        return root.appendingPathComponent(
            "entries/\(parts[0])/\(parts[1])/\(entry.locator.storageBasename) 2.\(pathExtension)"
        )
    }

    private func legacyRepository() -> FileJournalRepository {
        composition.makeRepository(
            writerPolicy: .legacyCompatibleWrites,
            writerContext: context
        )
    }
}

private func appendProductionPairLength(_ count: Int, to data: inout Data) {
    var length = UInt64(count).bigEndian
    Swift.withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
}

private struct FixedBackupProvider:
    JournalProductionBackupReadinessProviding,
    Sendable
{
    enum Mode: Equatable, Sendable {
        case ready
        case blocked(JournalProductionBackupBlocker)
        case wrongRoot
        case staleGeneration
    }

    var mode: Mode

    func readiness(
        for requirement: JournalProductionBackupRequirement
    ) async -> JournalProductionBackupReadiness {
        switch mode {
        case .ready:
            return .ready(evidence(for: requirement))
        case .blocked(let blocker):
            return .blocked(blocker)
        case .wrongRoot:
            return .ready(
                JournalProductionBackupEvidence(
                    backupID: UUID(),
                    rootID: JournalRootID(identityMaterial: "wrong-root"),
                    scanGeneration: requirement.scanGeneration,
                    completedAt: Date(timeIntervalSince1970: 1)
                )
            )
        case .staleGeneration:
            return .ready(
                JournalProductionBackupEvidence(
                    backupID: UUID(),
                    rootID: requirement.rootID,
                    scanGeneration: JournalProductionScanGeneration(
                        rawValue: String(repeating: "f", count: 64)
                    ),
                    completedAt: Date(timeIntervalSince1970: 1)
                )
            )
        }
    }

    private func evidence(
        for requirement: JournalProductionBackupRequirement
    ) -> JournalProductionBackupEvidence {
        JournalProductionBackupEvidence(
            backupID: UUID(),
            rootID: requirement.rootID,
            scanGeneration: requirement.scanGeneration,
            completedAt: Date(timeIntervalSince1970: 1)
        )
    }
}

private final class CountingBackupProvider:
    JournalProductionBackupReadinessProviding,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storage = 0

    var count: Int { lock.withLock { storage } }

    func readiness(
        for requirement: JournalProductionBackupRequirement
    ) async -> JournalProductionBackupReadiness {
        lock.withLock { storage += 1 }
        return .ready(
            JournalProductionBackupEvidence(
                backupID: UUID(),
                rootID: requirement.rootID,
                scanGeneration: requirement.scanGeneration,
                completedAt: Date(timeIntervalSince1970: 1)
            )
        )
    }
}

private struct FixedProductionAccessClock: JournalRepositoryClock, Sendable {
    var date: Date
    func now() -> Date { date }
}

private enum ProductionAccessTestError: Error, Equatable {
    case interrupted
    case unexpectedResult
}

private final class ProductionBranchFaultLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var available = true

    func takeOnce() -> Bool {
        lock.withLock {
            guard available else { return false }
            available = false
            return true
        }
    }
}

private final class OneShotProductionAccessFault: @unchecked Sendable {
    private let lock = NSLock()
    private var target: JournalProductionAccessFaultPoint?

    init(_ target: JournalProductionAccessFaultPoint) {
        self.target = target
    }

    func inject(_ point: JournalProductionAccessFaultPoint) throws {
        let shouldThrow = lock.withLock { () -> Bool in
            guard target == point else { return false }
            target = nil
            return true
        }
        if shouldThrow { throw ProductionAccessTestError.interrupted }
    }
}

private final class OneShotCanonicalArchiveFault: @unchecked Sendable {
    private let lock = NSLock()
    private let predicate: @Sendable (JournalTransactionFaultPoint) -> Bool
    private var didFail = false

    init(
        predicate: @escaping @Sendable (JournalTransactionFaultPoint) -> Bool
    ) {
        self.predicate = predicate
    }

    func inject(_ point: JournalTransactionFaultPoint) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail, predicate(point) else { return false }
            didFail = true
            return true
        }
        if shouldFail { throw ProductionAccessTestError.interrupted }
    }
}

private func appliedValue<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> Value {
    guard case .applied(_, let value) = result else {
        XCTFail("Expected applied result: \(result)", file: file, line: line)
        throw ProductionAccessTestError.unexpectedResult
    }
    return value
}

private func treeSnapshot(_ root: URL) throws -> [String: Data] {
    let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
    guard FileManager.default.fileExists(atPath: canonicalRoot.path),
          let enumerator = FileManager.default.enumerator(
              at: canonicalRoot,
              includingPropertiesForKeys: [.isRegularFileKey],
              options: []
          ) else { return [:] }
    var result: [String: Data] = [:]
    for case let url as URL in enumerator {
        guard try url.resourceValues(forKeys: [.isRegularFileKey])
                .isRegularFile == true else { continue }
        let relative = String(url.path.dropFirst(canonicalRoot.path.count + 1))
        result[relative] = try Data(contentsOf: url)
    }
    return result
}

private func regularFiles(below root: URL) throws -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: []
    ) else { return [] }
    return try enumerator.compactMap { item in
        guard let url = item as? URL,
              try url.resourceValues(forKeys: [.isRegularFileKey])
                .isRegularFile == true else { return nil }
        return url
    }
}
