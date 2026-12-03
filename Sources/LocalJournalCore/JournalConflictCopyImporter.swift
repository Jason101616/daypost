import CryptoKit
import Foundation

public enum JournalConflictCopyImportResolution: Equatable, Sendable {
    case committed(JournalMutationChangeSet, sourceRetained: Bool)
    case conflict(current: VersionedEntry)
    case pending(JournalRepositoryOperation)
    case rejected(RepositoryRejection)
    case staleSelection
    case failed(JournalRepositoryMutationFailure)
}

/// Narrow conflict-remediation operation. It can create one deterministic
/// canonical copy through the controller's remediation-only live service; it
/// has no API for deleting, moving, quarantining, or rewriting the source pair.
public actor JournalConflictCopyImporter {
    private let scanner: JournalConflictInboxScanner
    private let mutations: JournalRepositoryMutationService

    public init(
        rootURL: URL,
        mutationService: JournalRepositoryMutationService
    ) throws {
        scanner = try JournalConflictInboxScanner(rootURL: rootURL)
        mutations = mutationService
    }

    public func snapshot() throws -> JournalConflictInboxSnapshot {
        try scanner.scan()
    }

    public func importCopy(
        _ selection: JournalConflictRemediationSelection
    ) async -> JournalConflictCopyImportResolution {
        guard let current = try? scanner.scan(),
              current.generation == selection.scanGeneration,
              let material = scanner.importMaterial(for: selection) else {
            return .staleSelection
        }
        let identity = Self.deterministicEntryID(for: selection)
        let result = await mutations.create(
            operationID: identity.rawValue,
            entryID: identity,
            dateString: material.logicalDate,
            title: material.title,
            body: material.body,
            mediaRefs: material.mediaRefs,
            creationMetadata: material.creationMetadata
        )
        switch result {
        case .committed(let changes):
            return .committed(changes, sourceRetained: true)
        case .conflict(let current):
            return .conflict(current: current)
        case .pending(let operation):
            return .pending(operation)
        case .requiresSnapshot:
            return .rejected(RepositoryRejection(code: .recoveryRequired))
        case .rejected(let rejection):
            return .rejected(rejection)
        case .failed(let failure):
            return .failed(failure)
        }
    }

    static func deterministicEntryID(
        for selection: JournalConflictRemediationSelection
    ) -> EntryID {
        var namespace = conflictImportNamespace.uuid
        var input = withUnsafeBytes(of: &namespace) { Data($0) }
        input.append(contentsOf: selection.artifactID.rawValue.utf8)
        input.append(0)
        input.append(contentsOf: selection.occurrenceToken.rawValue.utf8)
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return EntryID(
            rawValue: UUID(
                uuid: (
                    bytes[0], bytes[1], bytes[2], bytes[3],
                    bytes[4], bytes[5], bytes[6], bytes[7],
                    bytes[8], bytes[9], bytes[10], bytes[11],
                    bytes[12], bytes[13], bytes[14], bytes[15]
                )
            )
        )
    }

    private static let conflictImportNamespace = UUID(
        uuidString: "b0463d34-74b8-5b82-9d8e-0f104cc4fa63"
    )!
}
