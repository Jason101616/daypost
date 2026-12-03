import Foundation

/// One transport-verified text component presented to the durable Core
/// inbox. The opaque record name is retained only as replay identity; it
/// grants no remote or repository authority.
public struct JournalManagedReadableTextInboundComponent: Equatable, Sendable {
    public let namespaceID: String
    public let component: SyncComponentID
    public let opaqueRecordName: String
    public let canonicalPayload: Data
    public let receiveGeneration: Int64
    public let receivedAtMilliseconds: Int64

    public init(
        namespaceID: String,
        component: SyncComponentID,
        opaqueRecordName: String,
        canonicalPayload: Data,
        receiveGeneration: Int64,
        receivedAtMilliseconds: Int64
    ) {
        self.namespaceID = namespaceID
        self.component = component
        self.opaqueRecordName = opaqueRecordName
        self.canonicalPayload = canonicalPayload
        self.receiveGeneration = receiveGeneration
        self.receivedAtMilliseconds = receivedAtMilliseconds
    }
}

public enum JournalManagedReadableTextInboundOutcome: Equatable, Sendable {
    /// Durable components and the covering engine state advanced, but no
    /// complete validated text closure was available.
    case staged
    /// At least one complete closure became canonical readable state in the
    /// same transaction as inbox disposition and covering engine state.
    case materialized
    /// Every byte, disposition, canonical row, and engine state was already
    /// committed exactly.
    case alreadyCommitted
}

public struct JournalManagedReadableTextInboundCounts: Equatable, Sendable {
    public let stagedComponentCount: Int
    public let materializedComponentCount: Int
    public let engineStateCount: Int

    public init(
        stagedComponentCount: Int,
        materializedComponentCount: Int,
        engineStateCount: Int
    ) {
        self.stagedComponentCount = stagedComponentCount
        self.materializedComponentCount = materializedComponentCount
        self.engineStateCount = engineStateCount
    }

    public static let zero = Self(
        stagedComponentCount: 0,
        materializedComponentCount: 0,
        engineStateCount: 0
    )
}

public enum JournalManagedReadableTextInboundTransactionPoint: String,
    CaseIterable, Equatable, Sendable {
    case afterInbox
    case afterAssembly
    case afterOperation
    case afterEventsAndParents
    case afterHeadsAndConflicts
    case afterProjection
    case afterInboxDisposition
    case afterEngineState
    case beforeCommit
}

public enum JournalManagedReadableTextInboundError: Error, Equatable, Sendable {
    case scopeMismatch
    case componentDigestMismatch
    case invalidComponent
    case invalidClosure
    case storeConflict
    case injectedFailure(JournalManagedReadableTextInboundTransactionPoint)
}

struct JournalManagedReadableTextStagedComponent: Equatable, Sendable {
    let component: SyncComponentID
    let opaqueRecordName: String
    let canonicalPayload: Data
    let receiveGeneration: Int64
    let receivedAtMilliseconds: Int64
    let disposition: Int
}

struct JournalManagedReadableTextMaterializedClosure: Sendable {
    let rootComponent: SyncComponentID
    let canonicalRoot: Data
    let operationID: UUID
    let semanticCommandDigest: String
    let events: [JournalManagedEventV1]
    let operationMemberEventHashes: [String]
    let headEventHashes: [String]
    let componentIDs: Set<SyncComponentID>
    let observedAtMilliseconds: Int64
}

enum JournalManagedReadableTextInboundAssembler {
    static func assemble(
        root row: JournalManagedReadableTextStagedComponent,
        namespaceID: String,
        components: [SyncComponentID: JournalManagedReadableTextStagedComponent]
    ) throws -> JournalManagedReadableTextMaterializedClosure? {
        guard row.component.kind == .operationRoot,
              row.disposition == 0 || row.disposition == 1 else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        let root: JournalManagedTextOperationRootV1
        do {
            root = try JournalManagedTextOperationRootV1
                .decodeCanonicalJSONData(row.canonicalPayload)
        } catch {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        guard root.journalNamespaceID == namespaceID else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }

        var used = Set([row.component])
        var pageRows: [JournalManagedReadableTextStagedComponent] = []
        pageRows.reserveCapacity(root.pageLogicalDigests.count)
        for digest in root.pageLogicalDigests {
            let id: SyncComponentID
            do {
                id = try SyncComponentID(
                    kind: .operationPage,
                    logicalDigest: digest
                )
            } catch {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            guard let pageRow = components[id] else { return nil }
            pageRows.append(pageRow)
            used.insert(id)
        }

        var members: [JournalManagedTextOperationMemberV1] = []
        for (ordinal, pageRow) in pageRows.enumerated() {
            let page: JournalManagedTextOperationPageV1
            do {
                page = try JournalManagedTextOperationPageV1
                    .decodeCanonicalJSONData(pageRow.canonicalPayload)
            } catch {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            guard page.journalNamespaceID == namespaceID,
                  page.operationID == root.operationID,
                  page.semanticCommandDigest == root.semanticCommandDigest,
                  page.transportOperationEntryIDs
                    == root.operationEntryIDs,
                  page.ordinal == ordinal else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            members.append(contentsOf: page.members)
        }
        let operationMembers = members.filter {
            $0.role == .operationMember
        }
        guard members.count == root.closureEventCount,
              Set(members.map(\.eventHash)).count == members.count,
              Set(members.map(\.envelopeLogicalDigest)).count
                == members.count,
              members.allSatisfy({
                  $0.transportOperationEntryIDs == root.operationEntryIDs
              }),
              operationMembers.count == root.operationMemberCount,
              root.requiredEventEnvelopeCount == members.count else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }

        var events: [JournalManagedEventV1] = []
        events.reserveCapacity(members.count)
        var requiredChunkCount = 0
        for member in members {
            let envelopeID: SyncComponentID
            do {
                envelopeID = try SyncComponentID(
                    kind: .eventEnvelope,
                    logicalDigest: member.envelopeLogicalDigest
                )
            } catch {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            guard let envelopeRow = components[envelopeID] else { return nil }
            used.insert(envelopeID)
            let envelope: JournalManagedTextEventEnvelopeV1
            do {
                envelope = try JournalManagedTextEventEnvelopeV1
                    .decodeCanonicalJSONData(envelopeRow.canonicalPayload)
            } catch {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            guard envelope.journalNamespaceID == namespaceID,
                  envelope.operationID == root.operationID,
                  envelope.entryID == member.entryID,
                  envelope.operationEntryIDs == member.operationEntryIDs,
                  envelope.transportOperationEntryIDs
                    == root.operationEntryIDs,
                  envelope.eventHash == member.eventHash else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }

            let canonicalEvent: Data
            if let inline = envelope.inlineCanonicalEvent {
                canonicalEvent = inline
            } else {
                guard let chunkDigests = envelope.chunkLogicalDigests else {
                    throw JournalManagedReadableTextInboundError.invalidClosure
                }
                requiredChunkCount += chunkDigests.count
                var assembled = Data()
                for (ordinal, digest) in chunkDigests.enumerated() {
                    let chunkID: SyncComponentID
                    do {
                        chunkID = try SyncComponentID(
                            kind: .eventChunk,
                            logicalDigest: digest
                        )
                    } catch {
                        throw JournalManagedReadableTextInboundError.invalidClosure
                    }
                    guard let chunkRow = components[chunkID] else { return nil }
                    used.insert(chunkID)
                    let chunk: JournalManagedTextEventChunkV1
                    do {
                        chunk = try JournalManagedTextEventChunkV1
                            .decodeCanonicalJSONData(chunkRow.canonicalPayload)
                    } catch {
                        throw JournalManagedReadableTextInboundError.invalidClosure
                    }
                    guard chunk.journalNamespaceID == namespaceID,
                          chunk.operationID == envelope.operationID,
                          chunk.entryID == envelope.entryID,
                          chunk.operationEntryIDs
                            == envelope.operationEntryIDs,
                          chunk.transportOperationEntryIDs
                            == root.operationEntryIDs,
                          chunk.eventHash == envelope.eventHash,
                          chunk.ordinal == ordinal,
                          chunk.chunkCount == chunkDigests.count else {
                        throw JournalManagedReadableTextInboundError
                            .invalidClosure
                    }
                    assembled.append(chunk.bytes)
                }
                canonicalEvent = assembled
            }
            guard canonicalEvent.count == envelope.canonicalEventByteCount,
                  JournalManagedTextWireCodec.eventCanonicalDigest(
                    canonicalEvent
                  ) == envelope.canonicalEventDigest else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            let event: JournalManagedEventV1
            do {
                event = try JournalManagedEventV1
                    .decodeCanonicalJSONData(canonicalEvent)
            } catch {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            guard event.selfHash == envelope.eventHash,
                  event.entryID.description == member.entryID,
                  (event.operationEntryIDs ?? [event.entryID])
                    .map(\.description).sorted()
                    == member.operationEntryIDs,
                  event.parentEventHashes == envelope.parentEventHashes,
                  event.journalNamespaceID == namespaceID else {
                throw JournalManagedReadableTextInboundError.invalidClosure
            }
            switch member.role {
            case .operationMember:
                guard envelope.operationID == root.operationID,
                      event.operationID == root.operationID,
                      event.semanticCommandDigest
                        == root.semanticCommandDigest else {
                    throw JournalManagedReadableTextInboundError.invalidClosure
                }
            case .requiredAncestor:
                guard event.operationID != root.operationID else {
                    throw JournalManagedReadableTextInboundError.invalidClosure
                }
            }
            events.append(event)
        }
        guard requiredChunkCount == root.requiredEventChunkCount else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }

        let closure: JournalManagedTextClosureV1
        do {
            closure = try JournalManagedTextClosureV1(
                operationID: root.operationID,
                events: events,
                headEventHashes: root.headEventHashes
            )
        } catch {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        guard closure.journalNamespaceID == namespaceID,
              closure.semanticCommandDigest == root.semanticCommandDigest,
              closure.operationMemberEventHashes
                == operationMembers.map(\.eventHash).sorted(),
              root.operationEntryIDs
                == operationMembers.map(\.entryID).sorted(),
              closure.headEventHashes == root.headEventHashes else {
            throw JournalManagedReadableTextInboundError.invalidClosure
        }
        let observed = used.compactMap { components[$0]?.receivedAtMilliseconds }
            .max() ?? row.receivedAtMilliseconds
        return JournalManagedReadableTextMaterializedClosure(
            rootComponent: row.component,
            canonicalRoot: row.canonicalPayload,
            operationID: root.operationID,
            semanticCommandDigest: root.semanticCommandDigest,
            events: closure.events,
            operationMemberEventHashes: closure.operationMemberEventHashes,
            headEventHashes: closure.headEventHashes,
            componentIDs: used,
            observedAtMilliseconds: observed
        )
    }
}
