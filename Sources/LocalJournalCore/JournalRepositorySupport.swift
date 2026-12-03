import Darwin
import Foundation

public enum JournalRepositorySupportError: Error, LocalizedError, Sendable {
    case invalidRepositoriesRoot(String)
    case unavailableApplicationSupport
    case unsafeSupportItem(path: String, actual: JournalFileSystemItemType)
    case supportIdentityChanged(path: String)
    case permissionHardeningFailed(path: String, code: Int32)
    case backupExclusionFailed(path: String, reason: String)
    case supportOverlapsJournal
    case rootBindingMismatch
    case isolatedTestingWriterUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidRepositoriesRoot(let value):
            return "Repository support root must be an absolute file URL: \(value)"
        case .unavailableApplicationSupport:
            return "The application-support directory is unavailable."
        case let .unsafeSupportItem(path, actual):
            return "Repository support item at \(path) is not a plain directory (\(actual.rawValue))."
        case .supportIdentityChanged(let path):
            return "Repository support directory identity changed while preparing \(path)."
        case let .permissionHardeningFailed(path, code):
            return "Could not restrict repository support permissions at \(path) (POSIX error \(code))."
        case let .backupExclusionFailed(path, reason):
            return "Could not exclude repository recovery state from backup at \(path): \(reason)"
        case .supportOverlapsJournal:
            return "Repository recovery support must be outside the journal root."
        case .rootBindingMismatch:
            return "Repository recovery state does not belong to this journal root."
        case .isolatedTestingWriterUnavailable:
            return "The isolated testing writer is unavailable for this journal root."
        }
    }
}

/// App-facing recovery failure with no operation identifier, artifact name,
/// canonical path, journal text, or underlying-error payload.
public enum JournalRepositoryRecoveryError: Error, LocalizedError, Equatable, Sendable {
    case blocked

    public var errorDescription: String? {
        "Journal recovery is required before this journal can be opened safely."
    }
}

protocol JournalEntryBranchOutboxStoring: Sendable {
    func load() throws -> [JournalEntryBranchOutboxRecord]
    func persist(_ record: JournalEntryBranchOutboxRecord) throws
    func remove(operationID: UUID) throws
}

/// App-local, root-ID-bound intent store. A complete multi-entry event set is
/// made durable here before the first shared branch member is appended, so a
/// relaunch can finish a crash-partial batch without UI command replay.
struct JournalEntryBranchOutboxStore: JournalEntryBranchOutboxStoring, Sendable {
    private static let maximumRecordBytes = 128 * 1_024 * 1_024
    private static let maximumRecordCount = 128

    private let recoveryRootURL: URL
    private let fileSystem: POSIXJournalFileSystem

    init(
        recoveryRootURL: URL,
        fileSystem: POSIXJournalFileSystem
    ) {
        self.recoveryRootURL = recoveryRootURL.standardizedFileURL
        self.fileSystem = fileSystem
    }

    func load() throws -> [JournalEntryBranchOutboxRecord] {
        switch try fileSystem.itemType(at: outboxRootURL) {
        case .missing:
            return []
        case .directory:
            break
        default:
            throw JournalRepositoryRecoveryError.blocked
        }
        let files = try fileSystem.contentsOfDirectory(at: outboxRootURL)
        guard files.count <= Self.maximumRecordCount else {
            throw JournalRepositoryRecoveryError.blocked
        }
        return try files.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let filename = url.lastPathComponent
                guard filename.hasSuffix(".json"),
                      let operationID = UUID(
                          uuidString: String(filename.dropLast(5))
                      ),
                      operationID.uuidString.lowercased()
                        == String(filename.dropLast(5)),
                      try fileSystem.itemType(at: url) == .regularFile else {
                    throw JournalRepositoryRecoveryError.blocked
                }
                let bytes = try fileSystem.readRegularFile(
                    at: url,
                    maximumBytes: Self.maximumRecordBytes
                )
                guard !bytes.isEmpty else {
                    throw JournalRepositoryRecoveryError.blocked
                }
                let record = try JournalEntryBranchOutboxRecord.decodeCanonical(
                    bytes
                )
                guard record.operationID == operationID else {
                    throw JournalRepositoryRecoveryError.blocked
                }
                return record
            }
    }

    func persist(_ record: JournalEntryBranchOutboxRecord) throws {
        let bytes = try record.canonicalJSONData()
        guard bytes.count <= Self.maximumRecordBytes else {
            throw JournalRepositoryRecoveryError.blocked
        }
        try prepareOutboxRoot()
        let destination = url(for: record.operationID)
        switch try fileSystem.itemType(at: destination) {
        case .missing:
            do {
                try fileSystem.writeNewRegularFile(bytes, to: destination)
            } catch {
                guard try fileSystem.itemType(at: destination) == .regularFile,
                      try fileSystem.readRegularFile(
                        at: destination,
                        maximumBytes: Self.maximumRecordBytes
                      ) == bytes else {
                    throw JournalRepositoryRecoveryError.blocked
                }
            }
        case .regularFile:
            guard try fileSystem.readRegularFile(
                at: destination,
                maximumBytes: Self.maximumRecordBytes
            ) == bytes else {
                throw JournalRepositoryRecoveryError.blocked
            }
        default:
            throw JournalRepositoryRecoveryError.blocked
        }
        try fileSystem.synchronizeRegularFile(at: destination)
        try fileSystem.synchronizeDirectory(at: outboxRootURL)
    }

    func remove(operationID: UUID) throws {
        let destination = url(for: operationID)
        switch try fileSystem.itemType(at: destination) {
        case .missing:
            return
        case .regularFile:
            try fileSystem.removeRegularFile(at: destination)
            try fileSystem.synchronizeDirectory(at: outboxRootURL)
        default:
            throw JournalRepositoryRecoveryError.blocked
        }
    }

    private var outboxRootURL: URL {
        recoveryRootURL.appendingPathComponent(
            "entry-branch-outbox-v1",
            isDirectory: true
        )
    }

    private func url(for operationID: UUID) -> URL {
        outboxRootURL.appendingPathComponent(
            "\(operationID.uuidString.lowercased()).json"
        )
    }

    private func prepareOutboxRoot() throws {
        switch try fileSystem.itemType(at: outboxRootURL) {
        case .missing:
            try fileSystem.createDirectory(at: outboxRootURL)
            try fileSystem.synchronizeDirectory(at: outboxRootURL)
            try fileSystem.synchronizeDirectory(at: recoveryRootURL)
        case .directory:
            break
        default:
            throw JournalRepositoryRecoveryError.blocked
        }
    }
}

/// Typed location for repository-private recovery state.
///
/// The final directory name is only an opaque `JournalRootID`; journal paths,
/// volume names, and device metadata are never encoded into the location or
/// persisted alongside it. Production callers use `applicationSupport(for:)`.
/// Tests in this module may inject a repositories root under `/tmp` through the
/// internal initializer; shipping callers can construct locations only through
/// `applicationSupport(for:)`.
public struct JournalRepositorySupportLocation: Hashable, Sendable {
    public let rootID: JournalRootID
    public let repositoriesRootURL: URL

    // Production locations retain the application-support directory as the
    // trusted namespace anchor and create every descendant relative to its
    // descriptor. Injected test locations retain the already-created
    // repositories directory itself as that anchor.
    private let namespaceAnchorURL: URL
    private let namespaceComponents: [String]
    private let repositoriesComponentIndex: Int?

    public var recoveryRootURL: URL {
        repositoriesRootURL.appendingPathComponent(rootID.opaqueValue, isDirectory: true)
    }

    init(rootID: JournalRootID, repositoriesRootURL: URL) throws {
        let standardized = repositoriesRootURL.standardizedFileURL
        guard repositoriesRootURL.isFileURL, standardized.path.hasPrefix("/") else {
            throw JournalRepositorySupportError.invalidRepositoriesRoot(
                repositoriesRootURL.absoluteString
            )
        }
        self.rootID = rootID
        self.repositoriesRootURL = standardized
        self.namespaceAnchorURL = standardized
        self.namespaceComponents = [rootID.opaqueValue]
        self.repositoriesComponentIndex = nil
    }

    private init(
        rootID: JournalRootID,
        applicationSupportURL: URL
    ) throws {
        let standardized = applicationSupportURL.standardizedFileURL
        guard applicationSupportURL.isFileURL, standardized.path.hasPrefix("/") else {
            throw JournalRepositorySupportError.invalidRepositoriesRoot(
                applicationSupportURL.absoluteString
            )
        }
        self.rootID = rootID
        self.namespaceAnchorURL = standardized
        self.namespaceComponents = ["LocalJournal", "Repositories", rootID.opaqueValue]
        self.repositoriesComponentIndex = 1
        self.repositoriesRootURL = standardized
            .appendingPathComponent("LocalJournal", isDirectory: true)
            .appendingPathComponent("Repositories", isDirectory: true)
    }

    public static func applicationSupport(
        for rootID: JournalRootID,
        fileManager: FileManager = .default
    ) throws -> JournalRepositorySupportLocation {
        guard let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw JournalRepositorySupportError.unavailableApplicationSupport
        }
        return try JournalRepositorySupportLocation(
            rootID: rootID,
            applicationSupportURL: applicationSupport
        )
    }

    /// Test seam for exercising the production namespace walk without
    /// redirecting the process's real Application Support directory.
    static func applicationSupport(
        for rootID: JournalRootID,
        applicationSupportURL: URL
    ) throws -> JournalRepositorySupportLocation {
        try JournalRepositorySupportLocation(
            rootID: rootID,
            applicationSupportURL: applicationSupportURL
        )
    }

    /// Creates only app-local support directories. Shipping callers cannot
    /// construct a location outside the application-support hierarchy.
    @discardableResult
    public func prepare(fileManager: FileManager = .default) throws -> URL {
        _ = fileManager // Retained for source compatibility; POSIX owns I/O.
        return try prepare(beforeFinalValidation: nil)
    }

    /// Deterministic test seam for replacing a pathname after all descriptor-
    /// relative writes but before the final namespace-binding validation.
    @discardableResult
    func prepare(
        beforeFinalValidation: (() throws -> Void)?
    ) throws -> URL {
        let anchor = try Self.openTrustedDirectory(at: namespaceAnchorURL)
        var retainedDescriptors = [anchor.descriptor]
        defer {
            for descriptor in retainedDescriptors.reversed() {
                _ = Darwin.close(descriptor)
            }
        }

        var bindings: [NamespaceBinding] = []
        var parentDescriptor = anchor.descriptor
        var diagnosticURL = namespaceAnchorURL

        // An injected repositories root is itself the trusted anchor. It is
        // safe to harden only after O_NOFOLLOW + lstat/fstat identity binding.
        if repositoriesComponentIndex == nil {
            try Self.restrictDirectoryPermissions(
                descriptor: anchor.descriptor,
                path: repositoriesRootURL.path
            )
            try Self.excludeRepositoriesFromBackup(
                descriptor: anchor.descriptor,
                path: repositoriesRootURL.path
            )
            try Self.synchronizeDirectory(
                descriptor: anchor.descriptor,
                path: repositoriesRootURL.path
            )
        }

        for (index, component) in namespaceComponents.enumerated() {
            diagnosticURL.appendPathComponent(component, isDirectory: true)
            let opened = try Self.openOrCreateDirectory(
                named: component,
                parentDescriptor: parentDescriptor,
                path: diagnosticURL.path
            )
            retainedDescriptors.append(opened.descriptor)
            bindings.append(
                NamespaceBinding(
                    parentDescriptor: parentDescriptor,
                    name: component,
                    descriptor: opened.descriptor,
                    identity: Self.identity(opened.information),
                    path: diagnosticURL.path
                )
            )

            try Self.restrictDirectoryPermissions(
                descriptor: opened.descriptor,
                path: diagnosticURL.path
            )
            if repositoriesComponentIndex == index {
                try Self.excludeRepositoriesFromBackup(
                    descriptor: opened.descriptor,
                    path: diagnosticURL.path
                )
            }
            try Self.synchronizeDirectory(
                descriptor: opened.descriptor,
                path: diagnosticURL.path
            )
            if opened.created {
                try Self.synchronizeDirectory(
                    descriptor: parentDescriptor,
                    path: diagnosticURL.deletingLastPathComponent().path
                )
            }
            parentDescriptor = opened.descriptor
        }

        try beforeFinalValidation?()
        try Self.validateTrustedDirectory(
            anchor,
            remainsAt: namespaceAnchorURL
        )
        for binding in bindings {
            try Self.validate(binding)
        }
        return recoveryRootURL
    }

    private struct OpenedDirectory {
        let descriptor: Int32
        let information: stat
        let created: Bool
    }

    private struct TrustedDirectory {
        let descriptor: Int32
        let identity: (UInt64, UInt64)
    }

    private struct NamespaceBinding {
        let parentDescriptor: Int32
        let name: String
        let descriptor: Int32
        let identity: (UInt64, UInt64)
        let path: String
    }

    private static func openTrustedDirectory(at url: URL) throws -> TrustedDirectory {
        guard let inspected = try inspect(url) else {
            throw JournalRepositorySupportError.unsafeSupportItem(
                path: url.path,
                actual: .missing
            )
        }
        guard itemType(inspected) == .directory else {
            throw JournalRepositorySupportError.unsafeSupportItem(
                path: url.path,
                actual: itemType(inspected)
            )
        }
        let descriptor: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else {
            throw JournalRepositorySupportError.supportIdentityChanged(path: url.path)
        }
        do {
            var opened = stat()
            guard Darwin.fstat(descriptor, &opened) == 0,
                  itemType(opened) == .directory,
                  identity(opened) == identity(inspected) else {
                throw JournalRepositorySupportError.supportIdentityChanged(path: url.path)
            }
            return TrustedDirectory(
                descriptor: descriptor,
                identity: identity(opened)
            )
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func openOrCreateDirectory(
        named name: String,
        parentDescriptor: Int32,
        path: String
    ) throws -> OpenedDirectory {
        var created = false
        var mkdirError: Int32 = 0
        let mkdirResult = name.withCString { pointer -> Int32 in
            let result = Darwin.mkdirat(parentDescriptor, pointer, mode_t(0o700))
            if result != 0 { mkdirError = errno }
            return result
        }
        if mkdirResult == 0 {
            created = true
        } else if mkdirError != EEXIST {
            throw JournalRepositorySupportError.supportIdentityChanged(path: path)
        }

        guard let inspected = try inspectAt(
            parentDescriptor: parentDescriptor,
            name: name,
            path: path
        ) else {
            throw JournalRepositorySupportError.supportIdentityChanged(path: path)
        }
        guard itemType(inspected) == .directory else {
            throw JournalRepositorySupportError.unsafeSupportItem(
                path: path,
                actual: itemType(inspected)
            )
        }

        let descriptor = name.withCString { pointer -> Int32 in
            Darwin.openat(
                parentDescriptor,
                pointer,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalRepositorySupportError.supportIdentityChanged(path: path)
        }
        do {
            var opened = stat()
            guard Darwin.fstat(descriptor, &opened) == 0,
                  itemType(opened) == .directory,
                  identity(opened) == identity(inspected) else {
                throw JournalRepositorySupportError.supportIdentityChanged(path: path)
            }
            return OpenedDirectory(
                descriptor: descriptor,
                information: opened,
                created: created
            )
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func validateTrustedDirectory(
        _ trusted: TrustedDirectory,
        remainsAt url: URL
    ) throws {
        let reopened = try openTrustedDirectory(at: url)
        defer { _ = Darwin.close(reopened.descriptor) }
        guard reopened.identity == trusted.identity else {
            throw JournalRepositorySupportError.supportIdentityChanged(path: url.path)
        }
    }

    private static func validate(_ binding: NamespaceBinding) throws {
        guard let current = try inspectAt(
            parentDescriptor: binding.parentDescriptor,
            name: binding.name,
            path: binding.path
        ), itemType(current) == .directory,
              identity(current) == binding.identity else {
            throw JournalRepositorySupportError.supportIdentityChanged(path: binding.path)
        }
        var retained = stat()
        guard Darwin.fstat(binding.descriptor, &retained) == 0,
              itemType(retained) == .directory,
              identity(retained) == binding.identity else {
            throw JournalRepositorySupportError.supportIdentityChanged(path: binding.path)
        }
    }

    private static func inspect(_ url: URL) throws -> stat? {
        var information = stat()
        var capturedErrno: Int32 = 0
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                capturedErrno = EINVAL
                return -1
            }
            let value = Darwin.lstat(path, &information)
            if value != 0 { capturedErrno = errno }
            return value
        }
        if result == 0 { return information }
        if capturedErrno == ENOENT { return nil }
        throw JournalRepositorySupportError.supportIdentityChanged(path: url.path)
    }

    private static func inspectAt(
        parentDescriptor: Int32,
        name: String,
        path: String
    ) throws -> stat? {
        var information = stat()
        var capturedErrno: Int32 = 0
        let result = name.withCString { pointer -> Int32 in
            let value = Darwin.fstatat(
                parentDescriptor,
                pointer,
                &information,
                AT_SYMLINK_NOFOLLOW
            )
            if value != 0 { capturedErrno = errno }
            return value
        }
        if result == 0 { return information }
        if capturedErrno == ENOENT { return nil }
        throw JournalRepositorySupportError.supportIdentityChanged(path: path)
    }

    private static func restrictDirectoryPermissions(
        descriptor: Int32,
        path: String
    ) throws {
        var capturedErrno: Int32 = 0
        let result = Darwin.fchmod(descriptor, S_IRWXU)
        if result != 0 { capturedErrno = errno }
        guard result == 0 else {
            throw JournalRepositorySupportError.permissionHardeningFailed(
                path: path,
                code: capturedErrno == 0 ? EIO : capturedErrno
            )
        }
    }

    private static func excludeRepositoriesFromBackup(
        descriptor: Int32,
        path: String
    ) throws {
        do {
            let propertyList = try PropertyListSerialization.data(
                fromPropertyList: "com.apple.backupd",
                format: .binary,
                options: 0
            )
            let attribute = "com.apple.metadata:com_apple_backup_excludeItem"
            var setError: Int32 = 0
            let setResult = attribute.withCString { name in
                propertyList.withUnsafeBytes { bytes -> Int32 in
                    let value = Darwin.fsetxattr(
                        descriptor,
                        name,
                        bytes.baseAddress,
                        bytes.count,
                        0,
                        0
                    )
                    if value != 0 { setError = errno }
                    return value
                }
            }
            guard setResult == 0 else {
                throw JournalRepositorySupportError.backupExclusionFailed(
                    path: path,
                    reason: "POSIX error \(setError == 0 ? EIO : setError)"
                )
            }

            var readError: Int32 = 0
            let observedSize = attribute.withCString { name -> Int in
                let value = Darwin.fgetxattr(descriptor, name, nil, 0, 0, 0)
                if value < 0 { readError = errno }
                return value
            }
            guard observedSize == propertyList.count else {
                throw JournalRepositorySupportError.backupExclusionFailed(
                    path: path,
                    reason: "the exclusion flag was not retained"
                )
            }
            var observed = Data(count: observedSize)
            let readSize = attribute.withCString { name in
                observed.withUnsafeMutableBytes { bytes -> Int in
                    let value = Darwin.fgetxattr(
                        descriptor,
                        name,
                        bytes.baseAddress,
                        bytes.count,
                        0,
                        0
                    )
                    if value < 0 { readError = errno }
                    return value
                }
            }
            guard readSize == observedSize, observed == propertyList else {
                throw JournalRepositorySupportError.backupExclusionFailed(
                    path: path,
                    reason: "the exclusion flag was not retained (POSIX error \(readError))"
                )
            }
        } catch let error as JournalRepositorySupportError {
            throw error
        } catch {
            throw JournalRepositorySupportError.backupExclusionFailed(
                path: path,
                reason: String(describing: error)
            )
        }
    }

    private static func synchronizeDirectory(
        descriptor: Int32,
        path: String
    ) throws {
        while Darwin.fsync(descriptor) != 0 {
            if errno == EINTR { continue }
            throw JournalRepositorySupportError.supportIdentityChanged(path: path)
        }
    }

    private static func identity(_ information: stat) -> (UInt64, UInt64) {
        (
            UInt64(bitPattern: Int64(information.st_dev)),
            UInt64(information.st_ino)
        )
    }

    private static func itemType(_ information: stat) -> JournalFileSystemItemType {
        switch information.st_mode & S_IFMT {
        case S_IFREG: return .regularFile
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        case S_IFIFO: return .fifo
        case S_IFSOCK: return .socket
        case S_IFCHR: return .characterDevice
        case S_IFBLK: return .blockDevice
        default: return .other
        }
    }
}

/// Production composition boundary for a root-anchored repository and its
/// app-local recovery state. It is deliberately separate from the read-only
/// `FileJournalRepository` API so the writer can adopt it without changing the
/// existing repository initializer in this phase.
public struct JournalRepositoryComposition: Sendable {
    public let journalRootURL: URL
    public let supportLocation: JournalRepositorySupportLocation

    // Module-internal so the production-access controller can reuse this exact
    // descriptor-rooted graph. No public initializer exposes these pieces for
    // ad-hoc writer composition.
    let canonicalFileSystem: POSIXJournalFileSystem
    let recoveryFileSystem: POSIXJournalFileSystem
    let repositoryLock: JournalRepositoryLock
    let transactionEngine: JournalTransactionEngine
    let branchLog: any JournalEventStore
    let branchOutbox: JournalEntryBranchOutboxStore
    let branchHistoryValidator: JournalWriterCapabilityHistoryValidator
    let canonicalAccessCoordinator: any JournalCanonicalAccessCoordinating

    init(
        journalRootURL: URL,
        supportLocation: JournalRepositorySupportLocation
    ) throws {
        try self.init(
            journalRootURL: journalRootURL,
            supportLocation: supportLocation,
            requiredRootID: nil,
            canonicalAccessCoordinator: nil
        )
    }

    init(
        journalRootURL: URL,
        supportLocation: JournalRepositorySupportLocation,
        requiredRootID: JournalRootID? = nil,
        canonicalAccessCoordinator injectedCanonicalAccessCoordinator:
            (any JournalCanonicalAccessCoordinating)?
    ) throws {
        let standardizedJournalRoot = journalRootURL.standardizedFileURL
        let requestedRecoveryRoot = supportLocation.recoveryRootURL.standardizedFileURL
        guard Self.rootsAreDisjoint(
            standardizedJournalRoot,
            requestedRecoveryRoot
        ), Self.rootsAreDisjoint(
            standardizedJournalRoot.resolvingSymlinksInPath().standardizedFileURL,
            requestedRecoveryRoot.resolvingSymlinksInPath().standardizedFileURL
        ) else {
            throw JournalRepositorySupportError.supportOverlapsJournal
        }
        let canonicalFileSystem = try POSIXJournalFileSystem(rootURL: standardizedJournalRoot)
        if let requiredRootID {
            guard supportLocation.rootID == requiredRootID,
                  canonicalFileSystem.rootIdentity.map({
                      JournalRootID(fileSystemRootIdentity: $0)
                  }) == requiredRootID else {
                throw JournalRepositorySupportError.rootBindingMismatch
            }
        }
        let recoveryRootURL = try supportLocation.prepare()
        let recoveryFileSystem = try POSIXJournalFileSystem(rootURL: recoveryRootURL)
        let repositoryLock = try JournalRepositoryLock(
            rootURL: journalRootURL,
            recoveryRootURL: recoveryRootURL
        )
        let committedMutationPublisher = try JournalCommittedMutationPublisherFactory
            .productionDefault(
                rootURL: standardizedJournalRoot,
                fileSystem: canonicalFileSystem
            )
        let transactionEngine = JournalTransactionEngine(
            rootURL: journalRootURL,
            recoveryRootURL: recoveryRootURL,
            canonicalFileSystem: canonicalFileSystem,
            recoveryFileSystem: recoveryFileSystem,
            committedMutationPublisher: committedMutationPublisher
        )
        let branchLog = try FileSystemJournalEventStore(
            rootURL: standardizedJournalRoot
        )
        let branchOutbox = JournalEntryBranchOutboxStore(
            recoveryRootURL: recoveryRootURL,
            fileSystem: recoveryFileSystem
        )
        let branchHistoryValidator = JournalWriterCapabilityHistoryValidator(
            rootURL: standardizedJournalRoot,
            localRootIdentityDigest: supportLocation.rootID.opaqueValue,
            fileSystem: canonicalFileSystem,
            witnessStore: try FileJournalWriterCapabilityWitnessStore(
                supportLocation: supportLocation
            )
        )
        let canonicalAccessCoordinator = try injectedCanonicalAccessCoordinator
            ?? NSFileCoordinatorJournalCanonicalAccess(
                rootURL: standardizedJournalRoot,
                fileSystem: canonicalFileSystem
            )

        self.journalRootURL = standardizedJournalRoot
        self.supportLocation = supportLocation
        self.canonicalFileSystem = canonicalFileSystem
        self.recoveryFileSystem = recoveryFileSystem
        self.repositoryLock = repositoryLock
        self.transactionEngine = transactionEngine
        self.branchLog = branchLog
        self.branchOutbox = branchOutbox
        self.branchHistoryValidator = branchHistoryValidator
        self.canonicalAccessCoordinator = canonicalAccessCoordinator
    }

    public static func production(
        journalRootURL: URL
    ) throws -> JournalRepositoryComposition {
        let rootID = try JournalRootID.descriptorAnchored(at: journalRootURL)
        return try JournalRepositoryComposition(
            journalRootURL: journalRootURL,
            supportLocation: .applicationSupport(for: rootID),
            requiredRootID: rootID,
            canonicalAccessCoordinator: nil
        )
    }

    /// The only general repository construction surface exposed to the app.
    /// Production remains read-only until the shared multi-device writer has
    /// a parent-linked conflict/merge protocol and is explicitly activated.
    public func makeReadOnlyRepository() -> FileJournalRepository {
        makeRepository()
    }

    /// Release UI tests exercise the v3 mutation path only inside one exact,
    /// task-owned Documents clone. The activation and unfenced binding are
    /// constructed here so shipping callers cannot synthesize either value or
    /// direct them at a real journal root.
    public func makeIsolatedUITestRepository(
        writerContext: JournalRepositoryWriterContext
    ) throws -> FileJournalRepository {
        #if UI_TEST_SUPPORT
        let environment = ProcessInfo.processInfo.environment
        let documentsURL = JournalStore.isolatedUITestDocumentsRootURL(
            environment: environment
        )
        guard let documentsURL,
              Self.isAllowedIsolatedUITestRoot(
                  journalRootURL,
                  environment: environment,
                  documentsURL: documentsURL
              ),
              Self.hasValidIsolatedUITestOwnershipMarker(
                  at: journalRootURL,
                  environment: environment
              ),
              writerContext.rootIdentityDigest == supportLocation.rootID.opaqueValue
        else {
            throw JournalRepositorySupportError.isolatedTestingWriterUnavailable
        }
        let acknowledgement = JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: writerContext.deviceIdentityDigest,
            appBuild: writerContext.currentBuild,
            protocolVersion: .branchSnapshotV4
        )
        let activation = JournalVersionedWriterActivation(
            rootIdentityDigest: supportLocation.rootID.opaqueValue,
            minimumCompatibleBuild: writerContext.currentBuild,
            requiredDeviceIdentityDigests: [writerContext.deviceIdentityDigest],
            acknowledgements: [acknowledgement],
            explicitApprovalID: UUID(),
            approvedAt: writerContext.clock.now()
        )
        return makeRepository(
            writerPolicy: .activated(activation),
            writerContext: writerContext,
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        #else
        _ = writerContext
        throw JournalRepositorySupportError.isolatedTestingWriterUnavailable
        #endif
    }

    func makeRepository(
        writerPolicy: JournalRepositoryWriterPolicy = .readOnlyCompatibility,
        writerContext: JournalRepositoryWriterContext? = nil,
        writerCapabilityBinding: JournalRepositoryWriterCapabilityBinding? = nil
    ) -> FileJournalRepository {
        FileJournalRepository(
            rootURL: journalRootURL,
            fileSystem: canonicalFileSystem,
            writerPolicy: writerPolicy,
            writerContext: writerContext,
            writerCapabilityBinding: writerCapabilityBinding,
            transactionCoordinator: transactionEngine,
            exclusiveLock: repositoryLock,
            eventStore: branchLog,
            branchOutbox: branchOutbox,
            branchHistoryValidator: branchHistoryValidator,
            canonicalAccessCoordinator: canonicalAccessCoordinator
        )
    }

    public func recoverPendingTransactions() async throws -> [JournalTransactionRecoveryRecord] {
        let plan = JournalCanonicalAccessPlan.recovery(rootURL: journalRootURL)
        return try await canonicalAccessCoordinator.coordinate(
            intents: plan.intents
        ) { updated in
            try validateCoordinatedCanonicalAccess(
                requested: plan.intents,
                updated: updated,
                rootURL: journalRootURL,
                fileSystem: canonicalFileSystem
            )
            return try repositoryLock.withLock {
                let records = try transactionEngine.recoverPendingTransactions()
                guard !records.contains(where: { record in
                    if case .blocked = record.outcome { return true }
                    return false
                }) else {
                    throw JournalRepositoryRecoveryError.blocked
                }
                return records
            }
        }
    }

    private static func rootsAreDisjoint(_ first: URL, _ second: URL) -> Bool {
        !contains(first, root: second) && !contains(second, root: first)
    }

    static func isAllowedIsolatedUITestRoot(
        _ journalRootURL: URL,
        environment: [String: String],
        documentsURL: URL
    ) -> Bool {
        #if UI_TEST_SUPPORT
        guard environment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] == "1",
              let rawSuffix = environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"],
              let rawToken = environment[
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"
              ]
        else { return false }
        let suffix = rawSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty,
              suffix.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics
                      .union(CharacterSet(charactersIn: "-"))
                      .contains($0)
              }),
              UUID(uuidString: token) != nil
        else { return false }

        var allowedNames = ["LocalJournalUITests-\(suffix)"]
        if environment["LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE"] == "1" {
            allowedNames.append("LocalJournalUITests-\(suffix)-TimelineClone")
        }
        let candidate = journalRootURL.standardizedFileURL.resolvingSymlinksInPath()
        return allowedNames.contains { name in
            let expected = documentsURL
                .appendingPathComponent(name, isDirectory: true)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            return candidate == expected
        }
        #else
        _ = journalRootURL
        _ = environment
        _ = documentsURL
        return false
        #endif
    }

    /// Claims a newly created, empty UI-test root or validates its existing
    /// ownership marker. A pre-existing journal with user data is never
    /// converted into a test-writable root merely because launch environment
    /// variables were supplied.
    @discardableResult
    public static func prepareIsolatedUITestOwnershipIfAllowed(
        at journalRootURL: URL
    ) throws -> Bool {
        #if UI_TEST_SUPPORT
        let environment = ProcessInfo.processInfo.environment
        guard let documentsURL = JournalStore.isolatedUITestDocumentsRootURL(
            environment: ProcessInfo.processInfo.environment
        ) else {
            return false
        }
        return try prepareIsolatedUITestOwnershipIfAllowed(
            at: journalRootURL,
            environment: environment,
            documentsURL: documentsURL
        )
        #else
        _ = journalRootURL
        return false
        #endif
    }

    /// Injectable form used only by Core checks so every fail-closed branch of
    /// the shipping UI-test writer gate can be exercised without depending on
    /// the test runner's real Documents directory or process environment.
    @discardableResult
    static func prepareIsolatedUITestOwnershipIfAllowed(
        at journalRootURL: URL,
        environment: [String: String],
        documentsURL: URL
    ) throws -> Bool {
        #if UI_TEST_SUPPORT
        guard isAllowedIsolatedUITestRoot(
            journalRootURL,
            environment: environment,
            documentsURL: documentsURL
        ),
              let markerData = isolatedUITestOwnershipMarkerData(
                  environment: environment
              ) else {
            return false
        }
        let root = journalRootURL.standardizedFileURL
        let fileSystem = try POSIXJournalFileSystem(rootURL: root)
        let markerURL = root.appendingPathComponent(
            ".localjournal-ui-test-owner-v1",
            isDirectory: false
        )
        switch try fileSystem.itemType(at: markerURL) {
        case .missing:
            guard try fileSystem.contentsOfDirectory(at: root).isEmpty else {
                throw JournalRepositorySupportError.isolatedTestingWriterUnavailable
            }
            try fileSystem.writeNewRegularFile(markerData, to: markerURL)
            try fileSystem.synchronizeRegularFile(at: markerURL)
            try fileSystem.synchronizeDirectory(at: root)
        case .regularFile:
            guard try fileSystem.readRegularFile(at: markerURL) == markerData else {
                throw JournalRepositorySupportError.isolatedTestingWriterUnavailable
            }
        default:
            throw JournalRepositorySupportError.isolatedTestingWriterUnavailable
        }
        return true
        #else
        _ = journalRootURL
        _ = environment
        _ = documentsURL
        return false
        #endif
    }

    private static func hasValidIsolatedUITestOwnershipMarker(
        at journalRootURL: URL,
        environment: [String: String]
    ) -> Bool {
        #if UI_TEST_SUPPORT
        guard let markerData = isolatedUITestOwnershipMarkerData(
            environment: environment
        ), let fileSystem = try? POSIXJournalFileSystem(rootURL: journalRootURL) else {
            return false
        }
        let markerURL = journalRootURL.standardizedFileURL.appendingPathComponent(
            ".localjournal-ui-test-owner-v1",
            isDirectory: false
        )
        guard (try? fileSystem.itemType(at: markerURL)) == .regularFile else {
            return false
        }
        return (try? fileSystem.readRegularFile(at: markerURL)) == markerData
        #else
        _ = journalRootURL
        _ = environment
        return false
        #endif
    }

    private static func isolatedUITestOwnershipMarkerData(
        environment: [String: String]
    ) -> Data? {
        #if UI_TEST_SUPPORT
        guard let rawSuffix = environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"],
              let rawToken = environment[
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"
              ] else { return nil }
        let suffix = rawSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tokenUUID = UUID(uuidString: token) else { return nil }
        return Data(
            "LocalJournalIsolatedUITestRootV1\n\(suffix)\n"
                .appending(tokenUUID.uuidString.lowercased())
                .appending("\n")
                .utf8
        )
        #else
        _ = environment
        return nil
        #endif
    }

    private static func contains(_ url: URL, root: URL) -> Bool {
        if url.path == root.path { return true }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix)
    }
}
