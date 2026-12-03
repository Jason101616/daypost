import CryptoKit
import Foundation

enum JournalConflictArchiveOutcome: Equatable, Sendable {
    case archived
    case alreadyArchived
    case staleSelection
    case importedCopyMissingOrChanged
}

enum JournalConflictArchiveError: Error, Equatable, Sendable {
    case blocked
    case outcomePending
}

/// Narrow, transaction-backed resolver for a conflict pair that has already
/// been imported as its deterministic canonical copy. The source pair moves
/// into a root-local archive; it is never deleted without a durable archive
/// replacement and transaction receipt.
struct JournalConflictArchiveService: Sendable {
    let rootURL: URL
    let scanner: JournalConflictInboxScanner
    let fileSystem: POSIXJournalFileSystem
    let transaction: JournalTransactionEngine
    let repositoryLock: JournalRepositoryLock
    let coordinator: any JournalCanonicalAccessCoordinating

    func archiveImportedConflict(
        _ selection: JournalConflictRemediationSelection
    ) async throws -> JournalConflictArchiveOutcome {
        let operationID = Self.operationID(for: selection)
        let semanticPayload = Self.semanticPayload(for: selection)
        let semanticCommand = JournalSemanticCommand.payload(semanticPayload)
        let plan = JournalCanonicalAccessPlan.recovery(rootURL: rootURL)
        do {
            return try await coordinator.coordinate(intents: plan.intents) { updated in
                try validateCoordinatedCanonicalAccess(
                    requested: plan.intents,
                    updated: updated,
                    rootURL: rootURL,
                    fileSystem: fileSystem
                )
                return try repositoryLock.withLock {
                    try transaction.prepareForMutation(operationID: operationID)
                    switch try transaction.reconcileOperation(
                        operationID: operationID,
                        semanticCommand: semanticCommand
                    ) {
                    case .alreadyApplied, .recoveredAndApplied:
                        return .alreadyArchived
                    case .conflict:
                        throw JournalConflictArchiveError.blocked
                    case .discardedUncommitted, .unknown:
                        break
                    }

                    guard let material = scanner.archiveMaterial(for: selection) else {
                        return .staleSelection
                    }
                    guard try importedCopyMatches(material, selection: selection) else {
                        return .importedCopyMissingOrChanged
                    }
                    let archiveKey = Self.archiveKey(for: selection)
                    let archiveDirectory = "conflict-archive/v1/\(archiveKey.prefix(2))"
                    try prepareArchiveDirectory(archiveDirectory)
                    let markdownArchive = "\(archiveDirectory)/\(archiveKey).md"
                    let sidecarArchive = "\(archiveDirectory)/\(archiveKey).json"
                    guard try destinationIsMissingOrExact(
                        markdownArchive,
                        expected: material.markdown
                    ), try destinationIsMissingOrExact(
                        sidecarArchive,
                        expected: material.sidecar
                    ) else {
                        throw JournalConflictArchiveError.blocked
                    }
                    let mutations = [
                        JournalFileMutation(
                            relativePath: markdownArchive,
                            newData: material.markdown
                        ),
                        JournalFileMutation(
                            relativePath: sidecarArchive,
                            newData: material.sidecar
                        ),
                        JournalFileMutation(
                            relativePath: material.markdownRelativePath,
                            newData: nil
                        ),
                        JournalFileMutation(
                            relativePath: material.sidecarRelativePath,
                            newData: nil
                        ),
                    ]
                    _ = try transaction.execute(
                        operationID: operationID,
                        mutations: mutations,
                        semanticCommand: semanticCommand
                    )
                    return .archived
                }
            }
        } catch JournalTransactionError.operationOutcomePending {
            throw JournalConflictArchiveError.outcomePending
        } catch let error as JournalConflictArchiveError {
            throw error
        } catch {
            throw error
        }
    }

    private func importedCopyMatches(
        _ archive: JournalConflictArchiveMaterial,
        selection: JournalConflictRemediationSelection
    ) throws -> Bool {
        let snapshot = try JournalPersistence(
            rootURL: rootURL,
            fileSystem: fileSystem
        ).snapshot()
        guard !snapshot.issues.contains(where: { $0.kind != .conflictCopyDetected }),
              let imported = (snapshot.active + snapshot.trash).first(where: {
                  $0.id == JournalConflictCopyImporter.deterministicEntryID(for: selection)
              }) else { return false }
        let expected = archive.importedContent
        let sidecar = imported.entry.sidecar
        return imported.locator.dateString == expected.logicalDate
            && sidecar.title == expected.title
            && imported.entry.body == expected.body
            && Set(sidecar.mediaRefs.map(\.stableKey))
                == Set(expected.mediaRefs.map(\.stableKey))
            && sidecar.isStarred == expected.creationMetadata.isStarred
            && Set(sidecar.pinnedMedia.map(\.stableKey))
                == Set(expected.creationMetadata.pinnedMedia.map(\.stableKey))
            && Set(sidecar.hiddenMedia.map(\.stableKey))
                == Set(expected.creationMetadata.hiddenMedia.map(\.stableKey))
    }

    private func destinationIsMissingOrExact(
        _ relativePath: String,
        expected: Data
    ) throws -> Bool {
        let url = rootURL.appendingPathComponent(relativePath)
        switch try fileSystem.itemType(at: url) {
        case .missing:
            return true
        case .regularFile:
            return try fileSystem.readRegularFile(at: url) == expected
        default:
            return false
        }
    }

    private func prepareArchiveDirectory(_ relativePath: String) throws {
        var current = rootURL
        for component in relativePath.split(separator: "/").map(String.init) {
            current.appendPathComponent(component, isDirectory: true)
            switch try fileSystem.itemType(at: current) {
            case .missing:
                try fileSystem.createDirectory(at: current)
                try fileSystem.synchronizeDirectory(
                    at: current.deletingLastPathComponent()
                )
            case .directory:
                break
            default:
                throw JournalConflictArchiveError.blocked
            }
        }
    }

    private static func archiveKey(
        for selection: JournalConflictRemediationSelection
    ) -> String {
        digest(
            Data(
                (
                    "LocalJournalConflictArchiveKeyV1\0"
                        + selection.artifactID.rawValue + "\0"
                        + selection.occurrenceToken.rawValue
                ).utf8
            )
        )
    }

    private static func semanticPayload(
        for selection: JournalConflictRemediationSelection
    ) -> Data {
        Data(
            (
                "LocalJournalConflictArchiveCommandV1\0"
                    + selection.artifactID.rawValue + "\0"
                    + selection.occurrenceToken.rawValue + "\0"
                    + selection.scanGeneration.rawValue
            ).utf8
        )
    }

    private static func operationID(
        for selection: JournalConflictRemediationSelection
    ) -> UUID {
        var namespace = archiveNamespace.uuid
        var input = withUnsafeBytes(of: &namespace) { Data($0) }
        input.append(semanticPayload(for: selection))
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            )
        )
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let archiveNamespace = UUID(
        uuidString: "24caf99a-1018-5ea1-b3ad-e446081c46ce"
    )!
}
