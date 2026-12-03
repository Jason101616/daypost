import CryptoKit
import Darwin
import Foundation

public enum JournalBackupError: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration
    case sourceUnavailable
    case destinationUnavailable
    case permissionDenied
    case unsafeItem
    case sourceNotDownloaded
    case sourceChanged
    case sizeLimitExceeded
    case lastKnownGoodInvalid
    case verificationFailed
    case operationOutcomePending

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "The journal and backup folders must be separate safe locations."
        case .sourceUnavailable:
            return "The journal is unavailable for backup."
        case .destinationUnavailable:
            return "The backup destination is unavailable."
        case .permissionDenied:
            return "Daypost does not have permission to complete the backup."
        case .unsafeItem:
            return "The backup stopped because an unsafe filesystem item was found."
        case .sourceNotDownloaded:
            return "The backup stopped because part of the journal is not downloaded."
        case .sourceChanged:
            return "The journal changed while the backup snapshot was being captured."
        case .sizeLimitExceeded:
            return "The backup exceeds the configured safety limit."
        case .lastKnownGoodInvalid:
            return "The previous backup could not be verified and was left untouched."
        case .verificationFailed:
            return "The new backup could not be verified and was not activated."
        case .operationOutcomePending:
            return "The backup commit outcome is pending verification."
        }
    }
}

public struct JournalBackupManifestEntry: Codable, Equatable, Sendable {
    public var relativePath: String
    public var byteCount: UInt64
    public var sha256: String

    public init(relativePath: String, byteCount: UInt64, sha256: String) {
        self.relativePath = relativePath
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

public struct JournalBackupManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var backupID: UUID
    public var sourceRootIdentityDigest: String
    public var completedAt: Date
    public var totalBytes: UInt64
    public var files: [JournalBackupManifestEntry]
    /// Optional production-access inventory binding. Older/manual backups
    /// remain valid restore points, but cannot authorize a production writer.
    public var productionScanGeneration: String?

    public init(
        backupID: UUID,
        sourceRootIdentityDigest: String,
        completedAt: Date,
        totalBytes: UInt64,
        files: [JournalBackupManifestEntry],
        productionScanGeneration: String? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.backupID = backupID
        self.sourceRootIdentityDigest = sourceRootIdentityDigest
        self.completedAt = completedAt
        self.totalBytes = totalBytes
        self.files = files
        self.productionScanGeneration = productionScanGeneration?.lowercased()
    }
}

public struct JournalBackupResult: Equatable, Sendable {
    public var backupID: UUID
    public var fileCount: Int
    public var totalBytes: UInt64
    public var replacedPreviousPointer: Bool

    public init(
        backupID: UUID,
        fileCount: Int,
        totalBytes: UInt64,
        replacedPreviousPointer: Bool
    ) {
        self.backupID = backupID
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.replacedPreviousPointer = replacedPreviousPointer
    }
}

enum JournalBackupFaultPoint: Equatable, Sendable {
    case afterFileCopy(Int)
    case afterManifest
    case beforePointerCommit
    case afterPointerCommit
}

/// Crash-safe external backup service. Every generation is immutable after its
/// verified manifest is written. `current.json` is the only commit point and is
/// atomically replaced after full read-back verification; old generations are
/// never removed by this operation.
public actor JournalBackupService {
    public static let defaultMaximumFileBytes = 64 * 1024 * 1024
    public static let defaultMaximumTotalBytes: UInt64 = 1024 * 1024 * 1024 * 1024
    public static let defaultMaximumFileCount = 500_000

    private struct CurrentPointer: Codable, Equatable, Sendable {
        var schemaVersion: Int
        var backupID: UUID
        var generationName: String
        var manifestDigest: String
    }

    private let sourceRoot: URL
    private let destinationRoot: URL
    private let sourceFileSystem: POSIXJournalFileSystem
    private let destinationFileSystem: POSIXJournalFileSystem
    private let sourceCoordinator: any JournalCanonicalAccessCoordinating
    private let sourceLock: JournalRepositoryLock
    private let sourceRootIdentityDigest: String
    private let clock: any JournalRepositoryClock
    private let maximumFileBytes: Int
    private let maximumTotalBytes: UInt64
    private let maximumFileCount: Int
    private let faultInjector: (@Sendable (JournalBackupFaultPoint) throws -> Void)?

    public static func production(
        sourceRootURL: URL,
        destinationRootURL: URL
    ) throws -> JournalBackupService {
        try JournalBackupService(
            sourceRootURL: sourceRootURL,
            destinationRootURL: destinationRootURL,
            clock: SystemJournalRepositoryClock(),
            maximumFileBytes: defaultMaximumFileBytes,
            maximumTotalBytes: defaultMaximumTotalBytes,
            maximumFileCount: defaultMaximumFileCount,
            faultInjector: nil
        )
    }

    init(
        sourceRootURL: URL,
        destinationRootURL: URL,
        clock: any JournalRepositoryClock = SystemJournalRepositoryClock(),
        maximumFileBytes: Int = JournalBackupService.defaultMaximumFileBytes,
        maximumTotalBytes: UInt64 = JournalBackupService.defaultMaximumTotalBytes,
        maximumFileCount: Int = JournalBackupService.defaultMaximumFileCount,
        testingRecoveryRootURL: URL? = nil,
        faultInjector: (@Sendable (JournalBackupFaultPoint) throws -> Void)? = nil
    ) throws {
        let source = sourceRootURL.standardizedFileURL
        let destination = destinationRootURL.standardizedFileURL
        guard maximumFileBytes > 0,
              maximumTotalBytes > 0,
              maximumFileCount > 0,
              Self.areDisjoint(source, destination) else {
            throw JournalBackupError.invalidConfiguration
        }
        do {
            let sourceFS = try POSIXJournalFileSystem(rootURL: source)
            let destinationFS = try POSIXJournalFileSystem(rootURL: destination)
            guard try sourceFS.itemType(at: source) == .directory,
                  try destinationFS.itemType(at: destination) == .directory,
                  let sourceIdentity = sourceFS.rootIdentity else {
                throw JournalBackupError.invalidConfiguration
            }
            let rootID = JournalRootID(fileSystemRootIdentity: sourceIdentity)
            let recoveryRoot: URL
            if let testingRecoveryRootURL {
                recoveryRoot = testingRecoveryRootURL.standardizedFileURL
                try FileManager.default.createDirectory(
                    at: recoveryRoot,
                    withIntermediateDirectories: true
                )
            } else {
                let support = try JournalRepositorySupportLocation.applicationSupport(for: rootID)
                recoveryRoot = try support.prepare()
            }
            self.sourceRoot = source
            self.destinationRoot = destination
            self.sourceFileSystem = sourceFS
            self.destinationFileSystem = destinationFS
            self.sourceCoordinator = try NSFileCoordinatorJournalCanonicalAccess(
                rootURL: source,
                fileSystem: sourceFS
            )
            self.sourceLock = try JournalRepositoryLock(
                rootURL: source,
                recoveryRootURL: recoveryRoot
            )
            self.sourceRootIdentityDigest = rootID.opaqueValue
            self.clock = clock
            self.maximumFileBytes = maximumFileBytes
            self.maximumTotalBytes = maximumTotalBytes
            self.maximumFileCount = maximumFileCount
            self.faultInjector = faultInjector
        } catch let error as JournalBackupError {
            throw error
        } catch {
            throw Self.publicError(
                error,
                source: !Self.errorTargetsRoot(error, rootURL: destination)
            )
        }
    }

    public func createBackup() async throws -> JournalBackupResult {
        try await createBackup(productionScanGeneration: nil)
    }

    func createBackup(
        productionScanGeneration: String?
    ) async throws -> JournalBackupResult {
        let intent = JournalCanonicalAccessIntent(url: sourceRoot, access: .read)
        do {
            return try await sourceCoordinator.coordinate(intents: [intent]) { [self] updated in
                try validateCoordinatedCanonicalAccess(
                    requested: [intent],
                    updated: updated,
                    rootURL: sourceRoot,
                    fileSystem: sourceFileSystem
                )
                return try sourceLock.withLock {
                    try createBackupUnderBarrier(
                        productionScanGeneration: productionScanGeneration
                    )
                }
            }
        } catch let error as JournalBackupError {
            throw error
        } catch {
            throw Self.publicError(
                error,
                source: !Self.errorTargetsRoot(error, rootURL: destinationRoot)
            )
        }
    }

    public func validateCurrentBackup() throws -> JournalBackupManifest? {
        do {
            return try validatedCurrentManifest()
        } catch let error as JournalBackupError {
            throw error
        } catch {
            throw Self.publicError(error, source: false)
        }
    }

    nonisolated private func createBackupUnderBarrier(
        productionScanGeneration: String?
    ) throws -> JournalBackupResult {
        try prepareDestinationNamespace()
        let previous = try validatedCurrentManifest()
        let backupID = UUID()
        let generationName = Self.generationName(backupID)
        let generationURL = generationsURL.appendingPathComponent(
            generationName,
            isDirectory: true
        )
        guard try destinationFileSystem.itemType(at: generationURL) == .missing else {
            throw JournalBackupError.verificationFailed
        }
        try destinationFileSystem.createDirectory(at: generationURL)
        try destinationFileSystem.synchronizeDirectory(at: generationsURL)

        var entries: [JournalBackupManifestEntry] = []
        var totalBytes: UInt64 = 0
        try copyDirectory(
            sourceURL: sourceRoot,
            destinationGenerationURL: generationURL,
            relativeComponents: [],
            entries: &entries,
            totalBytes: &totalBytes
        )
        entries.sort(by: { $0.relativePath < $1.relativePath })
        let recaptured = try captureSourceSnapshot()
        guard recaptured.entries == entries, recaptured.totalBytes == totalBytes else {
            throw JournalBackupError.sourceChanged
        }
        let manifest = JournalBackupManifest(
            backupID: backupID,
            sourceRootIdentityDigest: sourceRootIdentityDigest,
            completedAt: Date(
                timeIntervalSince1970: floor(clock.now().timeIntervalSince1970)
            ),
            totalBytes: totalBytes,
            files: entries,
            productionScanGeneration: productionScanGeneration
        )
        let manifestData = try Self.encode(manifest)
        let manifestURL = generationURL.appendingPathComponent("manifest.json")
        try destinationFileSystem.writeNewRegularFile(manifestData, to: manifestURL)
        try destinationFileSystem.synchronizeDirectory(at: generationURL)
        try faultInjector?(.afterManifest)
        let verified = try validateGeneration(
            at: generationURL,
            expectedBackupID: backupID,
            expectedManifestDigest: Self.digest(manifestData)
        )
        guard verified == manifest else { throw JournalBackupError.verificationFailed }

        let pointer = CurrentPointer(
            schemaVersion: 1,
            backupID: backupID,
            generationName: generationName,
            manifestDigest: Self.digest(manifestData)
        )
        let pointerData = try Self.encode(pointer)
        let temporaryPointer = namespaceURL.appendingPathComponent(
            ".current-\(backupID.uuidString.lowercased()).tmp"
        )
        try destinationFileSystem.writeNewRegularFile(pointerData, to: temporaryPointer)
        try faultInjector?(.beforePointerCommit)
        do {
            try destinationFileSystem.moveReplacingRegularFile(
                at: temporaryPointer,
                to: currentPointerURL
            )
            try destinationFileSystem.synchronizeDirectory(at: namespaceURL)
        } catch {
            if (try? validatedCurrentManifest()) == manifest {
                throw JournalBackupError.operationOutcomePending
            }
            throw error
        }
        do {
            try faultInjector?(.afterPointerCommit)
        } catch {
            guard (try? validatedCurrentManifest()) == manifest else { throw error }
            throw JournalBackupError.operationOutcomePending
        }
        guard try validatedCurrentManifest() == manifest else {
            throw JournalBackupError.operationOutcomePending
        }
        return JournalBackupResult(
            backupID: backupID,
            fileCount: entries.count,
            totalBytes: totalBytes,
            replacedPreviousPointer: previous != nil
        )
    }

    nonisolated private func copyDirectory(
        sourceURL: URL,
        destinationGenerationURL: URL,
        relativeComponents: [String],
        entries: inout [JournalBackupManifestEntry],
        totalBytes: inout UInt64
    ) throws {
        for child in try sourceFileSystem.contentsOfDirectory(at: sourceURL)
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = child.lastPathComponent
            guard Self.isSafeComponent(name) else { throw JournalBackupError.unsafeItem }
            let relative = relativeComponents + [name]
            let destination = relative.reduce(destinationGenerationURL) {
                $0.appendingPathComponent($1)
            }
            switch try sourceFileSystem.itemType(at: child) {
            case .directory:
                try destinationFileSystem.createDirectory(at: destination)
                try copyDirectory(
                    sourceURL: child,
                    destinationGenerationURL: destinationGenerationURL,
                    relativeComponents: relative,
                    entries: &entries,
                    totalBytes: &totalBytes
                )
                try destinationFileSystem.synchronizeDirectory(at: destination)
            case .regularFile:
                guard entries.count < maximumFileCount else {
                    throw JournalBackupError.sizeLimitExceeded
                }
                guard try Self.isResident(child) else {
                    throw JournalBackupError.sourceNotDownloaded
                }
                let data: Data
                do {
                    data = try sourceFileSystem.readRegularFile(
                        at: child,
                        maximumBytes: maximumFileBytes
                    )
                } catch let error as JournalFileSystemError {
                    if case let .posix(_, _, code) = error, code == EFBIG {
                        throw JournalBackupError.sizeLimitExceeded
                    }
                    if case .rootIdentityChanged = error {
                        throw JournalBackupError.sourceChanged
                    }
                    throw error
                }
                let byteCount = UInt64(data.count)
                guard byteCount <= maximumTotalBytes,
                      totalBytes <= maximumTotalBytes - byteCount else {
                    throw JournalBackupError.sizeLimitExceeded
                }
                totalBytes += byteCount
                try destinationFileSystem.writeNewRegularFile(data, to: destination)
                entries.append(
                    JournalBackupManifestEntry(
                        relativePath: relative.joined(separator: "/"),
                        byteCount: byteCount,
                        sha256: Self.digest(data)
                    )
                )
                try faultInjector?(.afterFileCopy(entries.count))
            case .missing:
                throw JournalBackupError.sourceChanged
            default:
                throw JournalBackupError.unsafeItem
            }
        }
    }

    nonisolated private func prepareDestinationNamespace() throws {
        for directory in [namespaceURL, generationsURL] {
            switch try destinationFileSystem.itemType(at: directory) {
            case .missing:
                try destinationFileSystem.createDirectory(at: directory)
                try destinationFileSystem.synchronizeDirectory(
                    at: directory.deletingLastPathComponent()
                )
            case .directory:
                break
            default:
                throw JournalBackupError.unsafeItem
            }
        }
    }

    nonisolated private func validatedCurrentManifest() throws -> JournalBackupManifest? {
        switch try destinationFileSystem.itemType(at: namespaceURL) {
        case .missing: return nil
        case .directory: break
        default: throw JournalBackupError.lastKnownGoodInvalid
        }
        switch try destinationFileSystem.itemType(at: currentPointerURL) {
        case .missing: return nil
        case .regularFile: break
        default: throw JournalBackupError.lastKnownGoodInvalid
        }
        let data = try destinationFileSystem.readRegularFile(
            at: currentPointerURL,
            maximumBytes: 64 * 1024
        )
        let pointer: CurrentPointer
        do { pointer = try Self.decode(CurrentPointer.self, data) }
        catch { throw JournalBackupError.lastKnownGoodInvalid }
        guard pointer.schemaVersion == 1,
              pointer.generationName == Self.generationName(pointer.backupID),
              Self.isDigest(pointer.manifestDigest) else {
            throw JournalBackupError.lastKnownGoodInvalid
        }
        let generation = generationsURL.appendingPathComponent(
            pointer.generationName,
            isDirectory: true
        )
        do {
            return try validateGeneration(
                at: generation,
                expectedBackupID: pointer.backupID,
                expectedManifestDigest: pointer.manifestDigest
            )
        } catch {
            throw JournalBackupError.lastKnownGoodInvalid
        }
    }

    nonisolated private func validateGeneration(
        at generationURL: URL,
        expectedBackupID: UUID,
        expectedManifestDigest: String
    ) throws -> JournalBackupManifest {
        guard try destinationFileSystem.itemType(at: generationURL) == .directory else {
            throw JournalBackupError.verificationFailed
        }
        let manifestURL = generationURL.appendingPathComponent("manifest.json")
        let manifestData = try destinationFileSystem.readRegularFile(
            at: manifestURL,
            maximumBytes: 16 * 1024 * 1024
        )
        guard Self.digest(manifestData) == expectedManifestDigest else {
            throw JournalBackupError.verificationFailed
        }
        let manifest = try Self.decode(JournalBackupManifest.self, manifestData)
        guard manifest.schemaVersion == JournalBackupManifest.currentSchemaVersion,
              manifest.backupID == expectedBackupID,
              manifest.sourceRootIdentityDigest == sourceRootIdentityDigest,
              Self.isDigest(manifest.sourceRootIdentityDigest),
              manifest.files.count <= maximumFileCount,
              manifest.productionScanGeneration == nil
                || Self.isDigest(manifest.productionScanGeneration ?? ""),
              manifest.files == manifest.files.sorted(by: { $0.relativePath < $1.relativePath }),
              Set(manifest.files.map(\.relativePath)).count == manifest.files.count,
              manifest.totalBytes <= maximumTotalBytes else {
            throw JournalBackupError.verificationFailed
        }
        var total: UInt64 = 0
        for entry in manifest.files {
            guard Self.isSafeRelativePath(entry.relativePath),
                  entry.byteCount <= UInt64(maximumFileBytes),
                  Self.isDigest(entry.sha256) else {
                throw JournalBackupError.verificationFailed
            }
            let url = entry.relativePath.split(separator: "/").reduce(generationURL) {
                $0.appendingPathComponent(String($1))
            }
            let data = try destinationFileSystem.readRegularFile(
                at: url,
                maximumBytes: maximumFileBytes
            )
            guard UInt64(data.count) == entry.byteCount,
                  Self.digest(data) == entry.sha256 else {
                throw JournalBackupError.verificationFailed
            }
            guard entry.byteCount <= maximumTotalBytes,
                  total <= maximumTotalBytes - entry.byteCount else {
                throw JournalBackupError.verificationFailed
            }
            total += entry.byteCount
        }
        guard total == manifest.totalBytes else {
            throw JournalBackupError.verificationFailed
        }
        let actualFiles = try destinationRegularFiles(
            under: generationURL,
            relativeComponents: []
        )
        guard actualFiles == Set(manifest.files.map(\.relativePath) + ["manifest.json"]) else {
            throw JournalBackupError.verificationFailed
        }
        return manifest
    }

    nonisolated private func captureSourceSnapshot()
        throws -> (entries: [JournalBackupManifestEntry], totalBytes: UInt64)
    {
        var entries: [JournalBackupManifestEntry] = []
        var total: UInt64 = 0
        try captureSourceDirectory(
            sourceRoot,
            relativeComponents: [],
            entries: &entries,
            totalBytes: &total
        )
        return (entries.sorted(by: { $0.relativePath < $1.relativePath }), total)
    }

    nonisolated private func captureSourceDirectory(
        _ directory: URL,
        relativeComponents: [String],
        entries: inout [JournalBackupManifestEntry],
        totalBytes: inout UInt64
    ) throws {
        for child in try sourceFileSystem.contentsOfDirectory(at: directory)
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = child.lastPathComponent
            guard Self.isSafeComponent(name) else { throw JournalBackupError.unsafeItem }
            let relative = relativeComponents + [name]
            switch try sourceFileSystem.itemType(at: child) {
            case .directory:
                try captureSourceDirectory(
                    child,
                    relativeComponents: relative,
                    entries: &entries,
                    totalBytes: &totalBytes
                )
            case .regularFile:
                guard entries.count < maximumFileCount,
                      try Self.isResident(child) else {
                    throw entries.count >= maximumFileCount
                        ? JournalBackupError.sizeLimitExceeded
                        : JournalBackupError.sourceNotDownloaded
                }
                let data = try sourceFileSystem.readRegularFile(
                    at: child,
                    maximumBytes: maximumFileBytes
                )
                let count = UInt64(data.count)
                guard count <= maximumTotalBytes,
                      totalBytes <= maximumTotalBytes - count else {
                    throw JournalBackupError.sizeLimitExceeded
                }
                totalBytes += count
                entries.append(
                    .init(
                        relativePath: relative.joined(separator: "/"),
                        byteCount: count,
                        sha256: Self.digest(data)
                    )
                )
            case .missing:
                throw JournalBackupError.sourceChanged
            default:
                throw JournalBackupError.unsafeItem
            }
        }
    }

    nonisolated private func destinationRegularFiles(
        under directory: URL,
        relativeComponents: [String]
    ) throws -> Set<String> {
        var result: Set<String> = []
        for child in try destinationFileSystem.contentsOfDirectory(at: directory) {
            let name = child.lastPathComponent
            guard Self.isSafeComponent(name) else { throw JournalBackupError.verificationFailed }
            let relative = relativeComponents + [name]
            switch try destinationFileSystem.itemType(at: child) {
            case .directory:
                result.formUnion(
                    try destinationRegularFiles(
                        under: child,
                        relativeComponents: relative
                    )
                )
            case .regularFile:
                result.insert(relative.joined(separator: "/"))
            default:
                throw JournalBackupError.verificationFailed
            }
        }
        return result
    }

    nonisolated private var namespaceURL: URL {
        destinationRoot.appendingPathComponent(".localjournal-backups", isDirectory: true)
    }

    nonisolated private var generationsURL: URL {
        namespaceURL.appendingPathComponent("generations", isDirectory: true)
    }

    nonisolated private var currentPointerURL: URL {
        namespaceURL.appendingPathComponent("current.json")
    }

    private static func generationName(_ id: UUID) -> String {
        "generation-\(id.uuidString.lowercased())"
    }

    private static func areDisjoint(_ first: URL, _ second: URL) -> Bool {
        let a = first.standardizedFileURL.resolvingSymlinksInPath().path
        let b = second.standardizedFileURL.resolvingSymlinksInPath().path
        func contains(_ child: String, root: String) -> Bool {
            child == root || child.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
        return !contains(a, root: b) && !contains(b, root: a)
    }

    private static func isResident(_ url: URL) throws -> Bool {
        var information = stat()
        guard url.path.withCString({ Darwin.lstat($0, &information) }) == 0 else {
            throw JournalBackupError.sourceChanged
        }
        #if os(macOS) || os(iOS)
        return (information.st_flags & UInt32(SF_DATALESS)) == 0
        #else
        return true
        #endif
    }

    private static func isSafeComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/")
            && !value.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            })
    }

    private static func isSafeRelativePath(_ value: String) -> Bool {
        !value.hasPrefix("/") && !value.hasSuffix("/")
            && value.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { isSafeComponent(String($0)) }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private static func publicError(_ error: Error, source: Bool) -> JournalBackupError {
        if let backup = error as? JournalBackupError { return backup }
        if let failure = error as? JournalCanonicalAccessFailure {
            switch failure.reason {
            case .permissionDenied: return .permissionDenied
            case .staleRoot: return .sourceChanged
            case .cancelled: return .operationOutcomePending
            case .temporarilyUnavailable: return source ? .sourceUnavailable : .destinationUnavailable
            }
        }
        if let fileSystem = error as? JournalFileSystemError {
            switch fileSystem {
            case let .posix(_, _, code) where code == EACCES || code == EPERM:
                return .permissionDenied
            case let .posix(_, _, code) where code == EFBIG:
                return .sizeLimitExceeded
            case .rootIdentityChanged:
                return source ? .sourceChanged : .verificationFailed
            case .unsafeAncestor, .unsafeLinkCount, .crossVolume, .unexpectedItem,
                 .pathEscapesRoot, .invalidPath:
                return .unsafeItem
            case .rootUnavailable:
                return source ? .sourceUnavailable : .destinationUnavailable
            case .posix:
                return source ? .sourceUnavailable : .destinationUnavailable
            }
        }
        return source ? .sourceUnavailable : .destinationUnavailable
    }

    private static func errorTargetsRoot(_ error: Error, rootURL: URL) -> Bool {
        let rootPath = rootURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        func matches(_ value: String) -> Bool {
            value == rootPath || value.hasPrefix(prefix) || value.contains(prefix)
        }
        guard let fileSystem = error as? JournalFileSystemError else { return false }
        switch fileSystem {
        case .invalidPath(let path), .rootUnavailable(let path),
             .rootIdentityChanged(let path), .crossVolume(let path):
            return matches(path)
        case let .pathEscapesRoot(root, path):
            return matches(root) || matches(path)
        case let .unsafeAncestor(path, _), let .unsafeLinkCount(path, _),
             let .posix(_, path, _), let .unexpectedItem(path, _, _):
            return matches(path)
        }
    }
}
