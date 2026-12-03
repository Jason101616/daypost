import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1WriterActivationRegistryTests: XCTestCase {
    private let deviceA = String(repeating: "a", count: 64)
    private let deviceB = String(repeating: "b", count: 64)
    private let deviceC = String(repeating: "c", count: 64)

    func testDeepMissingNamespaceCreateIntentAndRegistrationAloneRemainReadOnly()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try fixture.registry()

        let initialResolution = await registry.resolvePolicy(for: writer(deviceA))
        let initialStatus = await registry.status()
        XCTAssertEqual(initialResolution, .readOnly(.activationRequired))
        XCTAssertEqual(
            initialStatus,
            .available(
                JournalVersionedWriterRegistrySnapshot(
                    registrations: [],
                    activationState: .notActivated
                )
            )
        )

        try await registry.register(registration(deviceA, time: 10))
        let registeredResolution = await registry.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(registeredResolution, .readOnly(.activationRequired))
        guard case .available(let status) = await registry.snapshot() else {
            return XCTFail("Registered capability status was unavailable")
        }
        XCTAssertEqual(status.registrations.map(\.deviceIdentityDigest), [deviceA])
        XCTAssertEqual(status.registrations.first?.appBuild, 100)
        XCTAssertEqual(status.activationState, .notActivated)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.namespace.path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: fixture.acknowledgement(deviceA).path
            ),
            "NSFileCoordinator must enter the accessor when deep parents are initially missing"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent("entries").path
            )
        )
        XCTAssertTrue(
            try JournalStore(rootURL: fixture.root, deviceName: "test-device")
                .loadEntries()
                .isEmpty,
            "The hidden capability namespace must not appear in legacy entry scans"
        )
        let repositorySnapshot = try await FileJournalRepository(
            rootURL: fixture.root
        ).snapshot()
        XCTAssertTrue(repositorySnapshot.active.isEmpty)
        XCTAssertTrue(repositorySnapshot.issues.isEmpty)
    }

    func testMissingAndOldAcknowledgementsCannotCreateActivation() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try fixture.registry()
        try await registry.register(registration(deviceA, time: 10))

        do {
            try await registry.approve(approval(required: [deviceA, deviceB], time: 20))
            XCTFail("Missing device acknowledgement unexpectedly activated writes")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .requirementsNotMet
            )
        }
        let missingResolution = await registry.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(missingResolution, .readOnly(.activationRequired))

        try await registry.register(
            registration(
                deviceB,
                build: 99,
                protocolVersion: .legacyPairV2,
                time: 30
            )
        )
        do {
            try await registry.approve(approval(required: [deviceA, deviceB], time: 40))
            XCTFail("An old acknowledgement unexpectedly satisfied v3 approval")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .requirementsNotMet
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.activation.path))
    }

    func testPersistedV3ActivationRemainsInspectableButCannotAuthorizeProductionWrites()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try fixture.registry()
        try await registry.register(
            registration(
                deviceA,
                protocolVersion: .revisionedPairV3,
                time: 10
            )
        )
        let legacyHead = try JournalVersionedWriterActivationRegistry
            .PersistedCapabilityEvent.active(
                approval: JournalVersionedWriterApproval(
                    approvingDeviceIdentityDigest: deviceA,
                    requiredDeviceIdentityDigests: [deviceA],
                    minimumCompatibleBuild: 100,
                    minimumProtocolVersion: .revisionedPairV3,
                    explicitApprovalID: UUID(),
                    approvedAt: Date(timeIntervalSince1970: 20)
                ),
                acknowledgements: try fixture.decodedAcknowledgements(),
                parents: []
            )
        try fixture.installEvent(legacyHead)

        guard case .available(let status) = await registry.status(),
              case .activated(let activation) = status.activationState else {
            return XCTFail("The valid v3 activation history was not inspectable")
        }
        XCTAssertEqual(
            activation.minimumProtocolVersion,
            .revisionedPairV3
        )
        let v3WriterResolution = await registry.resolvePolicy(
            for: writer(
                deviceA,
                protocolVersion: .revisionedPairV3
            )
        )
        XCTAssertEqual(
            v3WriterResolution,
            .readOnly(.incompatibleDeviceAcknowledgement)
        )
        let v4WriterResolution = await registry.resolvePolicy(
            for: writer(deviceA)
        )
        XCTAssertEqual(
            v4WriterResolution,
            .readOnly(.incompatibleDeviceAcknowledgement)
        )
    }

    func testExplicitTwoInstallApprovalEnablesOnlyRequiredCompatibleWriters() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let installA = try fixture.registry()
        let installB = try fixture.registry()
        let registrationA = registration(deviceA, time: 10)
        let registrationB = registration(deviceB, time: 11)

        async let registerA: Void = installA.register(registrationA)
        async let registerB: Void = installB.register(registrationB)
        _ = try await (registerA, registerB)
        try await installA.approve(
            approval(required: [deviceB, deviceA], time: 20)
        )

        let resolutionA = await installA.resolvePolicy(for: writer(deviceA))
        let resolutionB = await installB.resolvePolicy(for: writer(deviceB))
        let resolutionC = await installB.resolvePolicy(for: writer(deviceC))
        guard case .activated(let activationA) = resolutionA,
              case .activated(let activationB) = resolutionB else {
            return XCTFail("Both approved installs must receive local activated policies")
        }
        XCTAssertEqual(
            activationA.rootIdentityDigest,
            installA.descriptorRootIdentityDigest
        )
        XCTAssertEqual(
            activationB.rootIdentityDigest,
            installB.descriptorRootIdentityDigest
        )
        XCTAssertEqual(activationA.requiredDeviceIdentityDigests, [deviceA, deviceB])
        XCTAssertEqual(
            resolutionA.repositoryPolicy.decision(
                expectedRootIdentityDigest: installA.descriptorRootIdentityDigest,
                currentDeviceIdentityDigest: deviceA,
                currentBuild: 100
            ),
            .enabled
        )
        XCTAssertEqual(resolutionC, .readOnly(.currentDeviceNotRequired))

        guard case .available(let status) = await installA.status() else {
            return XCTFail("Approved registry status was unavailable")
        }
        XCTAssertEqual(
            status.registrations.map(\.deviceIdentityDigest),
            [deviceA, deviceB]
        )
        guard case .activated(let activationStatus) = status.activationState else {
            return XCTFail("Status did not expose active approval")
        }
        XCTAssertEqual(activationStatus.requiredDeviceIdentityDigests, [deviceA, deviceB])
        XCTAssertEqual(activationStatus.minimumCompatibleBuild, 100)
        XCTAssertEqual(activationStatus.minimumProtocolVersion, .branchSnapshotV4)
    }

    func testTwoDistinctDescriptorRootsPropagatePerDeviceBindingsAndActivateLocally()
        async throws
    {
        let fixtureA = try ActivationFixture()
        let fixtureB = try ActivationFixture()
        defer { fixtureA.remove() }
        defer { fixtureB.remove() }
        let registryA = try fixtureA.registry()
        let registryB = try fixtureB.registry()
        XCTAssertNotEqual(
            registryA.descriptorRootIdentityDigest,
            registryB.descriptorRootIdentityDigest,
            "The simulation must use distinct descriptor-bound roots"
        )

        try await registryA.register(registration(deviceA, time: 10))
        try await registryB.register(registration(deviceB, time: 11))

        // Simulate File Provider delivering B's independently bound ack to A.
        try FileManager.default.copyItem(
            at: fixtureB.acknowledgement(deviceB),
            to: fixtureA.acknowledgement(deviceB)
        )
        try await registryA.approve(
            approval(required: [deviceA, deviceB], time: 20)
        )

        // Simulate immutable lineage events arriving at B before A's separate
        // acknowledgement file. `head.json` is intentionally not copied or
        // consulted as authority.
        try fixtureA.copyEvents(to: fixtureB)
        let resolutionA = await registryA.resolvePolicy(for: writer(deviceA))
        let resolutionB = await registryB.resolvePolicy(for: writer(deviceB))
        guard case .activated(let activationA) = resolutionA,
              case .activated(let activationB) = resolutionB else {
            return XCTFail("Each descriptor root must build its own local activation")
        }
        XCTAssertEqual(
            activationA.rootIdentityDigest,
            registryA.descriptorRootIdentityDigest
        )
        XCTAssertEqual(
            activationB.rootIdentityDigest,
            registryB.descriptorRootIdentityDigest
        )

        let copiedRoot = fixtureA.container.appendingPathComponent(
            "copied-after-propagation",
            isDirectory: true
        )
        try FileManager.default.copyItem(at: fixtureA.root, to: copiedRoot)
        let copiedRegistry = try JournalVersionedWriterActivationRegistry.production(
            journalRootURL: copiedRoot
        )
        let copiedResolution = await copiedRegistry.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(copiedResolution, .readOnly(.rootBindingMismatch))
    }

    func testEmbeddedAcknowledgementsPermitManifestFirstPropagation() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )

        try FileManager.default.removeItem(at: fixture.acknowledgements)
        let receivingInstall = try fixture.registry()
        let resolutionA = await receivingInstall.resolvePolicy(for: writer(deviceA))
        let resolutionB = await receivingInstall.resolvePolicy(for: writer(deviceB))
        guard case .activated = resolutionA, case .activated = resolutionB else {
            return XCTFail(
                "The self-contained manifest must survive acknowledgement delivery reordering"
            )
        }
        guard case .available(let status) = await receivingInstall.status() else {
            return XCTFail("Manifest-first status was unavailable")
        }
        XCTAssertTrue(status.registrations.isEmpty)
        guard case .activated = status.activationState else {
            return XCTFail("The embedded approval was not retained")
        }
        _ = registry
    }

    func testMalformedSymlinkUnknownAndNonregularArtifactsFailClosed() async throws {
        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try fixture.registry()
            try await registry.register(registration(deviceA, time: 10))
            // Mutable v1 bytes are never authorization, even when replayed
            // beside an otherwise valid v2 registration.
            try FileManager.default.createDirectory(
                at: fixture.legacyActivation.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(#"{"schemaVersion":1,"state":"active"}"#.utf8)
                .write(to: fixture.legacyActivation)
            let v1ReplayResolution = await registry.resolvePolicy(
                for: writer(deviceA)
            )
            XCTAssertEqual(v1ReplayResolution, .readOnly(.activationRequired))

            let malformedEvent = fixture.events.appendingPathComponent(
                "\(String(repeating: "d", count: 64)).json"
            )
            try Data("{not-json".utf8).write(to: malformedEvent)
            let resolution = await registry.resolvePolicy(for: writer(deviceA))
            let status = await registry.status()
            XCTAssertEqual(resolution, .readOnly(.malformedRegistry))
            XCTAssertEqual(status, .unavailable(.malformedRegistry))
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let outside = fixture.container.appendingPathComponent("outside.json")
            let outsideBytes = Data("outside-must-not-be-read-as-activation".utf8)
            try outsideBytes.write(to: outside)
            let registry = try fixture.registry()
            try await registry.register(registration(deviceA, time: 10))
            try FileManager.default.createSymbolicLink(
                at: fixture.events.appendingPathComponent(
                    "\(String(repeating: "d", count: 64)).json"
                ),
                withDestinationURL: outside
            )
            let resolution = await registry.resolvePolicy(for: writer(deviceA))
            XCTAssertEqual(resolution, .readOnly(.unsafeRegistry))
            XCTAssertEqual(try Data(contentsOf: outside), outsideBytes)
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            try Data("unknown".utf8).write(
                to: fixture.events.appendingPathComponent("activation 2.json")
            )
            let resolution = await registry.resolvePolicy(for: writer(deviceA))
            XCTAssertEqual(resolution, .readOnly(.unsafeRegistry))
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            let ownedTemp = fixture.events.appendingPathComponent(
                ".ljcap-write-00000000-0000-0000-0000-000000000001.tmp"
            )
            try FileManager.default.createSymbolicLink(
                at: ownedTemp,
                withDestinationURL: fixture.activation
            )
            let resolution = await registry.resolvePolicy(for: writer(deviceA))
            XCTAssertEqual(resolution, .readOnly(.unsafeRegistry))
        }
    }

    func testCopiedAndSubstitutedRootsCannotReuseActivation() async throws {
        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            _ = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            let copiedRoot = fixture.container.appendingPathComponent(
                "copied-journal",
                isDirectory: true
            )
            try FileManager.default.copyItem(at: fixture.root, to: copiedRoot)
            let copiedRegistry = try JournalVersionedWriterActivationRegistry.production(
                journalRootURL: copiedRoot
            )
            let copiedResolution = await copiedRegistry.resolvePolicy(
                for: writer(deviceA)
            )
            XCTAssertEqual(copiedResolution, .readOnly(.rootBindingMismatch))
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try fixture.registry()
            let movedRoot = fixture.container.appendingPathComponent(
                "original-journal",
                isDirectory: true
            )
            try FileManager.default.moveItem(at: fixture.root, to: movedRoot)
            try FileManager.default.createDirectory(
                at: fixture.root,
                withIntermediateDirectories: true
            )
            let substitutedResolution = await registry.resolvePolicy(
                for: writer(deviceA)
            )
            XCTAssertEqual(substitutedResolution, .readOnly(.rootIdentityChanged))
        }
    }

    func testConcurrentPerDeviceRegistrationsDoNotLoseAcknowledgements() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let digests = (1...12).map { String(format: "%064x", $0) }
        let registrations = digests.enumerated().map { index, digest in
            registration(digest, time: TimeInterval(100 + index))
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for registration in registrations {
                group.addTask {
                    let registry = try fixture.registry()
                    try await registry.register(registration)
                }
            }
            try await group.waitForAll()
        }

        let statusRegistry = try fixture.registry()
        guard case .available(let status) = await statusRegistry.status() else {
            return XCTFail("Concurrent registration status was unavailable")
        }
        XCTAssertEqual(
            status.registrations.map(\.deviceIdentityDigest),
            digests.sorted()
        )
        XCTAssertEqual(Set(status.registrations.map(\.deviceIdentityDigest)).count, 12)
    }

    func testActivationDowngradeIsRejectedAndRevocationIsAtomicReadOnly() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )

        do {
            try await registry.approve(
                JournalVersionedWriterApproval(
                    approvingDeviceIdentityDigest: deviceA,
                    requiredDeviceIdentityDigests: [deviceA, deviceB],
                    minimumCompatibleBuild: 99,
                    explicitApprovalID: UUID(),
                    approvedAt: Date(timeIntervalSince1970: 30)
                )
            )
            XCTFail("Minimum build downgrade unexpectedly succeeded")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .activationDowngradeRejected
            )
        }
        do {
            try await registry.approve(
                JournalVersionedWriterApproval(
                    approvingDeviceIdentityDigest: deviceA,
                    requiredDeviceIdentityDigests: [deviceA],
                    minimumCompatibleBuild: 100,
                    explicitApprovalID: UUID(),
                    approvedAt: Date(timeIntervalSince1970: 31)
                )
            )
            XCTFail("Removing an approved device unexpectedly succeeded")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .activationDowngradeRejected
            )
        }
        guard case .activated = await registry.resolvePolicy(for: writer(deviceA)) else {
            return XCTFail("Rejected downgrade changed the valid activation")
        }

        let revocationID = UUID()
        let revocation = JournalVersionedWriterRevocation(
            revokingDeviceIdentityDigest: deviceA,
            explicitRevocationID: revocationID,
            revokedAt: Date(timeIntervalSince1970: 40)
        )
        try await registry.revoke(revocation)
        try await registry.revoke(revocation)
        let revokedResolution = await registry.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(revokedResolution, .readOnly(.activationRevoked))
        guard case .available(let status) = await registry.status(),
              case .revoked(let revoked) = status.activationState else {
            return XCTFail("Revocation status was not retained")
        }
        XCTAssertEqual(revoked.explicitRevocationID, revocationID)
        XCTAssertEqual(revoked.revokedAt, revocation.revokedAt)

        do {
            try await registry.approve(
                JournalVersionedWriterApproval(
                    approvingDeviceIdentityDigest: deviceA,
                    requiredDeviceIdentityDigests: [deviceA],
                    minimumCompatibleBuild: 100,
                    explicitApprovalID: UUID(),
                    approvedAt: Date(timeIntervalSince1970: 50)
                )
            )
            XCTFail("Revocation unexpectedly waived the required-device floor")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .activationDowngradeRejected
            )
        }
    }

    func testMonotonicBuildUpgradeKeepsAuthorizationAndRevocationRetryMatchesFullPayload()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try fixture.registry()
        let registrationA = JournalWriterDeviceRegistration(
            acknowledgement: writer(deviceA),
            registrationID: UUID(),
            registeredAt: Date(timeIntervalSince1970: 10.75)
        )
        try await registry.register(registrationA)
        try await registry.register(registrationA)
        try await registry.register(registration(deviceB, time: 11))
        let approval = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 100,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 20.75)
        )
        try await registry.approve(approval)

        try await registry.register(registration(deviceA, build: 101, time: 30))
        try await registry.approve(approval)
        let upgradedWriter = await registry.resolvePolicy(
            for: writer(deviceA, build: 101)
        )
        guard case .activated = upgradedWriter else {
            return XCTFail("A monotonic same-root app-build upgrade lost authorization")
        }

        let revocation = JournalVersionedWriterRevocation(
            revokingDeviceIdentityDigest: deviceA,
            explicitRevocationID: UUID(),
            revokedAt: Date(timeIntervalSince1970: 40.75)
        )
        try await registry.revoke(revocation)
        try await registry.revoke(revocation)

        for changed in [
            JournalVersionedWriterRevocation(
                revokingDeviceIdentityDigest: deviceA,
                explicitRevocationID: revocation.explicitRevocationID,
                revokedAt: Date(timeIntervalSince1970: 41)
            ),
            JournalVersionedWriterRevocation(
                revokingDeviceIdentityDigest: deviceB,
                explicitRevocationID: revocation.explicitRevocationID,
                revokedAt: revocation.revokedAt
            ),
        ] {
            do {
                try await registry.revoke(changed)
                XCTFail("Same revocation ID accepted a different semantic payload")
            } catch {
                XCTAssertEqual(
                    error as? JournalVersionedWriterRegistryError,
                    .invalidRequest
                )
            }
        }
        guard case .available(let status) = await registry.status(),
              case .revoked(let revoked) = status.activationState else {
            return XCTFail("Revocation status was unavailable")
        }
        XCTAssertEqual(revoked.revokingDeviceIdentityDigest, deviceA)
        XCTAssertEqual(revoked.revokedAt, Date(timeIntervalSince1970: 40))
    }

    func testClockRollbackAndRootRebindRequireExplicitReplacementAndReapproval()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )

        do {
            try await registry.register(
                registration(deviceA, build: 101, time: 5)
            )
            XCTFail("A wall-clock rollback unexpectedly replaced a newer registration")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .staleRegistration
            )
        }
        try await registry.register(
            registration(
                deviceA,
                build: 101,
                time: 5,
                explicitReplacementID: UUID()
            )
        )
        let replacementRequiresApproval = await registry.resolvePolicy(
            for: writer(deviceA, build: 101)
        )
        XCTAssertEqual(
            replacementRequiresApproval,
            .readOnly(.acknowledgementChanged)
        )
        try await registry.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceA,
                requiredDeviceIdentityDigests: [deviceA, deviceB],
                minimumCompatibleBuild: 100,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 30)
            )
        )
        guard case .activated = await registry.resolvePolicy(
            for: writer(deviceA, build: 101)
        ) else {
            return XCTFail("Explicit reapproval did not accept the clock-rollback replacement")
        }

        let copiedRoot = fixture.container.appendingPathComponent(
            "explicit-rebind-root",
            isDirectory: true
        )
        try FileManager.default.copyItem(at: fixture.root, to: copiedRoot)
        let rebound = try JournalVersionedWriterActivationRegistry.production(
            journalRootURL: copiedRoot
        )
        do {
            try await rebound.register(
                registration(deviceA, build: 102, time: 60)
            )
            XCTFail("A descriptor change unexpectedly rebound without explicit intent")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .staleRegistration
            )
        }
        try await rebound.register(
            registration(
                deviceA,
                build: 102,
                time: 60,
                explicitReplacementID: UUID()
            )
        )
        let reboundBeforeApproval = await rebound.resolvePolicy(
            for: writer(deviceA, build: 102)
        )
        XCTAssertEqual(
            reboundBeforeApproval,
            .readOnly(.acknowledgementChanged)
        )

        try await rebound.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceA,
                requiredDeviceIdentityDigests: [deviceA, deviceB],
                minimumCompatibleBuild: 100,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 70)
            )
        )
        guard case .activated(let localActivation) = await rebound.resolvePolicy(
            for: writer(deviceA, build: 102)
        ) else {
            return XCTFail("Explicit reapproval did not bind activation to the new root")
        }
        XCTAssertEqual(
            localActivation.rootIdentityDigest,
            rebound.descriptorRootIdentityDigest
        )
    }

    func testPOSIXPermissionFailuresMapToRedactedTypedResults() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let fileSystem = try POSIXJournalFileSystem(rootURL: fixture.root)
        let coordinator = PermissionDeniedActivationCoordinator()
        let registry = try JournalVersionedWriterActivationRegistry(
            journalRootURL: fixture.root,
            fileSystem: fileSystem,
            canonicalAccessCoordinator: coordinator
        )

        let resolution = await registry.resolvePolicy(for: writer(deviceA))
        let status = await registry.status()
        XCTAssertEqual(resolution, .readOnly(.permissionDenied))
        XCTAssertEqual(status, .unavailable(.permissionDenied))
        do {
            try await registry.register(registration(deviceA, time: 10))
            XCTFail("Permission-denied write unexpectedly succeeded")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .permissionDenied
            )
            let message = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertFalse(message.contains(fixture.root.path))
        }
    }

    func testOwnedRegularTempKeepsOldManifestAuthoritativeAndNextWriteCleansIt()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        let ownedTemp = fixture.events.appendingPathComponent(
            ".ljcap-write-00000000-0000-0000-0000-000000000002.tmp"
        )
        try Data("uncommitted-new-manifest".utf8).write(to: ownedTemp)

        guard case .activated = await registry.resolvePolicy(for: writer(deviceA)) else {
            return XCTFail("A regular pre-rename temp displaced the old manifest")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownedTemp.path))
        try await registry.register(
            registration(deviceA, build: 101, time: 50)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownedTemp.path))
        let upgradedWriter = await registry.resolvePolicy(
            for: writer(deviceA, build: 101)
        )
        guard case .activated = upgradedWriter else {
            return XCTFail("A compatible build update unexpectedly required reapproval")
        }
    }

    func testMetadataEncodingIsPrivacySafeAndWritesUseDurableAtomicFiles() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let events = DurabilityRecorder()
        let fileSystem = try POSIXJournalFileSystem(
            rootURL: fixture.root,
            durabilityObserver: events.record
        )
        let coordinator = try NSFileCoordinatorJournalCanonicalAccess(
            rootURL: fixture.root,
            fileSystem: fileSystem
        )
        let registry = try JournalVersionedWriterActivationRegistry(
            journalRootURL: fixture.root,
            fileSystem: fileSystem,
            canonicalAccessCoordinator: coordinator
        )
        let rawDeviceName = "Alice Personal MacBook"
        let privateDigest = JournalRootID(identityMaterial: rawDeviceName).opaqueValue
        let secondDigest = String(repeating: "e", count: 64)
        try await registry.register(registration(privateDigest, time: 10))
        try await registry.register(registration(secondDigest, time: 11))
        try await registry.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: privateDigest,
                requiredDeviceIdentityDigests: [privateDigest, secondDigest],
                minimumCompatibleBuild: 100,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 20)
            )
        )

        XCTAssertGreaterThanOrEqual(events.values.count, 3)
        XCTAssertTrue(events.values.allSatisfy { event in
            switch event.method {
            case .fullFSync, .fsyncFallback:
                return true
            }
        })
        let files = try fixture.allCapabilityFiles()
        XCTAssertFalse(files.isEmpty)
        for url in files {
            XCTAssertFalse(url.lastPathComponent.contains(rawDeviceName))
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                let bytes = try Data(contentsOf: url)
                let text = String(decoding: bytes, as: UTF8.self)
                XCTAssertFalse(text.contains(rawDeviceName))
                XCTAssertFalse(text.contains(fixture.root.path))
            }
        }
        XCTAssertFalse(files.contains(where: {
            $0.lastPathComponent.hasPrefix(".ljcap-write-")
        }))
    }

    func testOldActiveHeadCacheReplayAfterRevocationCannotReenableWrites()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        let oldHeadCache = try Data(contentsOf: fixture.activation)
        let activeEvents = try fixture.decodedEvents()
        XCTAssertEqual(activeEvents.count, 1)

        try await registry.revoke(
            JournalVersionedWriterRevocation(
                revokingDeviceIdentityDigest: deviceA,
                explicitRevocationID: UUID(),
                revokedAt: Date(timeIntervalSince1970: 40)
            )
        )
        let revokedResolution = await registry.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(revokedResolution, .readOnly(.activationRevoked))

        // Replay both the old pointer and the already-present immutable active
        // bytes. Authority is still derived from the graph's revoked head.
        try oldHeadCache.write(to: fixture.activation, options: .atomic)
        let active = try XCTUnwrap(activeEvents.first)
        let activeBytes = try JournalVersionedWriterActivationRegistry.encode(active)
        try activeBytes.write(
            to: fixture.eventURL(active.eventHash),
            options: .atomic
        )

        let reopened = try fixture.registry()
        let resolution = await reopened.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(resolution, .readOnly(.activationRevoked))
        guard case .available(let status) = await reopened.status(),
              case .revoked = status.activationState else {
            return XCTFail("Replayed head cache selected an obsolete active event")
        }
    }

    func testDeletingWitnessedRevocationEventIsDetectedAsRollback() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        try await registry.revoke(
            JournalVersionedWriterRevocation(
                revokingDeviceIdentityDigest: deviceA,
                explicitRevocationID: UUID(),
                revokedAt: Date(timeIntervalSince1970: 40)
            )
        )
        guard case .available(let status) = await registry.status(),
              case .revoked(let revoked) = status.activationState,
              let head = revoked.activation.capabilityLineage?.headEventHash else {
            return XCTFail("Revocation did not publish a witnessed lineage head")
        }

        try FileManager.default.removeItem(at: fixture.eventURL(head))
        let resolution = await registry.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(resolution, .readOnly(.rollbackDetected))
        let rolledBackStatus = await registry.status()
        XCTAssertEqual(rolledBackStatus, .unavailable(.rollbackDetected))
    }

    func testStricterApprovalCannotBeRolledBackAfterWitnessAdvances() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        try await registry.register(registration(deviceA, build: 200, time: 30))
        try await registry.register(registration(deviceB, build: 200, time: 31))
        try await registry.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceA,
                requiredDeviceIdentityDigests: [deviceA, deviceB],
                minimumCompatibleBuild: 200,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 40)
            )
        )
        guard case .activated(let activation) = await registry.resolvePolicy(
            for: writer(deviceA, build: 200)
        ), let stricterHead = activation.capabilityLineage?.headEventHash else {
            return XCTFail("Stricter approval was not active")
        }

        try FileManager.default.removeItem(at: fixture.eventURL(stricterHead))
        let resolution = await registry.resolvePolicy(
            for: writer(deviceA, build: 200)
        )
        XCTAssertEqual(resolution, .readOnly(.rollbackDetected))
    }

    func testConcurrentDivergentChildrenFailClosedThenExplicitApprovalMerges()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        try await registry.register(registration(deviceA, build: 102, time: 30))
        try await registry.register(registration(deviceB, build: 102, time: 31))
        let base = try XCTUnwrap(try fixture.decodedEvents().first)
        let acknowledgements = try fixture.decodedAcknowledgements()

        let branchAApproval = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 101,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 40)
        )
        let branchBApproval = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 102,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 41)
        )
        let branchA = try JournalVersionedWriterActivationRegistry
            .PersistedCapabilityEvent.active(
                approval: branchAApproval,
                acknowledgements: acknowledgements,
                parents: [base]
            )
        let branchB = try JournalVersionedWriterActivationRegistry
            .PersistedCapabilityEvent.active(
                approval: branchBApproval,
                acknowledgements: acknowledgements,
                parents: [base]
            )
        try fixture.installEvent(branchA)
        try fixture.installEvent(branchB)

        let divergentStatus = await registry.status()
        XCTAssertEqual(divergentStatus, .unavailable(.divergentLineage))
        let divergent = await registry.resolvePolicy(
            for: writer(deviceA, build: 102)
        )
        XCTAssertEqual(divergent, .readOnly(.divergentLineage))

        try await registry.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceA,
                requiredDeviceIdentityDigests: [deviceA, deviceB],
                minimumCompatibleBuild: 102,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 50)
            )
        )
        guard case .activated(let merged) = await registry.resolvePolicy(
            for: writer(deviceA, build: 102)
        ) else {
            return XCTFail("Explicit reapproval did not merge divergent heads")
        }
        XCTAssertEqual(merged.capabilityLineage?.generation, 3)
        let mergedEvent = try XCTUnwrap(
            try fixture.decodedEvents().first(where: {
                $0.eventHash == merged.capabilityLineage?.headEventHash
            })
        )
        XCTAssertEqual(
            Set(mergedEvent.parentEventHashes),
            Set([branchA.eventHash, branchB.eventHash])
        )
    }

    func testChildBeforeParentDeliveryIsReadOnlyThenRecovers() async throws {
        let source = try ActivationFixture()
        let destination = try ActivationFixture()
        defer { source.remove() }
        defer { destination.remove() }
        let sourceRegistry = try await source.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        try await sourceRegistry.register(registration(deviceA, build: 101, time: 30))
        try await sourceRegistry.register(registration(deviceB, build: 101, time: 31))
        try await sourceRegistry.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceA,
                requiredDeviceIdentityDigests: [deviceA, deviceB],
                minimumCompatibleBuild: 101,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 40)
            )
        )
        let sourceEvents = try source.decodedEvents().sorted {
            $0.generation < $1.generation
        }
        XCTAssertEqual(sourceEvents.count, 2)
        let parent = sourceEvents[0]
        let child = sourceEvents[1]

        let destinationRegistry = try destination.registry()
        try await destinationRegistry.register(registration(deviceC, time: 10))
        try destination.installEvent(child)
        let incompleteStatus = await destinationRegistry.status()
        XCTAssertEqual(incompleteStatus, .unavailable(.lineageIncomplete))

        try destination.installEvent(parent)
        guard case .available(let recovered) = await destinationRegistry.status(),
              case .activated = recovered.activationState else {
            return XCTFail("Parent delivery did not recover the valid lineage")
        }
    }

    func testImmutableEventCollisionFailsClosedWithoutOverwrite() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        try await registry.register(registration(deviceA, build: 101, time: 30))
        try await registry.register(registration(deviceB, build: 101, time: 31))
        let parent = try XCTUnwrap(try fixture.decodedEvents().first)
        let approval = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 101,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 40)
        )
        let expected = try JournalVersionedWriterActivationRegistry
            .PersistedCapabilityEvent.active(
                approval: approval,
                acknowledgements: try fixture.decodedAcknowledgements(),
                parents: [parent]
            )
        let collisionURL = fixture.eventURL(expected.eventHash)
        let collisionBytes = Data("immutable-collision".utf8)
        try collisionBytes.write(to: collisionURL)

        do {
            try await registry.approve(approval)
            XCTFail("A colliding immutable event was overwritten")
        } catch {
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .unsafeOrMalformedRegistry
            )
        }
        XCTAssertEqual(try Data(contentsOf: collisionURL), collisionBytes)
        let collisionResolution = await registry.resolvePolicy(
            for: writer(deviceA, build: 101)
        )
        XCTAssertEqual(collisionResolution, .readOnly(.malformedRegistry))
    }

    func testOversizedEventFailsClosedAndLiveFenceRejectsChangedHead()
        async throws
    {
        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try fixture.registry()
            try await registry.register(registration(deviceA, time: 10))
            let oversized = fixture.events.appendingPathComponent(
                "\(String(repeating: "f", count: 64)).json"
            )
            try Data(repeating: 0x61, count: 512 * 1024 + 1).write(to: oversized)
            let oversizedStatus = await registry.status()
            XCTAssertEqual(oversizedStatus, .unavailable(.malformedRegistry))
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            guard case .activated(let activation) = await registry.resolvePolicy(
                for: writer(deviceA)
            ), let lineage = activation.capabilityLineage else {
                return XCTFail("Activation did not expose a fence lineage")
            }
            let fence = await registry.makeLiveFence()
            let expectation = JournalWriterCapabilityFenceExpectation(
                lineage: lineage,
                currentWriter: writer(deviceA)
            )
            XCTAssertNoThrow(try fence.validate(expectation))
            try await registry.revoke(
                JournalVersionedWriterRevocation(
                    revokingDeviceIdentityDigest: deviceA,
                    explicitRevocationID: UUID(),
                    revokedAt: Date(timeIntervalSince1970: 40)
                )
            )
            let before = try fixture.sharedCapabilityFileDigest()
            XCTAssertThrowsError(try fence.validate(expectation)) { error in
                XCTAssertEqual(
                    error as? JournalWriterCapabilityFenceError,
                    .lineageChanged
                )
            }
            XCTAssertEqual(try fixture.sharedCapabilityFileDigest(), before)
            XCTAssertEqual(
                fence.canonicalReadIntents,
                [JournalCanonicalAccessIntent(url: fixture.root, access: .read)]
            )
        }
    }

    func testEventCountLimitFailsClosed() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try fixture.registry()
        try await registry.register(registration(deviceA, time: 10))
        let acknowledgement = try XCTUnwrap(
            try fixture.decodedAcknowledgements().first
        )

        // The v2 registry accepts at most 512 immutable events. All fixtures
        // below are otherwise independently valid genesis events so the
        // failure is specifically attributable to the bounded enumeration.
        for index in 0...512 {
            let event = try JournalVersionedWriterActivationRegistry
                .PersistedCapabilityEvent.active(
                    approval: JournalVersionedWriterApproval(
                        approvingDeviceIdentityDigest: deviceA,
                        requiredDeviceIdentityDigests: [deviceA],
                        minimumCompatibleBuild: 100,
                        explicitApprovalID: UUID(),
                        approvedAt: Date(timeIntervalSince1970: 20 + Double(index))
                    ),
                    acknowledgements: [acknowledgement],
                    parents: []
                )
            try fixture.installEvent(event)
        }

        let status = await registry.status()
        XCTAssertEqual(status, .unavailable(.unsafeRegistry))
        let resolution = await registry.resolvePolicy(for: writer(deviceA))
        XCTAssertEqual(resolution, .readOnly(.unsafeRegistry))
    }

    func testHistoryValidatorAcceptsAnApprovedRemoteWriterRoot() throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let observerRootDigest = String(repeating: "1", count: 64)
        let remoteRootDigest = String(repeating: "2", count: 64)
        let observer = JournalVersionedWriterActivationRegistry
            .PersistedWriterAcknowledgement(
                schemaVersion: 1,
                deviceIdentityDigest: deviceA,
                descriptorRootIdentityDigest: observerRootDigest,
                appBuild: 100,
                protocolVersion: .branchSnapshotV4,
                registrationID: UUID(),
                registeredAt: Date(timeIntervalSince1970: 10),
                explicitReplacementID: nil
            )
        let remote = JournalVersionedWriterActivationRegistry
            .PersistedWriterAcknowledgement(
                schemaVersion: 1,
                deviceIdentityDigest: deviceB,
                descriptorRootIdentityDigest: remoteRootDigest,
                appBuild: 100,
                protocolVersion: .branchSnapshotV4,
                registrationID: UUID(),
                registeredAt: Date(timeIntervalSince1970: 11),
                explicitReplacementID: nil
            )
        let activation = try JournalVersionedWriterActivationRegistry
            .PersistedCapabilityEvent.active(
                approval: JournalVersionedWriterApproval(
                    approvingDeviceIdentityDigest: deviceA,
                    requiredDeviceIdentityDigests: [deviceA, deviceB],
                    minimumCompatibleBuild: 100,
                    explicitApprovalID: UUID(),
                    approvedAt: Date(timeIntervalSince1970: 20)
                ),
                acknowledgements: [observer, remote],
                parents: []
            )
        try fixture.installEvent(activation)

        let entryID = EntryID()
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-13"
        )
        let parts = locator.dateString.split(separator: "-")
        let relativeBase = "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename)"
        func mutationEvent(
            writer: JournalWriterDeviceAcknowledgement
        ) throws -> JournalEntryBranchEvent {
            try JournalEntryBranchEvent.tombstone(
                operationID: UUID(),
                semanticCommandDigest: String(repeating: "f", count: 64),
                entryID: entryID,
                parentEventHashes: [],
                authorizationLineage: activation.lineage,
                writerAcknowledgement: writer,
                projection: try JournalEntryBranchProjection(
                    mutations: [
                        JournalEntryBranchProjectionMutation(
                            relativePath: relativeBase + ".json",
                            newData: nil
                        ),
                        JournalEntryBranchProjectionMutation(
                            relativePath: relativeBase + ".md",
                            newData: nil
                        ),
                    ]
                ),
                deletedLocators: [locator]
            )
        }

        let validator = JournalWriterCapabilityHistoryValidator(
            rootURL: fixture.root,
            localRootIdentityDigest: observerRootDigest,
            fileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
            witnessStore: fixture.witness,
            advancesWitness: false
        )
        XCTAssertNoThrow(
            try validator.validateMutationEvents([
                mutationEvent(writer: writer(deviceB))
            ]),
            "A remote writer's approved descriptor identity is not the observer's local root identity."
        )
        // The live fence keeps an approved writer writable across a
        // same-protocol app update, so its later events carry the newer build.
        XCTAssertNoThrow(
            try validator.validateMutationEvents([
                mutationEvent(writer: writer(deviceB, build: 101))
            ]),
            "An approved writer's events after an app update must stay readable everywhere."
        )
        for unauthorized in [writer(deviceC), writer(deviceB, build: 99)] {
            XCTAssertThrowsError(
                try validator.validateMutationEvents([
                    mutationEvent(writer: unauthorized)
                ])
            ) { error in
                XCTAssertEqual(
                    error as? JournalWriterCapabilityFenceError,
                    .writerNoLongerAuthorized
                )
            }
        }
    }

    func testBuildUpgradeFenceAndRegistrationRollbackProtection()
        async throws
    {
        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            guard case .activated(let activation) = await registry.resolvePolicy(
                for: writer(deviceA)
            ), let lineage = activation.capabilityLineage else {
                return XCTFail("Initial activation did not expose lineage")
            }
            let fence = await registry.makeLiveFence()
            let oldExpectation = JournalWriterCapabilityFenceExpectation(
                lineage: lineage,
                currentWriter: writer(deviceA)
            )
            XCTAssertNoThrow(try fence.validate(oldExpectation))
            try await registry.register(registration(deviceA, build: 101, time: 30))
            XCTAssertThrowsError(try fence.validate(oldExpectation)) { error in
                XCTAssertEqual(
                    error as? JournalWriterCapabilityFenceError,
                    .writerNoLongerAuthorized
                )
            }
            let replacementExpectation = JournalWriterCapabilityFenceExpectation(
                lineage: lineage,
                currentWriter: writer(deviceA, build: 101)
            )
            XCTAssertNoThrow(try fence.validate(replacementExpectation))
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            guard case .activated(let activation) = await registry.resolvePolicy(
                for: writer(deviceA)
            ), let lineage = activation.capabilityLineage else {
                return XCTFail("Initial activation did not expose lineage")
            }
            let fence = await registry.makeLiveFence()
            let oldExpectation = JournalWriterCapabilityFenceExpectation(
                lineage: lineage,
                currentWriter: writer(deviceA)
            )
            try await registry.register(registration(deviceA, build: 101, time: 30))
            try FileManager.default.removeItem(at: fixture.acknowledgement(deviceA))
            XCTAssertThrowsError(try fence.validate(oldExpectation)) { error in
                XCTAssertEqual(
                    error as? JournalWriterCapabilityFenceError,
                    .rollbackDetected
                )
            }
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            guard case .activated(let activation) = await registry.resolvePolicy(
                for: writer(deviceA)
            ), let lineage = activation.capabilityLineage else {
                return XCTFail("Initial activation did not expose lineage")
            }
            let fence = await registry.makeLiveFence()
            let oldExpectation = JournalWriterCapabilityFenceExpectation(
                lineage: lineage,
                currentWriter: writer(deviceA)
            )
            let oldRegistrationBytes = try Data(
                contentsOf: fixture.acknowledgement(deviceA)
            )
            try await registry.register(registration(deviceA, build: 101, time: 30))
            try oldRegistrationBytes.write(
                to: fixture.acknowledgement(deviceA),
                options: .atomic
            )
            XCTAssertThrowsError(try fence.validate(oldExpectation)) { error in
                XCTAssertEqual(
                    error as? JournalWriterCapabilityFenceError,
                    .rollbackDetected
                )
            }
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let registry = try await fixture.activatedRegistry(
                deviceA: deviceA,
                deviceB: deviceB
            )
            guard case .activated(let oldActivation) = await registry.resolvePolicy(
                for: writer(deviceA)
            ), let oldLineage = oldActivation.capabilityLineage else {
                return XCTFail("Initial activation did not expose lineage")
            }
            let fence = await registry.makeLiveFence()
            let oldExpectation = JournalWriterCapabilityFenceExpectation(
                lineage: oldLineage,
                currentWriter: writer(deviceA)
            )
            try await registry.register(registration(deviceA, build: 101, time: 30))
            try await registry.approve(
                JournalVersionedWriterApproval(
                    approvingDeviceIdentityDigest: deviceA,
                    requiredDeviceIdentityDigests: [deviceA, deviceB],
                    minimumCompatibleBuild: 100,
                    explicitApprovalID: UUID(),
                    approvedAt: Date(timeIntervalSince1970: 40)
                )
            )
            guard case .activated(let rebuilt) = await registry.resolvePolicy(
                for: writer(deviceA, build: 101)
            ), let rebuiltLineage = rebuilt.capabilityLineage else {
                return XCTFail("Explicit reapproval did not rebuild the expectation")
            }
            XCTAssertThrowsError(try fence.validate(oldExpectation)) { error in
                XCTAssertEqual(
                    error as? JournalWriterCapabilityFenceError,
                    .lineageChanged
                )
            }
            XCTAssertNoThrow(
                try fence.validate(
                    JournalWriterCapabilityFenceExpectation(
                        lineage: rebuiltLineage,
                        currentWriter: writer(deviceA, build: 101)
                    )
                )
            )
        }
    }

    func testApprovalAppendAmbiguitiesReturnPendingAndExactRetryConverges()
        async throws
    {
        let points: [JournalVersionedWriterRegistryFaultPoint] = [
            .beforeImmutableEventWrite,
            .afterImmutableEventWriteBeforeDirectorySync,
            .afterImmutableEventAppendBeforeReconciliation,
        ]

        for point in points {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let fault = OneShotRegistryFault(point)
            let registry = try fixture.registry(faultInjector: fault.inject)
            try await registry.register(registration(deviceA, time: 10))
            try await registry.register(registration(deviceB, time: 11))
            let request = JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceA,
                requiredDeviceIdentityDigests: [deviceA, deviceB],
                minimumCompatibleBuild: 100,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 20)
            )

            do {
                try await registry.approve(request)
                XCTFail("Injected append ambiguity unexpectedly returned success")
            } catch {
                assertPending(error, excluding: fixture.root.path)
            }
            XCTAssertEqual(fault.fireCount, 1)
            XCTAssertEqual(
                try fixture.decodedEvents().count,
                point == .beforeImmutableEventWrite ? 0 : 1
            )

            try await registry.approve(request)
            XCTAssertEqual(
                try fixture.decodedEvents().count,
                1,
                "An exact retry must reconcile or append once, never duplicate the event"
            )
            guard case .activated = await registry.resolvePolicy(
                for: writer(deviceA)
            ) else {
                return XCTFail("The reconciled approval was not authoritative")
            }
        }
    }

    func testApprovalWitnessFailureReturnsPendingAndMatchingRetryRepairsWitness()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let witness = FaultingCapabilityWitnessStore()
        let registry = try fixture.registry(witnessStore: witness)
        try await registry.register(registration(deviceA, time: 10))
        try await registry.register(registration(deviceB, time: 11))
        let request = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 100,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 20)
        )
        witness.failNextPersist()

        do {
            try await registry.approve(request)
            XCTFail("Witness persistence failure unexpectedly returned terminal success")
        } catch {
            assertPending(error)
        }
        XCTAssertEqual(try fixture.decodedEvents().count, 1)
        XCTAssertNil(try witness.load())

        try await registry.approve(request)
        XCTAssertEqual(try fixture.decodedEvents().count, 1)
        XCTAssertEqual(try witness.load()?.state, .active)
        guard case .activated = await registry.resolvePolicy(
            for: writer(deviceA)
        ) else {
            return XCTFail("Matching retry did not repair the local witness")
        }
    }

    func testMatchingDurabilityConfirmationFailureIsPendingAndRetryIsIdempotent()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let fault = OneShotRegistryFault()
        let registry = try fixture.registry(faultInjector: fault.inject)
        try await registry.register(registration(deviceA, time: 10))
        try await registry.register(registration(deviceB, time: 11))
        let request = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 100,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 20)
        )
        try await registry.approve(request)
        fault.arm(.beforeMatchingEventDurabilityConfirmation)

        do {
            try await registry.approve(request)
            XCTFail("Ambiguous matching-event confirmation unexpectedly succeeded")
        } catch {
            assertPending(error)
        }
        XCTAssertEqual(try fixture.decodedEvents().count, 1)

        try await registry.approve(request)
        XCTAssertEqual(try fixture.decodedEvents().count, 1)
    }

    func testRevocationAppendAndWitnessAmbiguitiesConvergeWithoutDuplicateEvents()
        async throws
    {
        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let fault = OneShotRegistryFault()
            let registry = try fixture.registry(faultInjector: fault.inject)
            try await registry.register(registration(deviceA, time: 10))
            try await registry.register(registration(deviceB, time: 11))
            try await registry.approve(approval(required: [deviceA, deviceB], time: 20))
            let revocation = JournalVersionedWriterRevocation(
                revokingDeviceIdentityDigest: deviceA,
                explicitRevocationID: UUID(),
                revokedAt: Date(timeIntervalSince1970: 40)
            )
            fault.arm(.afterImmutableEventWriteBeforeDirectorySync)

            do {
                try await registry.revoke(revocation)
                XCTFail("Ambiguous revocation append unexpectedly returned success")
            } catch {
                assertPending(error)
            }
            XCTAssertEqual(try fixture.decodedEvents().count, 2)

            try await registry.revoke(revocation)
            XCTAssertEqual(try fixture.decodedEvents().count, 2)
            let resolution = await registry.resolvePolicy(for: writer(deviceA))
            XCTAssertEqual(
                resolution,
                .readOnly(.activationRevoked)
            )
        }

        do {
            let fixture = try ActivationFixture()
            defer { fixture.remove() }
            let witness = FaultingCapabilityWitnessStore()
            let registry = try fixture.registry(witnessStore: witness)
            try await registry.register(registration(deviceA, time: 10))
            try await registry.register(registration(deviceB, time: 11))
            try await registry.approve(approval(required: [deviceA, deviceB], time: 20))
            let revocation = JournalVersionedWriterRevocation(
                revokingDeviceIdentityDigest: deviceA,
                explicitRevocationID: UUID(),
                revokedAt: Date(timeIntervalSince1970: 40)
            )
            witness.failNextPersist()

            do {
                try await registry.revoke(revocation)
                XCTFail("Revocation witness failure unexpectedly returned success")
            } catch {
                assertPending(error)
            }
            XCTAssertEqual(try fixture.decodedEvents().count, 2)
            XCTAssertEqual(try witness.load()?.state, .active)

            try await registry.revoke(revocation)
            XCTAssertEqual(try fixture.decodedEvents().count, 2)
            XCTAssertEqual(try witness.load()?.state, .revoked)
            let resolution = await registry.resolvePolicy(for: writer(deviceA))
            XCTAssertEqual(
                resolution,
                .readOnly(.activationRevoked)
            )
        }
    }

    func testHeadCacheFailureCannotChangeApprovalOrRevocationAuthority()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let fault = OneShotRegistryFault(.beforeHeadCacheWrite)
        let registry = try fixture.registry(faultInjector: fault.inject)
        try await registry.register(registration(deviceA, time: 10))
        try await registry.register(registration(deviceB, time: 11))
        let approval = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 100,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 20)
        )

        try await registry.approve(approval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.activation.path))
        guard case .activated = await registry.resolvePolicy(
            for: writer(deviceA)
        ) else {
            return XCTFail("Missing optional head cache changed graph authority")
        }

        try await registry.approve(approval)
        let activeCache = try Data(contentsOf: fixture.activation)
        let revocation = JournalVersionedWriterRevocation(
            revokingDeviceIdentityDigest: deviceA,
            explicitRevocationID: UUID(),
            revokedAt: Date(timeIntervalSince1970: 40)
        )
        fault.arm(.beforeHeadCacheWrite)
        try await registry.revoke(revocation)
        XCTAssertEqual(try Data(contentsOf: fixture.activation), activeCache)
        let inspection = await registry.inspect(for: writer(deviceA))
        XCTAssertEqual(inspection.resolution, .readOnly(.activationRevoked))
        guard case .available(let snapshot) = inspection.status,
              case .revoked = snapshot.activationState else {
            return XCTFail("A stale cache changed the authoritative revoked status")
        }

        try await registry.revoke(revocation)
        XCTAssertNotEqual(try Data(contentsOf: fixture.activation), activeCache)
        XCTAssertEqual(try fixture.decodedEvents().count, 2)
    }

    func testSupersededApprovalRetryIsHistoricalOnlyAndCannotReactivate()
        async throws
    {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try fixture.registry()
        try await registry.register(registration(deviceA, time: 10))
        try await registry.register(registration(deviceB, time: 11))
        let approval = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            minimumCompatibleBuild: 100,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 20)
        )
        let revocation = JournalVersionedWriterRevocation(
            revokingDeviceIdentityDigest: deviceA,
            explicitRevocationID: UUID(),
            revokedAt: Date(timeIntervalSince1970: 40)
        )
        try await registry.approve(approval)
        try await registry.revoke(revocation)
        let before = try fixture.decodedEvents()
        let revokedHead = try XCTUnwrap(before.first(where: {
            $0.explicitRevocationID == revocation.explicitRevocationID
        }))

        try await registry.approve(approval)

        let after = try fixture.decodedEvents()
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(
            after.first(where: {
                $0.explicitRevocationID == revocation.explicitRevocationID
            })?.eventHash,
            revokedHead.eventHash
        )
        let inspection = await registry.inspect(for: writer(deviceA))
        XCTAssertEqual(inspection.resolution, .readOnly(.activationRevoked))
        guard case .available(let snapshot) = inspection.status,
              case .revoked(let current) = snapshot.activationState else {
            return XCTFail("Historical approval retry replaced the current revocation")
        }
        XCTAssertEqual(current.explicitRevocationID, revocation.explicitRevocationID)
    }

    private func assertPending(
        _ error: Error,
        excluding privateText: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            error as? JournalVersionedWriterRegistryError,
            .operationOutcomePending,
            file: file,
            line: line
        )
        if let privateText,
           let description = (error as? LocalizedError)?.errorDescription {
            XCTAssertFalse(
                description.contains(privateText),
                "Pending errors must remain content-free",
                file: file,
                line: line
            )
        }
    }

    func testReRegisteringPastTheReplayHistoryCapNeverLocksTheDeviceOut() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        // Each build re-registers the device and adds one replay digest; go
        // well past the 64-digest cap.
        for build in 101...180 {
            try await registry.register(
                registration(deviceA, build: build, time: TimeInterval(100 + build))
            )
            let resolution = await registry.resolvePolicy(
                for: writer(deviceA, build: build)
            )
            XCTAssertNotEqual(
                resolution,
                .readOnly(.rollbackDetected),
                "build \(build) was treated as a rollback"
            )
        }
        let status = await registry.status()
        XCTAssertNotEqual(status, .unavailable(.rollbackDetected))
    }

    func testReplayingAnOldRegistrationStaysARollbackAfterTheCap() async throws {
        let fixture = try ActivationFixture()
        defer { fixture.remove() }
        let registry = try await fixture.activatedRegistry(
            deviceA: deviceA,
            deviceB: deviceB
        )
        try await registry.register(registration(deviceA, build: 101, time: 30))
        _ = await registry.resolvePolicy(for: writer(deviceA, build: 101))
        let build101Bytes = try Data(contentsOf: fixture.acknowledgement(deviceA))
        for build in 102...175 {
            try await registry.register(
                registration(deviceA, build: build, time: TimeInterval(100 + build))
            )
            _ = await registry.resolvePolicy(for: writer(deviceA, build: build))
        }
        try build101Bytes.write(to: fixture.acknowledgement(deviceA), options: .atomic)
        let resolution = await registry.resolvePolicy(for: writer(deviceA, build: 175))
        XCTAssertEqual(resolution, .readOnly(.rollbackDetected))
    }

    private func writer(
        _ digest: String,
        build: Int = 100,
        protocolVersion: JournalWriterProtocolVersion = .branchSnapshotV4
    ) -> JournalWriterDeviceAcknowledgement {
        JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: digest,
            appBuild: build,
            protocolVersion: protocolVersion
        )
    }

    private func registration(
        _ digest: String,
        build: Int = 100,
        protocolVersion: JournalWriterProtocolVersion = .branchSnapshotV4,
        time: TimeInterval,
        explicitReplacementID: UUID? = nil
    ) -> JournalWriterDeviceRegistration {
        JournalWriterDeviceRegistration(
            acknowledgement: writer(
                digest,
                build: build,
                protocolVersion: protocolVersion
            ),
            registrationID: UUID(),
            registeredAt: Date(timeIntervalSince1970: time),
            explicitReplacementID: explicitReplacementID
        )
    }

    private func approval(
        required: [String],
        time: TimeInterval
    ) -> JournalVersionedWriterApproval {
        JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: deviceA,
            requiredDeviceIdentityDigests: required,
            minimumCompatibleBuild: 100,
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: time)
        )
    }

}

private final class ActivationFixture: @unchecked Sendable {
    let container: URL
    let root: URL
    let witness = InMemoryCapabilityWitnessStore()

    var namespace: URL {
        root.appendingPathComponent(".localjournal", isDirectory: true)
    }
    var capabilities: URL {
        namespace.appendingPathComponent("writer-capabilities", isDirectory: true)
    }
    var version: URL {
        capabilities.appendingPathComponent("v2", isDirectory: true)
    }
    var acknowledgements: URL {
        version.appendingPathComponent("acknowledgements", isDirectory: true)
    }
    var events: URL {
        version.appendingPathComponent("events", isDirectory: true)
    }
    var activation: URL {
        version.appendingPathComponent("head.json")
    }
    var legacyActivation: URL {
        capabilities.appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("activation.json")
    }

    func acknowledgement(_ deviceIdentityDigest: String) -> URL {
        acknowledgements.appendingPathComponent("\(deviceIdentityDigest).json")
    }

    func eventURL(_ hash: String) -> URL {
        events.appendingPathComponent("\(hash).json")
    }

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalWriterActivation-\(UUID().uuidString)",
            isDirectory: true
        )
        root = container.appendingPathComponent("journal", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func registry(
        witnessStore: (any JournalWriterCapabilityWitnessStore)? = nil,
        faultInjector: JournalVersionedWriterRegistryFaultInjector? = nil
    ) throws -> JournalVersionedWriterActivationRegistry {
        let fileSystem = try POSIXJournalFileSystem(rootURL: root)
        let coordinator = try NSFileCoordinatorJournalCanonicalAccess(
            rootURL: root,
            fileSystem: fileSystem
        )
        return try JournalVersionedWriterActivationRegistry(
            journalRootURL: root,
            fileSystem: fileSystem,
            canonicalAccessCoordinator: coordinator,
            witnessStore: witnessStore ?? witness,
            faultInjector: faultInjector
        )
    }

    func copyEvents(to destination: ActivationFixture) throws {
        try FileManager.default.createDirectory(
            at: destination.events,
            withIntermediateDirectories: true
        )
        for event in try FileManager.default.contentsOfDirectory(
            at: events,
            includingPropertiesForKeys: nil
        ) {
            try FileManager.default.copyItem(
                at: event,
                to: destination.events.appendingPathComponent(event.lastPathComponent)
            )
        }
    }

    func decodedEvents() throws -> [
        JournalVersionedWriterActivationRegistry.PersistedCapabilityEvent
    ] {
        guard FileManager.default.fileExists(atPath: events.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: events,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .map { url in
            try JournalVersionedWriterActivationRegistry.decode(
                Data(contentsOf: url),
                maximumBytes: 512 * 1024
            )
        }
    }

    func decodedAcknowledgements() throws -> [
        JournalVersionedWriterActivationRegistry.PersistedWriterAcknowledgement
    ] {
        guard FileManager.default.fileExists(atPath: acknowledgements.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: acknowledgements,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .map { url in
            try JournalVersionedWriterActivationRegistry.decode(
                Data(contentsOf: url),
                maximumBytes: 128 * 1024
            )
        }
        .sorted { $0.deviceIdentityDigest < $1.deviceIdentityDigest }
    }

    func installEvent(
        _ event: JournalVersionedWriterActivationRegistry.PersistedCapabilityEvent
    ) throws {
        try FileManager.default.createDirectory(at: events, withIntermediateDirectories: true)
        try JournalVersionedWriterActivationRegistry.encode(event).write(
            to: eventURL(event.eventHash)
        )
    }

    func sharedCapabilityFileDigest() throws -> String {
        let files = try allCapabilityFiles().filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.path < $1.path }
        var material = Data()
        for file in files {
            material.append(Data(file.lastPathComponent.utf8))
            material.append(0)
            material.append(try Data(contentsOf: file))
            material.append(0)
        }
        return JournalRootID(identityMaterial: material).opaqueValue
    }

    func activatedRegistry(
        deviceA: String,
        deviceB: String
    ) async throws -> JournalVersionedWriterActivationRegistry {
        let registry = try self.registry()
        try await registry.register(
            JournalWriterDeviceRegistration(
                acknowledgement: JournalWriterDeviceAcknowledgement(
                    deviceIdentityDigest: deviceA,
                    appBuild: 100,
                    protocolVersion: .branchSnapshotV4
                ),
                registrationID: UUID(),
                registeredAt: Date(timeIntervalSince1970: 10)
            )
        )
        try await registry.register(
            JournalWriterDeviceRegistration(
                acknowledgement: JournalWriterDeviceAcknowledgement(
                    deviceIdentityDigest: deviceB,
                    appBuild: 100,
                    protocolVersion: .branchSnapshotV4
                ),
                registrationID: UUID(),
                registeredAt: Date(timeIntervalSince1970: 11)
            )
        )
        try await registry.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceA,
                requiredDeviceIdentityDigests: [deviceA, deviceB],
                minimumCompatibleBuild: 100,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 20)
            )
        )
        return registry
    }

    func allCapabilityFiles() throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: namespace,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else { return [] }
        return enumerator.compactMap { $0 as? URL }
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }
}

private final class InMemoryCapabilityWitnessStore:
    JournalWriterCapabilityWitnessStore,
    @unchecked Sendable
{
    let rollbackProtection: JournalWriterCapabilityRollbackProtection = .ephemeral
    private let lock = NSLock()
    private var value: JournalWriterCapabilityWitness?

    func load() throws -> JournalWriterCapabilityWitness? {
        lock.withLock { value }
    }

    func persist(_ witness: JournalWriterCapabilityWitness) throws {
        lock.withLock { value = witness }
    }

    func reset() {
        lock.withLock { value = nil }
    }
}

private enum InjectedRegistryControlPlaneFault: Error {
    case injected
}

private final class OneShotRegistryFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armedPoint: JournalVersionedWriterRegistryFaultPoint?
    private var fired = false
    private var totalFireCount = 0

    init(_ point: JournalVersionedWriterRegistryFaultPoint? = nil) {
        armedPoint = point
    }

    var fireCount: Int { lock.withLock { totalFireCount } }

    func arm(_ point: JournalVersionedWriterRegistryFaultPoint) {
        lock.withLock {
            armedPoint = point
            fired = false
        }
    }

    func inject(_ point: JournalVersionedWriterRegistryFaultPoint) throws {
        let shouldThrow = lock.withLock { () -> Bool in
            guard !fired, armedPoint == point else { return false }
            fired = true
            totalFireCount += 1
            return true
        }
        if shouldThrow { throw InjectedRegistryControlPlaneFault.injected }
    }
}

private final class FaultingCapabilityWitnessStore:
    JournalWriterCapabilityWitnessStore,
    @unchecked Sendable
{
    let rollbackProtection: JournalWriterCapabilityRollbackProtection = .ephemeral
    private let lock = NSLock()
    private var value: JournalWriterCapabilityWitness?
    private var shouldFailNextPersist = false

    func load() throws -> JournalWriterCapabilityWitness? {
        lock.withLock { value }
    }

    func persist(_ witness: JournalWriterCapabilityWitness) throws {
        let shouldThrow = lock.withLock { () -> Bool in
            if shouldFailNextPersist {
                shouldFailNextPersist = false
                return true
            }
            value = witness
            return false
        }
        if shouldThrow { throw InjectedRegistryControlPlaneFault.injected }
    }

    func failNextPersist() {
        lock.withLock { shouldFailNextPersist = true }
    }
}

private final class DurabilityRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [JournalFileDurabilityEvent] = []

    var values: [JournalFileDurabilityEvent] {
        lock.withLock { storage }
    }

    func record(_ event: JournalFileDurabilityEvent) {
        lock.withLock { storage.append(event) }
    }
}

private struct PermissionDeniedActivationCoordinator:
    JournalCanonicalAccessCoordinating,
    Sendable
{
    func coordinate<Value: Sendable>(
        intents: [JournalCanonicalAccessIntent],
        accessor: @escaping @Sendable ([JournalCanonicalAccessIntent]) throws -> Value
    ) async throws -> Value {
        throw JournalFileSystemError.posix(
            operation: "openat",
            path: "redacted-by-registry-boundary",
            code: EACCES
        )
    }
}
