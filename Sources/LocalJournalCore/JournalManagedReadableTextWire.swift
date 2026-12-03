import CryptoKit
import Foundation

public enum JournalManagedTextWireError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case invalidCanonicalEncoding
    case invalidDigest(String)
    case invalidCount(String)
    case invalidOperationClosure
    case incompleteParentClosure
    case headClosureMismatch
    case mediaNotSupported
    case unsupportedPayload
}

/// A transport-neutral, text-only closure rooted at one complete managed
/// operation. It is a pure value and grants no repository or sync authority.
public struct JournalManagedTextClosureV1: Equatable, Sendable {
    public let operationID: UUID
    public let journalNamespaceID: String
    public let semanticCommandDigest: String
    public let events: [JournalManagedEventV1]
    public let operationMemberEventHashes: [String]
    public let headEventHashes: [String]

    public init(
        operationID: UUID,
        events: [JournalManagedEventV1],
        headEventHashes: [String]
    ) throws {
        let orderedEvents = events.sorted { $0.selfHash < $1.selfHash }
        guard !orderedEvents.isEmpty,
              Set(orderedEvents.map(\.selfHash)).count == orderedEvents.count else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }
        for event in orderedEvents {
            try event.validate()
            guard case .snapshot(let snapshot) = event.payload else {
                throw JournalManagedTextWireError.unsupportedPayload
            }
            guard snapshot.portableMediaReferences.isEmpty,
                  snapshot.pinnedPortableMediaIDs.isEmpty,
                  snapshot.hiddenPortableMediaIDs.isEmpty else {
                throw JournalManagedTextWireError.mediaNotSupported
            }
        }

        let operationEvents = orderedEvents.filter {
            $0.operationID == operationID
        }
        guard let firstOperationEvent = operationEvents.first else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }
        let namespaceID = firstOperationEvent.journalNamespaceID
        let semanticDigest = firstOperationEvent.semanticCommandDigest
        guard orderedEvents.allSatisfy({
            $0.journalNamespaceID == namespaceID
        }), operationEvents.allSatisfy({
            $0.semanticCommandDigest == semanticDigest
        }) else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }

        let memberEntryIDs = operationEvents.map(\.entryID).sorted {
            $0.description < $1.description
        }
        guard Set(memberEntryIDs).count == memberEntryIDs.count else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }
        let declaredMembers = memberEntryIDs.count > 1 ? memberEntryIDs : nil
        guard operationEvents.allSatisfy({
            $0.operationEntryIDs == declaredMembers
        }) else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }

        let graph: JournalManagedGraphSnapshot
        do {
            graph = try JournalManagedEventGraph.reduce(orderedEvents)
        } catch JournalManagedEventError.missingParent {
            throw JournalManagedTextWireError.incompleteParentClosure
        }
        guard graph.incompleteOperationIDs.isEmpty else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }
        let actualHeads = graph.heads.map(\.eventHash).sorted()
        let declaredHeads = headEventHashes.map { $0.lowercased() }.sorted()
        guard !declaredHeads.isEmpty,
              Set(declaredHeads).count == declaredHeads.count,
              declaredHeads.allSatisfy(JournalManagedTextWireCodec.isDigest),
              actualHeads == declaredHeads else {
            throw JournalManagedTextWireError.headClosureMismatch
        }

        let byHash = Dictionary(
            uniqueKeysWithValues: orderedEvents.map { ($0.selfHash, $0) }
        )
        var requiredHashes = Set(operationEvents.map(\.selfHash))
        var pending = Array(requiredHashes)
        while let hash = pending.popLast() {
            guard let event = byHash[hash] else {
                throw JournalManagedTextWireError.incompleteParentClosure
            }
            for parentHash in event.parentEventHashes {
                guard byHash[parentHash] != nil else {
                    throw JournalManagedTextWireError.incompleteParentClosure
                }
                if requiredHashes.insert(parentHash).inserted {
                    pending.append(parentHash)
                }
            }
        }
        guard requiredHashes == Set(orderedEvents.map(\.selfHash)) else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }

        self.operationID = operationID
        self.journalNamespaceID = namespaceID
        self.semanticCommandDigest = semanticDigest
        self.events = orderedEvents
        self.operationMemberEventHashes = operationEvents.map(\.selfHash).sorted()
        self.headEventHashes = declaredHeads
    }
}

public enum JournalManagedTextOperationMemberRoleV1: String, Codable, Sendable {
    case operationMember
    case requiredAncestor
}

public struct JournalManagedTextOperationMemberV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let entryID: String
    public let operationEntryIDs: [String]
    public let transportOperationEntryIDs: [String]
    public let eventHash: String
    public let envelopeLogicalDigest: String
    public let role: JournalManagedTextOperationMemberRoleV1

    public init(
        entryID: String,
        operationEntryIDs: [String],
        transportOperationEntryIDs: [String],
        eventHash: String,
        envelopeLogicalDigest: String,
        role: JournalManagedTextOperationMemberRoleV1
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.entryID = entryID.lowercased()
        self.operationEntryIDs = operationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.transportOperationEntryIDs = transportOperationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.eventHash = eventHash.lowercased()
        self.envelopeLogicalDigest = envelopeLogicalDigest.lowercased()
        self.role = role
        try validate()
    }
}

public struct JournalManagedTextOperationRootV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let journalNamespaceID: String
    public let operationID: UUID
    public let semanticCommandDigest: String
    public let operationEntryIDs: [String]
    public let operationMemberCount: Int
    public let closureEventCount: Int
    public let requiredEventEnvelopeCount: Int
    public let requiredEventChunkCount: Int
    public let pageLogicalDigests: [String]
    public let pageContentRootDigest: String
    public let headEventHashes: [String]

    public init(
        journalNamespaceID: String,
        operationID: UUID,
        semanticCommandDigest: String,
        operationEntryIDs: [String],
        operationMemberCount: Int,
        closureEventCount: Int,
        requiredEventEnvelopeCount: Int,
        requiredEventChunkCount: Int,
        pageLogicalDigests: [String],
        headEventHashes: [String]
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.journalNamespaceID = journalNamespaceID.lowercased()
        self.operationID = operationID
        self.semanticCommandDigest = semanticCommandDigest.lowercased()
        self.operationEntryIDs = operationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.operationMemberCount = operationMemberCount
        self.closureEventCount = closureEventCount
        self.requiredEventEnvelopeCount = requiredEventEnvelopeCount
        self.requiredEventChunkCount = requiredEventChunkCount
        self.pageLogicalDigests = pageLogicalDigests.map { $0.lowercased() }
        self.pageContentRootDigest = JournalManagedTextWireCodec
            .pageContentRootDigest(self.pageLogicalDigests)
        self.headEventHashes = headEventHashes.map { $0.lowercased() }.sorted()
        try validate()
    }

    public func canonicalJSONData() throws -> Data {
        try JournalManagedTextWireCanonical.encodeValidated(self)
    }

    public static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        try JournalManagedTextWireCanonical.decode(Self.self, from: data)
    }
}

public struct JournalManagedTextOperationPageV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let journalNamespaceID: String
    public let operationID: UUID
    public let semanticCommandDigest: String
    public let ordinal: Int
    public let transportOperationEntryIDs: [String]
    public let members: [JournalManagedTextOperationMemberV1]

    public init(
        journalNamespaceID: String,
        operationID: UUID,
        semanticCommandDigest: String,
        ordinal: Int,
        transportOperationEntryIDs: [String],
        members: [JournalManagedTextOperationMemberV1]
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.journalNamespaceID = journalNamespaceID.lowercased()
        self.operationID = operationID
        self.semanticCommandDigest = semanticCommandDigest.lowercased()
        self.ordinal = ordinal
        self.transportOperationEntryIDs = transportOperationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.members = members.sorted { $0.eventHash < $1.eventHash }
        try validate()
    }

    public func canonicalJSONData() throws -> Data {
        try JournalManagedTextWireCanonical.encodeValidated(self)
    }

    public static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        try JournalManagedTextWireCanonical.decode(Self.self, from: data)
    }
}

public struct JournalManagedTextEventEnvelopeV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let journalNamespaceID: String
    public let operationID: UUID
    public let entryID: String
    public let operationEntryIDs: [String]
    public let transportOperationEntryIDs: [String]
    public let eventHash: String
    public let parentEventHashes: [String]
    public let canonicalEventByteCount: Int
    public let canonicalEventDigest: String
    public let inlineCanonicalEvent: Data?
    public let chunkLogicalDigests: [String]?
    public let chunkContentRootDigest: String?

    public static func inline(
        journalNamespaceID: String,
        operationID: UUID,
        entryID: String,
        operationEntryIDs: [String],
        transportOperationEntryIDs: [String],
        eventHash: String,
        parentEventHashes: [String],
        canonicalEvent: Data
    ) throws -> Self {
        try Self(
            journalNamespaceID: journalNamespaceID,
            operationID: operationID,
            entryID: entryID,
            operationEntryIDs: operationEntryIDs,
            transportOperationEntryIDs: transportOperationEntryIDs,
            eventHash: eventHash,
            parentEventHashes: parentEventHashes,
            canonicalEventByteCount: canonicalEvent.count,
            canonicalEventDigest: JournalManagedTextWireCodec
                .eventCanonicalDigest(canonicalEvent),
            inlineCanonicalEvent: canonicalEvent,
            chunkLogicalDigests: nil,
            chunkContentRootDigest: nil
        )
    }

    public static func chunked(
        journalNamespaceID: String,
        operationID: UUID,
        entryID: String,
        operationEntryIDs: [String],
        transportOperationEntryIDs: [String],
        eventHash: String,
        parentEventHashes: [String],
        canonicalEventByteCount: Int,
        canonicalEventDigest: String,
        chunkLogicalDigests: [String]
    ) throws -> Self {
        try Self(
            journalNamespaceID: journalNamespaceID,
            operationID: operationID,
            entryID: entryID,
            operationEntryIDs: operationEntryIDs,
            transportOperationEntryIDs: transportOperationEntryIDs,
            eventHash: eventHash,
            parentEventHashes: parentEventHashes,
            canonicalEventByteCount: canonicalEventByteCount,
            canonicalEventDigest: canonicalEventDigest,
            inlineCanonicalEvent: nil,
            chunkLogicalDigests: chunkLogicalDigests,
            chunkContentRootDigest: JournalManagedTextWireCodec
                .chunkContentRootDigest(chunkLogicalDigests)
        )
    }

    private init(
        journalNamespaceID: String,
        operationID: UUID,
        entryID: String,
        operationEntryIDs: [String],
        transportOperationEntryIDs: [String],
        eventHash: String,
        parentEventHashes: [String],
        canonicalEventByteCount: Int,
        canonicalEventDigest: String,
        inlineCanonicalEvent: Data?,
        chunkLogicalDigests: [String]?,
        chunkContentRootDigest: String?
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.journalNamespaceID = journalNamespaceID.lowercased()
        self.operationID = operationID
        self.entryID = entryID.lowercased()
        self.operationEntryIDs = operationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.transportOperationEntryIDs = transportOperationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.eventHash = eventHash.lowercased()
        self.parentEventHashes = parentEventHashes.map { $0.lowercased() }.sorted()
        self.canonicalEventByteCount = canonicalEventByteCount
        self.canonicalEventDigest = canonicalEventDigest.lowercased()
        self.inlineCanonicalEvent = inlineCanonicalEvent
        self.chunkLogicalDigests = chunkLogicalDigests?.map { $0.lowercased() }
        self.chunkContentRootDigest = chunkContentRootDigest?.lowercased()
        try validate()
    }

    public func canonicalJSONData() throws -> Data {
        try JournalManagedTextWireCanonical.encodeValidated(self)
    }

    public static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        try JournalManagedTextWireCanonical.decode(Self.self, from: data)
    }
}

public struct JournalManagedTextEventChunkV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let journalNamespaceID: String
    public let operationID: UUID
    public let entryID: String
    public let operationEntryIDs: [String]
    public let transportOperationEntryIDs: [String]
    public let eventHash: String
    public let ordinal: Int
    public let chunkCount: Int
    public let bytes: Data
    public let contentDigest: String

    public init(
        journalNamespaceID: String,
        operationID: UUID,
        entryID: String,
        operationEntryIDs: [String],
        transportOperationEntryIDs: [String],
        eventHash: String,
        ordinal: Int,
        chunkCount: Int,
        bytes: Data
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.journalNamespaceID = journalNamespaceID.lowercased()
        self.operationID = operationID
        self.entryID = entryID.lowercased()
        self.operationEntryIDs = operationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.transportOperationEntryIDs = transportOperationEntryIDs
            .map { $0.lowercased() }.sorted()
        self.eventHash = eventHash.lowercased()
        self.ordinal = ordinal
        self.chunkCount = chunkCount
        self.bytes = bytes
        self.contentDigest = JournalManagedTextWireCodec.chunkContentDigest(
            ordinal: ordinal,
            chunkCount: chunkCount,
            bytes: bytes
        )
        try validate()
    }

    public func canonicalJSONData() throws -> Data {
        try JournalManagedTextWireCanonical.encodeValidated(self)
    }

    public static func decodeCanonicalJSONData(_ data: Data) throws -> Self {
        try JournalManagedTextWireCanonical.decode(Self.self, from: data)
    }
}

/// Frozen domain-separated hashes shared by a transport adapter and the Core
/// wire values. These hashes identify bytes; they do not grant authority.
public enum JournalManagedTextWireCodec {
    public static func componentLogicalDigest(
        kind: SyncComponentKind,
        canonicalPayload: Data
    ) -> String {
        digest(
            domain: "LocalJournal.ManagedTextWire.Component.v1.\(kind.rawValue)",
            data: canonicalPayload
        )
    }

    public static func eventCanonicalDigest(_ data: Data) -> String {
        digest(
            domain: "LocalJournal.ManagedTextWire.EventCanonical.v1",
            data: data
        )
    }

    public static func chunkContentDigest(
        ordinal: Int,
        chunkCount: Int,
        bytes: Data
    ) -> String {
        var material = Data()
        append(UInt64(ordinal), to: &material)
        append(UInt64(chunkCount), to: &material)
        append(bytes, to: &material)
        return digest(
            domain: "LocalJournal.ManagedTextWire.EventChunkContent.v1",
            data: material
        )
    }

    public static func pageContentRootDigest(_ values: [String]) -> String {
        orderedDigest(
            domain: "LocalJournal.ManagedTextWire.OperationPages.v1",
            values: values
        )
    }

    public static func chunkContentRootDigest(_ values: [String]) -> String {
        orderedDigest(
            domain: "LocalJournal.ManagedTextWire.EventChunks.v1",
            values: values
        )
    }

    public static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private static func orderedDigest(
        domain: String,
        values: [String]
    ) -> String {
        var material = Data()
        for value in values {
            append(Data(value.utf8), to: &material)
        }
        return digest(domain: domain, data: material)
    }

    private static func append(_ value: UInt64, to result: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { result.append(contentsOf: $0) }
    }

    private static func append(_ value: Data, to result: inout Data) {
        append(UInt64(value.count), to: &result)
        result.append(value)
    }

    private static func digest(domain: String, data: Data) -> String {
        var scoped = Data(domain.utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private protocol JournalManagedTextWireValidatable: Codable {
    func validate() throws
}

extension JournalManagedTextOperationMemberV1: JournalManagedTextWireValidatable {
    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalManagedTextWireError.unsupportedSchemaVersion(
                schemaVersion
            )
        }
        try requireEntryIdentity(
            entryID: entryID,
            operationEntryIDs: operationEntryIDs
        )
        try requireOperationEntryIDs(transportOperationEntryIDs)
        guard JournalManagedTextWireCodec.isDigest(eventHash) else {
            throw JournalManagedTextWireError.invalidDigest("eventHash")
        }
        guard JournalManagedTextWireCodec.isDigest(envelopeLogicalDigest) else {
            throw JournalManagedTextWireError.invalidDigest(
                "envelopeLogicalDigest"
            )
        }
    }
}

extension JournalManagedTextOperationRootV1: JournalManagedTextWireValidatable {
    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalManagedTextWireError.unsupportedSchemaVersion(
                schemaVersion
            )
        }
        try requireDigest(journalNamespaceID, field: "journalNamespaceID")
        try requireDigest(
            semanticCommandDigest,
            field: "semanticCommandDigest"
        )
        guard operationEntryIDs.count == operationMemberCount else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }
        try requireOperationEntryIDs(operationEntryIDs)
        guard operationMemberCount > 0,
              closureEventCount >= operationMemberCount,
              requiredEventEnvelopeCount == closureEventCount,
              requiredEventChunkCount >= 0,
              !pageLogicalDigests.isEmpty else {
            throw JournalManagedTextWireError.invalidCount("operationRoot")
        }
        guard Set(pageLogicalDigests).count == pageLogicalDigests.count,
              pageLogicalDigests.allSatisfy(
                JournalManagedTextWireCodec.isDigest
              ) else {
            throw JournalManagedTextWireError.invalidDigest(
                "pageLogicalDigests"
            )
        }
        try requireDigest(
            pageContentRootDigest,
            field: "pageContentRootDigest"
        )
        guard pageContentRootDigest == JournalManagedTextWireCodec
                .pageContentRootDigest(pageLogicalDigests) else {
            throw JournalManagedTextWireError.invalidDigest(
                "pageContentRootDigest"
            )
        }
        guard !headEventHashes.isEmpty,
              headEventHashes == headEventHashes.sorted(),
              Set(headEventHashes).count == headEventHashes.count,
              headEventHashes.allSatisfy(
                JournalManagedTextWireCodec.isDigest
              ) else {
            throw JournalManagedTextWireError.invalidDigest(
                "headEventHashes"
            )
        }
    }
}

extension JournalManagedTextOperationPageV1: JournalManagedTextWireValidatable {
    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalManagedTextWireError.unsupportedSchemaVersion(
                schemaVersion
            )
        }
        try requireDigest(journalNamespaceID, field: "journalNamespaceID")
        try requireDigest(
            semanticCommandDigest,
            field: "semanticCommandDigest"
        )
        try requireOperationEntryIDs(transportOperationEntryIDs)
        guard ordinal >= 0, !members.isEmpty else {
            throw JournalManagedTextWireError.invalidCount("operationPage")
        }
        for member in members {
            try member.validate()
            guard member.transportOperationEntryIDs
                    == transportOperationEntryIDs else {
                throw JournalManagedTextWireError.invalidOperationClosure
            }
        }
        guard members == members.sorted(by: {
            $0.eventHash < $1.eventHash
        }), Set(members.map(\.eventHash)).count == members.count,
        Set(members.map(\.envelopeLogicalDigest)).count == members.count else {
            throw JournalManagedTextWireError.invalidOperationClosure
        }
    }
}

extension JournalManagedTextEventEnvelopeV1: JournalManagedTextWireValidatable {
    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalManagedTextWireError.unsupportedSchemaVersion(
                schemaVersion
            )
        }
        try requireDigest(journalNamespaceID, field: "journalNamespaceID")
        try requireDigest(eventHash, field: "eventHash")
        try requireDigest(
            canonicalEventDigest,
            field: "canonicalEventDigest"
        )
        try requireEntryIdentity(
            entryID: entryID,
            operationEntryIDs: operationEntryIDs
        )
        try requireOperationEntryIDs(transportOperationEntryIDs)
        guard canonicalEventByteCount > 0,
              parentEventHashes == parentEventHashes.sorted(),
              Set(parentEventHashes).count == parentEventHashes.count,
              parentEventHashes.allSatisfy(
                JournalManagedTextWireCodec.isDigest
              ) else {
            throw JournalManagedTextWireError.invalidCount("eventEnvelope")
        }
        if let inlineCanonicalEvent {
            guard chunkLogicalDigests == nil,
                  chunkContentRootDigest == nil,
                  inlineCanonicalEvent.count == canonicalEventByteCount,
                  JournalManagedTextWireCodec.eventCanonicalDigest(
                    inlineCanonicalEvent
                  ) == canonicalEventDigest else {
                throw JournalManagedTextWireError.invalidOperationClosure
            }
        } else {
            guard let chunkLogicalDigests,
                  let chunkContentRootDigest,
                  !chunkLogicalDigests.isEmpty,
                  Set(chunkLogicalDigests).count == chunkLogicalDigests.count,
                  chunkLogicalDigests.allSatisfy(
                    JournalManagedTextWireCodec.isDigest
                  ),
                  JournalManagedTextWireCodec.chunkContentRootDigest(
                    chunkLogicalDigests
                  ) == chunkContentRootDigest else {
                throw JournalManagedTextWireError.invalidOperationClosure
            }
        }
    }
}

extension JournalManagedTextEventChunkV1: JournalManagedTextWireValidatable {
    fileprivate func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw JournalManagedTextWireError.unsupportedSchemaVersion(
                schemaVersion
            )
        }
        try requireDigest(journalNamespaceID, field: "journalNamespaceID")
        try requireDigest(eventHash, field: "eventHash")
        try requireEntryIdentity(
            entryID: entryID,
            operationEntryIDs: operationEntryIDs
        )
        try requireOperationEntryIDs(transportOperationEntryIDs)
        guard ordinal >= 0, chunkCount > 0, ordinal < chunkCount,
              !bytes.isEmpty else {
            throw JournalManagedTextWireError.invalidCount("eventChunk")
        }
        try requireDigest(contentDigest, field: "contentDigest")
        guard contentDigest == JournalManagedTextWireCodec.chunkContentDigest(
            ordinal: ordinal,
            chunkCount: chunkCount,
            bytes: bytes
        ) else {
            throw JournalManagedTextWireError.invalidDigest("contentDigest")
        }
    }
}

private func requireDigest(_ value: String, field: String) throws {
    guard JournalManagedTextWireCodec.isDigest(value) else {
        throw JournalManagedTextWireError.invalidDigest(field)
    }
}

private func requireOperationEntryIDs(_ values: [String]) throws {
    guard !values.isEmpty,
          values == values.sorted(),
          Set(values).count == values.count else {
        throw JournalManagedTextWireError.invalidOperationClosure
    }
    do {
        _ = try values.map { try EntryID($0) }
    } catch {
        throw JournalManagedTextWireError.invalidOperationClosure
    }
}

private func requireEntryIdentity(
    entryID: String,
    operationEntryIDs: [String]
) throws {
    try requireOperationEntryIDs(operationEntryIDs)
    do {
        _ = try EntryID(entryID)
    } catch {
        throw JournalManagedTextWireError.invalidOperationClosure
    }
    guard operationEntryIDs.contains(entryID) else {
        throw JournalManagedTextWireError.invalidOperationClosure
    }
}

private enum JournalManagedTextWireCanonical {
    static func encodeValidated<T: JournalManagedTextWireValidatable>(
        _ value: T
    ) throws -> Data {
        try value.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: JournalManagedTextWireValidatable>(
        _ type: T.Type,
        from data: Data
    ) throws -> T {
        guard !data.isEmpty else {
            throw JournalManagedTextWireError.invalidCanonicalEncoding
        }
        let decoded: T
        do {
            decoded = try JSONDecoder().decode(T.self, from: data)
            try decoded.validate()
        } catch let error as JournalManagedTextWireError {
            throw error
        } catch {
            throw JournalManagedTextWireError.invalidCanonicalEncoding
        }
        guard try encodeValidated(decoded) == data else {
            throw JournalManagedTextWireError.invalidCanonicalEncoding
        }
        return decoded
    }
}
