import Foundation

public enum JournalVersionTokenError: Error, Equatable, Sendable {
    case invalidSelectedHeadHash
    case invalidCompleteHeadSetDigest
}

/// Compare-and-save evidence for a projection derived from a complete managed
/// head set. Neither digest is a file revision or a wall-clock version.
public struct ManagedHeadRevision: Codable, Hashable, Sendable {
    public let entryID: EntryID
    public let selectedHeadHash: String
    public let completeHeadSetDigest: String
    public let operationID: UUID

    public init(
        entryID: EntryID,
        selectedHeadHash: String,
        completeHeadSetDigest: String,
        operationID: UUID
    ) throws {
        guard Self.isCanonicalDigest(selectedHeadHash) else {
            throw JournalVersionTokenError.invalidSelectedHeadHash
        }
        guard Self.isCanonicalDigest(completeHeadSetDigest) else {
            throw JournalVersionTokenError.invalidCompleteHeadSetDigest
        }
        self.entryID = entryID
        self.selectedHeadHash = selectedHeadHash
        self.completeHeadSetDigest = completeHeadSetDigest
        self.operationID = operationID
    }

    private enum CodingKeys: String, CodingKey {
        case entryID
        case selectedHeadHash
        case completeHeadSetDigest
        case operationID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            entryID: container.decode(EntryID.self, forKey: .entryID),
            selectedHeadHash: container.decode(
                String.self,
                forKey: .selectedHeadHash
            ),
            completeHeadSetDigest: container.decode(
                String.self,
                forKey: .completeHeadSetDigest
            ),
            operationID: container.decode(UUID.self, forKey: .operationID)
        )
    }

    private static func isCanonicalDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

/// Repository-version evidence remains explicitly tagged throughout the
/// staged authority transition. A legacy pair digest is never reinterpreted as
/// a managed head and vice versa.
public enum JournalVersionToken: Codable, Hashable, Sendable {
    case legacyPair(Revision)
    case managedHead(ManagedHeadRevision)

    public var entryID: EntryID {
        switch self {
        case .legacyPair(let revision):
            revision.entryID
        case .managedHead(let revision):
            revision.entryID
        }
    }

    public var legacyRevision: Revision? {
        guard case .legacyPair(let revision) = self else { return nil }
        return revision
    }

    public var managedRevision: ManagedHeadRevision? {
        guard case .managedHead(let revision) = self else { return nil }
        return revision
    }
}
