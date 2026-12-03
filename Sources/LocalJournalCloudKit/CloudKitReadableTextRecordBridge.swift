import CloudKit
import Foundation
import LocalJournalCore

public enum CloudKitReadableTextRecordBridgeError: Error, Equatable, Sendable {
    case invalidConfiguration
    case recordPayloadTooLarge
    case recordNameMismatch
    case componentDigestMismatch
    case duplicateComponent
    case unsupportedComponentKind(SyncComponentKind)
    case recordQuarantined
    case missingOperationRoot
    case multipleOperationRoots
    case missingRequiredComponent
    case unexpectedComponent
    case componentBindingMismatch
    case componentCountExceeded
    case eventPayloadMismatch
    case mediaNotSupported
}

/// Pure, non-authorizing translation between a complete text-only managed
/// closure and content-addressed CloudKit records. This type constructs no
/// container/database, performs no service operation, and applies no data to a
/// repository. Durable staging and atomic projection remain a separate gate.
public struct CloudKitReadableTextRecordBridge: Sendable {
    private let maximumRecordPayloadByteCount: Int
    private let maximumOperationPageMemberCount: Int
    private let maximumOperationPageCount: Int
    private let maximumInlineEventByteCount: Int
    private let maximumEventChunkByteCount: Int
    private let maximumEventChunkCount: Int
    private let recordCodec: CloudKitRecordCodec
    private let recordNameCodec: CloudKitRecordNameCodec

    public init(
        addressingKey: Data,
        maximumRecordPayloadByteCount: Int,
        maximumOperationPageMemberCount: Int,
        maximumOperationPageCount: Int,
        maximumInlineEventByteCount: Int,
        maximumEventChunkByteCount: Int,
        maximumEventChunkCount: Int
    ) throws {
        guard maximumRecordPayloadByteCount > 0,
              maximumOperationPageMemberCount > 0,
              maximumOperationPageCount > 0,
              maximumInlineEventByteCount >= 0,
              maximumEventChunkByteCount > 0,
              maximumEventChunkCount > 0 else {
            throw CloudKitReadableTextRecordBridgeError.invalidConfiguration
        }
        self.maximumRecordPayloadByteCount = maximumRecordPayloadByteCount
        self.maximumOperationPageMemberCount =
            maximumOperationPageMemberCount
        self.maximumOperationPageCount = maximumOperationPageCount
        self.maximumInlineEventByteCount = maximumInlineEventByteCount
        self.maximumEventChunkByteCount = maximumEventChunkByteCount
        self.maximumEventChunkCount = maximumEventChunkCount
        self.recordCodec = CloudKitRecordCodec(
            maximumPayloadByteCount: maximumRecordPayloadByteCount
        )
        self.recordNameCodec = try CloudKitRecordNameCodec(
            addressingKey: addressingKey
        )
    }

    public func makeRecords(
        for closure: JournalManagedTextClosureV1
    ) throws -> [CKRecord] {
        try makeRecordMaterials(for: closure).map(recordCodec.encode)
    }

    public func makeRecordMaterials(
        for closure: JournalManagedTextClosureV1
    ) throws -> [CloudKitRecordMaterial] {
        let operationMembers = Set(closure.operationMemberEventHashes)
        let transportOperationEntryIDs = closure.events.filter {
            operationMembers.contains($0.selfHash)
        }.map { $0.entryID.description }.sorted()
        var envelopes: [(eventHash: String, material: CloudKitRecordMaterial)] = []
        var chunks: [(
            eventHash: String,
            ordinal: Int,
            material: CloudKitRecordMaterial
        )] = []

        for event in closure.events {
            let canonicalEvent = try event.canonicalJSONData()
            let envelope: JournalManagedTextEventEnvelopeV1
            if canonicalEvent.count <= maximumInlineEventByteCount {
                envelope = try .inline(
                    journalNamespaceID: closure.journalNamespaceID,
                    operationID: closure.operationID,
                    entryID: event.entryID.description,
                    operationEntryIDs: wireOperationEntryIDs(event),
                    transportOperationEntryIDs: transportOperationEntryIDs,
                    eventHash: event.selfHash,
                    parentEventHashes: event.parentEventHashes,
                    canonicalEvent: canonicalEvent
                )
            } else {
                let rawChunks = try splitEvent(canonicalEvent)
                var chunkDigests: [String] = []
                for (ordinal, bytes) in rawChunks.enumerated() {
                    let chunk = try JournalManagedTextEventChunkV1(
                        journalNamespaceID: closure.journalNamespaceID,
                        operationID: closure.operationID,
                        entryID: event.entryID.description,
                        operationEntryIDs: wireOperationEntryIDs(event),
                        transportOperationEntryIDs:
                            transportOperationEntryIDs,
                        eventHash: event.selfHash,
                        ordinal: ordinal,
                        chunkCount: rawChunks.count,
                        bytes: bytes
                    )
                    let material = try makeMaterial(
                        kind: .eventChunk,
                        payload: chunk.canonicalJSONData()
                    )
                    chunkDigests.append(material.component.logicalDigest)
                    chunks.append((event.selfHash, ordinal, material))
                }
                envelope = try .chunked(
                    journalNamespaceID: closure.journalNamespaceID,
                    operationID: closure.operationID,
                    entryID: event.entryID.description,
                    operationEntryIDs: wireOperationEntryIDs(event),
                    transportOperationEntryIDs: transportOperationEntryIDs,
                    eventHash: event.selfHash,
                    parentEventHashes: event.parentEventHashes,
                    canonicalEventByteCount: canonicalEvent.count,
                    canonicalEventDigest: JournalManagedTextWireCodec
                        .eventCanonicalDigest(canonicalEvent),
                    chunkLogicalDigests: chunkDigests
                )
            }
            let envelopeMaterial = try makeMaterial(
                kind: .eventEnvelope,
                payload: envelope.canonicalJSONData()
            )
            envelopes.append((event.selfHash, envelopeMaterial))
        }

        let envelopeByEventHash = Dictionary(
            uniqueKeysWithValues: envelopes.map {
                ($0.eventHash, $0.material)
            }
        )
        let members = try closure.events.map { event in
            guard let envelope = envelopeByEventHash[event.selfHash] else {
                throw CloudKitReadableTextRecordBridgeError
                    .missingRequiredComponent
            }
            return try JournalManagedTextOperationMemberV1(
                entryID: event.entryID.description,
                operationEntryIDs: wireOperationEntryIDs(event),
                transportOperationEntryIDs: transportOperationEntryIDs,
                eventHash: event.selfHash,
                envelopeLogicalDigest: envelope.component.logicalDigest,
                role: operationMembers.contains(event.selfHash)
                    ? .operationMember
                    : .requiredAncestor
            )
        }.sorted { $0.eventHash < $1.eventHash }

        let pages = try makePages(members, closure: closure)
        let root = try JournalManagedTextOperationRootV1(
            journalNamespaceID: closure.journalNamespaceID,
            operationID: closure.operationID,
            semanticCommandDigest: closure.semanticCommandDigest,
            operationEntryIDs: transportOperationEntryIDs,
            operationMemberCount: closure.operationMemberEventHashes.count,
            closureEventCount: closure.events.count,
            requiredEventEnvelopeCount: envelopes.count,
            requiredEventChunkCount: chunks.count,
            pageLogicalDigests: pages.map {
                $0.material.component.logicalDigest
            },
            headEventHashes: closure.headEventHashes
        )
        let rootMaterial = try makeMaterial(
            kind: .operationRoot,
            payload: root.canonicalJSONData()
        )

        let orderedEnvelopes = envelopes.sorted {
            $0.eventHash < $1.eventHash
        }.map(\.material)
        let orderedChunks = chunks.sorted {
            if $0.eventHash != $1.eventHash {
                return $0.eventHash < $1.eventHash
            }
            return $0.ordinal < $1.ordinal
        }.map(\.material)
        let result = [rootMaterial]
            + pages.sorted { $0.ordinal < $1.ordinal }.map(\.material)
            + orderedEnvelopes
            + orderedChunks
        guard Set(result.map(\.component)).count == result.count,
              Set(result.map(\.opaqueRecordName)).count == result.count else {
            throw CloudKitReadableTextRecordBridgeError.duplicateComponent
        }
        return result
    }

    public func decodeRecords(
        _ records: [CKRecord]
    ) throws -> JournalManagedTextClosureV1 {
        let materials = try records.map { record -> CloudKitRecordMaterial in
            switch try recordCodec.decode(record) {
            case .decoded(let material):
                return material
            case .quarantined:
                throw CloudKitReadableTextRecordBridgeError.recordQuarantined
            }
        }
        return try decodeRecordMaterials(materials)
    }

    public func decodeRecordMaterials(
        _ materials: [CloudKitRecordMaterial]
    ) throws -> JournalManagedTextClosureV1 {
        var roots: [(
            material: CloudKitRecordMaterial,
            value: JournalManagedTextOperationRootV1
        )] = []
        var pages: [String: JournalManagedTextOperationPageV1] = [:]
        var envelopes: [String: JournalManagedTextEventEnvelopeV1] = [:]
        var chunks: [String: JournalManagedTextEventChunkV1] = [:]
        var recordNames = Set<String>()

        for material in materials {
            guard material.payload.count <= maximumRecordPayloadByteCount else {
                throw CloudKitReadableTextRecordBridgeError
                    .recordPayloadTooLarge
            }
            switch material.component.kind {
            case .mediaManifest, .mediaBlob:
                throw CloudKitReadableTextRecordBridgeError.mediaNotSupported
            case .operationRoot, .operationPage, .eventEnvelope, .eventChunk:
                break
            default:
                throw CloudKitReadableTextRecordBridgeError
                    .unsupportedComponentKind(material.component.kind)
            }
            guard try recordNameCodec.recordName(
                for: material.component
            ) == material.opaqueRecordName else {
                throw CloudKitReadableTextRecordBridgeError.recordNameMismatch
            }
            let expectedDigest = JournalManagedTextWireCodec
                .componentLogicalDigest(
                    kind: material.component.kind,
                    canonicalPayload: material.payload
                )
            guard expectedDigest == material.component.logicalDigest else {
                throw CloudKitReadableTextRecordBridgeError
                    .componentDigestMismatch
            }
            guard recordNames.insert(material.opaqueRecordName).inserted else {
                throw CloudKitReadableTextRecordBridgeError.duplicateComponent
            }

            let digest = material.component.logicalDigest
            switch material.component.kind {
            case .operationRoot:
                roots.append((
                    material,
                    try JournalManagedTextOperationRootV1
                        .decodeCanonicalJSONData(material.payload)
                ))
            case .operationPage:
                guard pages[digest] == nil else {
                    throw CloudKitReadableTextRecordBridgeError
                        .duplicateComponent
                }
                pages[digest] = try JournalManagedTextOperationPageV1
                    .decodeCanonicalJSONData(material.payload)
            case .eventEnvelope:
                guard envelopes[digest] == nil else {
                    throw CloudKitReadableTextRecordBridgeError
                        .duplicateComponent
                }
                envelopes[digest] = try JournalManagedTextEventEnvelopeV1
                    .decodeCanonicalJSONData(material.payload)
            case .eventChunk:
                guard chunks[digest] == nil else {
                    throw CloudKitReadableTextRecordBridgeError
                        .duplicateComponent
                }
                chunks[digest] = try JournalManagedTextEventChunkV1
                    .decodeCanonicalJSONData(material.payload)
            default:
                preconditionFailure("Component kind was fenced above")
            }
        }

        guard !roots.isEmpty else {
            throw CloudKitReadableTextRecordBridgeError.missingOperationRoot
        }
        guard roots.count == 1 else {
            throw CloudKitReadableTextRecordBridgeError.multipleOperationRoots
        }
        let root = roots[0].value
        guard root.pageLogicalDigests.count <= maximumOperationPageCount else {
            throw CloudKitReadableTextRecordBridgeError.componentCountExceeded
        }

        let requiredPageDigests = Set(root.pageLogicalDigests)
        guard requiredPageDigests.isSubset(of: Set(pages.keys)) else {
            throw CloudKitReadableTextRecordBridgeError
                .missingRequiredComponent
        }
        guard Set(pages.keys) == requiredPageDigests else {
            throw CloudKitReadableTextRecordBridgeError.unexpectedComponent
        }
        var members: [JournalManagedTextOperationMemberV1] = []
        for (ordinal, digest) in root.pageLogicalDigests.enumerated() {
            guard let page = pages[digest],
                  page.ordinal == ordinal,
                  page.journalNamespaceID == root.journalNamespaceID,
                  page.operationID == root.operationID,
                  page.semanticCommandDigest == root.semanticCommandDigest,
                  page.transportOperationEntryIDs
                    == root.operationEntryIDs,
                  page.members.count <= maximumOperationPageMemberCount else {
                throw CloudKitReadableTextRecordBridgeError
                    .componentBindingMismatch
            }
            members.append(contentsOf: page.members)
        }
        guard members.count == root.closureEventCount,
              members.filter({ $0.role == .operationMember }).count
                == root.operationMemberCount,
              Set(members.map(\.eventHash)).count == members.count,
              Set(members.map(\.envelopeLogicalDigest)).count
                == members.count else {
            throw CloudKitReadableTextRecordBridgeError
                .componentCountExceeded
        }

        let requiredEnvelopeDigests = Set(
            members.map(\.envelopeLogicalDigest)
        )
        guard requiredEnvelopeDigests.isSubset(of: Set(envelopes.keys)) else {
            throw CloudKitReadableTextRecordBridgeError
                .missingRequiredComponent
        }
        guard Set(envelopes.keys) == requiredEnvelopeDigests,
              envelopes.count == root.requiredEventEnvelopeCount else {
            throw CloudKitReadableTextRecordBridgeError.unexpectedComponent
        }
        let requiredChunkDigests = Set(envelopes.values.flatMap {
            $0.chunkLogicalDigests ?? []
        })
        guard requiredChunkDigests.isSubset(of: Set(chunks.keys)) else {
            throw CloudKitReadableTextRecordBridgeError
                .missingRequiredComponent
        }
        guard Set(chunks.keys) == requiredChunkDigests,
              chunks.count == root.requiredEventChunkCount else {
            throw CloudKitReadableTextRecordBridgeError.unexpectedComponent
        }

        var decodedEvents: [JournalManagedEventV1] = []
        decodedEvents.reserveCapacity(members.count)
        for member in members {
            guard let envelope = envelopes[member.envelopeLogicalDigest],
                  envelope.journalNamespaceID == root.journalNamespaceID,
                  envelope.operationID == root.operationID,
                  envelope.entryID == member.entryID,
                  envelope.operationEntryIDs == member.operationEntryIDs,
                  member.transportOperationEntryIDs
                    == root.operationEntryIDs,
                  envelope.transportOperationEntryIDs
                    == root.operationEntryIDs,
                  envelope.eventHash == member.eventHash else {
                throw CloudKitReadableTextRecordBridgeError
                    .componentBindingMismatch
            }
            let canonicalEvent: Data
            if let inline = envelope.inlineCanonicalEvent {
                guard inline.count <= maximumInlineEventByteCount else {
                    throw CloudKitReadableTextRecordBridgeError
                        .componentBindingMismatch
                }
                canonicalEvent = inline
            } else {
                guard let chunkDigests = envelope.chunkLogicalDigests,
                      chunkDigests.count <= maximumEventChunkCount else {
                    throw CloudKitReadableTextRecordBridgeError
                        .componentCountExceeded
                }
                guard envelope.canonicalEventByteCount
                        > maximumInlineEventByteCount else {
                    throw CloudKitReadableTextRecordBridgeError
                        .componentBindingMismatch
                }
                var assembled = Data()
                for (ordinal, digest) in chunkDigests.enumerated() {
                    guard let chunk = chunks[digest],
                          chunk.journalNamespaceID
                            == root.journalNamespaceID,
                          chunk.operationID == root.operationID,
                          chunk.entryID == member.entryID,
                          chunk.operationEntryIDs
                            == member.operationEntryIDs,
                          chunk.transportOperationEntryIDs
                            == root.operationEntryIDs,
                          chunk.eventHash == member.eventHash,
                          chunk.ordinal == ordinal,
                          chunk.chunkCount == chunkDigests.count,
                          !chunk.bytes.isEmpty,
                          ordinal == chunkDigests.count - 1
                            || chunk.bytes.count
                                == maximumEventChunkByteCount,
                          chunk.bytes.count <= maximumEventChunkByteCount else {
                        throw CloudKitReadableTextRecordBridgeError
                            .componentBindingMismatch
                    }
                    assembled.append(chunk.bytes)
                }
                canonicalEvent = assembled
            }
            guard canonicalEvent.count == envelope.canonicalEventByteCount,
                  JournalManagedTextWireCodec.eventCanonicalDigest(
                    canonicalEvent
                  ) == envelope.canonicalEventDigest else {
                throw CloudKitReadableTextRecordBridgeError
                    .eventPayloadMismatch
            }
            let event = try JournalManagedEventV1.decodeCanonicalJSONData(
                canonicalEvent
            )
            guard event.selfHash == member.eventHash,
                  event.entryID.description == member.entryID,
                  wireOperationEntryIDs(event)
                    == member.operationEntryIDs,
                  event.journalNamespaceID == root.journalNamespaceID,
                  event.parentEventHashes == envelope.parentEventHashes else {
                throw CloudKitReadableTextRecordBridgeError
                    .eventPayloadMismatch
            }
            switch member.role {
            case .operationMember:
                guard event.operationID == root.operationID,
                      event.semanticCommandDigest
                        == root.semanticCommandDigest else {
                    throw CloudKitReadableTextRecordBridgeError
                        .componentBindingMismatch
                }
            case .requiredAncestor:
                guard event.operationID != root.operationID else {
                    throw CloudKitReadableTextRecordBridgeError
                        .componentBindingMismatch
                }
            }
            guard case .snapshot(let snapshot) = event.payload else {
                throw CloudKitReadableTextRecordBridgeError.mediaNotSupported
            }
            guard snapshot.portableMediaReferences.isEmpty,
                  snapshot.pinnedPortableMediaIDs.isEmpty,
                  snapshot.hiddenPortableMediaIDs.isEmpty else {
                throw CloudKitReadableTextRecordBridgeError.mediaNotSupported
            }
            decodedEvents.append(event)
        }

        let closure = try JournalManagedTextClosureV1(
            operationID: root.operationID,
            events: decodedEvents,
            headEventHashes: root.headEventHashes
        )
        guard closure.operationMemberEventHashes == members.filter({
            $0.role == .operationMember
        }).map(\.eventHash).sorted(),
        root.operationEntryIDs == members.filter({
            $0.role == .operationMember
        }).map(\.entryID).sorted() else {
            throw CloudKitReadableTextRecordBridgeError
                .componentBindingMismatch
        }
        return closure
    }

    private func splitEvent(_ event: Data) throws -> [Data] {
        let count = max(
            1,
            (event.count + maximumEventChunkByteCount - 1)
                / maximumEventChunkByteCount
        )
        guard count <= maximumEventChunkCount else {
            throw CloudKitReadableTextRecordBridgeError.componentCountExceeded
        }
        return stride(
            from: 0,
            to: event.count,
            by: maximumEventChunkByteCount
        ).map { offset in
            let end = min(
                offset + maximumEventChunkByteCount,
                event.count
            )
            return Data(event[offset..<end])
        }
    }

    private func makePages(
        _ members: [JournalManagedTextOperationMemberV1],
        closure: JournalManagedTextClosureV1
    ) throws -> [(
        ordinal: Int,
        material: CloudKitRecordMaterial
    )] {
        var grouped: [[JournalManagedTextOperationMemberV1]] = []
        var current: [JournalManagedTextOperationMemberV1] = []
        for member in members {
            var candidate = current
            candidate.append(member)
            let candidatePage = try JournalManagedTextOperationPageV1(
                journalNamespaceID: closure.journalNamespaceID,
                operationID: closure.operationID,
                semanticCommandDigest: closure.semanticCommandDigest,
                ordinal: grouped.count,
                transportOperationEntryIDs: members.first?
                    .transportOperationEntryIDs ?? [],
                members: candidate
            )
            let candidateBytes = try candidatePage.canonicalJSONData()
            if candidate.count <= maximumOperationPageMemberCount,
               candidateBytes.count <= maximumRecordPayloadByteCount {
                current = candidate
                continue
            }
            guard !current.isEmpty else {
                throw CloudKitReadableTextRecordBridgeError
                    .recordPayloadTooLarge
            }
            grouped.append(current)
            current = [member]
            let single = try JournalManagedTextOperationPageV1(
                journalNamespaceID: closure.journalNamespaceID,
                operationID: closure.operationID,
                semanticCommandDigest: closure.semanticCommandDigest,
                ordinal: grouped.count,
                transportOperationEntryIDs: member
                    .transportOperationEntryIDs,
                members: current
            )
            guard try single.canonicalJSONData().count
                    <= maximumRecordPayloadByteCount else {
                throw CloudKitReadableTextRecordBridgeError
                    .recordPayloadTooLarge
            }
        }
        if !current.isEmpty { grouped.append(current) }
        guard !grouped.isEmpty,
              grouped.count <= maximumOperationPageCount else {
            throw CloudKitReadableTextRecordBridgeError.componentCountExceeded
        }
        return try grouped.enumerated().map { ordinal, pageMembers in
            let page = try JournalManagedTextOperationPageV1(
                journalNamespaceID: closure.journalNamespaceID,
                operationID: closure.operationID,
                semanticCommandDigest: closure.semanticCommandDigest,
                ordinal: ordinal,
                transportOperationEntryIDs: pageMembers.first?
                    .transportOperationEntryIDs ?? [],
                members: pageMembers
            )
            return (
                ordinal,
                try makeMaterial(
                    kind: .operationPage,
                    payload: page.canonicalJSONData()
                )
            )
        }
    }

    private func makeMaterial(
        kind: SyncComponentKind,
        payload: Data
    ) throws -> CloudKitRecordMaterial {
        guard payload.count <= maximumRecordPayloadByteCount else {
            throw CloudKitReadableTextRecordBridgeError
                .recordPayloadTooLarge
        }
        let component = try SyncComponentID(
            kind: kind,
            logicalDigest: JournalManagedTextWireCodec
                .componentLogicalDigest(
                    kind: kind,
                    canonicalPayload: payload
                )
        )
        return try CloudKitRecordMaterial(
            component: component,
            opaqueRecordName: recordNameCodec.recordName(for: component),
            payload: payload
        )
    }

    private func wireOperationEntryIDs(
        _ event: JournalManagedEventV1
    ) -> [String] {
        (event.operationEntryIDs ?? [event.entryID])
            .map(\.description).sorted()
    }
}
