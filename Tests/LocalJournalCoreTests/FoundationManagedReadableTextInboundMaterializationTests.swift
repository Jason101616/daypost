import Foundation
import CryptoKit
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedReadableTextInboundMaterializationTests: XCTestCase {
    func testArbitraryOrderComponentsPersistAcrossRestartAndOnlyCompleteClosureMaterializesExactText() async throws {
        let fixture = try ReadableTextInboundFixture(label: "arbitrary-order-restart")
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure()
        var store = try await fixture.createStore()

        let firstOutcome = try await store.applyReadableTextInboundBatch(
            components: [wire.page.inbound(generation: 1)],
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(firstOutcome, .staged)
        try await assertNoReadableProjection(store, wire: wire)
        let firstInboundCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(
            firstInboundCounts,
            JournalManagedReadableTextInboundCounts(
                stagedComponentCount: 1,
                materializedComponentCount: 0,
                engineStateCount: 1
            )
        )
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let secondOutcome = try await store.applyReadableTextInboundBatch(
            components: [wire.envelope.inbound(generation: 2)],
            engineState: fixture.engineState(generation: 2)
        )
        XCTAssertEqual(secondOutcome, .staged)
        try await assertNoReadableProjection(store, wire: wire)
        let secondInboundCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(
            secondInboundCounts,
            JournalManagedReadableTextInboundCounts(
                stagedComponentCount: 2,
                materializedComponentCount: 0,
                engineStateCount: 1
            )
        )
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let finalOutcome = try await store.applyReadableTextInboundBatch(
            components: [wire.root.inbound(generation: 3)],
            engineState: fixture.engineState(generation: 3)
        )
        XCTAssertEqual(finalOutcome, .materialized)
        try await assertExactReadableProjection(store, wire: wire)
        let finalInboundCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(
            finalInboundCounts,
            JournalManagedReadableTextInboundCounts(
                stagedComponentCount: 0,
                materializedComponentCount: 3,
                engineStateCount: 1
            )
        )
        let finalEngineState = try await store.loadSyncEngineState(
            accountScopeDigest: fixture.accountScopeDigest,
            zoneName: fixture.zoneName
        )
        XCTAssertEqual(finalEngineState, fixture.engineState(generation: 3))
        await store.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        defer { raw.close() }
        try assertNoOutboundExportACKOrMediaSideEffects(raw)
    }

    func testCompleteClosureCommitsGraphProjectionDispositionAndCoveringStateThenReplayIsIdempotent() async throws {
        let fixture = try ReadableTextInboundFixture(label: "atomic-replay")
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure()
        var store = try await fixture.createStore()
        let delivery = wire.all.reversed().map {
            $0.inbound(generation: 7)
        }
        let state = fixture.engineState(generation: 7)

        let initialOutcome = try await store.applyReadableTextInboundBatch(
            components: delivery,
            engineState: state
        )
        XCTAssertEqual(initialOutcome, .materialized)
        try await assertExactReadableProjection(store, wire: wire)
        let firstCounts = try await store.counts()
        let firstInboundCounts = try await store.readableTextInboundCounts()
        let replayOutcome = try await store.applyReadableTextInboundBatch(
            components: delivery,
            engineState: state
        )
        XCTAssertEqual(replayOutcome, .alreadyCommitted)
        let replayCounts = try await store.counts()
        let replayInboundCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(replayCounts, firstCounts)
        XCTAssertEqual(replayInboundCounts, firstInboundCounts)
        try await assertExactReadableProjection(store, wire: wire)
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        try await assertExactReadableProjection(store, wire: wire)
        let reopenedEngineState = try await store.loadSyncEngineState(
            accountScopeDigest: fixture.accountScopeDigest,
            zoneName: fixture.zoneName
        )
        XCTAssertEqual(reopenedEngineState, state)
        await store.close()
    }

    func testMissingComponentStaysStagedWhileTamperScopeRootAndHeadsRejectWithoutProjection() async throws {
        let incompleteFixture = try ReadableTextInboundFixture(
            label: "missing-component"
        )
        defer { incompleteFixture.remove() }
        let incompleteWire = try incompleteFixture.makeWireClosure()
        var store = try await incompleteFixture.createStore()
        let incompleteOutcome = try await store.applyReadableTextInboundBatch(
            components: [
                incompleteWire.page.inbound(generation: 1),
                incompleteWire.envelope.inbound(generation: 1),
            ],
            engineState: incompleteFixture.engineState(generation: 1)
        )
        XCTAssertEqual(incompleteOutcome, .staged)
        try await assertNoReadableProjection(store, wire: incompleteWire)
        await store.close()

        let tamperFixture = try ReadableTextInboundFixture(label: "tamper")
        defer { tamperFixture.remove() }
        let tamperWire = try tamperFixture.makeWireClosure()
        store = try await tamperFixture.createStore()
        var changedPayload = tamperWire.page.payload
        changedPayload.append(0x20)
        let tampered = JournalManagedReadableTextInboundComponent(
            namespaceID: tamperFixture.namespaceID,
            component: tamperWire.page.component,
            opaqueRecordName: tamperWire.page.opaqueRecordName,
            canonicalPayload: changedPayload,
            receiveGeneration: 1,
            receivedAtMilliseconds: 101
        )
        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: [tampered],
                engineState: tamperFixture.engineState(generation: 1)
            )
            XCTFail("Digest-mismatched payload must not be staged")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .componentDigestMismatch
            )
        }
        try await assertNoReadableProjection(store, wire: tamperWire)
        let tamperCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(tamperCounts, .zero)
        await store.close()

        let scopeFixture = try ReadableTextInboundFixture(label: "scope")
        defer { scopeFixture.remove() }
        let scopeWire = try scopeFixture.makeWireClosure()
        store = try await scopeFixture.createStore()
        let wrongScope = JournalManagedReadableTextInboundComponent(
            namespaceID: String(repeating: "f", count: 64),
            component: scopeWire.root.component,
            opaqueRecordName: scopeWire.root.opaqueRecordName,
            canonicalPayload: scopeWire.root.payload,
            receiveGeneration: 1,
            receivedAtMilliseconds: 101
        )
        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: [wrongScope],
                engineState: scopeFixture.engineState(generation: 1)
            )
            XCTFail("A foreign namespace must fail before inbox mutation")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .scopeMismatch
            )
        }
        let scopeCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(scopeCounts, .zero)
        await store.close()

        let rootFixture = try ReadableTextInboundFixture(label: "wrong-root")
        defer { rootFixture.remove() }
        let wrongRootWire = try rootFixture.makeWireClosure(
            pageNamespaceID: String(repeating: "e", count: 64)
        )
        store = try await rootFixture.createStore()
        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: wrongRootWire.all.map {
                    $0.inbound(generation: 1)
                },
                engineState: rootFixture.engineState(generation: 1)
            )
            XCTFail("A root bound to a foreign page must fail closed")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .invalidClosure
            )
        }
        try await assertNoReadableProjection(store, wire: wrongRootWire)
        let wrongRootCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(wrongRootCounts, .zero)
        await store.close()

        let headsFixture = try ReadableTextInboundFixture(label: "wrong-heads")
        defer { headsFixture.remove() }
        let wrongHeadsWire = try headsFixture.makeWireClosure(
            rootHeadEventHashes: [String(repeating: "8", count: 64)]
        )
        store = try await headsFixture.createStore()
        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: wrongHeadsWire.all.map {
                    $0.inbound(generation: 1)
                },
                engineState: headsFixture.engineState(generation: 1)
            )
            XCTFail("A false declared head must not publish a projection")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .invalidClosure
            )
        }
        try await assertNoReadableProjection(store, wire: wrongHeadsWire)
        let wrongHeadsCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(wrongHeadsCounts, .zero)
        await store.close()
    }

    func testEveryMaterializationFaultPointRollsBackToStagedPrestateAndReopenProvesAllOrNothing() async throws {
        let expectedPoints = Set([
            "afterInbox",
            "afterAssembly",
            "afterOperation",
            "afterEventsAndParents",
            "afterHeadsAndConflicts",
            "afterProjection",
            "afterInboxDisposition",
            "afterEngineState",
            "beforeCommit",
        ])
        XCTAssertEqual(
            Set(
                JournalManagedReadableTextInboundTransactionPoint.allCases
                    .map(\.rawValue)
            ),
            expectedPoints
        )

        for point in JournalManagedReadableTextInboundTransactionPoint.allCases {
            let fixture = try ReadableTextInboundFixture(
                label: "fault-\(point.rawValue)"
            )
            defer { fixture.remove() }
            let wire = try fixture.makeWireClosure()
            var store = try await fixture.createStore()
            let stagedOutcome = try await store.applyReadableTextInboundBatch(
                components: [
                    wire.envelope.inbound(generation: 1),
                    wire.page.inbound(generation: 1),
                ],
                engineState: fixture.engineState(generation: 1)
            )
            XCTAssertEqual(stagedOutcome, .staged)

            do {
                _ = try await store.applyReadableTextInboundBatch(
                    components: [wire.root.inbound(generation: 2)],
                    engineState: fixture.engineState(generation: 2),
                    failurePoint: point
                )
                XCTFail("Expected rollback at \(point)")
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedReadableTextInboundError,
                    .injectedFailure(point)
                )
            }
            try await assertNoReadableProjection(store, wire: wire)
            let rolledBackCounts = try await store
                .readableTextInboundCounts()
            XCTAssertEqual(
                rolledBackCounts,
                JournalManagedReadableTextInboundCounts(
                    stagedComponentCount: 2,
                    materializedComponentCount: 0,
                    engineStateCount: 1
                )
            )
            let rolledBackEngineState = try await store.loadSyncEngineState(
                accountScopeDigest: fixture.accountScopeDigest,
                zoneName: fixture.zoneName
            )
            XCTAssertEqual(
                rolledBackEngineState,
                fixture.engineState(generation: 1)
            )
            await store.close()

            store = try await JournalManagedStore.open(at: fixture.databaseURL)
            try await assertNoReadableProjection(store, wire: wire)
            let reopenedCounts = try await store.readableTextInboundCounts()
            XCTAssertEqual(
                reopenedCounts,
                JournalManagedReadableTextInboundCounts(
                    stagedComponentCount: 2,
                    materializedComponentCount: 0,
                    engineStateCount: 1
                )
            )
            await store.close()

            let raw = try ReadableTextInboundRawDatabase(
                url: fixture.databaseURL
            )
            try assertNoOutboundExportACKOrMediaSideEffects(raw)
            raw.close()
        }
    }

    func testInboundMaterializationCreatesNoOutboundExportACKOrMediaWork() async throws {
        let fixture = try ReadableTextInboundFixture(label: "zero-side-effects")
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let outcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 4) },
            engineState: fixture.engineState(generation: 4)
        )
        XCTAssertEqual(outcome, .materialized)
        try await assertExactReadableProjection(store, wire: wire)
        await store.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        defer { raw.close() }
        try assertNoOutboundExportACKOrMediaSideEffects(raw)
        XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM conflicts"), 0)
    }

    func testRequiredAncestorClosureInArbitraryOrderPersistsAcrossRestartAndMaterializesChildOnlyWhenComplete() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "required-ancestor-restart"
        )
        defer { fixture.remove() }
        let pair = try fixture.makeParentChildWirePair()
        let ancestorEnvelope = try XCTUnwrap(
            pair.parent.envelopes.first
        )
        let incomplete = uniqueReadableTextMaterials(
            pair.parent.all + pair.child.all
        ).filter { $0.component != ancestorEnvelope.component }
        var store = try await fixture.createStore()

        let staged = try await store.applyReadableTextInboundBatch(
            components: incomplete.reversed().map {
                $0.inbound(generation: 1)
            },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(staged, .staged)
        let incompleteSummary = try await store.projectionSummary(
            entryID: pair.childOperationEvent.entryID.description
        )
        XCTAssertNil(incompleteSummary)
        let incompleteParent = try await store.canonicalManagedEvent(
            eventHash: pair.parentOperationEvent.selfHash
        )
        XCTAssertNil(incompleteParent)
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let materialized = try await store.applyReadableTextInboundBatch(
            components: [ancestorEnvelope.inbound(generation: 2)],
            engineState: fixture.engineState(generation: 2)
        )
        XCTAssertEqual(materialized, .materialized)
        let loadedParent = try await store.canonicalManagedEvent(
            eventHash: pair.parentOperationEvent.selfHash
        )
        XCTAssertEqual(
            loadedParent,
            pair.parentOperationEvent
        )
        let loadedChild = try await store.canonicalManagedEvent(
            eventHash: pair.childOperationEvent.selfHash
        )
        XCTAssertEqual(
            loadedChild,
            pair.childOperationEvent
        )
        let loadedChildSummary = try await store.projectionSummary(
            entryID: pair.childOperationEvent.entryID.description
        )
        let childSummary = try XCTUnwrap(loadedChildSummary)
        XCTAssertEqual(
            childSummary.selectedEventHash,
            pair.childOperationEvent.selfHash
        )
        XCTAssertEqual(childSummary.conflictState, 0)
        let childHeads = try await store.headEventHashes(
            entryID: pair.childOperationEvent.entryID.description
        )
        XCTAssertEqual(
            childHeads,
            [pair.childOperationEvent.selfHash]
        )
        let counts = try await store.counts()
        XCTAssertEqual(counts.events, 2)
        XCTAssertEqual(counts.operations, 2)
        XCTAssertEqual(counts.operationMembers, 2)
        await store.close()
    }

    func testTwoInboundOperationsForSameEntryAdvanceParentToChildWithoutTreatingEntryAsDuplicate() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "same-entry-parent-child"
        )
        defer { fixture.remove() }
        let pair = try fixture.makeParentChildWirePair()
        var store = try await fixture.createStore()

        let parentOutcome = try await store.applyReadableTextInboundBatch(
            components: pair.parent.all.map {
                $0.inbound(generation: 1)
            },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(
            parentOutcome,
            .materialized
        )
        let parentHeads = try await store.headEventHashes(
            entryID: pair.parentOperationEvent.entryID.description
        )
        XCTAssertEqual(
            parentHeads,
            [pair.parentOperationEvent.selfHash]
        )
        await store.close()

        store = try await JournalManagedStore.open(at: fixture.databaseURL)
        let childOnlyComponents = pair.child.all.filter {
            !pair.parent.all.map(\.component).contains($0.component)
        }
        let childOutcome = try await store.applyReadableTextInboundBatch(
            components: childOnlyComponents.reversed().map {
                $0.inbound(generation: 2)
            },
            engineState: fixture.engineState(generation: 2)
        )
        XCTAssertEqual(
            childOutcome,
            .materialized
        )
        let childHeads = try await store.headEventHashes(
            entryID: pair.childOperationEvent.entryID.description
        )
        XCTAssertEqual(
            childHeads,
            [pair.childOperationEvent.selfHash]
        )
        let loadedSummary = try await store.projectionSummary(
            entryID: pair.childOperationEvent.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        XCTAssertEqual(summary.selectedEventHash, pair.childOperationEvent.selfHash)
        let childBody = try await store.projectionBody(
            entryID: pair.childOperationEvent.entryID.description
        )
        XCTAssertEqual(
            childBody,
            "Inbound child body"
        )
        let counts = try await store.counts()
        XCTAssertEqual(counts.events, 2)
        XCTAssertEqual(counts.operations, 2)
        await store.close()
    }

    func testSiblingInboundHeadsPublishConflictAndNeverSilentlySelectOneBranch() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "sibling-conflict"
        )
        defer { fixture.remove() }
        let siblings = try fixture.makeSiblingWireSet()
        let store = try await fixture.createStore()

        let outcome = try await store.applyReadableTextInboundBatch(
            components: uniqueReadableTextMaterials(
                siblings.parent.all
                    + siblings.firstChild.all
                    + siblings.secondChild.all
            ).reversed().map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(outcome, .materialized)
        let expectedHeads = [
            siblings.firstChildEvent.selfHash,
            siblings.secondChildEvent.selfHash,
        ].sorted()
        let loadedHeads = try await store.headEventHashes(
            entryID: siblings.parentEvent.entryID.description
        )
        XCTAssertEqual(
            loadedHeads,
            expectedHeads
        )
        let loadedSummary = try await store.projectionSummary(
            entryID: siblings.parentEvent.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        XCTAssertNil(summary.selectedEventHash)
        XCTAssertEqual(summary.conflictState, 1)
        let conflictBody = try await store.projectionBody(
            entryID: siblings.parentEvent.entryID.description
        )
        XCTAssertEqual(
            conflictBody,
            ""
        )
        await store.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        defer { raw.close() }
        XCTAssertEqual(try raw.integer("SELECT COUNT(*) FROM conflicts"), 1)
    }

    func testLocallyCommittedExactOperationInboundReplayIsIdempotentWhileDifferentBytesFailClosed() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "local-operation-replay"
        )
        defer { fixture.remove() }
        let exact = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let localMutation = try fixture.localMutation(for: exact)
        let localOutcome = try await store.applyCanonicalManaged(localMutation)
        XCTAssertEqual(
            localOutcome,
            .committed
        )
        let before = try await store.counts()

        let replayOutcome = try await store.applyReadableTextInboundBatch(
            components: exact.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(
            replayOutcome,
            .alreadyCommitted
        )
        let afterReplay = try await store.counts()
        XCTAssertEqual(afterReplay, before)
        let loadedExact = try await store.canonicalManagedEvent(
            eventHash: exact.event.selfHash
        )
        XCTAssertEqual(
            loadedExact,
            exact.event
        )

        let different = try fixture.makeWireClosure(
            title: "Different bytes under the same operation identity",
            body: "Different body must not replace exact local state"
        )
        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: different.all.map {
                    $0.inbound(generation: 2)
                },
                engineState: fixture.engineState(generation: 2)
            )
            XCTFail("Different canonical bytes for an existing operation must fail")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .storeConflict
            )
        }
        let afterDifferent = try await store.counts()
        XCTAssertEqual(afterDifferent, before)
        let loadedDifferent = try await store.canonicalManagedEvent(
            eventHash: different.event.selfHash
        )
        XCTAssertNil(loadedDifferent)
        await store.close()
    }

    func testLocalOperationAReconciledAfterLocalBRetainsAInitialPublicationEvidence() async throws {
        let control = try ReadableTextInboundFixture(
            label: "local-a-reconcile-control"
        )
        defer { control.remove() }
        let controlPair = try control.makeParentChildWirePair()
        let controlStore = try await control.createStore()
        let controlLocalA = try await controlStore.applyCanonicalManaged(
            control.localMutation(for: controlPair.parent)
        )
        XCTAssertEqual(controlLocalA, .committed)
        let controlReconcile = try await controlStore
            .applyReadableTextInboundBatch(
                components: controlPair.parent.all.map {
                    $0.inbound(generation: 1)
                },
                engineState: control.engineState(generation: 1)
            )
        XCTAssertEqual(controlReconcile, .alreadyCommitted)
        await controlStore.close()
        let controlRaw = try ReadableTextInboundRawDatabase(
            url: control.databaseURL
        )
        let expectedReceipt = try controlRaw.data(
            """
            SELECT canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE operation_id =
              '\(controlPair.parent.operationID.uuidString.lowercased())'
            """
        )
        let expectedEvidence = try publicationReceiptModeEvidenceSnapshot(
            expectedReceipt
        )
        XCTAssertEqual(expectedEvidence.publicationMode, "localEcho")
        XCTAssertEqual(expectedEvidence.entryEvidence, [])
        controlRaw.close()

        let fixture = try ReadableTextInboundFixture(
            label: "local-a-local-b-reconcile-a"
        )
        defer { fixture.remove() }
        let pair = try fixture.makeParentChildWirePair()
        let store = try await fixture.createStore()
        let localA = try await store.applyCanonicalManaged(
            fixture.localMutation(for: pair.parent)
        )
        XCTAssertEqual(localA, .committed)
        let localB = try await store.applyCanonicalManaged(
            fixture.localMutation(for: pair.child)
        )
        XCTAssertEqual(localB, .committed)
        let bodyAfterLocalB = try await store.projectionBody(
            entryID: pair.childOperationEvent.entryID.description
        )
        XCTAssertEqual(
            bodyAfterLocalB,
            "Inbound child body"
        )

        let reconcileA = try await store.applyReadableTextInboundBatch(
            components: pair.parent.all.map {
                $0.inbound(generation: 1)
            },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(reconcileA, .alreadyCommitted)
        let bodyAfterReconcileA = try await store.projectionBody(
            entryID: pair.childOperationEvent.entryID.description
        )
        XCTAssertEqual(
            bodyAfterReconcileA,
            "Inbound child body",
            "Reconciling A may not rewind the later local B projection"
        )
        await store.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        let actualReceipt = try raw.data(
            """
            SELECT canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE operation_id =
              '\(pair.parent.operationID.uuidString.lowercased())'
            """
        )
        let actualEvidence = try publicationReceiptModeEvidenceSnapshot(
            actualReceipt
        )
        raw.close()
        XCTAssertEqual(actualEvidence.publicationMode, "localEcho")
        XCTAssertEqual(
            actualEvidence.entryEvidence,
            [],
            "Local-echo A may not record the later local B projection"
        )
        XCTAssertEqual(actualEvidence, expectedEvidence)

        let reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }

    func testOpenRejectsCanonicalParentMemberHeadAndProjectionTamperBeforePublication() async throws {
        enum Tamper: String, CaseIterable {
            case canonicalEvent
            case parentOrdinal
            case memberOrdinal
            case head
            case projectionBody
            case projectionHeadSet
            case materializationReceipt
        }

        for tamper in Tamper.allCases {
            let fixture = try ReadableTextInboundFixture(
                label: "raw-tamper-\(tamper.rawValue)"
            )
            let pair = try fixture.makeParentChildWirePair()
            let store = try await fixture.createStore()
            let parentOutcome = try await store.applyReadableTextInboundBatch(
                components: pair.parent.all.map {
                    $0.inbound(generation: 1)
                },
                engineState: fixture.engineState(generation: 1)
            )
            XCTAssertEqual(parentOutcome, .materialized)
            let parentComponentIDs = Set(pair.parent.all.map(\.component))
            let childOnly = pair.child.all.filter {
                !parentComponentIDs.contains($0.component)
            }
            let childOutcome = try await store.applyReadableTextInboundBatch(
                components: childOnly.map {
                    $0.inbound(generation: 2)
                },
                engineState: fixture.engineState(generation: 2)
            )
            XCTAssertEqual(childOutcome, .materialized)
            await store.close()

            let raw = try ReadableTextInboundRawDatabase(
                url: fixture.databaseURL,
                readOnly: false
            )
            switch tamper {
            case .canonicalEvent:
                try raw.execute(
                    """
                    UPDATE event_nodes SET canonical_event = X'00'
                    WHERE event_hash = '\(pair.childOperationEvent.selfHash)'
                    """
                )
            case .parentOrdinal:
                try raw.execute(
                    """
                    UPDATE event_parents SET ordinal = 7
                    WHERE event_hash = '\(pair.childOperationEvent.selfHash)'
                    """
                )
            case .memberOrdinal:
                try raw.execute(
                    """
                    UPDATE operation_members SET ordinal = 7
                    WHERE operation_id =
                      '\(pair.childOperationEvent.operationID.uuidString.lowercased())'
                    """
                )
            case .head:
                try raw.execute(
                    """
                    UPDATE entry_head_candidates
                    SET event_hash = '\(pair.parentOperationEvent.selfHash)'
                    WHERE entry_id =
                      '\(pair.childOperationEvent.entryID.description)'
                    """
                )
            case .projectionBody:
                try raw.execute(
                    """
                    UPDATE entry_projection SET body = 'tampered projection'
                    WHERE entry_id =
                      '\(pair.childOperationEvent.entryID.description)'
                    """
                )
            case .projectionHeadSet:
                try raw.execute(
                    """
                    UPDATE entry_projection
                    SET complete_head_set_digest = '\(String(repeating: "0", count: 64))'
                    WHERE entry_id =
                      '\(pair.childOperationEvent.entryID.description)'
                    """
                )
            case .materializationReceipt:
                try raw.execute(
                    """
                    UPDATE readable_text_inbound_materialization
                    SET root_component_digest =
                      '\(String(repeating: "0", count: 64))'
                    WHERE operation_id =
                      '\(pair.childOperationEvent.operationID.uuidString.lowercased())'
                    """
                )
            }
            raw.close()

            do {
                let reopened = try await JournalManagedStore.open(
                    at: fixture.databaseURL
                )
                await reopened.close()
                XCTFail("Open must reject \(tamper.rawValue) before publication")
            } catch {
                XCTAssertNotNil(error as? JournalManagedStoreError)
            }
            fixture.remove()
        }
    }

    func testVerifiedBackupRefusesTamperedReadableInboundSource() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "backup-source-tamper"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let outcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(
            outcome,
            .materialized
        )
        await store.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        try raw.execute(
            """
            UPDATE entry_projection SET body = 'tampered before backup'
            WHERE entry_id = '\(wire.event.entryID.description)'
            """
        )
        raw.close()
        let backupURL = fixture.rootURL.appendingPathComponent(
            "must-not-publish.sqlite"
        )
        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
            XCTFail("A tampered inbound source must not produce a verified backup")
        } catch {
            XCTAssertEqual(
                error as? JournalSQLiteRecoveryBackupError,
                .invalidManagedStore
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    func testChunkedMultiPageMultiMemberClosureSucceedsAndMissingWrongOrderOrDigestFailsClosed() async throws {
        let successFixture = try ReadableTextInboundFixture(
            label: "chunked-multipage-success"
        )
        defer { successFixture.remove() }
        let success = try successFixture.makeChunkedMultiPageWire()
        var store = try await successFixture.createStore()
        XCTAssertGreaterThan(success.pages.count, 1)
        XCTAssertGreaterThan(success.chunks.count, 1)
        let successOutcome = try await store.applyReadableTextInboundBatch(
            components: success.all.reversed().map {
                $0.inbound(generation: 1)
            },
            engineState: successFixture.engineState(generation: 1)
        )
        XCTAssertEqual(
            successOutcome,
            .materialized
        )
        let successCounts = try await store.counts()
        XCTAssertEqual(successCounts.events, 2)
        XCTAssertEqual(successCounts.operations, 1)
        XCTAssertEqual(successCounts.operationMembers, 2)
        XCTAssertEqual(successCounts.projections, 2)
        await store.close()

        let missingFixture = try ReadableTextInboundFixture(
            label: "chunked-missing"
        )
        defer { missingFixture.remove() }
        let missing = try missingFixture.makeChunkedMultiPageWire()
        let missingChunk = try XCTUnwrap(missing.chunks.last)
        store = try await missingFixture.createStore()
        let missingOutcome = try await store.applyReadableTextInboundBatch(
            components: missing.all.filter {
                $0.component != missingChunk.component
            }.map { $0.inbound(generation: 1) },
            engineState: missingFixture.engineState(generation: 1)
        )
        XCTAssertEqual(
            missingOutcome,
            .staged
        )
        let missingCounts = try await store.counts()
        XCTAssertEqual(missingCounts.events, 0)
        await store.close()

        let orderFixture = try ReadableTextInboundFixture(
            label: "chunked-wrong-order"
        )
        defer { orderFixture.remove() }
        let wrongOrder = try orderFixture.makeChunkedMultiPageWire(
            reverseFirstChunkReferenceOrder: true
        )
        store = try await orderFixture.createStore()
        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: wrongOrder.all.map {
                    $0.inbound(generation: 1)
                },
                engineState: orderFixture.engineState(generation: 1)
            )
            XCTFail("Chunk reference order must bind chunk ordinals")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .invalidClosure
            )
        }
        let wrongOrderCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(wrongOrderCounts, .zero)
        await store.close()

        let digestFixture = try ReadableTextInboundFixture(
            label: "chunked-digest"
        )
        defer { digestFixture.remove() }
        let digestWire = try digestFixture.makeChunkedMultiPageWire()
        let originalChunk = try XCTUnwrap(digestWire.chunks.first)
        var changedPayload = originalChunk.payload
        changedPayload.append(0)
        let digestMismatch = JournalManagedReadableTextInboundComponent(
            namespaceID: digestFixture.namespaceID,
            component: originalChunk.component,
            opaqueRecordName: originalChunk.opaqueRecordName,
            canonicalPayload: changedPayload,
            receiveGeneration: 1,
            receivedAtMilliseconds: 101
        )
        store = try await digestFixture.createStore()
        let validWithoutChangedChunk = digestWire.all.filter {
            $0.component != originalChunk.component
        }.map { $0.inbound(generation: 1) }
        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: validWithoutChangedChunk + [digestMismatch],
                engineState: digestFixture.engineState(generation: 1)
            )
            XCTFail("Chunk bytes must remain bound to their component digest")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .componentDigestMismatch
            )
        }
        let digestCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(digestCounts, .zero)
        await store.close()
    }

    func testLocalExactReplayRejectsAlternateCanonicalRootAndPagePackaging() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "local-alternate-packaging"
        )
        defer { fixture.remove() }
        let locallyCommitted = try fixture.makeChunkedMultiPageWire()
        let alternate = try fixture.repackage(
            locallyCommitted,
            pageSize: 2
        )
        XCTAssertNotEqual(
            locallyCommitted.root.component,
            alternate.root.component
        )
        XCTAssertEqual(locallyCommitted.events, alternate.events)
        let store = try await fixture.createStore()
        let localOutcome = try await store.applyCanonicalManaged(
            fixture.localMutation(for: locallyCommitted)
        )
        XCTAssertEqual(localOutcome, .committed)
        let before = try await store.counts()

        do {
            _ = try await store.applyReadableTextInboundBatch(
                components: alternate.all.map {
                    $0.inbound(generation: 1)
                },
                engineState: fixture.engineState(generation: 1)
            )
            XCTFail(
                "Alternate root/page packaging must not become an exact local replay"
            )
        } catch {
            XCTAssertEqual(
                error as? JournalManagedReadableTextInboundError,
                .storeConflict
            )
        }
        let after = try await store.counts()
        XCTAssertEqual(after, before)
        let inboundCounts = try await store.readableTextInboundCounts()
        XCTAssertEqual(inboundCounts, .zero)
        await store.close()
    }

    func testLocalExactReplayRejectsTamperedSyncOutboxAndMemberHeadSetEvidence() async throws {
        enum Tamper: String, CaseIterable {
            case syncLogicalKind
            case syncLogicalDigest
            case memberHeadSetDigest
        }

        for tamper in Tamper.allCases {
            let fixture = try ReadableTextInboundFixture(
                label: "local-replay-evidence-\(tamper.rawValue)"
            )
            let wire = try fixture.makeWireClosure()
            let store = try await fixture.createStore()
            let localOutcome = try await store.applyCanonicalManaged(
                fixture.localMutation(for: wire)
            )
            XCTAssertEqual(localOutcome, .committed)

            let raw = try ReadableTextInboundRawDatabase(
                url: fixture.databaseURL,
                readOnly: false
            )
            switch tamper {
            case .syncLogicalKind:
                try raw.execute(
                    """
                    UPDATE sync_outbox SET logical_kind = 7
                    WHERE operation_id =
                      '\(wire.event.operationID.uuidString.lowercased())'
                    """
                )
            case .syncLogicalDigest:
                try raw.execute(
                    """
                    UPDATE sync_outbox
                    SET logical_digest =
                      '\(String(repeating: "0", count: 64))'
                    WHERE operation_id =
                      '\(wire.event.operationID.uuidString.lowercased())'
                    """
                )
            case .memberHeadSetDigest:
                try raw.execute(
                    """
                    UPDATE operation_members
                    SET complete_head_set_digest =
                      '\(String(repeating: "0", count: 64))'
                    WHERE operation_id =
                      '\(wire.event.operationID.uuidString.lowercased())'
                    """
                )
            }
            raw.close()

            do {
                _ = try await store.applyReadableTextInboundBatch(
                    components: wire.all.map {
                        $0.inbound(generation: 1)
                    },
                    engineState: fixture.engineState(generation: 1)
                )
                XCTFail(
                    "Tampered \(tamper.rawValue) must not reconcile as exact"
                )
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedReadableTextInboundError,
                    .storeConflict
                )
            }
            let inboundCounts = try await store.readableTextInboundCounts()
            XCTAssertEqual(inboundCounts, .zero)
            await store.close()
            fixture.remove()
        }
    }

    func testLocalExactReplayMaterializationReceiptIsOneForOneAndTimestampTamperRejectsReopen() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "local-replay-receipt-tamper"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let localOutcome = try await store.applyCanonicalManaged(
            fixture.localMutation(for: wire)
        )
        XCTAssertEqual(localOutcome, .committed)
        let replayOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(replayOutcome, .alreadyCommitted)
        await store.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_materialization
                WHERE operation_id =
                  '\(wire.event.operationID.uuidString.lowercased())'
                """
            ),
            1
        )
        try raw.execute(
            """
            UPDATE readable_text_inbound_materialization
            SET materialized_at_ms = materialized_at_ms + 1
            WHERE operation_id =
              '\(wire.event.operationID.uuidString.lowercased())'
            """
        )
        raw.close()

        do {
            let reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await reopened.close()
            XCTFail("A changed one-for-one materialization receipt must reject reopen")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }
    }

    func testInboundPermanentPurgeRemovesReadablePayloadAndSurvivesReopenBackupInspectAndRestore() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "inbound-permanent-purge"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure(
            title: "PURGE_SENTINEL_TITLE",
            body: "PURGE_SENTINEL_BODY_7300"
        )
        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)
        let loadedSummary = try await store.projectionSummary(
            entryID: wire.event.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        let revision = try ManagedHeadRevision(
            entryID: wire.event.entryID,
            selectedHeadHash: wire.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: wire.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        var reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let reopenedSummaryValue = try await reopened.projectionSummary(
            entryID: wire.event.entryID.description
        )
        let reopenedSummary = try XCTUnwrap(reopenedSummaryValue)
        XCTAssertEqual(reopenedSummary.lifecycleState, 2)
        XCTAssertEqual(reopenedSummary.title, "")
        let reopenedBody = try await reopened.projectionBody(
            entryID: wire.event.entryID.description
        )
        XCTAssertEqual(reopenedBody, "")
        _ = try await reopened.verifyIntegrity()
        await reopened.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_kind IN ('eventEnvelope', 'eventChunk')
                """
            ),
            0,
            "No content-bearing inbound cache may survive permanent purge"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_materialization
                WHERE operation_id =
                  '\(wire.event.operationID.uuidString.lowercased())'
                """
            ),
            1,
            "A content-free materialization receipt must retain graph provenance"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM event_nodes
                WHERE event_hash = '\(wire.event.selfHash)'
                  AND node_kind = 1 AND canonical_event IS NULL
                  AND canonical_stub IS NOT NULL AND purge_id IS NOT NULL
                """
            ),
            1
        )
        raw.close()

        let backupURL = fixture.rootURL.appendingPathComponent(
            "purged-verified.sqlite"
        )
        let createdVerification =
            try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
        let inspectedVerification =
            try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
                at: backupURL
            )
        XCTAssertEqual(inspectedVerification, createdVerification)
        let restoreDirectory = fixture.rootURL.appendingPathComponent(
            "purged-restored",
            isDirectory: true
        )
        reopened =
            try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
                backupDatabaseURL: backupURL,
                restoreDirectoryURL: restoreDirectory
            )
        let restoredSummaryValue = try await reopened.projectionSummary(
            entryID: wire.event.entryID.description
        )
        let restoredSummary = try XCTUnwrap(restoredSummaryValue)
        XCTAssertEqual(restoredSummary.lifecycleState, 2)
        XCTAssertEqual(restoredSummary.title, "")
        let restoredBody = try await reopened.projectionBody(
            entryID: wire.event.entryID.description
        )
        XCTAssertEqual(restoredBody, "")
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }

    func testLateInboundChildAfterPurgeCannotRestoreContentAndPersistsCoveringStateWithContentFreeQuarantine() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "inbound-late-child-after-purge"
        )
        defer { fixture.remove() }
        let pair = try fixture.makeParentChildWirePair()
        let store = try await fixture.createStore()
        let parentOutcome = try await store.applyReadableTextInboundBatch(
            components: pair.parent.all.map {
                $0.inbound(generation: 1)
            },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(parentOutcome, .materialized)
        let summaryValue = try await store.projectionSummary(
            entryID: pair.parentOperationEvent.entryID.description
        )
        let summary = try XCTUnwrap(summaryValue)
        let revision = try ManagedHeadRevision(
            entryID: pair.parentOperationEvent.entryID,
            selectedHeadHash: pair.parentOperationEvent.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: pair.parentOperationEvent.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let parentComponentIDs = Set(pair.parent.all.map(\.component))
        let lateChild = pair.child.all.filter {
            !parentComponentIDs.contains($0.component)
        }
        let lateOutcome = try await reopened.applyReadableTextInboundBatch(
            components: lateChild.map {
                $0.inbound(generation: 3)
            },
            engineState: fixture.engineState(generation: 3)
        )
        XCTAssertEqual(lateOutcome, .staged)
        let child = try await reopened.canonicalManagedEvent(
            eventHash: pair.childOperationEvent.selfHash
        )
        XCTAssertNil(child)
        let coveringState = try await reopened.loadSyncEngineState(
            accountScopeDigest: fixture.accountScopeDigest,
            zoneName: fixture.zoneName
        )
        XCTAssertEqual(coveringState, fixture.engineState(generation: 3))
        let purgedSummaryValue = try await reopened.projectionSummary(
            entryID: pair.parentOperationEvent.entryID.description
        )
        let purgedSummary = try XCTUnwrap(purgedSummaryValue)
        XCTAssertEqual(purgedSummary.lifecycleState, 2)
        XCTAssertEqual(purgedSummary.title, "")
        await reopened.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        defer { raw.close() }
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_digest =
                  '\(pair.child.envelopes.last!.component.logicalDigest)'
                """
            ),
            0,
            "Late purged content must not remain in the readable inbox"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM purge_reachability
                WHERE entry_id =
                  '\(pair.childOperationEvent.entryID.description)'
                  AND copy_digest =
                    '\(pair.childOperationEvent.selfHash)'
                """
            ),
            1,
            "The rejection must leave only content-free purge-bound evidence"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM entry_projection
                WHERE entry_id =
                  '\(pair.childOperationEvent.entryID.description)'
                  AND lifecycle_state = 2 AND title = '' AND body = ''
                """
            ),
            1
        )
    }

    func testPermanentPurgePreservesUnrelatedIncompleteInboundClosureWhichCanLaterComplete() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "purge-preserves-unrelated-staged"
        )
        defer { fixture.remove() }
        let completed = try fixture.makeWireClosure(
            title: "Completed before purge",
            body: "Completed payload removed by purge"
        )
        let unrelated = try fixture.makeStandaloneWire(
            operationID: UUID(
                uuidString: "73000000-0000-4000-8000-000000000041"
            )!,
            entryID: try EntryID(
                "73000000-0000-4000-8000-000000000042"
            ),
            semanticCommandDigest: String(repeating: "4", count: 64),
            title: "Unrelated staged title",
            body: "Unrelated staged body",
            updatedAtMilliseconds: 1_700_000_000_410
        )
        let store = try await fixture.createStore()
        let completedOutcome = try await store.applyReadableTextInboundBatch(
            components: completed.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(completedOutcome, .materialized)
        let stagedOutcome = try await store.applyReadableTextInboundBatch(
            components: (
                unrelated.pages + unrelated.envelopes + unrelated.chunks
            ).map { $0.inbound(generation: 2) },
            engineState: fixture.engineState(generation: 2)
        )
        XCTAssertEqual(stagedOutcome, .staged)
        let completedSummary = try await store.projectionSummary(
            entryID: completed.event.entryID.description
        )
        let summary = try XCTUnwrap(completedSummary)
        let revision = try ManagedHeadRevision(
            entryID: completed.event.entryID,
            selectedHeadHash: completed.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: completed.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let stagedDigests = (
            unrelated.pages + unrelated.envelopes + unrelated.chunks
        ).map(\.component.logicalDigest)
        let raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_digest IN (
                    \(stagedDigests.map { "'\($0)'" }.joined(separator: ","))
                ) AND disposition = 0
                """
            ),
            stagedDigests.count,
            "Purging another entry must not erase an unrelated pending closure"
        )
        raw.close()

        let completionOutcome = try await reopened.applyReadableTextInboundBatch(
            components: [unrelated.root.inbound(generation: 3)],
            engineState: fixture.engineState(generation: 3)
        )
        XCTAssertEqual(completionOutcome, .materialized)
        let unrelatedEvent = try XCTUnwrap(unrelated.operationEvents.first)
        let loadedUnrelatedEvent = try await reopened.canonicalManagedEvent(
            eventHash: unrelatedEvent.selfHash
        )
        XCTAssertEqual(loadedUnrelatedEvent, unrelatedEvent)
        let unrelatedBody = try await reopened.projectionBody(
            entryID: unrelatedEvent.entryID.description
        )
        XCTAssertEqual(unrelatedBody, "Unrelated staged body")
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }

    func testMultiMemberInboundPurgeKeepsOneReceiptAndMixedRedactedCanonicalNodesReopen() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "multi-member-mixed-redaction"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeChunkedMultiPageWire()
        let purgedEvent = try XCTUnwrap(
            wire.operationEvents.first {
                $0.entryID == fixture.entryID
            }
        )
        let retainedEvent = try XCTUnwrap(
            wire.operationEvents.first {
                $0.entryID != fixture.entryID
            }
        )
        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)
        let loadedSummary = try await store.projectionSummary(
            entryID: purgedEvent.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        let revision = try ManagedHeadRevision(
            entryID: purgedEvent.entryID,
            selectedHeadHash: purgedEvent.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: purgedEvent.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let loadedRetained = try await reopened.canonicalManagedEvent(
            eventHash: retainedEvent.selfHash
        )
        XCTAssertEqual(loadedRetained, retainedEvent)
        _ = try await reopened.verifyIntegrity()
        await reopened.close()

        let raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        defer { raw.close() }
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_materialization
                WHERE operation_id =
                  '\(wire.operationID.uuidString.lowercased())'
                  AND canonical_publication_receipt IS NOT NULL
                """
            ),
            1,
            "The multi-member operation keeps exactly one content-free receipt"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_digest IN (
                    \(wire.all.map {
                        "'\($0.component.logicalDigest)'"
                    }.joined(separator: ","))
                )
                """
            ),
            0,
            "A mixed operation may retain its canonical sibling, never payload cache"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM event_nodes
                WHERE operation_id =
                  '\(wire.operationID.uuidString.lowercased())'
                  AND (
                    (event_hash = '\(purgedEvent.selfHash)'
                      AND node_kind = 1 AND canonical_event IS NULL
                      AND canonical_stub IS NOT NULL)
                    OR
                    (event_hash = '\(retainedEvent.selfHash)'
                      AND node_kind = 0 AND canonical_event IS NOT NULL
                      AND canonical_stub IS NULL)
                  )
                """
            ),
            2
        )
    }

    func testMultiMemberInboundSequentialPurgesKeepImmutablePublicationAndTwoPerMemberRedactionReceipts() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "multi-member-sequential-redaction-receipts"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeChunkedMultiPageWire()
        let firstEvent = try XCTUnwrap(
            wire.operationEvents.first {
                $0.entryID == fixture.entryID
            }
        )
        let secondEvent = try XCTUnwrap(
            wire.operationEvents.first {
                $0.entryID != fixture.entryID
            }
        )
        let operationID = wire.operationID.uuidString.lowercased()

        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)
        let firstSummaryValue = try await store.projectionSummary(
            entryID: firstEvent.entryID.description
        )
        let firstSummary = try XCTUnwrap(firstSummaryValue)
        let firstRevision = try ManagedHeadRevision(
            entryID: firstEvent.entryID,
            selectedHeadHash: firstEvent.selfHash,
            completeHeadSetDigest: firstSummary.completeHeadSetDigest,
            operationID: firstEvent.operationID
        )
        let firstRepository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let firstPurge = try await firstRepository.commit(
            fixture.permanentDeleteCommand(revision: firstRevision)
        )
        XCTAssertEqual(firstPurge.outcome, .committed)
        await firstRepository.close()

        var raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        let firstPublicationReceipt = try raw.data(
            """
            SELECT canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE operation_id = '\(operationID)'
            """
        )
        let firstPurgeID = try raw.text(
            """
            SELECT purge_id FROM event_nodes
            WHERE event_hash = '\(firstEvent.selfHash)'
            """
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*)
                FROM readable_text_inbound_redaction_receipt
                WHERE operation_id = '\(operationID)'
                  AND entry_id = '\(firstEvent.entryID.description)'
                  AND event_hash = '\(firstEvent.selfHash)'
                  AND purge_id = '\(firstPurgeID)'
                  AND length(canonical_redaction_receipt) > 0
                """
            ),
            1
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM event_nodes
                WHERE operation_id = '\(operationID)'
                  AND (
                    (event_hash = '\(firstEvent.selfHash)'
                      AND node_kind = 1 AND canonical_event IS NULL
                      AND canonical_stub IS NOT NULL)
                    OR
                    (event_hash = '\(secondEvent.selfHash)'
                      AND node_kind = 0 AND canonical_event IS NOT NULL
                      AND canonical_stub IS NULL)
                  )
                """
            ),
            2
        )
        raw.close()

        var reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let secondSummaryValue = try await reopened.projectionSummary(
            entryID: secondEvent.entryID.description
        )
        let secondSummary = try XCTUnwrap(secondSummaryValue)
        let secondRevision = try ManagedHeadRevision(
            entryID: secondEvent.entryID,
            selectedHeadHash: secondEvent.selfHash,
            completeHeadSetDigest: secondSummary.completeHeadSetDigest,
            operationID: secondEvent.operationID
        )
        let secondRepository = SQLiteJournalRepository(
            store: reopened,
            writerEvidence: fixture.writerEvidence
        )
        let secondPurge = try await secondRepository.commit(
            fixture.permanentDeleteCommand(
                revision: secondRevision,
                operationID: UUID(
                    uuidString: "73000000-0000-4000-8000-000000000091"
                )!,
                semanticCommandDigest: String(repeating: "8", count: 64),
                updatedAtMilliseconds: 1_700_000_000_901
            )
        )
        XCTAssertEqual(secondPurge.outcome, .committed)
        await secondRepository.close()

        reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        for event in [firstEvent, secondEvent] {
            let summaryValue = try await reopened.projectionSummary(
                entryID: event.entryID.description
            )
            let summary = try XCTUnwrap(summaryValue)
            XCTAssertEqual(summary.lifecycleState, 2)
            XCTAssertEqual(summary.title, "")
            let body = try await reopened.projectionBody(
                entryID: event.entryID.description
            )
            XCTAssertEqual(body, "")
        }
        _ = try await reopened.verifyIntegrity()

        let replayOutcome = try await reopened.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 3) },
            engineState: fixture.engineState(generation: 3)
        )
        XCTAssertEqual(
            replayOutcome,
            .staged,
            "Replaying the original payload must remain quarantined"
        )
        for event in [firstEvent, secondEvent] {
            let summaryValue = try await reopened.projectionSummary(
                entryID: event.entryID.description
            )
            let summary = try XCTUnwrap(summaryValue)
            XCTAssertEqual(summary.lifecycleState, 2)
            XCTAssertEqual(summary.title, "")
            let body = try await reopened.projectionBody(
                entryID: event.entryID.description
            )
            XCTAssertEqual(body, "")
        }
        _ = try await reopened.verifyIntegrity()
        await reopened.close()

        raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        let secondPurgeID = try raw.text(
            """
            SELECT purge_id FROM event_nodes
            WHERE event_hash = '\(secondEvent.selfHash)'
            """
        )
        XCTAssertNotEqual(firstPurgeID, secondPurgeID)
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_materialization
                WHERE operation_id = '\(operationID)'
                  AND canonical_publication_receipt IS NOT NULL
                """
            ),
            1
        )
        XCTAssertEqual(
            try raw.data(
                """
                SELECT canonical_publication_receipt
                FROM readable_text_inbound_materialization
                WHERE operation_id = '\(operationID)'
                """
            ),
            firstPublicationReceipt,
            "The publication receipt must remain immutable across later purges"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*)
                FROM readable_text_inbound_redaction_receipt
                WHERE operation_id = '\(operationID)'
                  AND (
                    (entry_id = '\(firstEvent.entryID.description)'
                      AND event_hash = '\(firstEvent.selfHash)'
                      AND purge_id = '\(firstPurgeID)')
                    OR
                    (entry_id = '\(secondEvent.entryID.description)'
                      AND event_hash = '\(secondEvent.selfHash)'
                      AND purge_id = '\(secondPurgeID)')
                  )
                  AND length(canonical_redaction_receipt) > 0
                """
            ),
            2,
            "Each member and purge ID needs its own append-only receipt"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*)
                FROM readable_text_inbound_redaction_receipt
                WHERE operation_id = '\(operationID)'
                """
            ),
            2
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM event_nodes
                WHERE operation_id = '\(operationID)'
                  AND node_kind = 1 AND canonical_event IS NULL
                  AND canonical_stub IS NOT NULL
                """
            ),
            2
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_digest IN (
                    \(wire.all.map {
                        "'\($0.component.logicalDigest)'"
                    }.joined(separator: ","))
                )
                """
            ),
            0,
            "Neither purge nor replay may resurrect inbound payload bytes"
        )
        raw.close()

        let backupURL = fixture.rootURL.appendingPathComponent(
            "sequential-purges-verified.sqlite"
        )
        let createdVerification =
            try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
        let inspectedVerification =
            try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
                at: backupURL
            )
        XCTAssertEqual(inspectedVerification, createdVerification)
        let restoreDirectory = fixture.rootURL.appendingPathComponent(
            "sequential-purges-restored",
            isDirectory: true
        )
        reopened =
            try await JournalSQLiteRecoveryBackup.restoreAndOpenVerifiedBackup(
                backupDatabaseURL: backupURL,
                restoreDirectoryURL: restoreDirectory
            )
        for event in [firstEvent, secondEvent] {
            let summaryValue = try await reopened.projectionSummary(
                entryID: event.entryID.description
            )
            let summary = try XCTUnwrap(summaryValue)
            XCTAssertEqual(summary.lifecycleState, 2)
            XCTAssertEqual(summary.title, "")
            let body = try await reopened.projectionBody(
                entryID: event.entryID.description
            )
            XCTAssertEqual(body, "")
        }
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }

    func testRedactedMultiMemberOperationManifestPreservesStoredOrdinalAcrossPartialAndSequentialPurge() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "redacted-operation-ordinal"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeReverseEntryOrdinalWire()
        let events = wire.operationEvents
        XCTAssertEqual(events.count, 2)
        let ordinalEntryIDs = events.map { $0.entryID.description }
        XCTAssertEqual(
            ordinalEntryIDs,
            ordinalEntryIDs.sorted(by: >),
            "Fixture must reverse entry lexicographic order"
        )
        let operationID = wire.operationID.uuidString.lowercased()

        let store = try await fixture.createStore()
        let inbound = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inbound, .materialized)
        var raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        XCTAssertEqual(
            try raw.textRows(
                """
                SELECT entry_id FROM operation_members
                WHERE operation_id = '\(operationID)'
                ORDER BY ordinal
                """
            ),
            ordinalEntryIDs
        )
        raw.close()

        let firstEvent = events[0]
        let firstSummaryValue = try await store.projectionSummary(
            entryID: firstEvent.entryID.description
        )
        let firstSummary = try XCTUnwrap(firstSummaryValue)
        let firstRevision = try ManagedHeadRevision(
            entryID: firstEvent.entryID,
            selectedHeadHash: firstEvent.selfHash,
            completeHeadSetDigest: firstSummary.completeHeadSetDigest,
            operationID: firstEvent.operationID
        )
        let firstRepository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let firstPurge = try await firstRepository.commit(
            fixture.permanentDeleteCommand(revision: firstRevision)
        )
        XCTAssertEqual(firstPurge.outcome, .committed)
        await firstRepository.close()

        raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        let firstPurgeID = try raw.text(
            """
            SELECT purge_id FROM event_nodes
            WHERE event_hash = '\(firstEvent.selfHash)'
            """
        )
        let firstStub = Data(
            "LocalJournal.ManagedRedactedStub.v1\0\(fixture.namespaceID)\0\(firstEvent.entryID.description)\0\(firstEvent.selfHash)\0\(firstPurgeID)".utf8
        )
        let partialExpected = redactedOperationManifest(
            [
                (firstEvent.entryID.description, firstStub),
                (
                    events[1].entryID.description,
                    try events[1].canonicalJSONData()
                ),
            ]
        )
        XCTAssertEqual(
            try raw.data(
                """
                SELECT canonical_manifest FROM operations
                WHERE operation_id = '\(operationID)'
                """
            ),
            partialExpected,
            "Partial purge manifest must retain stored ordinal"
        )
        raw.close()

        var reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
        let partialBackupURL = fixture.rootURL.appendingPathComponent(
            "partial-ordinal.sqlite"
        )
        let partialBackup =
            try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: partialBackupURL
            )
        let inspectedPartialBackup =
            try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
                at: partialBackupURL
            )
        XCTAssertEqual(
            inspectedPartialBackup,
            partialBackup
        )

        reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let secondEvent = events[1]
        let secondSummaryValue = try await reopened.projectionSummary(
            entryID: secondEvent.entryID.description
        )
        let secondSummary = try XCTUnwrap(secondSummaryValue)
        let secondRevision = try ManagedHeadRevision(
            entryID: secondEvent.entryID,
            selectedHeadHash: secondEvent.selfHash,
            completeHeadSetDigest: secondSummary.completeHeadSetDigest,
            operationID: secondEvent.operationID
        )
        let secondRepository = SQLiteJournalRepository(
            store: reopened,
            writerEvidence: fixture.writerEvidence
        )
        let secondPurge = try await secondRepository.commit(
            fixture.permanentDeleteCommand(
                revision: secondRevision,
                operationID: UUID(
                    uuidString: "73000000-0000-4000-8000-000000000091"
                )!,
                semanticCommandDigest: String(repeating: "8", count: 64),
                updatedAtMilliseconds: 1_700_000_000_901
            )
        )
        XCTAssertEqual(secondPurge.outcome, .committed)
        await secondRepository.close()

        raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        let secondPurgeID = try raw.text(
            """
            SELECT purge_id FROM event_nodes
            WHERE event_hash = '\(secondEvent.selfHash)'
            """
        )
        let secondStub = Data(
            "LocalJournal.ManagedRedactedStub.v1\0\(fixture.namespaceID)\0\(secondEvent.entryID.description)\0\(secondEvent.selfHash)\0\(secondPurgeID)".utf8
        )
        let sequentialExpected = redactedOperationManifest(
            [
                (firstEvent.entryID.description, firstStub),
                (secondEvent.entryID.description, secondStub),
            ]
        )
        XCTAssertEqual(
            try raw.data(
                """
                SELECT canonical_manifest FROM operations
                WHERE operation_id = '\(operationID)'
                """
            ),
            sequentialExpected,
            "Sequential purge manifest must retain stored ordinal"
        )
        raw.close()

        reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
        let sequentialBackupURL = fixture.rootURL.appendingPathComponent(
            "sequential-ordinal.sqlite"
        )
        let sequentialBackup =
            try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: sequentialBackupURL
            )
        let inspectedSequentialBackup =
            try await JournalSQLiteRecoveryBackup.inspectVerifiedBackup(
                at: sequentialBackupURL
            )
        XCTAssertEqual(
            inspectedSequentialBackup,
            sequentialBackup
        )
    }

    func testCompleteLateMultiMemberClosureWithAnyPurgedMemberQuarantinesWholeOperation() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "late-multi-member-whole-quarantine"
        )
        defer { fixture.remove() }
        let initial = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let initialOutcome = try await store.applyReadableTextInboundBatch(
            components: initial.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(initialOutcome, .materialized)
        let loadedSummary = try await store.projectionSummary(
            entryID: initial.event.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        let revision = try ManagedHeadRevision(
            entryID: initial.event.entryID,
            selectedHeadHash: initial.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: initial.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let late = try fixture.makeChunkedMultiPageWire()
        let unpurgedLateEvent = try XCTUnwrap(
            late.operationEvents.first {
                $0.entryID != fixture.entryID
            }
        )
        let reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let lateOutcome = try await reopened.applyReadableTextInboundBatch(
            components: late.all.map { $0.inbound(generation: 4) },
            engineState: fixture.engineState(generation: 4)
        )
        XCTAssertEqual(
            lateOutcome, .staged,
            "One purged member must dominate the complete multi-member closure"
        )
        let lateEvent = try await reopened.canonicalManagedEvent(
            eventHash: unpurgedLateEvent.selfHash
        )
        XCTAssertNil(lateEvent)
        let lateProjection = try await reopened.projectionSummary(
            entryID: unpurgedLateEvent.entryID.description
        )
        XCTAssertNil(lateProjection)
        let coveringState = try await reopened.loadSyncEngineState(
            accountScopeDigest: fixture.accountScopeDigest,
            zoneName: fixture.zoneName
        )
        XCTAssertEqual(coveringState, fixture.engineState(generation: 4))
        await reopened.close()

        let raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        defer { raw.close() }
        let operationID = late.operationID.uuidString.lowercased()
        for table in ["operations", "sync_outbox"] {
            XCTAssertEqual(
                try raw.integer(
                    """
                    SELECT COUNT(*) FROM \(table)
                    WHERE operation_id = '\(operationID)'
                    """
                ),
                0,
                "A purge-dominated closure must create no \(table) row"
            )
        }
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM event_nodes
                WHERE operation_id = '\(operationID)'
                """
            ),
            0
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM entry_projection
                WHERE entry_id =
                  '\(unpurgedLateEvent.entryID.description)'
                """
            ),
            0
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_digest IN (
                    \(late.all.map {
                        "'\($0.component.logicalDigest)'"
                    }.joined(separator: ","))
                )
                """
            ),
            0,
            "The whole late closure must be content-free after quarantine"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM purge_reachability
                WHERE copy_kind = 4
                  AND copy_digest IN (
                    \(late.all.map {
                        "'\($0.component.logicalDigest)'"
                    }.joined(separator: ","))
                  )
                """
            ),
            Set(late.all.map(\.component.logicalDigest)).count
        )
    }

    func testLateMultiMemberTransportWithTwoPurgeFencesKeepsCompleteEvidenceForEachFenceAndReplaysAsFixedPoint() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "late-multi-member-two-purge-fences"
        )
        defer { fixture.remove() }
        let firstEntryID = fixture.entryID
        let secondEntryID = try EntryID(
            "73000000-0000-4000-8000-000000000031"
        )
        let firstInitial = try fixture.makeStandaloneWire(
            operationID: UUID(
                uuidString: "73000000-0000-4000-8000-000000000040"
            )!,
            entryID: firstEntryID,
            semanticCommandDigest: String(repeating: "4", count: 64),
            title: "First fence source",
            body: "First fence source body",
            updatedAtMilliseconds: 1_700_000_000_400
        )
        let secondInitial = try fixture.makeStandaloneWire(
            operationID: UUID(
                uuidString: "73000000-0000-4000-8000-000000000041"
            )!,
            entryID: secondEntryID,
            semanticCommandDigest: String(repeating: "5", count: 64),
            title: "Second fence source",
            body: "Second fence source body",
            updatedAtMilliseconds: 1_700_000_000_410
        )
        let firstInitialEvent = try XCTUnwrap(
            firstInitial.operationEvents.first
        )
        let secondInitialEvent = try XCTUnwrap(
            secondInitial.operationEvents.first
        )
        let store = try await fixture.createStore()
        let firstOutcome = try await store.applyReadableTextInboundBatch(
            components: firstInitial.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(firstOutcome, .materialized)
        let secondOutcome = try await store.applyReadableTextInboundBatch(
            components: secondInitial.all.map { $0.inbound(generation: 2) },
            engineState: fixture.engineState(generation: 2)
        )
        XCTAssertEqual(secondOutcome, .materialized)

        let firstSummaryValue = try await store.projectionSummary(
            entryID: firstEntryID.description
        )
        let firstSummary = try XCTUnwrap(firstSummaryValue)
        let firstRevision = try ManagedHeadRevision(
            entryID: firstEntryID,
            selectedHeadHash: firstInitialEvent.selfHash,
            completeHeadSetDigest: firstSummary.completeHeadSetDigest,
            operationID: firstInitialEvent.operationID
        )
        let firstRepository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let firstPurge = try await firstRepository.commit(
            fixture.permanentDeleteCommand(revision: firstRevision)
        )
        XCTAssertEqual(firstPurge.outcome, .committed)
        await firstRepository.close()

        var reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let secondSummaryValue = try await reopened.projectionSummary(
            entryID: secondEntryID.description
        )
        let secondSummary = try XCTUnwrap(secondSummaryValue)
        let secondRevision = try ManagedHeadRevision(
            entryID: secondEntryID,
            selectedHeadHash: secondInitialEvent.selfHash,
            completeHeadSetDigest: secondSummary.completeHeadSetDigest,
            operationID: secondInitialEvent.operationID
        )
        let secondRepository = SQLiteJournalRepository(
            store: reopened,
            writerEvidence: fixture.writerEvidence
        )
        let secondPurge = try await secondRepository.commit(
            fixture.permanentDeleteCommand(
                revision: secondRevision,
                operationID: UUID(
                    uuidString: "73000000-0000-4000-8000-000000000091"
                )!,
                semanticCommandDigest: String(repeating: "8", count: 64),
                updatedAtMilliseconds: 1_700_000_000_901
            )
        )
        XCTAssertEqual(secondPurge.outcome, .committed)
        await secondRepository.close()

        var raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        let firstPurgeID = try raw.text(
            """
            SELECT purge_id FROM purge_fences
            WHERE entry_id = '\(firstEntryID.description)'
            """
        )
        let secondPurgeID = try raw.text(
            """
            SELECT purge_id FROM purge_fences
            WHERE entry_id = '\(secondEntryID.description)'
            """
        )
        XCTAssertNotEqual(firstPurgeID, secondPurgeID)
        raw.close()

        let late = try fixture.makeChunkedMultiPageWire()
        let delivery = Array(late.chunks.reversed())
            + [late.root]
            + Array(late.envelopes.reversed())
            + Array(late.pages.reversed())
        reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let lateOutcome = try await reopened.applyReadableTextInboundBatch(
            components: delivery.map { $0.inbound(generation: 3) },
            engineState: fixture.engineState(generation: 3)
        )
        XCTAssertEqual(lateOutcome, .staged)
        _ = try await reopened.verifyIntegrity()
        await reopened.close()

        let componentDigests = Set(
            late.all.map(\.component.logicalDigest)
        ).sorted()
        let componentList = componentDigests.map {
            "'\($0)'"
        }.joined(separator: ",")
        let lateOperationID = late.operationID.uuidString.lowercased()
        raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_digest IN (\(componentList))
                """
            ),
            0,
            "No component payload may persist behind either purge fence"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_quarantine
                WHERE operation_id = '\(lateOperationID)'
                """
            ),
            componentDigests.count * 2,
            "Every component needs content-free evidence for both fences"
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM (
                    SELECT component_kind, component_digest
                    FROM readable_text_inbound_quarantine
                    WHERE operation_id = '\(lateOperationID)'
                    GROUP BY component_kind, component_digest
                    HAVING COUNT(*) = 2
                       AND COUNT(DISTINCT purge_id) = 2
                )
                """
            ),
            componentDigests.count,
            "One fence may not swallow the other fence's evidence"
        )
        for (entryID, purgeID) in [
            (firstEntryID.description, firstPurgeID),
            (secondEntryID.description, secondPurgeID),
        ] {
            XCTAssertEqual(
                try raw.integer(
                    """
                    SELECT COUNT(*) FROM readable_text_inbound_quarantine
                    WHERE operation_id = '\(lateOperationID)'
                      AND entry_id = '\(entryID)'
                      AND purge_id = '\(purgeID)'
                    """
                ),
                componentDigests.count
            )
            XCTAssertEqual(
                try raw.integer(
                    """
                    SELECT COUNT(*) FROM purge_reachability
                    WHERE entry_id = '\(entryID)'
                      AND purge_id = '\(purgeID)'
                      AND copy_kind = 4
                      AND copy_digest IN (\(componentList))
                    """
                ),
                componentDigests.count
            )
        }
        let quarantineBeforeReplay = try raw.textRows(
            """
            SELECT entry_id || '|' || purge_id || '|' || component_kind
                || '|' || component_digest || '|' || receive_generation
                || '|' || hex(canonical_evidence)
            FROM readable_text_inbound_quarantine
            WHERE operation_id = '\(lateOperationID)'
            ORDER BY entry_id, purge_id, component_kind, component_digest,
                     receive_generation
            """
        )
        let reachabilityBeforeReplay = try raw.textRows(
            """
            SELECT entry_id || '|' || purge_id || '|' || copy_kind
                || '|' || copy_digest || '|' || disposition
                || '|' || observed_at_ms
            FROM purge_reachability
            WHERE (entry_id = '\(firstEntryID.description)'
                    AND purge_id = '\(firstPurgeID)')
               OR (entry_id = '\(secondEntryID.description)'
                    AND purge_id = '\(secondPurgeID)')
            ORDER BY entry_id, purge_id, copy_kind, copy_digest
            """
        )
        raw.close()

        reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let replayOutcome = try await reopened.applyReadableTextInboundBatch(
            components: delivery.map { $0.inbound(generation: 3) },
            engineState: fixture.engineState(generation: 3)
        )
        XCTAssertEqual(replayOutcome, .staged)
        _ = try await reopened.verifyIntegrity()
        await reopened.close()

        raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(
            try raw.textRows(
                """
                SELECT entry_id || '|' || purge_id || '|' || component_kind
                    || '|' || component_digest || '|' || receive_generation
                    || '|' || hex(canonical_evidence)
                FROM readable_text_inbound_quarantine
                WHERE operation_id = '\(lateOperationID)'
                ORDER BY entry_id, purge_id, component_kind,
                         component_digest, receive_generation
                """
            ),
            quarantineBeforeReplay
        )
        XCTAssertEqual(
            try raw.textRows(
                """
                SELECT entry_id || '|' || purge_id || '|' || copy_kind
                    || '|' || copy_digest || '|' || disposition
                    || '|' || observed_at_ms
                FROM purge_reachability
                WHERE (entry_id = '\(firstEntryID.description)'
                        AND purge_id = '\(firstPurgeID)')
                   OR (entry_id = '\(secondEntryID.description)'
                        AND purge_id = '\(secondPurgeID)')
                ORDER BY entry_id, purge_id, copy_kind, copy_digest
                """
            ),
            reachabilityBeforeReplay,
            "Exact replay must be a durable evidence fixed point"
        )
        raw.close()
    }

    func testSecondPurgeBackfillsAlreadyQuarantinedLateClosureWithoutReplay() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "second-purge-backfills-existing-quarantine"
        )
        defer { fixture.remove() }
        let firstEntryID = fixture.entryID
        let secondEntryID = try EntryID(
            "73000000-0000-4000-8000-000000000031"
        )
        let firstInitial = try fixture.makeStandaloneWire(
            operationID: UUID(
                uuidString: "73000000-0000-4000-8000-000000000040"
            )!,
            entryID: firstEntryID,
            semanticCommandDigest: String(repeating: "4", count: 64),
            title: "First fence source",
            body: "First fence source body",
            updatedAtMilliseconds: 1_700_000_000_400
        )
        let secondInitial = try fixture.makeStandaloneWire(
            operationID: UUID(
                uuidString: "73000000-0000-4000-8000-000000000041"
            )!,
            entryID: secondEntryID,
            semanticCommandDigest: String(repeating: "5", count: 64),
            title: "Second fence source",
            body: "Second fence source body",
            updatedAtMilliseconds: 1_700_000_000_410
        )
        let firstInitialEvent = try XCTUnwrap(
            firstInitial.operationEvents.first
        )
        let secondInitialEvent = try XCTUnwrap(
            secondInitial.operationEvents.first
        )
        let store = try await fixture.createStore()
        let firstOutcome = try await store.applyReadableTextInboundBatch(
            components: firstInitial.all.map {
                $0.inbound(generation: 1)
            },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(
            firstOutcome,
            .materialized
        )
        let secondOutcome = try await store.applyReadableTextInboundBatch(
            components: secondInitial.all.map {
                $0.inbound(generation: 2)
            },
            engineState: fixture.engineState(generation: 2)
        )
        XCTAssertEqual(
            secondOutcome,
            .materialized
        )

        let firstSummaryValue = try await store.projectionSummary(
            entryID: firstEntryID.description
        )
        let firstSummary = try XCTUnwrap(firstSummaryValue)
        let firstRepository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let firstCommit = try await firstRepository.commit(
            fixture.permanentDeleteCommand(
                revision: try ManagedHeadRevision(
                    entryID: firstEntryID,
                    selectedHeadHash: firstInitialEvent.selfHash,
                    completeHeadSetDigest:
                        firstSummary.completeHeadSetDigest,
                    operationID: firstInitialEvent.operationID
                )
            )
        )
        XCTAssertEqual(
            firstCommit.outcome,
            .committed
        )
        await firstRepository.close()

        var raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL
        )
        let firstPurgeID = try raw.text(
            """
            SELECT purge_id FROM purge_fences
            WHERE entry_id = '\(firstEntryID.description)'
            """
        )
        raw.close()

        let late = try fixture.makeChunkedMultiPageWire()
        let lateOperationID = late.operationID.uuidString.lowercased()
        let expectedComponentKeys = Set(late.all.map {
            "\($0.component.kind.rawValue)|\($0.component.logicalDigest)"
        }).sorted()
        let lateStore = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let lateOutcome = try await lateStore.applyReadableTextInboundBatch(
            components: late.all.reversed().map {
                $0.inbound(generation: 3)
            },
            engineState: fixture.engineState(generation: 3)
        )
        XCTAssertEqual(
            lateOutcome,
            .staged
        )
        raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(
            try raw.textRows(
                """
                SELECT component_kind || '|' || component_digest
                FROM readable_text_inbound_quarantine
                WHERE operation_id = '\(lateOperationID)'
                  AND entry_id = '\(firstEntryID.description)'
                  AND purge_id = '\(firstPurgeID)'
                ORDER BY component_kind, component_digest
                """
            ),
            expectedComponentKeys,
            "Late closure must first archive completely to fence A"
        )
        raw.close()

        let secondSummaryValue = try await lateStore.projectionSummary(
            entryID: secondEntryID.description
        )
        let secondSummary = try XCTUnwrap(secondSummaryValue)
        let secondRepository = SQLiteJournalRepository(
            store: lateStore,
            writerEvidence: fixture.writerEvidence
        )
        let secondCommit = try await secondRepository.commit(
            fixture.permanentDeleteCommand(
                revision: try ManagedHeadRevision(
                    entryID: secondEntryID,
                    selectedHeadHash: secondInitialEvent.selfHash,
                    completeHeadSetDigest:
                        secondSummary.completeHeadSetDigest,
                    operationID: secondInitialEvent.operationID
                ),
                operationID: UUID(
                    uuidString:
                        "73000000-0000-4000-8000-000000000091"
                )!,
                semanticCommandDigest: String(repeating: "8", count: 64),
                updatedAtMilliseconds: 1_700_000_000_901
            )
        )
        XCTAssertEqual(
            secondCommit.outcome,
            .committed
        )
        await secondRepository.close()

        raw = try ReadableTextInboundRawDatabase(url: fixture.databaseURL)
        let secondPurgeID = try raw.text(
            """
            SELECT purge_id FROM purge_fences
            WHERE entry_id = '\(secondEntryID.description)'
            """
        )
        XCTAssertNotEqual(firstPurgeID, secondPurgeID)
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM readable_text_inbound_component
                WHERE component_digest IN (
                    \(late.all.map {
                        "'\($0.component.logicalDigest)'"
                    }.joined(separator: ","))
                )
                """
            ),
            0,
            "No replay is needed to keep the archive content-free"
        )
        for (entryID, purgeID) in [
            (firstEntryID.description, firstPurgeID),
            (secondEntryID.description, secondPurgeID),
        ] {
            XCTAssertEqual(
                try raw.textRows(
                    """
                    SELECT component_kind || '|' || component_digest
                    FROM readable_text_inbound_quarantine
                    WHERE operation_id = '\(lateOperationID)'
                      AND entry_id = '\(entryID)'
                      AND purge_id = '\(purgeID)'
                    ORDER BY component_kind, component_digest
                    """
                ),
                expectedComponentKeys,
                "Each fence needs exact typed quarantine evidence immediately"
            )
            XCTAssertEqual(
                try raw.textRows(
                    """
                    SELECT component_kind || '|' || copy_digest
                    FROM purge_reachability
                    WHERE entry_id = '\(entryID)'
                      AND purge_id = '\(purgeID)'
                      AND copy_kind = 4
                      AND component_kind IS NOT NULL
                      AND copy_digest IN (
                        \(late.all.map {
                            "'\($0.component.logicalDigest)'"
                        }.joined(separator: ","))
                      )
                    ORDER BY component_kind, copy_digest
                    """
                ),
                expectedComponentKeys,
                "Each fence needs exact typed reachability without replay"
            )
        }
        raw.close()

        var reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        _ = try await reopened.verifyIntegrity()
        await reopened.close()

        let backupURL = fixture.rootURL.appendingPathComponent(
            "second-purge-backfill.sqlite"
        )
        let created = try await JournalSQLiteRecoveryBackup
            .createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
        let inspected = try await JournalSQLiteRecoveryBackup
            .inspectVerifiedBackup(
                at: backupURL
            )
        XCTAssertEqual(
            inspected,
            created
        )
        let restoreDirectory = fixture.rootURL.appendingPathComponent(
            "second-purge-backfill-restored",
            isDirectory: true
        )
        reopened = try await JournalSQLiteRecoveryBackup
            .restoreAndOpenVerifiedBackup(
                backupDatabaseURL: backupURL,
                restoreDirectoryURL: restoreDirectory
            )
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }

    func testComponentKeyAndOpaqueIdentityAreOneToOneAcrossLiveAndQuarantineWhileExactReplayIsIdempotent() async throws {
        enum Mismatch: String, CaseIterable {
            case sameComponentDifferentOpaque
            case differentComponentSameOpaque
        }

        for mismatch in Mismatch.allCases {
            let context = try await makeQuarantinedIdentityContext(
                label: "identity-\(mismatch.rawValue)"
            )
            defer { context.fixture.remove() }
            let beforeState = try await context.store.loadSyncEngineState(
                accountScopeDigest: context.fixture.accountScopeDigest,
                zoneName: context.fixture.zoneName
            )
            XCTAssertEqual(
                beforeState,
                context.fixture.engineState(generation: 2)
            )
            var raw = try ReadableTextInboundRawDatabase(
                url: context.fixture.databaseURL
            )
            let rowsBefore = try readableTextInboundIdentityRows(raw)
            raw.close()

            let mismatched: ReadableTextInboundWireMaterial
            switch mismatch {
            case .sameComponentDifferentOpaque:
                mismatched = ReadableTextInboundWireMaterial(
                    component: context.quarantined.component,
                    opaqueRecordName:
                        "\(context.quarantined.opaqueRecordName)_different",
                    payload: context.quarantined.payload,
                    namespaceID: context.fixture.namespaceID
                )
            case .differentComponentSameOpaque:
                let unrelatedEntry = try EntryID(
                    "73000000-0000-4000-8000-000000000098"
                )
                let unrelated = try context.fixture.makeStandaloneWire(
                    operationID: UUID(
                        uuidString:
                            "73000000-0000-4000-8000-000000000099"
                    )!,
                    entryID: unrelatedEntry,
                    semanticCommandDigest: String(
                        repeating: "6",
                        count: 64
                    ),
                    title: "Independent identity fixture",
                    body: "Independent fixture body",
                    updatedAtMilliseconds: 1_700_000_000_990
                ).root
                XCTAssertNotEqual(
                    unrelated.component,
                    context.quarantined.component
                )
                mismatched = ReadableTextInboundWireMaterial(
                    component: unrelated.component,
                    opaqueRecordName:
                        context.quarantined.opaqueRecordName,
                    payload: unrelated.payload,
                    namespaceID: context.fixture.namespaceID
                )
            }

            do {
                _ = try await context.store.applyReadableTextInboundBatch(
                    components: [mismatched.inbound(generation: 3)],
                    engineState: context.fixture.engineState(generation: 3)
                )
                XCTFail(
                    "A one-sided component identity change must fail closed"
                )
            } catch {
                XCTAssertEqual(
                    error as? JournalManagedReadableTextInboundError,
                    .storeConflict
                )
            }
            let afterState = try await context.store.loadSyncEngineState(
                accountScopeDigest: context.fixture.accountScopeDigest,
                zoneName: context.fixture.zoneName
            )
            XCTAssertEqual(
                afterState,
                beforeState,
                "Rejected identity input may not advance engine state"
            )
            raw = try ReadableTextInboundRawDatabase(
                url: context.fixture.databaseURL
            )
            XCTAssertEqual(
                try readableTextInboundIdentityRows(raw),
                rowsBefore,
                "Rejected identity input must leave SQLite state unchanged"
            )
            raw.close()
            await context.store.close()
        }

        let exact = try await makeQuarantinedIdentityContext(
            label: "identity-exact-replay"
        )
        defer { exact.fixture.remove() }
        let firstReplay = try await exact.store
            .applyReadableTextInboundBatch(
                components: [
                    exact.quarantined.inbound(generation: 3),
                ],
                engineState: exact.fixture.engineState(generation: 3)
            )
        XCTAssertEqual(firstReplay, .staged)
        var raw = try ReadableTextInboundRawDatabase(
            url: exact.fixture.databaseURL
        )
        let rowsAfterFirstReplay = try readableTextInboundIdentityRows(raw)
        raw.close()

        let secondReplay = try await exact.store
            .applyReadableTextInboundBatch(
                components: [
                    exact.quarantined.inbound(generation: 3),
                ],
                engineState: exact.fixture.engineState(generation: 3)
            )
        XCTAssertEqual(secondReplay, .staged)
        let exactState = try await exact.store.loadSyncEngineState(
            accountScopeDigest: exact.fixture.accountScopeDigest,
            zoneName: exact.fixture.zoneName
        )
        XCTAssertEqual(
            exactState,
            exact.fixture.engineState(generation: 3)
        )
        _ = try await exact.store.verifyIntegrity()
        await exact.store.close()

        raw = try ReadableTextInboundRawDatabase(
            url: exact.fixture.databaseURL
        )
        XCTAssertEqual(
            try readableTextInboundIdentityRows(raw),
            rowsAfterFirstReplay,
            "An exact same-generation replay must be a SQLite fixed point"
        )
        XCTAssertEqual(
            try raw.integer(
                "SELECT COUNT(*) FROM readable_text_inbound_component"
            ),
            0,
            "Quarantined identity evidence must remain content-free"
        )
        raw.close()
    }

    func testArbitraryOrderWireV1LateChunksAndEnvelopesAfterFenceNeverPersistPayloadAndAdvanceCoveringState() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "late-wire-v1-arbitrary-order-zero-payload"
        )
        defer { fixture.remove() }
        let initial = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let initialOutcome = try await store.applyReadableTextInboundBatch(
            components: initial.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(initialOutcome, .materialized)
        let loadedSummary = try await store.projectionSummary(
            entryID: initial.event.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        let revision = try ManagedHeadRevision(
            entryID: initial.event.entryID,
            selectedHeadHash: initial.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: initial.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let late = try fixture.makeChunkedMultiPageWire()
        let delivery = Array(late.chunks.reversed())
            + Array(late.envelopes.reversed())
            + Array(late.pages.reversed())
            + [late.root]
        var reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        for (offset, material) in delivery.enumerated() {
            let generation = Int64(offset + 2)
            let componentOutcome =
                try await reopened.applyReadableTextInboundBatch(
                    components: [material.inbound(generation: generation)],
                    engineState: fixture.engineState(generation: generation)
                )
            XCTAssertEqual(componentOutcome, .staged)
            let coveringState = try await reopened.loadSyncEngineState(
                accountScopeDigest: fixture.accountScopeDigest,
                zoneName: fixture.zoneName
            )
            XCTAssertEqual(
                coveringState,
                fixture.engineState(generation: generation)
            )
            await reopened.close()

            let raw = try ReadableTextInboundRawDatabase(
                url: fixture.databaseURL
            )
            XCTAssertEqual(
                try raw.integer(
                    """
                    SELECT COUNT(*) FROM readable_text_inbound_component
                    WHERE component_digest =
                      '\(material.component.logicalDigest)'
                    """
                ),
                0,
                "Wire v1 component \(offset) may not persist after a purge fence"
            )
            raw.close()
            reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
        }
        for event in late.operationEvents {
            let loadedEvent = try await reopened.canonicalManagedEvent(
                eventHash: event.selfHash
            )
            XCTAssertNil(loadedEvent)
        }
        _ = try await reopened.verifyIntegrity()
        await reopened.close()
    }

    func testPurgedInboundPublicationReceiptTamperRejectsReopenAndBackup() async throws {
        try await assertPurgedInboundTamperRejectsReopenAndBackup(
            label: "publication-receipt",
            mutation: """
            UPDATE readable_text_inbound_materialization
            SET canonical_publication_receipt = X'00'
            """
        )
    }

    func testResignedDeepPublicationReceiptTamperRejectsLiveIntegrityReopenAndBackup() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "resigned-deep-publication-receipt-tamper"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeChunkedMultiPageWire()
        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        let originalReceipt = try raw.data(
            """
            SELECT canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE operation_id =
              '\(wire.operationID.uuidString.lowercased())'
            """
        )
        let tamperedReceipt = try resignedDeepPublicationReceiptTamper(
            originalReceipt
        )
        XCTAssertNotEqual(tamperedReceipt, originalReceipt)
        let tamperedHex = tamperedReceipt.map {
            String(format: "%02x", $0)
        }.joined()
        try raw.execute(
            """
            UPDATE readable_text_inbound_materialization
            SET canonical_publication_receipt = X'\(tamperedHex)'
            WHERE operation_id =
              '\(wire.operationID.uuidString.lowercased())'
            """
        )
        raw.close()

        do {
            _ = try await store.verifyIntegrity()
            XCTFail("Live integrity must reject a deeply re-signed receipt")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }
        await store.close()

        do {
            let reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await reopened.close()
            XCTFail("Reopen must reject a deeply re-signed receipt")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }

        let backupURL = fixture.rootURL.appendingPathComponent(
            "resigned-deep-tamper-must-not-publish.sqlite"
        )
        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
            XCTFail("Backup must reject a deeply re-signed receipt")
        } catch {
            XCTAssertNotNil(error as? JournalSQLiteRecoveryBackupError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    func testResignedEntryEvidencePublicationReceiptTamperRejectsLiveIntegrityReopenAndBackup() async throws {
        try await assertResignedDeepPublicationReceiptTamperRejects(
            label: "entry-evidence",
            target: .entryEvidence
        )
    }

    func testReceiptStateOneRejectsResignedLiveSiblingClosureEventAcrossVerifyReopenAndBackup() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "receipt-state-one-live-sibling-closure"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeChunkedMultiPageWire()
        let purgedEvent = try XCTUnwrap(
            wire.operationEvents.first {
                $0.entryID == fixture.entryID
            }
        )
        let liveEvent = try XCTUnwrap(
            wire.operationEvents.first {
                $0.entryID != fixture.entryID
            }
        )
        let operationID = wire.operationID.uuidString.lowercased()

        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)
        let summaryValue = try await store.projectionSummary(
            entryID: purgedEvent.entryID.description
        )
        let summary = try XCTUnwrap(summaryValue)
        let revision = try ManagedHeadRevision(
            entryID: purgedEvent.entryID,
            selectedHeadHash: purgedEvent.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: purgedEvent.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let liveStore = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT receipt_state
                FROM readable_text_inbound_materialization
                WHERE operation_id = '\(operationID)'
                """
            ),
            1
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM event_nodes
                WHERE operation_id = '\(operationID)'
                  AND entry_id = '\(liveEvent.entryID.description)'
                  AND event_hash = '\(liveEvent.selfHash)'
                  AND node_kind = 0
                  AND canonical_event IS NOT NULL
                """
            ),
            1,
            "The tamper target must remain a live canonical sibling"
        )
        let originalPublication = try raw.data(
            """
            SELECT canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE operation_id = '\(operationID)'
            """
        )
        let resignedPublication = try resignedDeepPublicationReceiptTamper(
            originalPublication,
            target: .closureEvent,
            closureEventHash: liveEvent.selfHash
        )
        let originalRedaction = try raw.data(
            """
            SELECT canonical_redaction_receipt
            FROM readable_text_inbound_redaction_receipt
            WHERE operation_id = '\(operationID)'
              AND entry_id = '\(purgedEvent.entryID.description)'
              AND event_hash = '\(purgedEvent.selfHash)'
            """
        )
        let resignedRedaction = try resignedPublicationDependency(
            originalRedaction,
            publicationReceipt: resignedPublication
        )
        XCTAssertNotEqual(resignedPublication, originalPublication)
        XCTAssertNotEqual(resignedRedaction, originalRedaction)
        let publicationHex = resignedPublication.map {
            String(format: "%02x", $0)
        }.joined()
        let redactionHex = resignedRedaction.map {
            String(format: "%02x", $0)
        }.joined()
        try raw.execute("BEGIN IMMEDIATE")
        try raw.execute(
            """
            UPDATE readable_text_inbound_materialization
            SET canonical_publication_receipt = X'\(publicationHex)'
            WHERE operation_id = '\(operationID)'
            """
        )
        try raw.execute(
            """
            UPDATE readable_text_inbound_redaction_receipt
            SET canonical_redaction_receipt = X'\(redactionHex)'
            WHERE operation_id = '\(operationID)'
              AND entry_id = '\(purgedEvent.entryID.description)'
              AND event_hash = '\(purgedEvent.selfHash)'
            """
        )
        try raw.execute("COMMIT")
        raw.close()

        do {
            _ = try await liveStore.verifyIntegrity()
            XCTFail(
                "Live integrity must reject a re-signed live sibling closure"
            )
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }
        await liveStore.close()

        do {
            let reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await reopened.close()
            XCTFail("Reopen must reject a re-signed live sibling closure")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }

        let backupURL = fixture.rootURL.appendingPathComponent(
            "resigned-live-sibling-must-not-publish.sqlite"
        )
        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
            XCTFail("Backup must reject a re-signed live sibling closure")
        } catch {
            XCTAssertNotNil(error as? JournalSQLiteRecoveryBackupError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    func testReceiptStateOneRejectsResignedAlternateInitialHeadEvidenceAcrossVerifyReopenAndBackup() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "receipt-state-one-alternate-initial-head"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeChunkedMultiPageWire()
        let purgedEvent = try XCTUnwrap(
            wire.operationEvents.first {
                $0.entryID == fixture.entryID
            }
        )
        let operationID = wire.operationID.uuidString.lowercased()

        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)
        let summaryValue = try await store.projectionSummary(
            entryID: purgedEvent.entryID.description
        )
        let summary = try XCTUnwrap(summaryValue)
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(
                revision: try ManagedHeadRevision(
                    entryID: purgedEvent.entryID,
                    selectedHeadHash: purgedEvent.selfHash,
                    completeHeadSetDigest: summary.completeHeadSetDigest,
                    operationID: purgedEvent.operationID
                )
            )
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let liveStore = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT receipt_state
                FROM readable_text_inbound_materialization
                WHERE operation_id = '\(operationID)'
                """
            ),
            1
        )
        let originalPublication = try raw.data(
            """
            SELECT canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE operation_id = '\(operationID)'
            """
        )
        let resignedPublication =
            try resignedAlternateInitialHeadPublicationReceipt(
                originalPublication
            )
        let originalRedaction = try raw.data(
            """
            SELECT canonical_redaction_receipt
            FROM readable_text_inbound_redaction_receipt
            WHERE operation_id = '\(operationID)'
              AND entry_id = '\(purgedEvent.entryID.description)'
              AND event_hash = '\(purgedEvent.selfHash)'
            """
        )
        let resignedRedaction = try resignedPublicationDependency(
            originalRedaction,
            publicationReceipt: resignedPublication
        )
        XCTAssertNotEqual(resignedPublication, originalPublication)
        XCTAssertNotEqual(resignedRedaction, originalRedaction)
        let publicationHex = resignedPublication.map {
            String(format: "%02x", $0)
        }.joined()
        let redactionHex = resignedRedaction.map {
            String(format: "%02x", $0)
        }.joined()
        try raw.execute("BEGIN IMMEDIATE")
        try raw.execute(
            """
            UPDATE readable_text_inbound_materialization
            SET canonical_publication_receipt = X'\(publicationHex)'
            WHERE operation_id = '\(operationID)'
            """
        )
        try raw.execute(
            """
            UPDATE readable_text_inbound_redaction_receipt
            SET canonical_redaction_receipt = X'\(redactionHex)'
            WHERE operation_id = '\(operationID)'
              AND entry_id = '\(purgedEvent.entryID.description)'
              AND event_hash = '\(purgedEvent.selfHash)'
            """
        )
        try raw.execute("COMMIT")
        raw.close()

        do {
            _ = try await liveStore.verifyIntegrity()
            XCTFail("Live integrity must reject alternate initial heads")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }
        await liveStore.close()

        do {
            let reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await reopened.close()
            XCTFail("Reopen must reject alternate initial heads")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }

        let backupURL = fixture.rootURL.appendingPathComponent(
            "resigned-alternate-heads-must-not-publish.sqlite"
        )
        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
            XCTFail("Backup must reject alternate initial heads")
        } catch {
            XCTAssertNotNil(error as? JournalSQLiteRecoveryBackupError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    private func assertResignedDeepPublicationReceiptTamperRejects(
        label: String,
        target: PublicationReceiptDeepTamperTarget
    ) async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "resigned-\(label)-publication-receipt-tamper"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeChunkedMultiPageWire()
        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        let originalReceipt = try raw.data(
            """
            SELECT canonical_publication_receipt
            FROM readable_text_inbound_materialization
            WHERE operation_id =
              '\(wire.operationID.uuidString.lowercased())'
            """
        )
        let tamperedReceipt = try resignedDeepPublicationReceiptTamper(
            originalReceipt,
            target: target
        )
        XCTAssertNotEqual(tamperedReceipt, originalReceipt)
        let tamperedHex = tamperedReceipt.map {
            String(format: "%02x", $0)
        }.joined()
        try raw.execute(
            """
            UPDATE readable_text_inbound_materialization
            SET canonical_publication_receipt = X'\(tamperedHex)'
            WHERE operation_id =
              '\(wire.operationID.uuidString.lowercased())'
            """
        )
        raw.close()

        do {
            _ = try await store.verifyIntegrity()
            XCTFail("Live integrity must reject re-signed \(label)")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }
        await store.close()

        do {
            let reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await reopened.close()
            XCTFail("Reopen must reject re-signed \(label)")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }

        let backupURL = fixture.rootURL.appendingPathComponent(
            "resigned-\(label)-tamper-must-not-publish.sqlite"
        )
        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
            XCTFail("Backup must reject re-signed \(label)")
        } catch {
            XCTAssertNotNil(error as? JournalSQLiteRecoveryBackupError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    func testPurgedInboundPublicationInventoryMissingReachabilityRejectsReopenAndBackup() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "purged-publication-inventory-missing-reachability"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)
        let summaryValue = try await store.projectionSummary(
            entryID: wire.event.entryID.description
        )
        let summary = try XCTUnwrap(summaryValue)
        let revision = try ManagedHeadRevision(
            entryID: wire.event.entryID,
            selectedHeadHash: wire.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: wire.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        let purgeID = try raw.text(
            """
            SELECT purge_id FROM purge_fences
            WHERE entry_id = '\(wire.event.entryID.description)'
            """
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM purge_reachability
                WHERE entry_id = '\(wire.event.entryID.description)'
                  AND purge_id = '\(purgeID)' AND copy_kind = 4
                  AND copy_digest = '\(wire.root.component.logicalDigest)'
                """
            ),
            1
        )
        try raw.execute(
            """
            DELETE FROM purge_reachability
            WHERE entry_id = '\(wire.event.entryID.description)'
              AND purge_id = '\(purgeID)' AND copy_kind = 4
              AND copy_digest = '\(wire.root.component.logicalDigest)'
            """
        )
        raw.close()

        try await assertReopenAndBackupRejectTamperedFixture(
            fixture,
            label: "missing-publication-inventory-reachability"
        )
    }

    func testQuarantineReachabilityWithWrongCopyKindRejectsReopenAndBackup() async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "quarantine-wrong-reachability-kind"
        )
        defer { fixture.remove() }
        let initial = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let initialOutcome = try await store.applyReadableTextInboundBatch(
            components: initial.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(initialOutcome, .materialized)
        let summaryValue = try await store.projectionSummary(
            entryID: initial.event.entryID.description
        )
        let summary = try XCTUnwrap(summaryValue)
        let revision = try ManagedHeadRevision(
            entryID: initial.event.entryID,
            selectedHeadHash: initial.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: initial.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let late = try fixture.makeChunkedMultiPageWire()
        let reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let lateOutcome = try await reopened.applyReadableTextInboundBatch(
            components: [late.root.inbound(generation: 2)],
            engineState: fixture.engineState(generation: 2)
        )
        XCTAssertEqual(lateOutcome, .staged)
        await reopened.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        let purgeID = try raw.text(
            """
            SELECT purge_id FROM purge_fences
            WHERE entry_id = '\(initial.event.entryID.description)'
            """
        )
        XCTAssertEqual(
            try raw.integer(
                """
                SELECT COUNT(*) FROM purge_reachability
                WHERE entry_id = '\(initial.event.entryID.description)'
                  AND purge_id = '\(purgeID)' AND copy_kind = 4
                  AND copy_digest = '\(late.root.component.logicalDigest)'
                """
            ),
            1
        )
        try raw.execute(
            """
            UPDATE purge_reachability SET copy_kind = 3
            WHERE entry_id = '\(initial.event.entryID.description)'
              AND purge_id = '\(purgeID)' AND copy_kind = 4
              AND copy_digest = '\(late.root.component.logicalDigest)'
            """
        )
        raw.close()

        try await assertReopenAndBackupRejectTamperedFixture(
            fixture,
            label: "wrong-quarantine-reachability-kind"
        )
    }

    func testPurgedInboundReachabilityTamperRejectsReopenAndBackup() async throws {
        try await assertPurgedInboundTamperRejectsReopenAndBackup(
            label: "reachability",
            mutation: """
            UPDATE purge_reachability
            SET copy_digest = '\(String(repeating: "0", count: 64))'
            WHERE copy_kind = 0
            """
        )
    }

    func testPurgedInboundCanonicalStubTamperRejectsReopenAndBackup() async throws {
        try await assertPurgedInboundTamperRejectsReopenAndBackup(
            label: "canonical-stub",
            mutation: """
            UPDATE event_nodes
            SET canonical_stub = X'00'
            WHERE node_kind = 1
            """
        )
    }

    private func assertPurgedInboundTamperRejectsReopenAndBackup(
        label: String,
        mutation: String
    ) async throws {
        let fixture = try ReadableTextInboundFixture(
            label: "purged-tamper-\(label)"
        )
        defer { fixture.remove() }
        let wire = try fixture.makeWireClosure(
            title: "Tamper sentinel title",
            body: "Tamper sentinel body"
        )
        let store = try await fixture.createStore()
        let inboundOutcome = try await store.applyReadableTextInboundBatch(
            components: wire.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        XCTAssertEqual(inboundOutcome, .materialized)
        let loadedSummary = try await store.projectionSummary(
            entryID: wire.event.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        let revision = try ManagedHeadRevision(
            entryID: wire.event.entryID,
            selectedHeadHash: wire.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: wire.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        XCTAssertEqual(purge.outcome, .committed)
        await repository.close()

        let raw = try ReadableTextInboundRawDatabase(
            url: fixture.databaseURL,
            readOnly: false
        )
        try raw.execute(mutation)
        raw.close()

        do {
            let reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await reopened.close()
            XCTFail("Tampered \(label) evidence must reject reopen")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }

        let backupURL = fixture.rootURL.appendingPathComponent(
            "tampered-\(label)-must-not-publish.sqlite"
        )
        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
            XCTFail("Tampered \(label) evidence must reject backup")
        } catch {
            XCTAssertNotNil(error as? JournalSQLiteRecoveryBackupError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    private func assertReopenAndBackupRejectTamperedFixture(
        _ fixture: ReadableTextInboundFixture,
        label: String
    ) async throws {
        do {
            let reopened = try await JournalManagedStore.open(
                at: fixture.databaseURL
            )
            await reopened.close()
            XCTFail("Tampered \(label) evidence must reject reopen")
        } catch {
            XCTAssertNotNil(error as? JournalManagedStoreError)
        }

        let backupURL = fixture.rootURL.appendingPathComponent(
            "tampered-\(label)-must-not-publish.sqlite"
        )
        do {
            _ = try await JournalSQLiteRecoveryBackup.createVerifiedBackup(
                sourceDatabaseURL: fixture.databaseURL,
                destinationDatabaseURL: backupURL
            )
            XCTFail("Tampered \(label) evidence must reject backup")
        } catch {
            XCTAssertNotNil(error as? JournalSQLiteRecoveryBackupError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    private func makeQuarantinedIdentityContext(
        label: String
    ) async throws -> (
        fixture: ReadableTextInboundFixture,
        quarantined: ReadableTextInboundWireMaterial,
        store: JournalManagedStore
    ) {
        let fixture = try ReadableTextInboundFixture(label: label)
        let initial = try fixture.makeWireClosure()
        let store = try await fixture.createStore()
        let initialOutcome = try await store.applyReadableTextInboundBatch(
            components: initial.all.map { $0.inbound(generation: 1) },
            engineState: fixture.engineState(generation: 1)
        )
        guard initialOutcome == .materialized else {
            throw NSError(
                domain: "QuarantinedIdentityContext",
                code: 1
            )
        }
        let summaryValue = try await store.projectionSummary(
            entryID: initial.event.entryID.description
        )
        guard let summary = summaryValue else {
            throw NSError(
                domain: "QuarantinedIdentityContext",
                code: 2
            )
        }
        let revision = try ManagedHeadRevision(
            entryID: initial.event.entryID,
            selectedHeadHash: initial.event.selfHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: initial.event.operationID
        )
        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: fixture.writerEvidence
        )
        let purge = try await repository.commit(
            fixture.permanentDeleteCommand(revision: revision)
        )
        guard purge.outcome == .committed else {
            throw NSError(
                domain: "QuarantinedIdentityContext",
                code: 3
            )
        }
        await repository.close()

        let late = try fixture.makeChunkedMultiPageWire()
        let reopened = try await JournalManagedStore.open(
            at: fixture.databaseURL
        )
        let lateOutcome = try await reopened.applyReadableTextInboundBatch(
            components: [late.root.inbound(generation: 2)],
            engineState: fixture.engineState(generation: 2)
        )
        guard lateOutcome == .staged else {
            await reopened.close()
            throw NSError(
                domain: "QuarantinedIdentityContext",
                code: 4
            )
        }
        return (fixture, late.root, reopened)
    }

    private func readableTextInboundIdentityRows(
        _ raw: ReadableTextInboundRawDatabase
    ) throws -> [String] {
        try raw.textRows(
            """
            SELECT identity FROM (
                SELECT 'live|' || component_kind || '|'
                    || component_digest || '|' || opaque_record_name
                    || '|' || receive_generation AS identity
                FROM readable_text_inbound_component
                UNION ALL
                SELECT 'quarantine|' || component_kind || '|'
                    || component_digest || '|'
                    || opaque_record_name_digest || '|'
                    || receive_generation || '|' || entry_id || '|'
                    || purge_id AS identity
                FROM readable_text_inbound_quarantine
            )
            ORDER BY identity
            """
        )
    }

    private func redactedOperationManifest(
        _ members: [(entryID: String, evidence: Data)]
    ) -> Data {
        var manifest = Data("LocalJournal.ManagedOperationManifest.v1".utf8)
        manifest.append(0)
        for member in members {
            for value in [Data(member.entryID.utf8), member.evidence] {
                var count = UInt64(value.count).bigEndian
                withUnsafeBytes(of: &count) {
                    manifest.append(contentsOf: $0)
                }
                manifest.append(value)
            }
        }
        return manifest
    }

    private enum PublicationReceiptDeepTamperTarget {
        case closureEvent
        case entryEvidence
    }

    private struct PublicationReceiptEntryEvidenceSnapshot: Equatable {
        let entryID: String
        let initialHeadSetDigest: String
        let projectionDigest: String
    }

    private struct PublicationReceiptModeEvidenceSnapshot: Equatable {
        let publicationMode: String
        let entryEvidence: [PublicationReceiptEntryEvidenceSnapshot]
    }

    private func publicationReceiptModeEvidenceSnapshot(
        _ receiptData: Data
    ) throws -> PublicationReceiptModeEvidenceSnapshot {
        guard let receipt = try JSONSerialization.jsonObject(
            with: receiptData
        ) as? [String: Any],
        let payload = receipt["payload"] as? [String: Any],
        let publicationMode = payload["publicationMode"] as? String,
        let evidence = payload["entryEvidence"] as? [[String: Any]] else {
            throw NSError(
                domain: "PublicationReceiptModeEvidenceSnapshot",
                code: 1
            )
        }
        let snapshots = try evidence.map {
            row -> PublicationReceiptEntryEvidenceSnapshot in
            guard let entryID = row["entryID"] as? String,
                  let initialHeadSetDigest =
                    row["initialHeadSetDigest"] as? String,
                  let projectionDigest =
                    row["projectionDigest"] as? String else {
                throw NSError(
                    domain: "PublicationReceiptModeEvidenceSnapshot",
                    code: 2
                )
            }
            return PublicationReceiptEntryEvidenceSnapshot(
                entryID: entryID,
                initialHeadSetDigest: initialHeadSetDigest,
                projectionDigest: projectionDigest
            )
        }
        return PublicationReceiptModeEvidenceSnapshot(
            publicationMode: publicationMode,
            entryEvidence: snapshots
        )
    }

    private func resignedDeepPublicationReceiptTamper(
        _ receiptData: Data
    ) throws -> Data {
        try resignedDeepPublicationReceiptTamper(
            receiptData,
            target: .closureEvent
        )
    }

    private func resignedDeepPublicationReceiptTamper(
        _ receiptData: Data,
        target: PublicationReceiptDeepTamperTarget,
        closureEventHash: String? = nil
    ) throws -> Data {
        let options: JSONSerialization.WritingOptions = [
            .sortedKeys, .withoutEscapingSlashes,
        ]
        guard var receipt = try JSONSerialization.jsonObject(
            with: receiptData
        ) as? [String: Any],
        var payload = receipt["payload"] as? [String: Any] else {
            throw NSError(
                domain: "ResignedDeepPublicationReceiptTamper",
                code: 1
            )
        }
        switch target {
        case .closureEvent:
            guard var events =
                payload["closureEvents"] as? [[String: Any]],
                !events.isEmpty else {
                throw NSError(
                    domain: "ResignedDeepPublicationReceiptTamper",
                    code: 3
                )
            }
            let index: Int
            if let closureEventHash {
                guard let matched = events.firstIndex(where: {
                    $0["eventHash"] as? String == closureEventHash
                }) else {
                    throw NSError(
                        domain: "ResignedDeepPublicationReceiptTamper",
                        code: 5
                    )
                }
                index = matched
            } else {
                index = 0
            }
            events[index]["canonicalEventDigest"] = String(
                repeating: "0",
                count: 64
            )
            payload["closureEvents"] = events
        case .entryEvidence:
            guard var evidence =
                payload["entryEvidence"] as? [[String: Any]],
                !evidence.isEmpty else {
                throw NSError(
                    domain: "ResignedDeepPublicationReceiptTamper",
                    code: 4
                )
            }
            evidence[0]["projectionDigest"] = String(
                repeating: "1",
                count: 64
            )
            payload["entryEvidence"] = evidence
        }
        let payloadData = try JSONSerialization.data(
            withJSONObject: payload,
            options: options
        )
        var digestMaterial = Data(
            "LocalJournal.ManagedReadableTextInboundPublicationReceipt.v1".utf8
        )
        digestMaterial.append(0)
        digestMaterial.append(payloadData)
        receipt["payload"] = payload
        receipt["receiptDigest"] = SHA256.hash(data: digestMaterial).map {
            String(format: "%02x", $0)
        }.joined()
        return try JSONSerialization.data(
            withJSONObject: receipt,
            options: options
        )
    }

    private func resignedPublicationDependency(
        _ redactionReceiptData: Data,
        publicationReceipt: Data
    ) throws -> Data {
        let options: JSONSerialization.WritingOptions = [
            .sortedKeys, .withoutEscapingSlashes,
        ]
        guard var receipt = try JSONSerialization.jsonObject(
            with: redactionReceiptData
        ) as? [String: Any],
        var payload = receipt["payload"] as? [String: Any] else {
            throw NSError(
                domain: "ResignedPublicationDependency",
                code: 1
            )
        }
        func digest(domain: String, data: Data) -> String {
            var scoped = Data(domain.utf8)
            scoped.append(0)
            scoped.append(data)
            return SHA256.hash(data: scoped).map {
                String(format: "%02x", $0)
            }.joined()
        }
        payload["publicationReceiptDigest"] = digest(
            domain:
                "LocalJournal.ManagedReadableTextInboundPublicationReceiptBytes.v1",
            data: publicationReceipt
        )
        let payloadData = try JSONSerialization.data(
            withJSONObject: payload,
            options: options
        )
        receipt["payload"] = payload
        receipt["receiptDigest"] = digest(
            domain:
                "LocalJournal.ManagedReadableTextInboundRedactionReceipt.v1",
            data: payloadData
        )
        return try JSONSerialization.data(
            withJSONObject: receipt,
            options: options
        )
    }

    private func resignedAlternateInitialHeadPublicationReceipt(
        _ receiptData: Data
    ) throws -> Data {
        let options: JSONSerialization.WritingOptions = [
            .sortedKeys, .withoutEscapingSlashes,
        ]
        guard var receipt = try JSONSerialization.jsonObject(
            with: receiptData
        ) as? [String: Any],
        var payload = receipt["payload"] as? [String: Any],
        let events = payload["closureEvents"] as? [[String: Any]],
        let originalHeads = payload["initialHeadEventHashes"] as? [String],
        let alternateHead = events.compactMap({
            $0["eventHash"] as? String
        }).first(where: {
            originalHeads.count != 1 || originalHeads[0] != $0
        }) else {
            throw NSError(
                domain: "ResignedAlternateInitialHeadPublicationReceipt",
                code: 1
            )
        }
        func digest(domain: String, data: Data) -> String {
            var scoped = Data(domain.utf8)
            scoped.append(0)
            scoped.append(data)
            return SHA256.hash(data: scoped).map {
                String(format: "%02x", $0)
            }.joined()
        }
        let alternateHeads = [alternateHead]
        guard alternateHeads != originalHeads else {
            throw NSError(
                domain: "ResignedAlternateInitialHeadPublicationReceipt",
                code: 3
            )
        }
        payload["initialHeadEventHashes"] = alternateHeads
        var headMaterial = Data()
        for hash in alternateHeads.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) {
                headMaterial.append(contentsOf: $0)
            }
            headMaterial.append(Data(hash.utf8))
        }
        payload["initialHeadSetDigest"] = digest(
            domain: "LocalJournal.ManagedHeadSet.v1",
            data: headMaterial
        )
        let payloadData = try JSONSerialization.data(
            withJSONObject: payload,
            options: options
        )
        receipt["payload"] = payload
        receipt["receiptDigest"] = digest(
            domain:
                "LocalJournal.ManagedReadableTextInboundPublicationReceipt.v1",
            data: payloadData
        )
        return try JSONSerialization.data(
            withJSONObject: receipt,
            options: options
        )
    }

    private func assertNoReadableProjection(
        _ store: JournalManagedStore,
        wire: ReadableTextInboundWireClosure
    ) async throws {
        let counts = try await store.counts()
        let summary = try await store.projectionSummary(
            entryID: wire.event.entryID.description
        )
        let event = try await store.canonicalManagedEvent(
            eventHash: wire.event.selfHash
        )
        let heads = try await store.headEventHashes(
            entryID: wire.event.entryID.description
        )
        XCTAssertEqual(counts, .zero)
        XCTAssertNil(summary)
        XCTAssertNil(event)
        XCTAssertEqual(heads, [])
    }

    private func assertExactReadableProjection(
        _ store: JournalManagedStore,
        wire: ReadableTextInboundWireClosure
    ) async throws {
        let counts = try await store.counts()
        XCTAssertEqual(
            counts,
            JournalManagedStoreCounts(
                events: 1,
                operations: 1,
                operationMembers: 1,
                headCandidates: 1,
                projections: 1,
                syncOutboxItems: 0,
                exportOutboxItems: 0
            )
        )
        let loadedSummary = try await store.projectionSummary(
            entryID: wire.event.entryID.description
        )
        let summary = try XCTUnwrap(loadedSummary)
        XCTAssertEqual(summary.selectedEventHash, wire.event.selfHash)
        XCTAssertEqual(summary.title, wire.title)
        let body = try await store.projectionBody(
            entryID: wire.event.entryID.description
        )
        XCTAssertEqual(body, wire.body)
        let event = try await store.canonicalManagedEvent(
            eventHash: wire.event.selfHash
        )
        XCTAssertEqual(event, wire.event)
        let heads = try await store.headEventHashes(
            entryID: wire.event.entryID.description
        )
        XCTAssertEqual(heads, [wire.event.selfHash])
        let integrity = try await store.verifyIntegrity()
        XCTAssertEqual(integrity.eventCount, 1)
        XCTAssertEqual(integrity.operationCount, 1)
    }

    private func assertNoOutboundExportACKOrMediaSideEffects(
        _ raw: ReadableTextInboundRawDatabase
    ) throws {
        for table in [
            "sync_outbox",
            "export_outbox",
            "export_ledger",
            "cloud_record_map",
            "remote_required_components",
            "remote_component_ack",
            "remote_component_delivery",
            "device_media_bindings",
        ] {
            XCTAssertEqual(
                try raw.integer("SELECT COUNT(*) FROM \(table)"),
                0,
                "Inbound text must not create side effects in \(table)"
            )
        }
    }
}

private struct ReadableTextInboundFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let accountScopeDigest = String(repeating: "9", count: 64)
    let zoneName = "LocalJournalManagedV1"
    let entryID = try! EntryID("73000000-0000-4000-8000-000000000001")
    let operationID = UUID(
        uuidString: "73000000-0000-4000-8000-000000000002"
    )!
    let title = "Inbound exact title"
    let body = "Inbound exact body before any media hydration"

    var writerEvidence: JournalManagedWriterEvidence {
        .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(
                    repeating: "c",
                    count: 64
                ),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-readable-text-inbound-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "readable-text-\(UUID().uuidString)",
                migrationEpoch: "readable-text-inbound-v1",
                createdAtMilliseconds: 1_700_000_000_000,
                accountScopeDigest: accountScopeDigest
            )
        )
    }

    func engineState(generation: Int64) -> JournalManagedSyncEngineState {
        JournalManagedSyncEngineState(
            namespaceID: namespaceID,
            accountScopeDigest: accountScopeDigest,
            zoneName: zoneName,
            stateSerialization: Data("covering-state-\(generation)".utf8),
            engineGeneration: generation,
            updatedAtMilliseconds: 1_700_000_000_000 + generation
        )
    }

    func makeWireClosure(
        pageNamespaceID: String? = nil,
        rootHeadEventHashes: [String]? = nil,
        title: String? = nil,
        body: String? = nil
    ) throws -> ReadableTextInboundWireClosure {
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: String(repeating: "d", count: 64),
            parentEventHashes: [],
            writerEvidence: .managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "b", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(
                        repeating: "c",
                        count: 64
                    ),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: JournalManagedSnapshotV1(
                journalDay: "2026-07-24",
                title: title ?? self.title,
                body: body ?? self.body,
                isStarred: true,
                isTrashed: false,
                createdAtMilliseconds: 1_700_000_000_000,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: 1_700_000_000_100,
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        )
        let canonicalEvent = try event.canonicalJSONData()
        let envelopeValue = try JournalManagedTextEventEnvelopeV1.inline(
            journalNamespaceID: namespaceID,
            operationID: operationID,
            entryID: event.entryID.description,
            operationEntryIDs: (
                event.operationEntryIDs ?? [event.entryID]
            ).map(\.description),
            transportOperationEntryIDs: [event.entryID.description],
            eventHash: event.selfHash,
            parentEventHashes: event.parentEventHashes,
            canonicalEvent: canonicalEvent
        )
        let envelope = try wireMaterial(
            kind: .eventEnvelope,
            payload: envelopeValue.canonicalJSONData()
        )
        let member = try JournalManagedTextOperationMemberV1(
            entryID: event.entryID.description,
            operationEntryIDs: (
                event.operationEntryIDs ?? [event.entryID]
            ).map(\.description),
            transportOperationEntryIDs: [event.entryID.description],
            eventHash: event.selfHash,
            envelopeLogicalDigest: envelope.component.logicalDigest,
            role: .operationMember
        )
        let pageValue = try JournalManagedTextOperationPageV1(
            journalNamespaceID: pageNamespaceID ?? namespaceID,
            operationID: operationID,
            semanticCommandDigest: event.semanticCommandDigest,
            ordinal: 0,
            transportOperationEntryIDs: [event.entryID.description],
            members: [member]
        )
        let page = try wireMaterial(
            kind: .operationPage,
            payload: pageValue.canonicalJSONData()
        )
        let rootValue = try JournalManagedTextOperationRootV1(
            journalNamespaceID: namespaceID,
            operationID: operationID,
            semanticCommandDigest: event.semanticCommandDigest,
            operationEntryIDs: [event.entryID.description],
            operationMemberCount: 1,
            closureEventCount: 1,
            requiredEventEnvelopeCount: 1,
            requiredEventChunkCount: 0,
            pageLogicalDigests: [page.component.logicalDigest],
            headEventHashes: rootHeadEventHashes ?? [event.selfHash]
        )
        let root = try wireMaterial(
            kind: .operationRoot,
            payload: rootValue.canonicalJSONData()
        )
        return ReadableTextInboundWireClosure(
            event: event,
            title: title ?? self.title,
            body: body ?? self.body,
            root: root,
            page: page,
            envelope: envelope
        )
    }

    func makeParentChildWirePair() throws -> ReadableTextInboundParentChildPair {
        let parentOperationID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000010"
        )!
        let childOperationID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000011"
        )!
        let parent = try makeEvent(
            operationID: parentOperationID,
            semanticCommandDigest: String(repeating: "1", count: 64),
            parentEventHashes: [],
            title: "Inbound parent",
            body: "Inbound parent body",
            updatedAtMilliseconds: 1_700_000_000_110
        )
        let child = try makeEvent(
            operationID: childOperationID,
            semanticCommandDigest: String(repeating: "2", count: 64),
            parentEventHashes: [parent.selfHash],
            title: "Inbound child",
            body: "Inbound child body",
            updatedAtMilliseconds: 1_700_000_000_120
        )
        return ReadableTextInboundParentChildPair(
            parentOperationEvent: parent,
            childOperationEvent: child,
            parent: try makeWireBundle(
                operationID: parentOperationID,
                events: [parent]
            ),
            child: try makeWireBundle(
                operationID: childOperationID,
                events: [parent, child]
            )
        )
    }

    func makeStandaloneWire(
        operationID: UUID,
        entryID: EntryID,
        semanticCommandDigest: String,
        title: String,
        body: String,
        updatedAtMilliseconds: Int64
    ) throws -> ReadableTextInboundWireBundle {
        let event = try makeEvent(
            operationID: operationID,
            entryID: entryID,
            semanticCommandDigest: semanticCommandDigest,
            parentEventHashes: [],
            title: title,
            body: body,
            updatedAtMilliseconds: updatedAtMilliseconds
        )
        return try makeWireBundle(
            operationID: operationID,
            events: [event]
        )
    }

    func makeSiblingWireSet() throws -> ReadableTextInboundSiblingSet {
        let parentOperationID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000020"
        )!
        let firstOperationID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000021"
        )!
        let secondOperationID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000022"
        )!
        let parent = try makeEvent(
            operationID: parentOperationID,
            semanticCommandDigest: String(repeating: "3", count: 64),
            parentEventHashes: [],
            title: "Sibling parent",
            body: "Sibling parent body",
            updatedAtMilliseconds: 1_700_000_000_210
        )
        let first = try makeEvent(
            operationID: firstOperationID,
            semanticCommandDigest: String(repeating: "4", count: 64),
            parentEventHashes: [parent.selfHash],
            title: "Sibling first",
            body: "Sibling first body",
            updatedAtMilliseconds: 1_700_000_000_220
        )
        let second = try makeEvent(
            operationID: secondOperationID,
            semanticCommandDigest: String(repeating: "5", count: 64),
            parentEventHashes: [parent.selfHash],
            title: "Sibling second",
            body: "Sibling second body",
            updatedAtMilliseconds: 1_700_000_000_230
        )
        return ReadableTextInboundSiblingSet(
            parentEvent: parent,
            firstChildEvent: first,
            secondChildEvent: second,
            parent: try makeWireBundle(
                operationID: parentOperationID,
                events: [parent]
            ),
            firstChild: try makeWireBundle(
                operationID: firstOperationID,
                events: [parent, first]
            ),
            secondChild: try makeWireBundle(
                operationID: secondOperationID,
                events: [parent, second]
            )
        )
    }

    func makeChunkedMultiPageWire(
        reverseFirstChunkReferenceOrder: Bool = false
    ) throws -> ReadableTextInboundWireBundle {
        let operationID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000030"
        )!
        let secondEntryID = try EntryID(
            "73000000-0000-4000-8000-000000000031"
        )
        let entries = [entryID, secondEntryID].sorted {
            $0.description < $1.description
        }
        let semantic = String(repeating: "6", count: 64)
        let first = try makeEvent(
            operationID: operationID,
            entryID: entryID,
            semanticCommandDigest: semantic,
            parentEventHashes: [],
            operationEntryIDs: entries,
            title: "Chunked first",
            body: String(repeating: "first-body-", count: 80),
            updatedAtMilliseconds: 1_700_000_000_310
        )
        let second = try makeEvent(
            operationID: operationID,
            entryID: secondEntryID,
            semanticCommandDigest: semantic,
            parentEventHashes: [],
            operationEntryIDs: entries,
            title: "Chunked second",
            body: String(repeating: "second-body-", count: 80),
            updatedAtMilliseconds: 1_700_000_000_320
        )
        return try makeWireBundle(
            operationID: operationID,
            events: [first, second],
            chunkedEventHashes: [first.selfHash, second.selfHash],
            pageSize: 1,
            reverseChunkReferencesForEventHash:
                reverseFirstChunkReferenceOrder ? first.selfHash : nil
        )
    }

    func makeReverseEntryOrdinalWire() throws
        -> ReadableTextInboundWireBundle {
        let operationID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000032"
        )!
        let secondEntryID = try EntryID(
            "73000000-0000-4000-8000-000000000033"
        )
        let entries = [entryID, secondEntryID].sorted {
            $0.description < $1.description
        }
        let semantic = String(repeating: "7", count: 64)
        let first = try makeEvent(
            operationID: operationID,
            entryID: entryID,
            semanticCommandDigest: semantic,
            parentEventHashes: [],
            operationEntryIDs: entries,
            title: "Ordinal first",
            body: "Ordinal first body",
            updatedAtMilliseconds: 1_700_000_000_330
        )
        for attempt in 0..<256 {
            let second = try makeEvent(
                operationID: operationID,
                entryID: secondEntryID,
                semanticCommandDigest: semantic,
                parentEventHashes: [],
                operationEntryIDs: entries,
                title: "Ordinal second \(attempt)",
                body: "Ordinal second body \(attempt)",
                updatedAtMilliseconds:
                    1_700_000_000_331 + Int64(attempt)
            )
            guard second.selfHash < first.selfHash else { continue }
            let wire = try makeWireBundle(
                operationID: operationID,
                events: [first, second],
                pageSize: 1
            )
            guard wire.operationEvents.map(\.entryID.description)
                    == [secondEntryID.description, entryID.description] else {
                continue
            }
            return wire
        }
        throw NSError(
            domain: "ReverseEntryOrdinalWire",
            code: 1
        )
    }

    func repackage(
        _ wire: ReadableTextInboundWireBundle,
        pageSize: Int
    ) throws -> ReadableTextInboundWireBundle {
        try makeWireBundle(
            operationID: wire.operationID,
            events: wire.events,
            chunkedEventHashes: Set(wire.events.map(\.selfHash)),
            pageSize: pageSize
        )
    }

    func permanentDeleteCommand(
        revision: ManagedHeadRevision,
        operationID: UUID = UUID(
            uuidString: "73000000-0000-4000-8000-000000000090"
        )!,
        semanticCommandDigest: String = String(repeating: "9", count: 64),
        updatedAtMilliseconds: Int64 = 1_700_000_000_900
    ) -> SQLiteManagedRepositoryCommand {
        SQLiteManagedRepositoryCommand(
            namespaceID: namespaceID,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            changes: [
                .tombstone(
                    entryID: revision.entryID,
                    expectedRevision: revision,
                    deletionSemantic: .permanent,
                    updatedAtMilliseconds: updatedAtMilliseconds
                ),
            ],
            createdAtMilliseconds: updatedAtMilliseconds
        )
    }

    func localMutation(
        for wire: ReadableTextInboundWireClosure
    ) throws -> JournalManagedStoreMutation {
        try localMutation(
            for: ReadableTextInboundWireBundle(
                operationID: wire.event.operationID,
                operationEvents: [wire.event],
                events: [wire.event],
                root: wire.root,
                pages: [wire.page],
                envelopes: [wire.envelope],
                chunks: []
            )
        )
    }

    func localMutation(
        for wire: ReadableTextInboundWireBundle
    ) throws -> JournalManagedStoreMutation {
        let members = try wire.operationEvents.enumerated().map {
            offset, event -> JournalManagedStoreMutation.Member in
            guard case .snapshot(let snapshot) = event.payload else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            return JournalManagedStoreMutation.Member(
                entryID: event.entryID.description,
                eventHash: event.selfHash,
                canonicalEvent: try event.canonicalJSONData(),
                parentHashes: event.parentEventHashes,
                completeHeadSetDigest: headSetDigest(
                    wire.events.filter {
                        $0.entryID == event.entryID
                            && !wire.events.flatMap(\.parentEventHashes)
                                .contains($0.selfHash)
                    }.map(\.selfHash)
                ),
                title: snapshot.title,
                body: snapshot.body,
                createdAtMilliseconds: snapshot.createdAtMilliseconds,
                createdAtProvenance: snapshot.createdAtProvenance,
                updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                isStarred: snapshot.isStarred,
                lifecycleState: snapshot.isTrashed ? 1 : 0,
                conflictState: 0,
                projectionGeneration: Int64(offset + 1),
                exportTargetDigest: String(repeating: "7", count: 64)
            )
        }
        return JournalManagedStoreMutation(
            namespaceID: namespaceID,
            operationID: wire.operationID.uuidString.lowercased(),
            semanticDigest: wire.operationEvents[0].semanticCommandDigest,
            canonicalManifest: wire.root.payload,
            members: members,
            syncChangeID: "fixture-local-\(wire.root.component.logicalDigest)",
            syncLogicalKind: 0,
            syncLogicalDigest: wire.root.component.logicalDigest,
            createdAtMilliseconds: 1_700_000_000_500
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    private func wireMaterial(
        kind: SyncComponentKind,
        payload: Data
    ) throws -> ReadableTextInboundWireMaterial {
        let component = try SyncComponentID(
            kind: kind,
            logicalDigest: JournalManagedTextWireCodec
                .componentLogicalDigest(
                    kind: kind,
                    canonicalPayload: payload
                )
        )
        return ReadableTextInboundWireMaterial(
            component: component,
            opaqueRecordName: "lj1_\(component.logicalDigest)",
            payload: payload,
            namespaceID: namespaceID
        )
    }

    private func makeEvent(
        operationID: UUID,
        entryID: EntryID? = nil,
        semanticCommandDigest: String,
        parentEventHashes: [String],
        operationEntryIDs: [EntryID]? = nil,
        title: String,
        body: String,
        updatedAtMilliseconds: Int64
    ) throws -> JournalManagedEventV1 {
        try JournalManagedEventV1.snapshot(
            journalNamespaceID: namespaceID,
            entryID: entryID ?? self.entryID,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            parentEventHashes: parentEventHashes,
            operationEntryIDs: operationEntryIDs,
            writerEvidence: .managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "b", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(
                        repeating: "c",
                        count: 64
                    ),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: JournalManagedSnapshotV1(
                journalDay: "2026-07-24",
                title: title,
                body: body,
                isStarred: true,
                isTrashed: false,
                createdAtMilliseconds: 1_700_000_000_000,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: updatedAtMilliseconds,
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        )
    }

    private func makeWireBundle(
        operationID: UUID,
        events: [JournalManagedEventV1],
        chunkedEventHashes: Set<String> = [],
        pageSize: Int = 64,
        reverseChunkReferencesForEventHash: String? = nil
    ) throws -> ReadableTextInboundWireBundle {
        let operationEvents = events.filter { $0.operationID == operationID }
        guard let first = operationEvents.first else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        let transportOperationEntryIDs = operationEvents
            .map { $0.entryID.description }.sorted()
        var envelopes: [ReadableTextInboundWireMaterial] = []
        var chunks: [ReadableTextInboundWireMaterial] = []
        var members: [JournalManagedTextOperationMemberV1] = []
        for event in events.sorted(by: { $0.selfHash < $1.selfHash }) {
            let canonical = try event.canonicalJSONData()
            let envelopeValue: JournalManagedTextEventEnvelopeV1
            if chunkedEventHashes.contains(event.selfHash) {
                let midpoint = max(1, canonical.count / 2)
                let pieces = [
                    Data(canonical[..<midpoint]),
                    Data(canonical[midpoint...]),
                ]
                let eventChunks = try pieces.enumerated().map {
                    ordinal, bytes in
                    try wireMaterial(
                        kind: .eventChunk,
                        payload: JournalManagedTextEventChunkV1(
                            journalNamespaceID: namespaceID,
                            operationID: operationID,
                            entryID: event.entryID.description,
                            operationEntryIDs: (
                                event.operationEntryIDs ?? [event.entryID]
                            ).map(\.description),
                            transportOperationEntryIDs:
                                transportOperationEntryIDs,
                            eventHash: event.selfHash,
                            ordinal: ordinal,
                            chunkCount: pieces.count,
                            bytes: bytes
                        ).canonicalJSONData()
                    )
                }
                chunks.append(contentsOf: eventChunks)
                var digests = eventChunks.map(\.component.logicalDigest)
                if reverseChunkReferencesForEventHash == event.selfHash {
                    digests.reverse()
                }
                envelopeValue = try .chunked(
                    journalNamespaceID: namespaceID,
                    operationID: operationID,
                    entryID: event.entryID.description,
                    operationEntryIDs: (
                        event.operationEntryIDs ?? [event.entryID]
                    ).map(\.description),
                    transportOperationEntryIDs:
                        transportOperationEntryIDs,
                    eventHash: event.selfHash,
                    parentEventHashes: event.parentEventHashes,
                    canonicalEventByteCount: canonical.count,
                    canonicalEventDigest: JournalManagedTextWireCodec
                        .eventCanonicalDigest(canonical),
                    chunkLogicalDigests: digests
                )
            } else {
                envelopeValue = try .inline(
                    journalNamespaceID: namespaceID,
                    operationID: operationID,
                    entryID: event.entryID.description,
                    operationEntryIDs: (
                        event.operationEntryIDs ?? [event.entryID]
                    ).map(\.description),
                    transportOperationEntryIDs:
                        transportOperationEntryIDs,
                    eventHash: event.selfHash,
                    parentEventHashes: event.parentEventHashes,
                    canonicalEvent: canonical
                )
            }
            let envelope = try wireMaterial(
                kind: .eventEnvelope,
                payload: envelopeValue.canonicalJSONData()
            )
            envelopes.append(envelope)
            members.append(
                try JournalManagedTextOperationMemberV1(
                    entryID: event.entryID.description,
                    operationEntryIDs: (
                        event.operationEntryIDs ?? [event.entryID]
                    ).map(\.description),
                    transportOperationEntryIDs:
                        transportOperationEntryIDs,
                    eventHash: event.selfHash,
                    envelopeLogicalDigest: envelope.component.logicalDigest,
                    role: event.operationID == operationID
                        ? .operationMember
                        : .requiredAncestor
                )
            )
        }
        let orderedMembers = members.sorted { $0.eventHash < $1.eventHash }
        var pages: [ReadableTextInboundWireMaterial] = []
        var cursor = 0
        while cursor < orderedMembers.count {
            let end = min(cursor + pageSize, orderedMembers.count)
            let page = try JournalManagedTextOperationPageV1(
                journalNamespaceID: namespaceID,
                operationID: operationID,
                semanticCommandDigest: first.semanticCommandDigest,
                ordinal: pages.count,
                transportOperationEntryIDs: transportOperationEntryIDs,
                members: Array(orderedMembers[cursor..<end])
            )
            pages.append(
                try wireMaterial(
                    kind: .operationPage,
                    payload: page.canonicalJSONData()
                )
            )
            cursor = end
        }
        let parentHashes = Set(events.flatMap(\.parentEventHashes))
        let heads = events.map(\.selfHash).filter {
            !parentHashes.contains($0)
        }.sorted()
        _ = try JournalManagedTextClosureV1(
            operationID: operationID,
            events: events,
            headEventHashes: heads
        )
        let rootValue = try JournalManagedTextOperationRootV1(
            journalNamespaceID: namespaceID,
            operationID: operationID,
            semanticCommandDigest: first.semanticCommandDigest,
            operationEntryIDs: transportOperationEntryIDs,
            operationMemberCount: operationEvents.count,
            closureEventCount: events.count,
            requiredEventEnvelopeCount: envelopes.count,
            requiredEventChunkCount: chunks.count,
            pageLogicalDigests: pages.map(\.component.logicalDigest),
            headEventHashes: heads
        )
        return ReadableTextInboundWireBundle(
            operationID: operationID,
            operationEvents: operationEvents.sorted {
                $0.selfHash < $1.selfHash
            },
            events: events.sorted { $0.selfHash < $1.selfHash },
            root: try wireMaterial(
                kind: .operationRoot,
                payload: rootValue.canonicalJSONData()
            ),
            pages: pages,
            envelopes: envelopes,
            chunks: chunks
        )
    }

    private func headSetDigest(_ hashes: [String]) -> String {
        var data = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(Data(hash.utf8))
        }
        var scoped = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

private struct ReadableTextInboundWireClosure {
    let event: JournalManagedEventV1
    let title: String
    let body: String
    let root: ReadableTextInboundWireMaterial
    let page: ReadableTextInboundWireMaterial
    let envelope: ReadableTextInboundWireMaterial

    var all: [ReadableTextInboundWireMaterial] {
        [root, page, envelope]
    }
}

private struct ReadableTextInboundWireBundle {
    let operationID: UUID
    let operationEvents: [JournalManagedEventV1]
    let events: [JournalManagedEventV1]
    let root: ReadableTextInboundWireMaterial
    let pages: [ReadableTextInboundWireMaterial]
    let envelopes: [ReadableTextInboundWireMaterial]
    let chunks: [ReadableTextInboundWireMaterial]

    var all: [ReadableTextInboundWireMaterial] {
        [root] + pages + envelopes + chunks
    }
}

private struct ReadableTextInboundParentChildPair {
    let parentOperationEvent: JournalManagedEventV1
    let childOperationEvent: JournalManagedEventV1
    let parent: ReadableTextInboundWireBundle
    let child: ReadableTextInboundWireBundle
}

private struct ReadableTextInboundSiblingSet {
    let parentEvent: JournalManagedEventV1
    let firstChildEvent: JournalManagedEventV1
    let secondChildEvent: JournalManagedEventV1
    let parent: ReadableTextInboundWireBundle
    let firstChild: ReadableTextInboundWireBundle
    let secondChild: ReadableTextInboundWireBundle
}

private func uniqueReadableTextMaterials(
    _ materials: [ReadableTextInboundWireMaterial]
) -> [ReadableTextInboundWireMaterial] {
    var seen = Set<SyncComponentID>()
    return materials.filter { seen.insert($0.component).inserted }
}

private struct ReadableTextInboundWireMaterial {
    let component: SyncComponentID
    let opaqueRecordName: String
    let payload: Data
    let namespaceID: String

    func inbound(
        generation: Int64
    ) -> JournalManagedReadableTextInboundComponent {
        JournalManagedReadableTextInboundComponent(
            namespaceID: namespaceID,
            component: component,
            opaqueRecordName: opaqueRecordName,
            canonicalPayload: payload,
            receiveGeneration: generation,
            receivedAtMilliseconds: 100 + generation
        )
    }
}

private final class ReadableTextInboundRawDatabase {
    private var database: OpaquePointer?

    init(url: URL, readOnly: Bool = true) throws {
        guard sqlite3_open_v2(
            url.path,
            &database,
            readOnly
                ? SQLITE_OPEN_READONLY
                : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX),
            nil
        ) == SQLITE_OK, database != nil else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: 1
            )
        }
    }

    func integer(_ sql: String) throws -> Int {
        guard let database else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: 2
            )
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            sql,
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        let statement = try rowStatement(sql)
        defer { sqlite3_finalize(statement) }
        guard let value = sqlite3_column_text(statement, 0) else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: 4
            )
        }
        return String(cString: value)
    }

    func data(_ sql: String) throws -> Data {
        let statement = try rowStatement(sql)
        defer { sqlite3_finalize(statement) }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0,
              let value = sqlite3_column_blob(statement, 0) else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: 5
            )
        }
        return Data(bytes: value, count: count)
    }

    func textRows(_ sql: String) throws -> [String] {
        guard let database else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: 2
            )
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            sql,
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
        defer { sqlite3_finalize(statement) }
        var rows: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW,
                  let value = sqlite3_column_text(statement, 0) else {
                throw NSError(
                    domain: "ReadableTextInboundRawDatabase",
                    code: Int(sqlite3_extended_errcode(database))
                )
            }
            rows.append(String(cString: value))
        }
    }

    private func rowStatement(_ sql: String) throws -> OpaquePointer {
        guard let database else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: 2
            )
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            sql,
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            sqlite3_finalize(statement)
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
        return statement
    }

    func execute(_ sql: String) throws {
        guard let database else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: 3
            )
        }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(
            database,
            sql,
            nil,
            nil,
            &errorMessage
        )
        if let errorMessage {
            sqlite3_free(errorMessage)
        }
        guard result == SQLITE_OK else {
            throw NSError(
                domain: "ReadableTextInboundRawDatabase",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
    }

    func close() {
        if let database {
            sqlite3_close(database)
            self.database = nil
        }
    }

    deinit {
        close()
    }
}
