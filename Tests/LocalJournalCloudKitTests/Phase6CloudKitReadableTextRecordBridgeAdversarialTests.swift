import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit

final class Phase6CloudKitReadableTextRecordBridgeAdversarialTests: XCTestCase {
    private let addressingKey = Data(repeating: 0x5a, count: 32)

    func testEverySmallRecordArrivalPermutationDecodesButEveryIncompleteSetDoesNot() throws {
        let event = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000001"),
            title: "Permutation title",
            body: "Permutation body"
        )
        let closure = try makeClosure(event)
        let bridge = try makeBridge(inline: 8_192, chunk: 256)
        let materials = try bridge.makeRecordMaterials(for: closure)
        XCTAssertEqual(materials.count, 3)

        for permutation in permutations(materials) {
            XCTAssertEqual(
                try bridge.decodeRecordMaterials(permutation),
                closure
            )
        }
        for missingIndex in materials.indices {
            var incomplete = materials
            incomplete.remove(at: missingIndex)
            XCTAssertThrowsError(
                try bridge.decodeRecordMaterials(incomplete),
                "Removing record \(missingIndex) must not expose text"
            )
        }
    }

    func testEveryChunkMayArriveOutOfOrderButMissingAndDuplicateChunksFailClosed() throws {
        let event = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000002"),
            title: "Chunk title",
            body: String(repeating: "chunk-body-", count: 180)
        )
        let closure = try makeClosure(event)
        let bridge = try makeBridge(inline: 32, chunk: 160)
        let materials = try bridge.makeRecordMaterials(for: closure)
        let chunkMaterials = materials.filter {
            $0.component.kind == .eventChunk
        }
        XCTAssertGreaterThan(chunkMaterials.count, 2)

        let nonChunks = materials.filter { $0.component.kind != .eventChunk }
        let everyChunkOutOfOrder = Array(chunkMaterials.reversed()) + nonChunks
        XCTAssertEqual(
            try bridge.decodeRecordMaterials(everyChunkOutOfOrder),
            closure
        )

        var missing = materials
        missing.removeAll {
            $0.component == chunkMaterials[chunkMaterials.count / 2].component
        }
        XCTAssertThrowsError(try bridge.decodeRecordMaterials(missing)) { error in
            XCTAssertEqual(
                error as? CloudKitReadableTextRecordBridgeError,
                .missingRequiredComponent
            )
        }

        var duplicate = materials
        duplicate.append(chunkMaterials[0])
        XCTAssertThrowsError(try bridge.decodeRecordMaterials(duplicate)) { error in
            XCTAssertEqual(
                error as? CloudKitReadableTextRecordBridgeError,
                .duplicateComponent
            )
        }
    }

    func testTamperedPayloadAndCanonicalEventFailBeforeReadableTextExists() throws {
        let event = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000003"),
            title: "Original title",
            body: "Original body"
        )
        let closure = try makeClosure(event)
        let bridge = try makeBridge(inline: 8_192, chunk: 256)
        let materials = try bridge.makeRecordMaterials(for: closure)

        var payloadTamper = materials
        let original = payloadTamper[0]
        var appendedPayload = original.payload
        appendedPayload.append(0x20)
        payloadTamper[0] = try CloudKitRecordMaterial(
            component: original.component,
            opaqueRecordName: original.opaqueRecordName,
            payload: appendedPayload
        )
        XCTAssertThrowsError(
            try bridge.decodeRecordMaterials(payloadTamper)
        ) { error in
            XCTAssertEqual(
                error as? CloudKitReadableTextRecordBridgeError,
                .componentDigestMismatch
            )
        }

        let canonicalEvent = try event.canonicalJSONData()
        let changedEvent = try mutateObject(canonicalEvent) { object in
            var payload = object["payload"] as! [String: Any]
            var snapshot = payload["snapshot"] as! [String: Any]
            snapshot["body"] = "Tampered readable body"
            payload["snapshot"] = snapshot
            object["payload"] = payload
        }
        let rewired = try makeSingleInlineMaterials(
            closure: closure,
            canonicalEvent: changedEvent
        )
        XCTAssertThrowsError(
            try bridge.decodeRecordMaterials(rewired)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedEventError,
                .selfHashMismatch
            )
        }
    }

    func testUnknownRequiredWireAndManagedEventSchemasFailClosed() throws {
        let event = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000004"),
            title: "Schema title",
            body: "Schema body"
        )
        let closure = try makeClosure(event)
        let bridge = try makeBridge(inline: 8_192, chunk: 256)
        var unknownWire = try bridge.makeRecordMaterials(for: closure)
        let rootIndex = try XCTUnwrap(
            unknownWire.firstIndex { $0.component.kind == .operationRoot }
        )
        let changedRoot = try mutateObject(unknownWire[rootIndex].payload) {
            $0["schemaVersion"] = 3
        }
        unknownWire[rootIndex] = try makeMaterial(
            kind: .operationRoot,
            payload: changedRoot
        )
        XCTAssertThrowsError(
            try bridge.decodeRecordMaterials(unknownWire)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedTextWireError,
                .unsupportedSchemaVersion(3)
            )
        }

        let changedEvent = try mutateObject(event.canonicalJSONData()) {
            $0["schemaVersion"] = 2
        }
        let unknownEvent = try makeSingleInlineMaterials(
            closure: closure,
            canonicalEvent: changedEvent
        )
        XCTAssertThrowsError(
            try bridge.decodeRecordMaterials(unknownEvent)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedEventError,
                .unsupportedSchema
            )
        }
    }

    func testSourceClosureRejectsMissingParentsWrongHeadsAndUnrelatedEvents() throws {
        let parent = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000005"),
            title: "Parent",
            body: "Parent"
        )
        let child = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000006"),
            parentEventHashes: [parent.selfHash],
            title: "Child",
            body: "Child"
        )
        XCTAssertThrowsError(
            try JournalManagedTextClosureV1(
                operationID: child.operationID,
                events: [child],
                headEventHashes: [child.selfHash]
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedTextWireError,
                .incompleteParentClosure
            )
        }
        XCTAssertThrowsError(
            try JournalManagedTextClosureV1(
                operationID: child.operationID,
                events: [parent, child],
                headEventHashes: [parent.selfHash]
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedTextWireError,
                .headClosureMismatch
            )
        }

        let unrelated = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000007"),
            entryID: try EntryID("72000000-0000-4000-8000-000000000099"),
            title: "Unrelated",
            body: "Unrelated"
        )
        XCTAssertThrowsError(
            try JournalManagedTextClosureV1(
                operationID: child.operationID,
                events: [parent, child, unrelated],
                headEventHashes: [child.selfHash, unrelated.selfHash]
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedTextWireError,
                .invalidOperationClosure
            )
        }
    }

    func testDecodeRejectsNonCanonicalChunkBoundariesAndChunkingBelowInlineThreshold() throws {
        let event = try makeEvent(
            operationID: uuid("72000000-0000-4000-8000-000000000008"),
            title: "Canonical chunk title",
            body: String(repeating: "canonical-chunk-body-", count: 80)
        )
        let closure = try makeClosure(event)
        let chunkBridge = try makeBridge(inline: 32, chunk: 256)
        let smallerChunks = try makeSingleChunkedMaterials(
            closure: closure,
            chunkByteCount: 128
        )
        XCTAssertThrowsError(
            try chunkBridge.decodeRecordMaterials(smallerChunks)
        ) { error in
            XCTAssertEqual(
                error as? CloudKitReadableTextRecordBridgeError,
                .componentBindingMismatch
            )
        }

        let inlineBridge = try makeBridge(inline: 8_192, chunk: 256)
        let unnecessarilyChunked = try makeSingleChunkedMaterials(
            closure: closure,
            chunkByteCount: 256
        )
        XCTAssertThrowsError(
            try inlineBridge.decodeRecordMaterials(unnecessarilyChunked)
        ) { error in
            XCTAssertEqual(
                error as? CloudKitReadableTextRecordBridgeError,
                .componentBindingMismatch
            )
        }
    }

    private func makeClosure(
        _ event: JournalManagedEventV1
    ) throws -> JournalManagedTextClosureV1 {
        try JournalManagedTextClosureV1(
            operationID: event.operationID,
            events: [event],
            headEventHashes: [event.selfHash]
        )
    }

    private func makeBridge(
        inline: Int,
        chunk: Int
    ) throws -> CloudKitReadableTextRecordBridge {
        try CloudKitReadableTextRecordBridge(
            addressingKey: addressingKey,
            maximumRecordPayloadByteCount: 16_384,
            maximumOperationPageMemberCount: 4,
            maximumOperationPageCount: 8,
            maximumInlineEventByteCount: inline,
            maximumEventChunkByteCount: chunk,
            maximumEventChunkCount: 64
        )
    }

    private func makeEvent(
        operationID: UUID,
        entryID: EntryID? = nil,
        parentEventHashes: [String] = [],
        operationEntryIDs: [EntryID]? = nil,
        title: String,
        body: String
    ) throws -> JournalManagedEventV1 {
        try JournalManagedEventV1.snapshot(
            journalNamespaceID: String(repeating: "a", count: 64),
            entryID: entryID
                ?? EntryID("72000000-0000-4000-8000-000000000010"),
            operationID: operationID,
            semanticCommandDigest: String(repeating: "d", count: 64),
            parentEventHashes: parentEventHashes,
            operationEntryIDs: operationEntryIDs,
            writerEvidence: .managedWriter(
                JournalManagedWriterV1(
                    managedLineageID: String(repeating: "b", count: 64),
                    managedLineageGeneration: 1,
                    installationIdentityDigest: String(repeating: "c", count: 64),
                    appBuild: 76,
                    managedProtocolVersion: 1
                )
            ),
            snapshot: JournalManagedSnapshotV1(
                journalDay: "2026-07-24",
                title: title,
                body: body,
                isStarred: false,
                isTrashed: false,
                createdAtMilliseconds: 1_700_000_000_000,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: 1_700_000_001_000,
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        )
    }

    private func makeSingleInlineMaterials(
        closure: JournalManagedTextClosureV1,
        canonicalEvent: Data
    ) throws -> [CloudKitRecordMaterial] {
        let event = closure.events[0]
        let envelope = try JournalManagedTextEventEnvelopeV1.inline(
            journalNamespaceID: closure.journalNamespaceID,
            operationID: closure.operationID,
            entryID: event.entryID.description,
            operationEntryIDs: (
                event.operationEntryIDs ?? [event.entryID]
            ).map(\.description),
            transportOperationEntryIDs: [event.entryID.description],
            eventHash: event.selfHash,
            parentEventHashes: event.parentEventHashes,
            canonicalEvent: canonicalEvent
        )
        let envelopeMaterial = try makeMaterial(
            kind: .eventEnvelope,
            payload: envelope.canonicalJSONData()
        )
        return try makeSingleEventMaterials(
            closure: closure,
            envelopeMaterial: envelopeMaterial,
            chunkMaterials: []
        )
    }

    private func makeSingleChunkedMaterials(
        closure: JournalManagedTextClosureV1,
        chunkByteCount: Int
    ) throws -> [CloudKitRecordMaterial] {
        let event = closure.events[0]
        let canonical = try event.canonicalJSONData()
        let rawChunks = stride(
            from: 0,
            to: canonical.count,
            by: chunkByteCount
        ).map { offset in
            Data(canonical[offset..<min(offset + chunkByteCount, canonical.count)])
        }
        let chunks = try rawChunks.enumerated().map { ordinal, bytes in
            try makeMaterial(
                kind: .eventChunk,
                payload: JournalManagedTextEventChunkV1(
                    journalNamespaceID: closure.journalNamespaceID,
                    operationID: closure.operationID,
                    entryID: event.entryID.description,
                    operationEntryIDs: (
                        event.operationEntryIDs ?? [event.entryID]
                    ).map(\.description),
                    transportOperationEntryIDs: [event.entryID.description],
                    eventHash: event.selfHash,
                    ordinal: ordinal,
                    chunkCount: rawChunks.count,
                    bytes: bytes
                ).canonicalJSONData()
            )
        }
        let envelope = try JournalManagedTextEventEnvelopeV1.chunked(
            journalNamespaceID: closure.journalNamespaceID,
            operationID: closure.operationID,
            entryID: event.entryID.description,
            operationEntryIDs: (
                event.operationEntryIDs ?? [event.entryID]
            ).map(\.description),
            transportOperationEntryIDs: [event.entryID.description],
            eventHash: event.selfHash,
            parentEventHashes: event.parentEventHashes,
            canonicalEventByteCount: canonical.count,
            canonicalEventDigest: JournalManagedTextWireCodec
                .eventCanonicalDigest(canonical),
            chunkLogicalDigests: chunks.map { $0.component.logicalDigest }
        )
        let envelopeMaterial = try makeMaterial(
            kind: .eventEnvelope,
            payload: envelope.canonicalJSONData()
        )
        return try makeSingleEventMaterials(
            closure: closure,
            envelopeMaterial: envelopeMaterial,
            chunkMaterials: chunks
        )
    }

    private func makeSingleEventMaterials(
        closure: JournalManagedTextClosureV1,
        envelopeMaterial: CloudKitRecordMaterial,
        chunkMaterials: [CloudKitRecordMaterial]
    ) throws -> [CloudKitRecordMaterial] {
        let event = closure.events[0]
        let member = try JournalManagedTextOperationMemberV1(
            entryID: event.entryID.description,
            operationEntryIDs: (
                event.operationEntryIDs ?? [event.entryID]
            ).map(\.description),
            transportOperationEntryIDs: [event.entryID.description],
            eventHash: event.selfHash,
            envelopeLogicalDigest: envelopeMaterial.component.logicalDigest,
            role: .operationMember
        )
        let page = try JournalManagedTextOperationPageV1(
            journalNamespaceID: closure.journalNamespaceID,
            operationID: closure.operationID,
            semanticCommandDigest: closure.semanticCommandDigest,
            ordinal: 0,
            transportOperationEntryIDs: [event.entryID.description],
            members: [member]
        )
        let pageMaterial = try makeMaterial(
            kind: .operationPage,
            payload: page.canonicalJSONData()
        )
        let root = try JournalManagedTextOperationRootV1(
            journalNamespaceID: closure.journalNamespaceID,
            operationID: closure.operationID,
            semanticCommandDigest: closure.semanticCommandDigest,
            operationEntryIDs: [event.entryID.description],
            operationMemberCount: 1,
            closureEventCount: 1,
            requiredEventEnvelopeCount: 1,
            requiredEventChunkCount: chunkMaterials.count,
            pageLogicalDigests: [pageMaterial.component.logicalDigest],
            headEventHashes: closure.headEventHashes
        )
        let rootMaterial = try makeMaterial(
            kind: .operationRoot,
            payload: root.canonicalJSONData()
        )
        return [rootMaterial, pageMaterial, envelopeMaterial] + chunkMaterials
    }

    private func makeMaterial(
        kind: SyncComponentKind,
        payload: Data
    ) throws -> CloudKitRecordMaterial {
        let component = try SyncComponentID(
            kind: kind,
            logicalDigest: JournalManagedTextWireCodec
                .componentLogicalDigest(
                    kind: kind,
                    canonicalPayload: payload
                )
        )
        let nameCodec = try CloudKitRecordNameCodec(
            addressingKey: addressingKey
        )
        return try CloudKitRecordMaterial(
            component: component,
            opaqueRecordName: nameCodec.recordName(for: component),
            payload: payload
        )
    }

    private func mutateObject(
        _ data: Data,
        mutation: (inout [String: Any]) -> Void
    ) throws -> Data {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        mutation(&object)
        return try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    private func permutations<T>(_ values: [T]) -> [[T]] {
        guard values.count > 1 else { return [values] }
        return values.indices.flatMap { index -> [[T]] in
            var remainder = values
            let selected = remainder.remove(at: index)
            return permutations(remainder).map { [selected] + $0 }
        }
    }

    private func uuid(_ value: String) -> UUID {
        UUID(uuidString: value)!
    }
}
