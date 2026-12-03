import Foundation

/// Runs after the canonical transaction commit is durable but before its
/// receipt is installed. A throw therefore leaves the committed WAL intact and
/// forces exact operation reconciliation instead of reporting local-only
/// success to the caller.
struct JournalCommittedMutation: Sendable {
    var relativePath: String
    var newData: Data?
}

protocol JournalCommittedMutationPublishing: Sendable {
    func reconcileInterruptedPublication(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws

    func publishCommittedMutations(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws
}

extension JournalCommittedMutationPublishing {
    func reconcileInterruptedPublication(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws {
        _ = operationID
        _ = mutations
    }
}

/// The operation-bound bytes the publisher writes at a deleted entry path
/// for a moment so File Provider sees the deletion. If the app dies in that
/// moment the pulse can reach other devices; readers must treat it as a
/// deletion still in flight, never as entry content or an orphan to archive.
enum JournalDeletionPulse {
    static let prefix = Data("LocalJournal.FileProvider.Delete.v2\n".utf8)

    static func bytes(operationID: UUID, relativePath: String) -> Data {
        var data = prefix
        data.append(
            contentsOf: (
                operationID.uuidString.lowercased() + "\n"
                    + relativePath + "\n"
            ).utf8
        )
        return data
    }

    static func isPulse(_ data: Data) -> Bool {
        data.starts(with: prefix)
    }
}

enum JournalCommittedMutationPublisherError: Error, Equatable, Sendable {
    case containerUnavailable
    case rootOutsideContainer
    case rootIdentityChanged
    case invalidMutation
    case canonicalStateMismatch
    case foundationPublicationFailed
}

struct NoOpJournalCommittedMutationPublisher:
    JournalCommittedMutationPublishing,
    Sendable
{
    func publishCommittedMutations(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws {
        _ = operationID
        _ = mutations
    }
}

/// Bridges descriptor-safe committed bytes into Apple's ubiquitous-document
/// transport. File Provider on iOS does not reliably discover a hidden-temp to
/// canonical POSIX rename even while the path is coordinated. Re-publishing
/// only the exact committed paths through Foundation makes that durable state
/// visible without widening the transaction or touching unrelated entries.
///
/// The transaction's root lock and NSFileCoordinator accessor remain held for
/// this call. Exact bytes/state and the descriptor root identity are checked
/// before and after every Foundation operation. A crash or any failed check
/// leaves the committed WAL for idempotent roll-forward and re-publication.
final class FoundationUbiquitousCommittedMutationPublisher:
    JournalCommittedMutationPublishing,
    @unchecked Sendable
{
    private let rootURL: URL
    private let rootID: JournalRootID
    private let fileSystem: POSIXJournalFileSystem
    private let fileManager: FileManager

    init(
        rootURL: URL,
        fileSystem: POSIXJournalFileSystem,
        fileManager: FileManager = .default
    ) throws {
        let root = rootURL.standardizedFileURL
        guard let container = fileManager.url(
            forUbiquityContainerIdentifier: JournalStore.iCloudContainerIdentifier
        )?.standardizedFileURL else {
            throw JournalCommittedMutationPublisherError.containerUnavailable
        }
        let documents = container.appendingPathComponent(
            "Documents",
            isDirectory: true
        ).standardizedFileURL
        guard Self.contains(root, root: documents), root != documents else {
            throw JournalCommittedMutationPublisherError.rootOutsideContainer
        }
        self.rootURL = root
        self.rootID = try JournalRootID.descriptorAnchored(at: root)
        self.fileSystem = fileSystem
        self.fileManager = fileManager
    }

    func publishCommittedMutations(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws {
        _ = operationID
        guard !mutations.isEmpty,
              Set(mutations.map(\.relativePath)).count == mutations.count
        else {
            throw JournalCommittedMutationPublisherError.invalidMutation
        }
        try validateRoot()
        var parentsToSynchronize: [String: URL] = [:]
        for mutation in mutations.sorted(by: {
            $0.relativePath < $1.relativePath
        }) {
            let url = try canonicalURL(for: mutation.relativePath)
            let parent = url.deletingLastPathComponent()
            guard try fileSystem.itemType(at: parent) == .directory else {
                throw JournalCommittedMutationPublisherError.invalidMutation
            }
            if let data = mutation.newData {
                try publishWrite(data, at: url)
            } else {
                try publishDeletion(
                    operationID: operationID,
                    relativePath: mutation.relativePath,
                    at: url,
                    parent: parent
                )
                parentsToSynchronize[parent.path] = parent
            }
            try validateRoot()
        }
        for parent in parentsToSynchronize.values.sorted(by: {
            $0.path < $1.path
        }) {
            try fileSystem.synchronizeDirectory(at: parent)
            try validateRoot()
        }
    }

    func reconcileInterruptedPublication(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws {
        guard !mutations.isEmpty,
              Set(mutations.map(\.relativePath)).count == mutations.count
        else {
            throw JournalCommittedMutationPublisherError.invalidMutation
        }
        try validateRoot()
        for mutation in mutations where mutation.newData == nil {
            let url = try canonicalURL(for: mutation.relativePath)
            switch try fileSystem.itemType(at: url) {
            case .missing:
                continue
            case .regularFile:
                let pulse = Self.deletionPulse(
                    operationID: operationID,
                    relativePath: mutation.relativePath
                )
                guard try fileSystem.readRegularFile(
                    at: url,
                    maximumBytes: pulse.count
                ) == pulse else {
                    // Old canonical bytes and external third-party states are
                    // left for the transaction's authenticated preflight.
                    continue
                }
                do {
                    try fileManager.removeItem(at: url)
                } catch {
                    throw JournalCommittedMutationPublisherError
                        .foundationPublicationFailed
                }
                try fileSystem.synchronizeDirectory(
                    at: url.deletingLastPathComponent()
                )
            default:
                continue
            }
            try validateRoot()
        }
    }

    private func publishWrite(
        _ expected: Data,
        at url: URL
    ) throws {
        guard try fileSystem.itemType(at: url) == .regularFile,
              try fileSystem.readRegularFile(
                at: url,
                maximumBytes: max(1, expected.count)
              ) == expected else {
            throw JournalCommittedMutationPublisherError.canonicalStateMismatch
        }
        // The transaction has already atomically installed and synchronized
        // these exact bytes. Mutating the exact canonical item's modification
        // date through Foundation supplies the File Provider event that a
        // hidden POSIX temp-to-rename can miss, without replacing the durable
        // inode a second time. Rewriting every pair/index here roughly doubles
        // foreground mutation latency and creates a second durability problem
        // which the WAL has already solved.
        do {
            try fileManager.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: url.path
            )
        } catch {
            throw JournalCommittedMutationPublisherError
                .foundationPublicationFailed
        }
        guard try fileSystem.itemType(at: url) == .regularFile,
              try fileSystem.readRegularFile(
                at: url,
                maximumBytes: max(1, expected.count)
              ) == expected else {
            throw JournalCommittedMutationPublisherError.canonicalStateMismatch
        }
    }

    private func publishDeletion(
        operationID: UUID,
        relativePath: String,
        at url: URL,
        parent: URL
    ) throws {
        guard try fileSystem.itemType(at: url) == .missing else {
            throw JournalCommittedMutationPublisherError.canonicalStateMismatch
        }
        let pulse = Self.deletionPulse(
            operationID: operationID,
            relativePath: relativePath
        )
        // The operation-bound pulse is the only publication intermediate that
        // recovery may remove before canonical preflight. It keeps committed
        // recovery independent of old staged payload bytes while allowing a
        // crash between Foundation's exact-path create and delete to converge.
        do {
            try pulse.write(to: url, options: [.atomic])
        } catch {
            throw JournalCommittedMutationPublisherError
                .foundationPublicationFailed
        }
        guard try fileSystem.itemType(at: url) == .regularFile,
              try fileSystem.readRegularFile(
                at: url,
                maximumBytes: pulse.count
              ) == pulse else {
            throw JournalCommittedMutationPublisherError.canonicalStateMismatch
        }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            throw JournalCommittedMutationPublisherError
                .foundationPublicationFailed
        }
        guard try fileSystem.itemType(at: url) == .missing else {
            throw JournalCommittedMutationPublisherError.canonicalStateMismatch
        }
        _ = parent
    }

    /// First line of every deletion pulse. Readers on other devices refuse a
    /// file that starts with it: if this process dies between the pulse's
    /// create and delete, File Provider can upload it in place of an entry.
    static let deletionPulseHeader = "LocalJournal.FileProvider.Delete.v2\n"

    private static func deletionPulse(
        operationID: UUID,
        relativePath: String
    ) -> Data {
        JournalDeletionPulse.bytes(
            operationID: operationID,
            relativePath: relativePath
        )
    }

    private func canonicalURL(for relativePath: String) throws -> URL {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.hasSuffix("/"),
              !relativePath.contains("\\"),
              !relativePath.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else {
            throw JournalCommittedMutationPublisherError.invalidMutation
        }
        let components = relativePath.split(
            separator: "/",
            omittingEmptySubsequences: false
        )
        guard !components.isEmpty,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }),
              components.first != ".localjournal" else {
            throw JournalCommittedMutationPublisherError.invalidMutation
        }
        let url = components.reduce(rootURL) {
            $0.appendingPathComponent(String($1), isDirectory: false)
        }.standardizedFileURL
        guard Self.contains(url, root: rootURL), url != rootURL else {
            throw JournalCommittedMutationPublisherError.invalidMutation
        }
        return url
    }

    private func validateRoot() throws {
        guard (try? JournalRootID.descriptorAnchored(at: rootURL)) == rootID
        else {
            throw JournalCommittedMutationPublisherError.rootIdentityChanged
        }
    }

    private static func contains(_ url: URL, root: URL) -> Bool {
        if url.path == root.path { return true }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix)
    }
}

enum JournalCommittedMutationPublisherFactory {
    static func productionDefault(
        rootURL: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws -> any JournalCommittedMutationPublishing {
        guard JournalStore.isAppICloudContainerRoot(rootURL) else {
            return NoOpJournalCommittedMutationPublisher()
        }
        return try FoundationUbiquitousCommittedMutationPublisher(
            rootURL: rootURL,
            fileSystem: fileSystem
        )
    }
}
