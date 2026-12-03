import CryptoKit
import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitDevelopmentAuditFixedLaneVerifierTests:
    XCTestCase
{
    private let runID = UUID(
        uuidString: "6F000000-0000-4000-8000-000000000006"
    )!
    private let manifestDigest = String(repeating: "a", count: 64)
    private let generation = String(repeating: "1", count: 64)

    func testDedicatedEmptyQAIssuesOpaqueWitnessFromCompletePagedInventory()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)

        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        await fixture.backend.resetReadCursors()
        let material = try expectedFixtureMaterial(for: fixture.fixtures[0])
        let proof = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
            witness,
            expectedFixtureMaterial: material
        )

        XCTAssertEqual(
            proof.containerIdentifier,
            CloudKitDevelopmentAuditZoneCoordinator
                .expectedContainerIdentifier
        )
        XCTAssertEqual(proof.environment, .development)
        XCTAssertEqual(proof.databaseScope, .privateDatabase)
        XCTAssertEqual(proof.accountAlias, "qa-account-a")
        XCTAssertEqual(proof.teamIdentifier, "LOCALJOURNALTEAM")
        XCTAssertEqual(proof.deviceIdentifier, "qa-mac")
        XCTAssertEqual(proof.platform, .macOS)
        XCTAssertEqual(
            proof.zoneName,
            CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName
        )
        XCTAssertEqual(proof.zoneOwnerName, fixedOwner)
        XCTAssertEqual(proof.accountGeneration, generation)
        XCTAssertEqual(proof.runID, runID)
        XCTAssertEqual(
            proof.taskOwnershipMarker,
            "localjournal.task-owned.\(runID.uuidString)"
        )
        XCTAssertEqual(proof.fixtureManifestDigest, manifestDigest)
        XCTAssertEqual(proof.policy, .dedicatedEmptyQA)
        XCTAssertEqual(
            proof.namespaceRecordName,
            CloudKitDevelopmentAuditZoneCoordinator.fixedNamespaceRecordName
        )
        XCTAssertEqual(
            proof.namespaceRecordType,
            CloudKitDevelopmentAuditZoneCoordinator.fixedNamespaceRecordName
        )
        XCTAssertEqual(proof.namespaceChangeTag, "namespace-change-tag")
        XCTAssertEqual(proof.expectedFixtureKind, material.component.kind)
        XCTAssertEqual(
            proof.expectedFixtureOpaqueRecordName,
            material.opaqueRecordName
        )
        XCTAssertEqual(
            proof.expectedFixtureLogicalDigest,
            material.component.logicalDigest
        )
        XCTAssertEqual(
            proof.expectedFixturePayloadSHA256,
            SHA256.hash(data: material.payload)
                .map { String(format: "%02x", $0) }
                .joined()
        )
        XCTAssertEqual(
            proof.description,
            "CloudKitDevelopmentAuditFixedLaneCanonicalScopeProof(verified)"
        )
        XCTAssertFalse(proof.description.contains(manifestDigest))
        XCTAssertFalse(
            proof.description.contains(material.component.logicalDigest)
        )
        XCTAssertFalse(
            proof.description.contains(
                material.payload.base64EncodedString()
            )
        )
        XCTAssertFalse(
            Mirror(reflecting: proof).children.contains {
                $0.value is Data
            }
        )
        XCTAssertEqual(
            witness.description,
            "CloudKitDevelopmentAuditFixedLaneWitness(verified)"
        )
        XCTAssertFalse(witness.description.contains(manifestDigest))
        let snapshot = await fixture.backend.snapshot()
        XCTAssertEqual(
            Array(snapshot.readEvents.suffix(5)),
            ["zones", "zones", "records", "records", "namespace"]
        )
        XCTAssertEqual(
            snapshot.exactFetches.last?.recordName,
            CloudKitDevelopmentAuditZoneCoordinator.fixedNamespaceRecordName
        )
        XCTAssertEqual(snapshot.exactFetches.last?.zoneName, fixedZone)
        XCTAssertEqual(snapshot.readEvents.last, "namespace")

        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial: material
            )
        }
    }

    func testFreshVerifierRejectsPreRestartWitnessAsStale() async throws {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        let freshVerifier = CloudKitDevelopmentAuditFixedLaneVerifier(
            backend: fixture.backend
        )

        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await freshVerifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
    }

    func testManagedQAPolicyIsRejectedBeforeBackendAccess() async throws {
        let fixture = try makeFixture(
            policy: .preservePreexistingManagedQA,
            additionalRecords: [
                baselineRecord(
                    name: "preexisting-synthetic-baseline",
                    type: "LJEventV1"
                ),
            ]
        )

        await XCTAssertThrowsFixedLaneError(.invalidScope) {
            _ = try await fixture.verifier.issueWitness(
                request: fixture.request,
                accountWitnessVerifier: fixture.accountVerifier
            )
        }
        let snapshot = await fixture.backend.snapshot()
        XCTAssertEqual(snapshot.readCount, 0)
    }

    func testDedicatedEmptyBaselineAndExactRunOverlayCanBeRevalidated()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let first = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )

        await fixture.backend.setRecords(
            namespaceRecords()
                + fixture.fixtures.map(runRecord)
        )
        let second = try await fixture.verifier.revalidate(first)

        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await fixture.verifier.revalidate(first)
        }
        await fixture.backend.setRecords(namespaceRecords())
        let proof = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
            second,
            expectedFixtureMaterial:
                expectedFixtureMaterial(for: fixture.fixtures[0])
        )
        XCTAssertEqual(proof.accountGeneration, generation)
        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                second,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
    }

    func testNamespaceAbsenceWrongTypeOwnerAndChangeTagFailClosed() async throws {
        let cases: [(
            [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem],
            CloudKitDevelopmentAuditFixedLaneNamespaceObservation,
            CloudKitDevelopmentAuditFixedLaneVerifierError
        )] = [
            (
                [],
                .absent(
                    zoneName: fixedZone,
                    ownerName: fixedOwner,
                    accountGeneration: generation
                ),
                .namespaceMissing
            ),
            (
                [namespaceRecord(type: "WrongNamespaceV1")],
                .present(
                    namespaceRecord(type: "WrongNamespaceV1"),
                    accountGeneration: generation
                ),
                .namespaceMismatch
            ),
            (
                [namespaceRecord(owner: "foreign-owner")],
                .present(
                    namespaceRecord(owner: "foreign-owner"),
                    accountGeneration: generation
                ),
                .foreignEvidence
            ),
            (
                [namespaceRecord(changeTag: "")],
                .present(
                    namespaceRecord(changeTag: ""),
                    accountGeneration: generation
                ),
                .namespaceMismatch
            ),
        ]

        for (records, namespace, expectedError) in cases {
            let fixture = try makeFixture(
                policy: .dedicatedEmptyQA,
                records: records,
                namespaceObservation: namespace
            )
            await XCTAssertThrowsFixedLaneError(expectedError) {
                _ = try await fixture.verifier.issueWitness(
                    request: fixture.request,
                    accountWitnessVerifier: fixture.accountVerifier
                )
            }
            let snapshot = await fixture.backend.snapshot()
            XCTAssertEqual(snapshot.mutationCount, 0)
        }
    }

    func testInventoryAndExactNamespaceMustAgree() async throws {
        let fixture = try makeFixture(
            policy: .dedicatedEmptyQA,
            namespaceObservation: .present(
                namespaceRecord(changeTag: "different-tag"),
                accountGeneration: generation
            )
        )

        await XCTAssertThrowsFixedLaneError(.namespaceMismatch) {
            _ = try await fixture.verifier.issueWitness(
                request: fixture.request,
                accountWitnessVerifier: fixture.accountVerifier
            )
        }
    }

    func testDedicatedEmptyRejectsAdditionalRecordAndManagedPolicyCannotOverride()
        async throws
    {
        let extra = baselineRecord(name: "existing-synthetic", type: "LJEventV1")
        let emptyFixture = try makeFixture(
            policy: .dedicatedEmptyQA,
            additionalRecords: [extra]
        )
        await XCTAssertThrowsFixedLaneError(.dedicatedZoneNotEmpty) {
            _ = try await emptyFixture.verifier.issueWitness(
                request: emptyFixture.request,
                accountWitnessVerifier: emptyFixture.accountVerifier
            )
        }

        let managedFixture = try makeFixture(
            policy: .preservePreexistingManagedQA,
            additionalRecords: [extra]
        )
        await XCTAssertThrowsFixedLaneError(.invalidScope) {
            _ = try await managedFixture.verifier.issueWitness(
                request: managedFixture.request,
                accountWitnessVerifier: managedFixture.accountVerifier
            )
        }
        let managedSnapshot = await managedFixture.backend.snapshot()
        XCTAssertEqual(managedSnapshot.readCount, 0)
    }

    func testPartialDuplicateForeignAndFixtureCollisionInventoriesFailClosed()
        async throws
    {
        let base = try makeFixture(policy: .dedicatedEmptyQA)
        await base.backend.setZonePages([
            .init(
                items: [.init(zoneName: fixedZone, ownerName: fixedOwner)],
                accountGeneration: generation,
                nextCursor: nil,
                isComplete: false
            ),
        ])
        await XCTAssertThrowsFixedLaneError(.partialInventory) {
            _ = try await base.verifier.issueWitness(
                request: base.request,
                accountWitnessVerifier: base.accountVerifier
            )
        }

        let duplicate = try makeFixture(
            policy: .dedicatedEmptyQA,
            records: namespaceRecords() + namespaceRecords()
        )
        await XCTAssertThrowsFixedLaneError(.duplicateEvidence) {
            _ = try await duplicate.verifier.issueWitness(
                request: duplicate.request,
                accountWitnessVerifier: duplicate.accountVerifier
            )
        }

        let foreign = try makeFixture(policy: .dedicatedEmptyQA)
        await foreign.backend.setZonePages([
            .init(
                items: [
                    .init(zoneName: fixedZone, ownerName: fixedOwner),
                    .init(zoneName: "ForeignCustomZone", ownerName: fixedOwner),
                ],
                accountGeneration: generation,
                nextCursor: nil,
                isComplete: true
            ),
        ])
        await XCTAssertThrowsFixedLaneError(.foreignEvidence) {
            _ = try await foreign.verifier.issueWitness(
                request: foreign.request,
                accountWitnessVerifier: foreign.accountVerifier
            )
        }

        let collisionSeed = try makeFixture(policy: .dedicatedEmptyQA)
        let colliding = runRecord(collisionSeed.fixtures[0])
        await collisionSeed.backend.setRecords(namespaceRecords() + [colliding])
        await XCTAssertThrowsFixedLaneError(.fixtureCollision) {
            _ = try await collisionSeed.verifier.issueWitness(
                request: collisionSeed.request,
                accountWitnessVerifier: collisionSeed.accountVerifier
            )
        }
    }

    func testAccountGenerationDriftAcrossPagesAndExactFetchFailsClosed()
        async throws
    {
        let pageDrift = try makeFixture(policy: .dedicatedEmptyQA)
        await pageDrift.backend.setRecordPages([
            .init(
                items: namespaceRecords(),
                accountGeneration: generation,
                nextCursor: "records-2",
                isComplete: false
            ),
            .init(
                items: [],
                accountGeneration: String(repeating: "2", count: 64),
                nextCursor: nil,
                isComplete: true
            ),
        ])
        await XCTAssertThrowsFixedLaneError(.accountGenerationDrift) {
            _ = try await pageDrift.verifier.issueWitness(
                request: pageDrift.request,
                accountWitnessVerifier: pageDrift.accountVerifier
            )
        }

        let exactDrift = try makeFixture(
            policy: .dedicatedEmptyQA,
            namespaceObservation: .present(
                namespaceRecord(),
                accountGeneration: String(repeating: "3", count: 64)
            )
        )
        await XCTAssertThrowsFixedLaneError(.accountGenerationDrift) {
            _ = try await exactDrift.verifier.issueWitness(
                request: exactDrift.request,
                accountWitnessVerifier: exactDrift.accountVerifier
            )
        }
    }

    func testInvalidScopeManifestAndFixtureNamespaceFailBeforeBackendAccess()
        async throws
    {
        let valid = try makeFixture(policy: .dedicatedEmptyQA)
        let invalidRequests: [CloudKitDevelopmentAuditFixedLaneRequest] = [
            valid.request.replacing(environment: .production),
            valid.request.replacing(databaseScope: .publicDatabase),
            valid.request.replacing(zoneName: "ForeignZone"),
            valid.request.replacing(isPerRunZone: true),
            valid.request.replacing(
                taskOwnershipMarker: "localjournal.task-owned.foreign"
            ),
            valid.request.replacing(
                fixtureManifestDigest: String(repeating: "A", count: 64)
            ),
            valid.request.replacing(fixtures: [
                .init(
                    recordName:
                        CloudKitDevelopmentAuditZoneCoordinator
                            .fixedNamespaceRecordName,
                    recordType: "LJEventV1",
                    syntheticOwnerMarker: valid.request.authorization
                        .taskOwnershipMarker
                ),
            ]),
            valid.request.replacing(fixtures: [
                .init(
                    recordName: "run-namespace-type",
                    recordType:
                        CloudKitDevelopmentAuditZoneCoordinator
                            .fixedNamespaceRecordName,
                    syntheticOwnerMarker: valid.request.authorization
                        .taskOwnershipMarker
                ),
            ]),
        ]

        for request in invalidRequests {
            let backend = RecordingFixedLaneBackend(
                zonePages: validZonePages(),
                recordPages: validRecordPages(),
                namespaceObservation: validNamespaceObservation()
            )
            let verifier = CloudKitDevelopmentAuditFixedLaneVerifier(
                backend: backend
            )
            await XCTAssertThrowsFixedLaneError(.invalidScope) {
                _ = try await verifier.issueWitness(
                    request: request,
                    accountWitnessVerifier: valid.accountVerifier
                )
            }
            let snapshot = await backend.snapshot()
            XCTAssertEqual(snapshot.readCount, 0)
        }
    }

    func testRejectedAccountWitnessStopsBeforeInventoryAccess() async throws {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let rejecting = accountVerifier(
            authorization: fixture.request.authorization,
            observedIdentity: "foreign-stable-account"
        )

        await XCTAssertThrowsFixedLaneError(.accountWitnessRejected) {
            _ = try await fixture.verifier.issueWitness(
                request: fixture.request,
                accountWitnessVerifier: rejecting
            )
        }
        let snapshot = await fixture.backend.snapshot()
        XCTAssertEqual(snapshot.readCount, 0)
    }

    func testFinalizationRejectsAccountDriftInsteadOfReusingPriorWitness()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let identitySource = MutableFixedLaneIdentitySource(
            recordName: "qa-stable-account"
        )
        let verifier = CloudKitDevelopmentAuditFixedLaneVerifier(
            backend: fixture.backend
        )
        let witness = try await verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: accountVerifier(
                authorization: fixture.request.authorization,
                identitySource: identitySource
            )
        )

        await identitySource.setRecordName("foreign-stable-account")

        await XCTAssertThrowsFixedLaneError(.accountWitnessRejected) {
            _ = try await verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
    }

    func testFinalizationRejectsNamespaceDriftBeforeIssuingProof() async throws {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        await fixture.backend.setNamespaceObservation(.present(
            namespaceRecord(changeTag: "namespace-drift"),
            accountGeneration: generation
        ))
        await fixture.backend.setRecords([
            namespaceRecord(changeTag: "namespace-drift"),
        ])

        await XCTAssertThrowsFixedLaneError(.namespaceChanged) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
    }

    func testFinalizationRejectsMismatchedExpectedFixtureAndConsumesWitness()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        let foreignMaterial = try CloudKitRecordMaterial(
            component: SyncComponentID(
                kind: .operationRoot,
                logicalDigest: String(repeating: "c", count: 64)
            ),
            opaqueRecordName: "foreign-record-name",
            payload: Data([0x01])
        )

        await XCTAssertThrowsFixedLaneError(.expectedMaterialMismatch) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial: foreignMaterial
            )
        }
        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
    }

    func testFinalizationRejectsSameFixtureLogicalDigestDriftFromIssuedExpectation()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let issuedMaterial = try expectedFixtureMaterial(
            for: fixture.fixtures[0]
        )
        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        await fixture.backend.resetReadCursors()
        let driftedMaterial = try CloudKitRecordMaterial(
            component: SyncComponentID(
                kind: issuedMaterial.component.kind,
                logicalDigest: String(repeating: "d", count: 64)
            ),
            opaqueRecordName: issuedMaterial.opaqueRecordName,
            payload: issuedMaterial.payload
        )

        await XCTAssertThrowsFixedLaneError(.expectedMaterialMismatch) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial: driftedMaterial
            )
        }
    }

    func testFinalizationRejectsSameFixturePayloadDriftFromIssuedExpectation()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let issuedMaterial = try expectedFixtureMaterial(
            for: fixture.fixtures[0]
        )
        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        await fixture.backend.resetReadCursors()
        let driftedMaterial = try CloudKitRecordMaterial(
            component: issuedMaterial.component,
            opaqueRecordName: issuedMaterial.opaqueRecordName,
            payload: issuedMaterial.payload + Data([0x42])
        )

        await XCTAssertThrowsFixedLaneError(.expectedMaterialMismatch) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial: driftedMaterial
            )
        }
    }

    func testFinalizationRejectsAccountGenerationDriftAndConsumesWitness()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        let driftedGeneration = String(repeating: "9", count: 64)
        await fixture.backend.setZonePages([
            .init(
                items: [.init(zoneName: fixedZone, ownerName: fixedOwner)],
                accountGeneration: driftedGeneration,
                nextCursor: nil,
                isComplete: true
            ),
        ])
        await fixture.backend.setRecordPages([
            .init(
                items: namespaceRecords(),
                accountGeneration: driftedGeneration,
                nextCursor: nil,
                isComplete: true
            ),
        ])
        await fixture.backend.setNamespaceObservation(.present(
            namespaceRecord(),
            accountGeneration: driftedGeneration
        ))

        await XCTAssertThrowsFixedLaneError(.accountGenerationDrift) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await fixture.verifier.finalizeReadOnlyCanonicalScope(
                witness,
                expectedFixtureMaterial:
                    expectedFixtureMaterial(for: fixture.fixtures[0])
            )
        }
    }

    func testRevalidationFailsOnNamespaceOrDedicatedBaselineChangeAndConsumesOldWitness()
        async throws
    {
        let fixture = try makeFixture(policy: .dedicatedEmptyQA)
        let witness = try await fixture.verifier.issueWitness(
            request: fixture.request,
            accountWitnessVerifier: fixture.accountVerifier
        )
        await fixture.backend.setRecords(
            namespaceRecords()
                + [baselineRecord(name: "changed-baseline", type: "LJEventV1")]
        )

        await XCTAssertThrowsFixedLaneError(.dedicatedZoneNotEmpty) {
            _ = try await fixture.verifier.revalidate(witness)
        }
        await XCTAssertThrowsFixedLaneError(.staleWitness) {
            _ = try await fixture.verifier.revalidate(witness)
        }

        let namespaceFixture = try makeFixture(policy: .dedicatedEmptyQA)
        let namespaceWitness =
            try await namespaceFixture.verifier.issueWitness(
                request: namespaceFixture.request,
                accountWitnessVerifier: namespaceFixture.accountVerifier
            )
        await namespaceFixture.backend.setNamespaceObservation(.present(
            namespaceRecord(changeTag: "changed-namespace-tag"),
            accountGeneration: generation
        ))
        await namespaceFixture.backend.setRecords([
            namespaceRecord(changeTag: "changed-namespace-tag"),
        ])
        await XCTAssertThrowsFixedLaneError(.namespaceChanged) {
            _ = try await namespaceFixture.verifier.revalidate(
                namespaceWitness
            )
        }
    }

    func testRepeatedCursorAndWrongRunOverlayFailClosed() async throws {
        let cursorFixture = try makeFixture(policy: .dedicatedEmptyQA)
        await cursorFixture.backend.setZonePages([
            .init(
                items: [.init(zoneName: fixedZone, ownerName: fixedOwner)],
                accountGeneration: generation,
                nextCursor: "same",
                isComplete: false
            ),
            .init(
                items: [],
                accountGeneration: generation,
                nextCursor: "same",
                isComplete: false
            ),
        ])
        await XCTAssertThrowsFixedLaneError(.partialInventory) {
            _ = try await cursorFixture.verifier.issueWitness(
                request: cursorFixture.request,
                accountWitnessVerifier: cursorFixture.accountVerifier
            )
        }

        let overlayFixture = try makeFixture(policy: .dedicatedEmptyQA)
        let witness = try await overlayFixture.verifier.issueWitness(
            request: overlayFixture.request,
            accountWitnessVerifier: overlayFixture.accountVerifier
        )
        var wrong = runRecord(overlayFixture.fixtures[0])
        wrong = .init(
            zoneName: wrong.zoneName,
            ownerName: wrong.ownerName,
            recordName: wrong.recordName,
            recordType: wrong.recordType,
            changeTag: wrong.changeTag,
            taskOwnershipMarker: "localjournal.task-owned.foreign"
        )
        await overlayFixture.backend.setRecords(namespaceRecords() + [wrong])
        await XCTAssertThrowsFixedLaneError(.fixtureCollision) {
            _ = try await overlayFixture.verifier.revalidate(witness)
        }
    }

    private var fixedZone: String {
        CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName
    }

    private var fixedOwner: String {
        CloudKitDevelopmentAuditFixedLaneVerifier.currentUserOwnerName
    }

    private func makeFixture(
        policy: CloudKitDevelopmentAuditFixedLanePolicy,
        additionalRecords: [
            CloudKitDevelopmentAuditFixedLaneRecordInventoryItem
        ] = [],
        records: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem]? = nil,
        namespaceObservation:
            CloudKitDevelopmentAuditFixedLaneNamespaceObservation? = nil
    ) throws -> FixedLaneFixture {
        let authorization = try makeAuthorization()
        let fixtures = try fixedLaneFixtures(authorization: authorization)
        let backend = RecordingFixedLaneBackend(
            zonePages: validZonePages(),
            recordPages: pagedRecordPages(
                records ?? (namespaceRecords() + additionalRecords)
            ),
            namespaceObservation:
                namespaceObservation ?? validNamespaceObservation()
        )
        let expectedFixtureMaterial = try expectedFixtureMaterial(
            for: fixtures[0]
        )
        let request = CloudKitDevelopmentAuditFixedLaneRequest(
            authorization: authorization,
            platform: .macOS,
            environment: .development,
            databaseScope: .privateDatabase,
            fixtureManifestDigest: manifestDigest,
            fixtures: fixtures,
            policy: policy,
            expectedFixtureMaterial: expectedFixtureMaterial
        )
        return .init(
            backend: backend,
            verifier: .init(backend: backend),
            request: request,
            accountVerifier: accountVerifier(authorization: authorization),
            fixtures: fixtures
        )
    }

    private func makeAuthorization(
        zoneName: String? = nil,
        isPerRunZone: Bool = false,
        taskOwnershipMarker: String? = nil
    ) throws -> CloudKitDevelopmentAuditAuthorization {
        try CloudKitDevelopmentAuditGuard.authorize(.init(
            allowRealDevelopmentAudit: true,
            authorizedContainerIdentifier:
                CloudKitDevelopmentAuditZoneCoordinator
                    .expectedContainerIdentifier,
            containerIdentifier:
                CloudKitDevelopmentAuditZoneCoordinator
                    .expectedContainerIdentifier,
            authorizedTaskOwnershipMarker:
                taskOwnershipMarker
                ?? "localjournal.task-owned.\(runID.uuidString)",
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: "qa-account-a",
            teamIdentifier: "LOCALJOURNALTEAM",
            deviceIdentifier: "qa-mac",
            runID: runID,
            zoneName: zoneName ?? fixedZone,
            taskOwnershipMarker:
                taskOwnershipMarker
                ?? "localjournal.task-owned.\(runID.uuidString)"
        ))
    }

    private func fixedLaneFixtures(
        authorization: CloudKitDevelopmentAuditAuthorization
    ) throws -> [CloudKitDevelopmentAuditFixedLaneFixture] {
        let compactRunID = authorization.runID.uuidString
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
        let manifestPrefix = manifestDigest.prefix(12)
        return try [
            (
                "operation",
                CloudKitRecordCodec.recordType(for: .operationRoot)
            ),
            (
                "event",
                CloudKitRecordCodec.recordType(for: .eventEnvelope)
            ),
        ].map { label, recordType in
            CloudKitDevelopmentAuditFixedLaneFixture(
                recordName:
                    "phase6-\(compactRunID)-\(manifestPrefix)-\(label)",
                recordType: recordType,
                syntheticOwnerMarker: authorization.taskOwnershipMarker
            )
        }.sorted()
    }

    private func accountVerifier(
        authorization: CloudKitDevelopmentAuditAuthorization,
        observedIdentity: String = "qa-stable-account"
    ) -> CloudKitDevelopmentAuditAccountWitnessVerifier {
        accountVerifier(
            authorization: authorization,
            identitySource: FixedLaneIdentitySource(
                recordName: observedIdentity
            )
        )
    }

    private func accountVerifier(
        authorization: CloudKitDevelopmentAuditAuthorization,
        identitySource: any CloudKitStableAccountIdentitySource
    ) -> CloudKitDevelopmentAuditAccountWitnessVerifier {
        let stable = try! CloudKitStableAccountIdentity(
            recordName: "qa-stable-account"
        )
        return .init(
            configuration: .init(
                expectedContainerIdentifier:
                    authorization.containerIdentifier,
                expectedEnvironment: .development,
                expectedDatabaseScope: .privateDatabase,
                expectedAccountAlias: authorization.accountAlias,
                expectedTeamIdentifier: authorization.teamIdentifier,
                expectedQAIdentity: stable,
                authorizedMacIdentity: stable,
                authorizedIPhoneIdentity: stable
            ),
            identitySource: identitySource
        )
    }

    private func validZonePages()
        -> [CloudKitDevelopmentAuditFixedLaneZoneInventoryPage] {
        [
            .init(
                items: [],
                accountGeneration: generation,
                nextCursor: "zones-2",
                isComplete: false
            ),
            .init(
                items: [.init(zoneName: fixedZone, ownerName: fixedOwner)],
                accountGeneration: generation,
                nextCursor: nil,
                isComplete: true
            ),
        ]
    }

    private func validRecordPages()
        -> [CloudKitDevelopmentAuditFixedLaneRecordInventoryPage] {
        pagedRecordPages(namespaceRecords())
    }

    private func pagedRecordPages(
        _ records: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem]
    ) -> [CloudKitDevelopmentAuditFixedLaneRecordInventoryPage] {
        let split = min(1, records.count)
        return [
            .init(
                items: Array(records.prefix(split)),
                accountGeneration: generation,
                nextCursor: "records-2",
                isComplete: false
            ),
            .init(
                items: Array(records.dropFirst(split)),
                accountGeneration: generation,
                nextCursor: nil,
                isComplete: true
            ),
        ]
    }

    private func validNamespaceObservation()
        -> CloudKitDevelopmentAuditFixedLaneNamespaceObservation {
        .present(namespaceRecord(), accountGeneration: generation)
    }

    private func namespaceRecords()
        -> [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem] {
        [namespaceRecord()]
    }

    private func namespaceRecord(
        type: String? = nil,
        owner: String? = nil,
        changeTag: String = "namespace-change-tag"
    ) -> CloudKitDevelopmentAuditFixedLaneRecordInventoryItem {
        .init(
            zoneName: fixedZone,
            ownerName: owner ?? fixedOwner,
            recordName:
                CloudKitDevelopmentAuditZoneCoordinator
                    .fixedNamespaceRecordName,
            recordType:
                type
                ?? CloudKitDevelopmentAuditZoneCoordinator
                    .fixedNamespaceRecordName,
            changeTag: changeTag,
            taskOwnershipMarker: nil
        )
    }

    private func baselineRecord(
        name: String,
        type: String
    ) -> CloudKitDevelopmentAuditFixedLaneRecordInventoryItem {
        .init(
            zoneName: fixedZone,
            ownerName: fixedOwner,
            recordName: name,
            recordType: type,
            changeTag: "baseline-\(name)",
            taskOwnershipMarker: nil
        )
    }

    private func runRecord(
        _ fixture: CloudKitDevelopmentAuditFixedLaneFixture
    ) -> CloudKitDevelopmentAuditFixedLaneRecordInventoryItem {
        .init(
            zoneName: fixedZone,
            ownerName: fixedOwner,
            recordName: fixture.recordName,
            recordType: fixture.recordType,
            changeTag: "run-\(fixture.recordName)",
            taskOwnershipMarker: fixture.syntheticOwnerMarker
        )
    }

    private func expectedFixtureMaterial(
        for fixture: CloudKitDevelopmentAuditFixedLaneFixture
    ) throws -> CloudKitRecordMaterial {
        let kind = try XCTUnwrap(SyncComponentKind.allCases.first {
            (try? CloudKitRecordCodec.recordType(for: $0))
                == fixture.recordType
        })
        return try CloudKitRecordMaterial(
            component: SyncComponentID(
                kind: kind,
                logicalDigest: String(repeating: "b", count: 64)
            ),
            opaqueRecordName: fixture.recordName,
            payload: Data([0x00, 0x7f, 0x80, 0xff])
        )
    }
}

private struct FixedLaneFixture {
    let backend: RecordingFixedLaneBackend
    let verifier: CloudKitDevelopmentAuditFixedLaneVerifier
    let request: CloudKitDevelopmentAuditFixedLaneRequest
    let accountVerifier: CloudKitDevelopmentAuditAccountWitnessVerifier
    let fixtures: [CloudKitDevelopmentAuditFixedLaneFixture]
}

private struct FixedLaneIdentitySource: CloudKitStableAccountIdentitySource {
    let recordName: String

    func stableAccountIdentity() async throws
        -> CloudKitStableAccountIdentity? {
        try CloudKitStableAccountIdentity(recordName: recordName)
    }
}

private actor MutableFixedLaneIdentitySource:
    CloudKitStableAccountIdentitySource
{
    private var recordName: String

    init(recordName: String) {
        self.recordName = recordName
    }

    func stableAccountIdentity() async throws
        -> CloudKitStableAccountIdentity? {
        try CloudKitStableAccountIdentity(recordName: recordName)
    }

    func setRecordName(_ recordName: String) {
        self.recordName = recordName
    }
}

private actor RecordingFixedLaneBackend:
    CloudKitDevelopmentAuditFixedLaneReadOnlyBackend
{
    struct ExactFetch {
        let recordName: String
        let zoneName: String
    }

    struct Snapshot {
        let readCount: Int
        let mutationCount: Int
        let readEvents: [String]
        let exactFetches: [ExactFetch]
    }

    private var zonePages: [
        CloudKitDevelopmentAuditFixedLaneZoneInventoryPage
    ]
    private var recordPages: [
        CloudKitDevelopmentAuditFixedLaneRecordInventoryPage
    ]
    private var namespaceObservation:
        CloudKitDevelopmentAuditFixedLaneNamespaceObservation
    private var zonePageIndex = 0
    private var recordPageIndex = 0
    private var readCount = 0
    private var readEvents: [String] = []
    private var exactFetches: [ExactFetch] = []

    init(
        zonePages: [CloudKitDevelopmentAuditFixedLaneZoneInventoryPage],
        recordPages: [CloudKitDevelopmentAuditFixedLaneRecordInventoryPage],
        namespaceObservation:
            CloudKitDevelopmentAuditFixedLaneNamespaceObservation
    ) {
        self.zonePages = zonePages
        self.recordPages = recordPages
        self.namespaceObservation = namespaceObservation
    }

    func fetchCustomZoneInventoryPage(
        after cursor: String?
    ) async throws -> CloudKitDevelopmentAuditFixedLaneZoneInventoryPage {
        readCount += 1
        readEvents.append("zones")
        guard zonePageIndex < zonePages.count else {
            throw FixedLaneBackendError.noPage
        }
        let page = zonePages[zonePageIndex]
        zonePageIndex += 1
        return page
    }

    func fetchRecordInventoryPage(
        inZone zoneName: String,
        after cursor: String?
    ) async throws -> CloudKitDevelopmentAuditFixedLaneRecordInventoryPage {
        readCount += 1
        readEvents.append("records")
        guard recordPageIndex < recordPages.count else {
            throw FixedLaneBackendError.noPage
        }
        let page = recordPages[recordPageIndex]
        recordPageIndex += 1
        return page
    }

    func fetchExactNamespaceRecord(
        named recordName: String,
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditFixedLaneNamespaceObservation {
        readCount += 1
        readEvents.append("namespace")
        exactFetches.append(.init(
            recordName: recordName,
            zoneName: zoneName
        ))
        guard recordName
                == CloudKitDevelopmentAuditZoneCoordinator
                    .fixedNamespaceRecordName,
              zoneName
                == CloudKitDevelopmentAuditZoneCoordinator
                    .fixedManagedZoneName else {
            throw FixedLaneBackendError.unexpectedExactFetch
        }
        return namespaceObservation
    }

    func setZonePages(
        _ pages: [CloudKitDevelopmentAuditFixedLaneZoneInventoryPage]
    ) {
        zonePages = pages
        zonePageIndex = 0
    }

    func setRecordPages(
        _ pages: [CloudKitDevelopmentAuditFixedLaneRecordInventoryPage]
    ) {
        recordPages = pages
        recordPageIndex = 0
    }

    func setRecords(
        _ records: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem]
    ) {
        let split = min(1, records.count)
        recordPages = [
            .init(
                items: Array(records.prefix(split)),
                accountGeneration: String(repeating: "1", count: 64),
                nextCursor: "records-2",
                isComplete: false
            ),
            .init(
                items: Array(records.dropFirst(split)),
                accountGeneration: String(repeating: "1", count: 64),
                nextCursor: nil,
                isComplete: true
            ),
        ]
        recordPageIndex = 0
        zonePageIndex = 0
    }

    func setNamespaceObservation(
        _ observation:
            CloudKitDevelopmentAuditFixedLaneNamespaceObservation
    ) {
        namespaceObservation = observation
        zonePageIndex = 0
        recordPageIndex = 0
    }

    func resetReadCursors() {
        zonePageIndex = 0
        recordPageIndex = 0
    }

    func snapshot() -> Snapshot {
        .init(
            readCount: readCount,
            mutationCount: 0,
            readEvents: readEvents,
            exactFetches: exactFetches
        )
    }
}

private enum FixedLaneBackendError: Error {
    case noPage
    case unexpectedExactFetch
}

private extension CloudKitDevelopmentAuditFixedLaneRequest {
    func replacing(
        environment: CloudKitAuditEnvironment? = nil,
        databaseScope: CloudKitAuditDatabaseScope? = nil,
        zoneName: String? = nil,
        isPerRunZone: Bool? = nil,
        taskOwnershipMarker: String? = nil,
        fixtureManifestDigest: String? = nil,
        fixtures: [CloudKitDevelopmentAuditFixedLaneFixture]? = nil
    ) -> CloudKitDevelopmentAuditFixedLaneRequest {
        let replacementAuthorization = CloudKitDevelopmentAuditAuthorization(
            containerIdentifier: authorization.containerIdentifier,
            accountAlias: authorization.accountAlias,
            teamIdentifier: authorization.teamIdentifier,
            deviceIdentifier: authorization.deviceIdentifier,
            runID: authorization.runID,
            zoneName: zoneName ?? authorization.zoneName,
            taskOwnershipMarker:
                taskOwnershipMarker ?? authorization.taskOwnershipMarker,
            isPerRunZone: isPerRunZone ?? authorization.isPerRunZone
        )
        return .init(
            authorization: replacementAuthorization,
            platform: platform,
            environment: environment ?? self.environment,
            databaseScope: databaseScope ?? self.databaseScope,
            fixtureManifestDigest:
                fixtureManifestDigest ?? self.fixtureManifestDigest,
            fixtures: fixtures ?? self.fixtures,
            policy: policy,
            expectedFixtureFingerprint: expectedFixtureFingerprint
        )
    }
}

private func XCTAssertThrowsFixedLaneError<T>(
    _ expected: CloudKitDevelopmentAuditFixedLaneVerifierError,
    _ expression: () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected \(expected)", file: file, line: line)
    } catch {
        XCTAssertEqual(
            error as? CloudKitDevelopmentAuditFixedLaneVerifierError,
            expected,
            file: file,
            line: line
        )
    }
}
