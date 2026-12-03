import Foundation
import LocalJournalCore
import LocalJournalCloudKit
import XCTest

final class Phase6CloudKitNamespaceBootstrapPolicyTests: XCTestCase {
    func testFrozenManagedZoneAndFixedNamespaceRecordNames() {
        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.managedZoneName,
            "LocalJournalManagedV1"
        )
        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.fixedNamespaceRecordName,
            "LJNamespaceV1"
        )
    }

    func testUnboundMustPersistBindingPreparedBeforeAnyRemoteDecision() throws {
        let session = try makeSession(generation: 7)
        let snapshot = try makeSnapshot(
            bindingState: .unboundLocalMigration,
            currentSession: session,
            localCanonicalEventCount: 0
        )

        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .start
            ),
            .persistBindingPrepared(session)
        )
    }

    func testBindingPreparedCreatesMissingFirstZoneThenFetchesFixedRecord() throws {
        let session = try makeSession(generation: 8)
        let snapshot = try makeSnapshot(
            bindingState: .bindingPrepared(session),
            currentSession: session,
            localCanonicalEventCount: 0
        )

        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .zoneMissing(priorServerZoneEvidence: false)
            ),
            .createZoneIdempotentlyThenFetchFixedNamespace
        )
        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .zoneAvailable
            ),
            .fetchFixedNamespace
        )
        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .fixedNamespaceMissing
            ),
            .compareAndCreateFixedNamespace(snapshot.localHandoff)
        )
    }

    func testMatchingFixedNamespaceAttachesIdempotently() throws {
        let session = try makeSession(generation: 9)
        let snapshot = try makeSnapshot(
            bindingState: .bindingPrepared(session),
            currentSession: session,
            localCanonicalEventCount: 4
        )

        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .fixedNamespaceFound(snapshot.localHandoff)
            ),
            .commitBoundVerified(snapshot.localHandoff)
        )
    }

    func testEmptyLoserAdoptsServerWinnerButNeverOverwritesIt() throws {
        let session = try makeSession(generation: 10)
        let snapshot = try makeSnapshot(
            bindingState: .bindingPrepared(session),
            currentSession: session,
            localCanonicalEventCount: 0
        )
        let winner = try makeHandoff(namespaceByte: 0x22, manifestByte: "d")

        XCTAssertNotEqual(winner, snapshot.localHandoff)
        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .fixedNamespaceFound(winner)
            ),
            .adoptServerWinnerAndCommitBoundVerified(winner)
        )
    }

    func testNonemptyNamespaceMismatchFailsClosedForExplicitImport() throws {
        let session = try makeSession(generation: 11)
        let snapshot = try makeSnapshot(
            bindingState: .bindingPrepared(session),
            currentSession: session,
            localCanonicalEventCount: 1
        )
        let winner = try makeHandoff(namespaceByte: 0x33, manifestByte: "e")

        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .fixedNamespaceFound(winner)
            ),
            .failClosed(.nonemptyNamespaceMismatchRequiresExplicitImport)
        )
    }

    func testPreviouslyVerifiedMissingZoneAlwaysRequiresRemoteReset() throws {
        let session = try makeSession(generation: 12)
        let verifiedStates: [CloudKitNamespaceBindingState] = [
            .boundVerified(session),
            .detachedPreviouslyVerified(session),
        ]

        for state in verifiedStates {
            let snapshot = try makeSnapshot(
                bindingState: state,
                currentSession: session,
                localCanonicalEventCount: 8
            )
            for priorEvidence in [false, true] {
                XCTAssertEqual(
                    CloudKitNamespaceBootstrapPolicy.decide(
                        snapshot: snapshot,
                        observation: .zoneMissing(
                            priorServerZoneEvidence: priorEvidence
                        )
                    ),
                    .remoteResetRequired
                )
            }
        }
    }

    func testCreateOnlyACKCommitsOnlyExactFixedNamespaceHandoff() throws {
        let session = try makeSession(generation: 13)
        let snapshot = try makeSnapshot(
            bindingState: .bindingPrepared(session),
            currentSession: session,
            localCanonicalEventCount: 3
        )

        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .createOnlyAcknowledged(snapshot.localHandoff)
            ),
            .commitBoundVerified(snapshot.localHandoff)
        )

        let mismatchedACK = try makeHandoff(
            namespaceByte: 0x44,
            manifestByte: "f"
        )
        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.decide(
                snapshot: snapshot,
                observation: .createOnlyAcknowledged(mismatchedACK)
            ),
            .failClosed(.fixedNamespaceAcknowledgementMismatch)
        )
    }

    func testStaleOrDifferentAccountSessionFailsBeforeZoneDecision() throws {
        let current = try makeSession(accountByte: "a", generation: 14)
        let stale = try makeSession(accountByte: "a", generation: 13)
        let differentAccount = try makeSession(accountByte: "b", generation: 14)

        for preparedState in [
            CloudKitNamespaceBindingState.bindingPrepared(stale),
            .bindingPrepared(differentAccount),
        ] {
            let snapshot = try makeSnapshot(
                bindingState: preparedState,
                currentSession: current,
                localCanonicalEventCount: 0
            )
            XCTAssertEqual(
                CloudKitNamespaceBootstrapPolicy.decide(
                    snapshot: snapshot,
                    observation: .zoneMissing(priorServerZoneEvidence: false)
                ),
                .failClosed(.accountSessionMismatch)
            )
        }
    }

    func testCanonicalPublishRequiresVerifiedCurrentBindingNamespaceACKAndWinnerKey() throws {
        let current = try makeSession(generation: 15)
        let stale = try makeSession(generation: 14)
        let confirmedKey = Data(repeating: 0x55, count: 32)

        let blocked: [(CloudKitNamespaceBindingState, Bool, Data?, CloudKitNamespacePublishAuthorization)] = [
            (
                .bindingPrepared(current),
                true,
                confirmedKey,
                .blocked(.bindingNotVerified)
            ),
            (
                .boundVerified(stale),
                true,
                confirmedKey,
                .blocked(.accountSessionMismatch)
            ),
            (
                .boundVerified(current),
                false,
                confirmedKey,
                .blocked(.fixedNamespaceNotAcknowledged)
            ),
            (
                .boundVerified(current),
                true,
                nil,
                .blocked(.addressingKeyNotConfirmed)
            ),
        ]

        for (binding, acknowledged, key, expected) in blocked {
            XCTAssertEqual(
                CloudKitNamespaceBootstrapPolicy.authorizeCanonicalPublish(
                    bindingState: binding,
                    currentSession: current,
                    fixedNamespaceAcknowledged: acknowledged,
                    confirmedAddressingKey: key
                ),
                expected
            )
        }

        XCTAssertEqual(
            CloudKitNamespaceBootstrapPolicy.authorizeCanonicalPublish(
                bindingState: .boundVerified(current),
                currentSession: current,
                fixedNamespaceAcknowledged: true,
                confirmedAddressingKey: confirmedKey
            ),
            .authorized
        )
    }

    private func makeSnapshot(
        bindingState: CloudKitNamespaceBindingState,
        currentSession: CloudKitAccountSessionFence,
        localCanonicalEventCount: Int
    ) throws -> CloudKitNamespaceBootstrapSnapshot {
        try CloudKitNamespaceBootstrapSnapshot(
            bindingState: bindingState,
            currentSession: currentSession,
            localCanonicalEventCount: localCanonicalEventCount,
            localHandoff: makeHandoff(namespaceByte: 0x11, manifestByte: "c")
        )
    }

    private func makeSession(
        accountByte: String = "a",
        generation: UInt64
    ) throws -> CloudKitAccountSessionFence {
        try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: accountByte, count: 64),
            generation: SyncAccountGeneration(generation)
        )
    }

    private func makeHandoff(
        namespaceByte: UInt8,
        manifestByte: String
    ) throws -> CloudKitNamespaceHandoff {
        try CloudKitNamespaceHandoff(
            namespaceID: UUID(
                uuid: (
                    namespaceByte, namespaceByte, namespaceByte, namespaceByte,
                    namespaceByte, namespaceByte, 0x40, 0x00,
                    0x80, 0x00, namespaceByte, namespaceByte,
                    namespaceByte, namespaceByte, namespaceByte, namespaceByte
                )
            ),
            manifestDigest: String(repeating: manifestByte, count: 64),
            lineageDigest: String(repeating: "b", count: 64),
            addressingKey: Data(repeating: namespaceByte, count: 32)
        )
    }
}
