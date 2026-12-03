import CryptoKit
import Foundation

public enum JournalAutomaticBackupStartupProjectionError: Error, Equatable, Sendable {
    case invalidBackup
}

/// Loads the last crash-safe automatic backup as a read-only startup
/// projection while FileProvider is still attaching the live iCloud root.
///
/// Automatic backup namespaces are keyed by the descriptor identity of the
/// exact journal root. Recomputing that identity before opening a generation
/// prevents a backup retained from a different iCloud container (including an
/// Apple ID change) from being displayed.
public enum JournalAutomaticBackupStartupProjection {
    private struct CurrentPointer: Codable {
        var schemaVersion: Int
        var backupID: UUID
        var generationName: String
        var manifestDigest: String
    }

    public static func load(
        automaticBackupRootURL: URL,
        journalRootURL: URL
    ) throws -> JournalSnapshot? {
        let rootID = try JournalRootID.descriptorAnchored(at: journalRootURL)
        return try load(
            automaticBackupRootURL: automaticBackupRootURL,
            expectedRootID: rootID
        )
    }

    public static func load(
        automaticBackupRootURL: URL,
        expectedRootID: JournalRootID
    ) throws -> JournalSnapshot? {
        let destination = automaticBackupRootURL
            .standardizedFileURL
            .appendingPathComponent(expectedRootID.opaqueValue, isDirectory: true)
        let namespace = destination
            .appendingPathComponent(".localjournal-backups", isDirectory: true)
        let pointerURL = namespace.appendingPathComponent("current.json")
        guard FileManager.default.fileExists(atPath: pointerURL.path) else {
            return nil
        }

        let pointerData = try boundedData(at: pointerURL, maximumBytes: 64 * 1024)
        let pointer: CurrentPointer
        do {
            pointer = try JSONDecoder().decode(CurrentPointer.self, from: pointerData)
        } catch {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }
        let expectedGenerationName = "generation-\(pointer.backupID.uuidString.lowercased())"
        guard pointer.schemaVersion == 1,
              pointer.generationName == expectedGenerationName,
              isDigest(pointer.manifestDigest) else {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }

        let generation = namespace
            .appendingPathComponent("generations", isDirectory: true)
            .appendingPathComponent(pointer.generationName, isDirectory: true)
        try requireDirectory(generation)
        let manifestURL = generation.appendingPathComponent("manifest.json")
        let manifestData = try boundedData(
            at: manifestURL,
            maximumBytes: 16 * 1024 * 1024
        )
        guard digest(manifestData) == pointer.manifestDigest else {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: JournalBackupManifest
        do {
            manifest = try decoder.decode(JournalBackupManifest.self, from: manifestData)
        } catch {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }
        guard manifest.schemaVersion == JournalBackupManifest.currentSchemaVersion,
              manifest.backupID == pointer.backupID,
              manifest.sourceRootIdentityDigest == expectedRootID.opaqueValue,
              manifest.files.count <= JournalBackupService.defaultMaximumFileCount,
              manifest.totalBytes <= JournalBackupService.defaultMaximumTotalBytes,
              manifest.files == manifest.files.sorted(by: { $0.relativePath < $1.relativePath }),
              Set(manifest.files.map(\.relativePath)).count == manifest.files.count else {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }

        var observedBytes: UInt64 = 0
        for entry in manifest.files {
            guard isSafeRelativePath(entry.relativePath),
                  entry.byteCount <= UInt64(JournalBackupService.defaultMaximumFileBytes),
                  isDigest(entry.sha256),
                  entry.byteCount <= manifest.totalBytes,
                  observedBytes <= manifest.totalBytes - entry.byteCount
            else {
                throw JournalAutomaticBackupStartupProjectionError.invalidBackup
            }
            let fileURL = entry.relativePath.split(separator: "/").reduce(generation) {
                $0.appendingPathComponent(String($1))
            }
            let values = try fileURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
            ])
            guard values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  UInt64(values.fileSize ?? -1) == entry.byteCount else {
                throw JournalAutomaticBackupStartupProjectionError.invalidBackup
            }
            observedBytes += entry.byteCount
        }
        guard observedBytes == manifest.totalBytes else {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }

        let snapshot = try JournalPersistence(rootURL: generation).snapshot()
        return snapshot.active.isEmpty && snapshot.trash.isEmpty ? nil : snapshot
    }

    private static func boundedData(at url: URL, maximumBytes: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize,
              size >= 0,
              size <= maximumBytes else {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    private static func requireDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [
            .isDirectoryKey,
            .isSymbolicLinkKey,
        ])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw JournalAutomaticBackupStartupProjectionError.invalidBackup
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private static func isSafeRelativePath(_ value: String) -> Bool {
        !value.hasPrefix("/") && !value.hasSuffix("/")
            && value.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { component in
                    let text = String(component)
                    return !text.isEmpty && text != "." && text != ".."
                        && !text.contains("/")
                        && !text.unicodeScalars.contains(where: {
                            CharacterSet.controlCharacters.contains($0)
                        })
                }
    }
}

/// Which Apple Account journal text held on this device belongs to.
///
/// The startup snapshot, the search index and the in-memory journal can all
/// outlive an Apple ID switch in a live process. Entry text verified under
/// one account must never be shown, published into, or re-cached under
/// another, so every consumer asks these questions with the same rules.
public enum JournalICloudIdentityBinding {
    /// The account whose cached state may paint at launch: the signed-in
    /// account, or (while the token is temporarily unavailable) the account
    /// this device last verified. A definite switch paints nothing.
    public static func startupIdentity(
        current: String?,
        lastVerified: String?
    ) -> String? {
        if let current, let lastVerified, current != lastVerified {
            return nil
        }
        return current ?? lastVerified
    }

    /// Whether state loaded under `bound` may be kept, published or cached
    /// while `current` is signed in. An unknown account on either side is
    /// not proof of a match.
    public static func stateMayFollow(
        bound: String?,
        current: String?
    ) -> Bool {
        guard let bound, let current else { return false }
        return bound == current
    }

    /// Whether the signed-in account is definitely not the one the state was
    /// loaded under. A missing token alone is not a switch: signing out is
    /// followed by a sign-in, which is.
    public static func hasDefinitelyChanged(
        bound: String?,
        current: String?
    ) -> Bool {
        guard let current else { return false }
        return bound != current
    }

    /// The SearchCache owner for one journal. An iCloud journal is owned by
    /// its account (one unverifiable owner while the account is unknown); any
    /// other folder by its path.
    public static func searchCacheOwner(
        isICloudContainerRoot: Bool,
        rootPath: String,
        identityFingerprint: String?
    ) -> String {
        guard isICloudContainerRoot else { return "folder:\(rootPath)" }
        return "icloud:\(identityFingerprint ?? "unverified")"
    }
}

/// An app-local, read-only projection used only while iCloud is attaching.
///
/// The cache is never a mutation source. Callers must still open and validate
/// the live repository before enabling writes. The iCloud identity fingerprint
/// prevents a snapshot from one signed-in Apple account appearing for another.
public final class JournalStartupSnapshotCache: @unchecked Sendable {
    private struct Payload: Codable {
        static let currentSchemaVersion = 1

        var schemaVersion: Int
        var containerIdentifier: String
        var identityFingerprint: String
        var savedAt: Date
        var active: [CachedVersionedEntry]
        var trash: [CachedVersionedEntry]
    }

    private struct CachedVersionedEntry: Codable {
        var id: EntryID
        var entryID: String
        var date: Date
        var body: String
        var sidecar: JournalSidecar
        var revision: Revision
        var locator: StorageLocator

        init(_ value: VersionedEntry) {
            id = value.id
            entryID = value.entry.entryID
            date = value.entry.date
            body = value.entry.body
            sidecar = value.entry.sidecar
            revision = value.revision
            locator = value.locator
        }

        var value: VersionedEntry {
            VersionedEntry(
                id: id,
                entry: JournalEntry(
                    date: date,
                    body: body,
                    sidecar: sidecar,
                    entryID: entryID
                ),
                revision: revision,
                locator: locator
            )
        }
    }

    private let url: URL
    private let lock = NSLock()

    public init(url: URL) {
        self.url = url.standardizedFileURL
    }

    public static func defaultURL(
        fileManager: FileManager = .default
    ) -> URL {
        let base = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("LocalJournal", isDirectory: true)
            .appendingPathComponent("startup-snapshot-v1.json")
    }

    public func save(
        snapshot: JournalSnapshot,
        containerIdentifier: String,
        identityFingerprint: String,
        savedAt: Date = Date()
    ) throws {
        let normalizedFingerprint = identityFingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedFingerprint.isEmpty else { return }

        let payload = Payload(
            schemaVersion: Payload.currentSchemaVersion,
            containerIdentifier: containerIdentifier,
            identityFingerprint: normalizedFingerprint,
            savedAt: savedAt,
            active: snapshot.active.map(CachedVersionedEntry.init),
            trash: snapshot.trash.map(CachedVersionedEntry.init)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)

        try lock.withLock {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        }
    }

    public func load(
        containerIdentifier: String,
        identityFingerprint: String
    ) throws -> JournalSnapshot? {
        let normalizedFingerprint = identityFingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedFingerprint.isEmpty else { return nil }

        return try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let payload = try decoder.decode(Payload.self, from: data)
            guard payload.schemaVersion == Payload.currentSchemaVersion,
                  payload.containerIdentifier == containerIdentifier,
                  payload.identityFingerprint == normalizedFingerprint
            else {
                return nil
            }
            return JournalSnapshot(
                active: payload.active.map(\.value),
                trash: payload.trash.map(\.value)
            )
        }
    }
}
