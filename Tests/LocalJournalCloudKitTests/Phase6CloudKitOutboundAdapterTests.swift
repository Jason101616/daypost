import CloudKit
import Foundation
import LocalJournalCloudKit
import LocalJournalCore
import XCTest

final class Phase6CloudKitOutboundAdapterTests: XCTestCase {
    func testNamespacePublishAuthorizationRunsBeforeRecordEncoding() throws {
        let fixture = try makeFixture(componentCount: 1)
        let adapter = makeAdapter(
            session: fixture.session,
            bindingState: .bindingPrepared(fixture.session),
            fixedNamespaceAcknowledged: false,
            confirmedAddressingKey: nil,
            maximumPayloadByteCount: 1
        )
        let oversized = try material(
            for: fixture.changes[0],
            payload: Data(repeating: 0x61, count: 2)
        )

        let decision = try adapter.prepare(
            change: fixture.changes[0],
            material: oversized
        )
        guard case .blocked(let reason) = decision else {
            return XCTFail("Unverified namespace must block before codec bounds")
        }
        XCTAssertEqual(reason, .namespacePublishBlocked(.bindingNotVerified))
    }

    func testExactPendingChangeAndMaterialProduceExactRecordBindingAndType() throws {
        let fixture = try makeFixture(componentCount: 1)
        let adapter = makeAuthorizedAdapter(session: fixture.session)
        let material = try material(for: fixture.changes[0])

        let prepared = try unwrapPrepared(
            adapter.prepare(change: fixture.changes[0], material: material)
        )

        XCTAssertEqual(prepared.change, fixture.changes[0])
        XCTAssertEqual(prepared.material, material)
        XCTAssertEqual(
            prepared.record.recordID.recordName,
            fixture.changes[0].binding.opaqueRecordName
        )
        XCTAssertEqual(
            prepared.record.recordType,
            try CloudKitRecordCodec.recordType(
                for: fixture.changes[0].binding.component.kind
            )
        )
        XCTAssertEqual(
            prepared.record.recordID.zoneID.zoneName,
            CloudKitNamespaceBootstrapPolicy.managedZoneName
        )
    }

    func testMaterialComponentMustMatchPendingBindingExactly() throws {
        let fixture = try makeFixture(componentCount: 1)
        let differentComponent = try SyncComponentID(
            kind: fixture.changes[0].binding.component.kind,
            logicalDigest: String(repeating: "f", count: 64)
        )
        let mismatched = try CloudKitRecordMaterial(
            component: differentComponent,
            opaqueRecordName: fixture.changes[0].binding.opaqueRecordName,
            payload: Data("payload".utf8)
        )

        let decision = try makeAuthorizedAdapter(
            session: fixture.session
        ).prepare(change: fixture.changes[0], material: mismatched)
        guard case .blocked(let reason) = decision else {
            return XCTFail("Component mismatch must not encode")
        }
        XCTAssertEqual(reason, .componentBindingMismatch)
    }

    func testMaterialRecordNameMustMatchPendingBindingExactly() throws {
        let fixture = try makeFixture(componentCount: 1)
        let mismatched = try CloudKitRecordMaterial(
            component: fixture.changes[0].binding.component,
            opaqueRecordName: "lj1_wrong_record",
            payload: Data("payload".utf8)
        )

        let decision = try makeAuthorizedAdapter(
            session: fixture.session
        ).prepare(change: fixture.changes[0], material: mismatched)
        guard case .blocked(let reason) = decision else {
            return XCTFail("Record-name mismatch must not encode")
        }
        XCTAssertEqual(reason, .opaqueRecordNameMismatch)
    }

    func testExactServerSuccessPassesAccountAndAttemptGate() throws {
        let fixture = try makeFixture(componentCount: 1)
        let adapter = makeAuthorizedAdapter(session: fixture.session)
        let prepared = try unwrapPrepared(
            adapter.prepare(
                change: fixture.changes[0],
                material: material(for: fixture.changes[0])
            )
        )

        let decision = adapter.callback(
            prepared: prepared,
            currentChange: fixture.changes[0],
            callbackSession: fixture.session,
            serviceResult: .saved(prepared.record)
        )
        let result = try unwrapAccepted(decision)
        XCTAssertEqual(result.binding, fixture.changes[0].binding)
        XCTAssertEqual(result.attempt, fixture.changes[0].attempt)
        XCTAssertEqual(result.leaseToken, fixture.changes[0].leaseToken)
        XCTAssertEqual(result.callbackAccountGeneration, fixture.session.generation)
        XCTAssertEqual(result.outcome, .success)
    }

    func testCKErrorBecomesTypedFailureOnlyAfterExactGate() throws {
        let fixture = try makeFixture(componentCount: 1)
        let adapter = makeAuthorizedAdapter(session: fixture.session)
        let prepared = try unwrapPrepared(
            adapter.prepare(
                change: fixture.changes[0],
                material: material(for: fixture.changes[0])
            )
        )

        let result = try unwrapAccepted(
            adapter.callback(
                prepared: prepared,
                currentChange: fixture.changes[0],
                callbackSession: fixture.session,
                serviceResult: .failed(ckError(.networkUnavailable))
            )
        )
        XCTAssertEqual(result.outcome, .failure(.networkUnavailable))
        XCTAssertEqual(result.attempt, fixture.changes[0].attempt)
        XCTAssertEqual(result.leaseToken, fixture.changes[0].leaseToken)
    }

    func testSavedRecordIDAndTypeMustMatchPreparedRecord() throws {
        let fixture = try makeFixture(componentCount: 1)
        let adapter = makeAuthorizedAdapter(session: fixture.session)
        let prepared = try unwrapPrepared(
            adapter.prepare(
                change: fixture.changes[0],
                material: material(for: fixture.changes[0])
            )
        )
        let wrongID = CKRecord.ID(
            recordName: "lj1_wrong_server_record",
            zoneID: prepared.record.recordID.zoneID
        )
        let wrongRecord = CKRecord(
            recordType: prepared.record.recordType,
            recordID: wrongID
        )
        XCTAssertEqual(
            adapter.callback(
                prepared: prepared,
                currentChange: fixture.changes[0],
                callbackSession: fixture.session,
                serviceResult: .saved(wrongRecord)
            ),
            .rejectedRecordName(wrongID.recordName)
        )

        let wrongType = CKRecord(
            recordType: "LJOperationV1",
            recordID: prepared.record.recordID
        )
        XCTAssertEqual(
            adapter.callback(
                prepared: prepared,
                currentChange: fixture.changes[0],
                callbackSession: fixture.session,
                serviceResult: .saved(wrongType)
            ),
            .rejectedRecordType("LJOperationV1")
        )
    }

    func testSupersededAttemptIsRejectedBeforeResultCreation() throws {
        var fixture = try makeFixture(componentCount: 1)
        let adapter = makeAuthorizedAdapter(session: fixture.session)
        let stalePrepared = try unwrapPrepared(
            adapter.prepare(
                change: fixture.changes[0],
                material: material(for: fixture.changes[0])
            )
        )
        fixture.changes = fixture.outbox.prepareBatch(
            currentTick: 2,
            accountGeneration: fixture.session.generation,
            limit: 1
        )
        let current = try XCTUnwrap(fixture.changes.first)

        XCTAssertEqual(
            adapter.callback(
                prepared: stalePrepared,
                currentChange: current,
                callbackSession: fixture.session,
                serviceResult: .saved(stalePrepared.record)
            ),
            .rejectedStaleAttempt(
                stalePrepared.change.binding.opaqueRecordName
            )
        )
    }

    func testStaleOrDifferentAccountSessionCannotCreateResult() throws {
        let fixture = try makeFixture(componentCount: 1)
        let adapter = makeAuthorizedAdapter(session: fixture.session)
        let prepared = try unwrapPrepared(
            adapter.prepare(
                change: fixture.changes[0],
                material: material(for: fixture.changes[0])
            )
        )
        let stale = try CloudKitAccountSessionFence(
            accountScopeDigest: fixture.session.accountScopeDigest,
            generation: SyncAccountGeneration(fixture.session.generation.rawValue + 1)
        )
        let different = try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: "f", count: 64),
            generation: fixture.session.generation
        )

        XCTAssertEqual(
            adapter.callback(
                prepared: prepared,
                currentChange: fixture.changes[0],
                callbackSession: stale,
                serviceResult: .saved(prepared.record)
            ),
            .rejectedStaleGeneration(prepared.record.recordID.recordName)
        )
        XCTAssertEqual(
            adapter.callback(
                prepared: prepared,
                currentChange: fixture.changes[0],
                callbackSession: different,
                serviceResult: .saved(prepared.record)
            ),
            .rejectedAccountScope(prepared.record.recordID.recordName)
        )
    }

    func testPartialPerRecordResultsCannotAcknowledgeWholeOperationEarly() throws {
        var fixture = try makeFixture(componentCount: 2)
        let adapter = makeAuthorizedAdapter(session: fixture.session)
        let prepared = try fixture.changes.map { change in
            try unwrapPrepared(
                adapter.prepare(
                    change: change,
                    material: material(for: change)
                )
            )
        }
        let decisions = [
            adapter.callback(
                prepared: prepared[0],
                currentChange: fixture.changes[0],
                callbackSession: fixture.session,
                serviceResult: .saved(prepared[0].record)
            ),
            adapter.callback(
                prepared: prepared[1],
                currentChange: fixture.changes[1],
                callbackSession: fixture.session,
                serviceResult: .failed(ckError(.networkUnavailable))
            ),
        ]
        let results = try decisions.map { try unwrapAccepted($0) }

        _ = fixture.outbox.apply(
            results: results,
            currentTick: 1,
            accountGeneration: fixture.session.generation
        )
        XCTAssertEqual(
            fixture.outbox.acknowledgedComponents(operationID: fixture.operationID),
            [fixture.changes[0].binding.component]
        )
        XCTAssertEqual(
            fixture.outbox.status(operationID: fixture.operationID),
            .retryScheduled
        )
    }

    private func makeAuthorizedAdapter(
        session: CloudKitAccountSessionFence
    ) -> CloudKitOutboundRecordAdapter {
        makeAdapter(
            session: session,
            bindingState: .boundVerified(session),
            fixedNamespaceAcknowledged: true,
            confirmedAddressingKey: Data(repeating: 0x77, count: 32),
            maximumPayloadByteCount: 1_024
        )
    }

    private func makeAdapter(
        session: CloudKitAccountSessionFence,
        bindingState: CloudKitNamespaceBindingState,
        fixedNamespaceAcknowledged: Bool,
        confirmedAddressingKey: Data?,
        maximumPayloadByteCount: Int
    ) -> CloudKitOutboundRecordAdapter {
        CloudKitOutboundRecordAdapter(
            codec: CloudKitRecordCodec(
                maximumPayloadByteCount: maximumPayloadByteCount
            ),
            currentSession: session,
            namespaceBindingState: bindingState,
            fixedNamespaceAcknowledged: fixedNamespaceAcknowledged,
            confirmedAddressingKey: confirmedAddressingKey
        )
    }

    private func material(
        for change: PendingRemoteChange,
        payload: Data = Data("outbound-payload".utf8)
    ) throws -> CloudKitRecordMaterial {
        try CloudKitRecordMaterial(
            component: change.binding.component,
            opaqueRecordName: change.binding.opaqueRecordName,
            payload: payload
        )
    }

    private func unwrapPrepared(
        _ decision: CloudKitOutboundPreparationDecision,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> CloudKitOutboundPreparedRecord {
        guard case .prepared(let prepared) = decision else {
            XCTFail("Expected prepared outbound record", file: file, line: line)
            throw TestFailure.unexpectedDecision
        }
        return prepared
    }

    private func unwrapAccepted(
        _ decision: CloudKitOutboundCallbackDecision,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> RemoteRecordResult {
        guard case .accepted(let result) = decision else {
            XCTFail("Expected accepted callback", file: file, line: line)
            throw TestFailure.unexpectedDecision
        }
        return result
    }

    private func ckError(_ code: CKError.Code) -> CKError {
        CKError(
            _nsError: NSError(
                domain: CKErrorDomain,
                code: code.rawValue
            )
        )
    }

    private func makeFixture(componentCount: Int) throws -> OutboundFixture {
        let session = try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: "a", count: 64),
            generation: SyncAccountGeneration(7)
        )
        let operationID = UUID(
            uuidString: "60000000-0000-4000-8000-000000000101"
        )!
        let kinds: [SyncComponentKind] = [.namespace, .eventEnvelope]
        let components = try (0..<componentCount).map { index in
            try SyncComponentID(
                kind: kinds[index],
                logicalDigest: String(
                    repeating: String(format: "%x", index + 1),
                    count: 64
                )
            )
        }
        let envelope = try SyncOperationEnvelope(
            operationID: operationID,
            namespaceDigest: String(repeating: "a", count: 64),
            semanticDigest: String(repeating: "b", count: 64),
            accountGeneration: session.generation,
            requiredComponents: components
        )
        let bindings = try components.enumerated().map { index, component in
            try SyncRecordBinding(
                component: component,
                opaqueRecordName: "lj1_outbound_\(index)",
                accountGeneration: session.generation
            )
        }
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: envelope, bindings: bindings)
        let changes = outbox.prepareBatch(
            currentTick: 0,
            accountGeneration: session.generation,
            limit: componentCount
        )
        return OutboundFixture(
            session: session,
            operationID: operationID,
            outbox: outbox,
            changes: changes
        )
    }
}

private struct OutboundFixture {
    let session: CloudKitAccountSessionFence
    let operationID: UUID
    var outbox: JournalSyncOutbox
    var changes: [PendingRemoteChange]
}

private enum TestFailure: Error {
    case unexpectedDecision
}
