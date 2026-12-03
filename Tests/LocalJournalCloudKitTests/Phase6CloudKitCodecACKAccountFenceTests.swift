import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit

final class Phase6CloudKitCodecACKAccountFenceTests: XCTestCase {
    func testRecordNameIsStableForSameKeyKindAndLogicalDigest() throws {
        let component = try makeComponent(kind: .eventEnvelope, digestByte: "a")
        let first = try CloudKitRecordNameCodec(addressingKey: key(0x11))
            .recordName(for: component)
        let second = try CloudKitRecordNameCodec(addressingKey: key(0x11))
            .recordName(for: component)

        XCTAssertEqual(first, second)
    }

    func testRecordNameUsesRecordKindDomainSeparation() throws {
        let codec = try CloudKitRecordNameCodec(addressingKey: key(0x22))
        let digest = String(repeating: "b", count: 64)
        let envelope = try SyncComponentID(
            kind: .eventEnvelope,
            logicalDigest: digest
        )
        let chunk = try SyncComponentID(
            kind: .eventChunk,
            logicalDigest: digest
        )

        XCTAssertNotEqual(
            try codec.recordName(for: envelope),
            try codec.recordName(for: chunk)
        )
    }

    func testRecordNameUsesNamespaceAddressingKeySeparation() throws {
        let component = try makeComponent(kind: .operationRoot, digestByte: "c")

        XCTAssertNotEqual(
            try CloudKitRecordNameCodec(addressingKey: key(0x33))
                .recordName(for: component),
            try CloudKitRecordNameCodec(addressingKey: key(0x44))
                .recordName(for: component)
        )
    }

    func testRecordNameIsOpaqueBoundedAndDoesNotExposeLogicalDigest() throws {
        let component = try makeComponent(kind: .purgeRoot, digestByte: "d")
        let recordName = try CloudKitRecordNameCodec(addressingKey: key(0x55))
            .recordName(for: component)

        XCTAssertFalse(recordName.lowercased().contains(component.logicalDigest))
        XCTAssertLessThanOrEqual(recordName.utf8.count, 255)
        XCTAssertFalse(recordName.isEmpty)
        XCTAssertTrue(recordName.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        })
    }

    func testRecordNameCodecRejectsNon256BitAddressingKey() throws {
        XCTAssertThrowsError(
            try CloudKitRecordNameCodec(addressingKey: Data(repeating: 0x66, count: 31))
        )
    }

    func testExactSavedRecordAndCurrentAccountSessionProduceACKResult() throws {
        let fixture = try makeCallbackFixture()
        let gate = CloudKitRecordCallbackGate(currentSession: fixture.session)

        let decision = gate.result(
            for: fixture.change,
            savedRecordName: fixture.change.binding.opaqueRecordName,
            callbackSession: fixture.session,
            outcome: .success
        )

        guard case .accepted(let result) = decision else {
            return XCTFail("Exact current-session callback must be accepted: \(decision)")
        }
        XCTAssertEqual(result.binding, fixture.change.binding)
        XCTAssertEqual(result.callbackAccountGeneration, fixture.session.generation)
        XCTAssertEqual(result.attempt, fixture.change.attempt)
        XCTAssertEqual(result.leaseToken, fixture.change.leaseToken)
        XCTAssertEqual(result.outcome, .success)
    }

    func testWrongSavedRecordNameCannotBecomeACKEvenWhenComponentMatches() throws {
        let fixture = try makeCallbackFixture()
        let decision = CloudKitRecordCallbackGate(currentSession: fixture.session).result(
            for: fixture.change,
            savedRecordName: "record-different",
            callbackSession: fixture.session,
            outcome: .success
        )

        guard case .rejectedRecordName(let recordName) = decision else {
            return XCTFail("Misbound callback must fail closed: \(decision)")
        }
        XCTAssertEqual(recordName, "record-different")
    }

    func testStaleGenerationCannotBecomeACKOrRetryResult() throws {
        let fixture = try makeCallbackFixture()
        let staleSession = try CloudKitAccountSessionFence(
            accountScopeDigest: fixture.session.accountScopeDigest,
            generation: SyncAccountGeneration(fixture.session.generation.rawValue + 1)
        )

        for outcome: RemoteRecordOutcome in [
            .success,
            .failure(.networkUnavailable),
        ] {
            let decision = CloudKitRecordCallbackGate(
                currentSession: fixture.session
            ).result(
                for: fixture.change,
                savedRecordName: fixture.change.binding.opaqueRecordName,
                callbackSession: staleSession,
                outcome: outcome
            )

            guard case .rejectedStaleGeneration(let recordName) = decision else {
                return XCTFail("Stale generation must fail closed: \(decision)")
            }
            XCTAssertEqual(recordName, fixture.change.binding.opaqueRecordName)
        }
    }

    func testDifferentAccountScopeCannotBecomeACKAtSameGeneration() throws {
        let fixture = try makeCallbackFixture()
        let differentAccount = try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: "f", count: 64),
            generation: fixture.session.generation
        )

        let decision = CloudKitRecordCallbackGate(currentSession: fixture.session).result(
            for: fixture.change,
            savedRecordName: fixture.change.binding.opaqueRecordName,
            callbackSession: differentAccount,
            outcome: .success
        )

        guard case .rejectedAccountScope(let recordName) = decision else {
            return XCTFail("Cross-account callback must fail closed: \(decision)")
        }
        XCTAssertEqual(recordName, fixture.change.binding.opaqueRecordName)
    }

    private func makeComponent(
        kind: SyncComponentKind,
        digestByte: String
    ) throws -> SyncComponentID {
        try SyncComponentID(
            kind: kind,
            logicalDigest: String(repeating: digestByte, count: 64)
        )
    }

    private func makeCallbackFixture() throws -> CallbackFixture {
        let generation = try SyncAccountGeneration(7)
        let session = try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: "e", count: 64),
            generation: generation
        )
        let component = try makeComponent(kind: .eventEnvelope, digestByte: "a")
        let binding = try SyncRecordBinding(
            component: component,
            opaqueRecordName: "record-current",
            accountGeneration: generation
        )
        let envelope = try SyncOperationEnvelope(
            operationID: UUID(uuidString: "60000000-0000-4000-8000-000000000001")!,
            namespaceDigest: String(repeating: "c", count: 64),
            semanticDigest: String(repeating: "b", count: 64),
            accountGeneration: generation,
            requiredComponents: [component]
        )
        var outbox = JournalSyncOutbox()
        try outbox.enqueue(envelope: envelope, bindings: [binding])
        let change = try XCTUnwrap(
            outbox.prepareBatch(
                currentTick: 1,
                accountGeneration: generation,
                limit: 1
            ).first
        )
        return CallbackFixture(session: session, change: change)
    }

    private func key(_ byte: UInt8) -> Data {
        Data(repeating: byte, count: 32)
    }
}

private struct CallbackFixture {
    let session: CloudKitAccountSessionFence
    let change: PendingRemoteChange
}
