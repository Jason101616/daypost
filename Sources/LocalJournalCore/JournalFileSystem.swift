import Darwin
import Foundation

public enum JournalFileSystemItemType: String, Codable, Sendable {
    case missing
    case regularFile
    case directory
    case symbolicLink
    case fifo
    case socket
    case characterDevice
    case blockDevice
    case other
}

public enum JournalFileSystemError: Error, LocalizedError, Sendable {
    case invalidPath(String)
    case pathEscapesRoot(root: String, path: String)
    case rootUnavailable(String)
    case rootIdentityChanged(String)
    case unsafeAncestor(path: String, actual: JournalFileSystemItemType)
    case crossVolume(path: String)
    case unsafeLinkCount(path: String, count: UInt64)
    case posix(operation: String, path: String, code: Int32)
    case unexpectedItem(path: String, expected: String, actual: JournalFileSystemItemType)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let path):
            return "Invalid filesystem path: \(path)"
        case let .pathEscapesRoot(root, path):
            return "Path \(path) escapes anchored journal root \(root)"
        case .rootUnavailable(let path):
            return "Journal root is unavailable and will not be created: \(path)"
        case .rootIdentityChanged(let path):
            return "Journal root identity changed after it was anchored: \(path)"
        case let .unsafeAncestor(path, actual):
            return "Unsafe ancestor at \(path): \(actual.rawValue)"
        case .crossVolume(let path):
            return "Path crosses the anchored journal volume: \(path)"
        case let .unsafeLinkCount(path, count):
            return "Regular file at \(path) has unsafe link count \(count)"
        case let .posix(operation, path, code):
            return "\(operation) failed for \(path) (POSIX error \(code))"
        case let .unexpectedItem(path, expected, actual):
            return "Expected \(expected) at \(path), found \(actual.rawValue)"
        }
    }
}

/// Stable identity of the directory descriptor that anchors all journal I/O.
/// `volumeDevice` catches mount substitution; the filesystem ID also catches
/// unusual cases where a device number is reused across remounts.
public struct JournalFileSystemRootIdentity: Hashable, Sendable {
    public let volumeDevice: UInt64
    public let inode: UInt64
    public let fileSystemIDHigh: UInt32
    public let fileSystemIDLow: UInt32
    /// Directory incarnation material. Device/inode pairs can eventually be
    /// reused after deletion; birth time and the filesystem generation keep
    /// app-local recovery state from being rebound to that new directory.
    public let birthTimeSeconds: Int64
    public let birthTimeNanoseconds: Int64
    public let generation: UInt32

    public init(
        volumeDevice: UInt64,
        inode: UInt64,
        fileSystemIDHigh: UInt32,
        fileSystemIDLow: UInt32,
        birthTimeSeconds: Int64,
        birthTimeNanoseconds: Int64,
        generation: UInt32
    ) {
        self.volumeDevice = volumeDevice
        self.inode = inode
        self.fileSystemIDHigh = fileSystemIDHigh
        self.fileSystemIDLow = fileSystemIDLow
        self.birthTimeSeconds = birthTimeSeconds
        self.birthTimeNanoseconds = birthTimeNanoseconds
        self.generation = generation
    }
}

public enum JournalFileDurabilityMethod: Equatable, Sendable {
    case fullFSync
    /// Used only when the mounted filesystem explicitly reports that
    /// `F_FULLFSYNC` is unsupported. The original errno remains observable.
    case fsyncFallback(fullFSyncError: Int32)
}

/// Content-free durability evidence for the exact descriptor that was flushed.
/// Paths and journal filenames are deliberately absent.
public struct JournalFileDurabilityEvent: Equatable, Sendable {
    public let method: JournalFileDurabilityMethod
    public let volumeDevice: UInt64
    public let inode: UInt64

    public init(
        method: JournalFileDurabilityMethod,
        volumeDevice: UInt64,
        inode: UInt64
    ) {
        self.method = method
        self.volumeDevice = volumeDevice
        self.inode = inode
    }
}

/// The narrow filesystem surface used by `JournalTransactionEngine` and the
/// revision-aware repository.
///
/// Implementations must inspect path components without following symbolic
/// links. The production adapter binds an already-existing root directory FD,
/// verifies its device/inode/filesystem identity, and performs descendant work
/// through descriptor-relative POSIX calls.
public protocol JournalFileSystem: Sendable {
    func itemType(at url: URL) throws -> JournalFileSystemItemType
    func createDirectory(at url: URL) throws
    func contentsOfDirectory(at url: URL) throws -> [URL]
    func readRegularFile(at url: URL) throws -> Data
    func writeNewRegularFile(_ data: Data, to url: URL) throws
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws
    func removeRegularFile(at url: URL) throws
    func removeEmptyDirectory(at url: URL) throws
    func synchronizeRegularFile(at url: URL) throws
    func synchronizeDirectory(at url: URL) throws
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool?
}

/// Root-anchored POSIX filesystem adapter.
///
/// The default initializer binds lazily on the first `itemType(rootURL)` call,
/// matching existing repository and transaction construction. The explicit
/// initializer binds immediately. In both modes the root must already exist;
/// a missing root is remembered as unavailable and is never created later.
///
/// Every public operation validates the live root pathname before and after
/// work. Descendant resolution stays under the retained root FD and opens each
/// directory component with `openat(O_DIRECTORY | O_NOFOLLOW)`. Root/ancestor
/// replacement therefore either fails validation or leaves the operation on
/// the original trusted descriptor; it can never redirect work to a substitute
/// tree.
public struct POSIXJournalFileSystem: JournalFileSystem, Sendable {
    private let state: JournalPOSIXRootState

    public init() {
        self.state = JournalPOSIXRootState()
    }

    public init(
        rootURL: URL,
        durabilityObserver: (@Sendable (JournalFileDurabilityEvent) -> Void)? = nil
    ) throws {
        let state = JournalPOSIXRootState(durabilityObserver: durabilityObserver)
        try state.bindExplicitly(to: rootURL)
        self.state = state
    }

    /// Test-only seam for forcing the documented fallback and interposing a
    /// namespace race between `write` and descriptor sync.
    init(
        testingRootURL rootURL: URL,
        durabilityObserver: (@Sendable (JournalFileDurabilityEvent) -> Void)? = nil,
        beforeDurableSync: (@Sendable (URL) -> Void)? = nil,
        fullSyncAttempt: (@Sendable (Int32) -> Int32?)? = nil
    ) throws {
        let state = JournalPOSIXRootState(
            durabilityObserver: durabilityObserver,
            beforeDurableSync: beforeDurableSync,
            fullSyncAttempt: fullSyncAttempt
        )
        try state.bindExplicitly(to: rootURL)
        self.state = state
    }

    public var rootIdentity: JournalFileSystemRootIdentity? {
        state.rootIdentity
    }

    public var lastDurabilityEvent: JournalFileDurabilityEvent? {
        state.lastDurabilityEvent
    }

    public func itemType(at url: URL) throws -> JournalFileSystemItemType {
        switch try state.resolveForItemType(at: url) {
        case .terminal(let type):
            return type
        case .anchor(let anchor):
            let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
            return try performValidated(anchor: anchor) {
                try journalItemType(
                    at: components,
                    anchor: anchor,
                    diagnosticURL: url
                )
            }
        }
    }

    public func createDirectory(at url: URL) throws {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        try performValidated(anchor: anchor) {
            guard !components.isEmpty else { return }
            let parent = try journalOpenDirectory(
                components: Array(components.dropLast()),
                anchor: anchor
            )
            defer { _ = Darwin.close(parent) }
            let name = components.last!
            let path = journalDiagnosticPath(rootURL: anchor.rootURL, components: components)

            if let existing = try journalInspectAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path
            ) {
                guard journalItemType(existing) == .directory else {
                    throw JournalFileSystemError.unexpectedItem(
                        path: path,
                        expected: "directory",
                        actual: journalItemType(existing)
                    )
                }
                let descriptor = try journalOpenDirectoryAt(
                    parentDescriptor: parent,
                    name: name,
                    diagnosticPath: path,
                    anchor: anchor,
                    inspected: existing
                )
                _ = Darwin.close(descriptor)
                try journalValidateDirectoryPath(
                    components: Array(components.dropLast()),
                    retainedDescriptor: parent,
                    anchor: anchor
                )
                return
            }

            var capturedErrno: Int32 = 0
            let result = name.withCString { pointer -> Int32 in
                let result = Darwin.mkdirat(parent, pointer, S_IRWXU)
                if result != 0 { capturedErrno = errno }
                return result
            }
            if result != 0, capturedErrno != EEXIST {
                throw JournalFileSystemError.posix(
                    operation: "mkdirat",
                    path: path,
                    code: capturedErrno == 0 ? EIO : capturedErrno
                )
            }
            guard let created = try journalInspectAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path
            ), journalItemType(created) == .directory else {
                throw JournalFileSystemError.rootIdentityChanged(path)
            }
            let descriptor = try journalOpenDirectoryAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path,
                anchor: anchor,
                inspected: created
            )
            _ = Darwin.close(descriptor)
            try journalValidateDirectoryPath(
                components: Array(components.dropLast()),
                retainedDescriptor: parent,
                anchor: anchor
            )
        }
    }

    public func contentsOfDirectory(at url: URL) throws -> [URL] {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        return try performValidated(anchor: anchor) {
            let descriptor = try journalOpenDirectory(components: components, anchor: anchor)
            defer { _ = Darwin.close(descriptor) }
            let enumerationDescriptor = try journalDuplicateDescriptor(
                descriptor,
                diagnosticPath: url.path
            )
            guard let stream = fdopendir(enumerationDescriptor) else {
                let code = errno
                _ = Darwin.close(enumerationDescriptor)
                throw JournalFileSystemError.posix(
                    operation: "fdopendir",
                    path: url.path,
                    code: code == 0 ? EIO : code
                )
            }
            defer { _ = closedir(stream) }

            var children: [URL] = []
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 {
                        throw JournalFileSystemError.posix(
                            operation: "readdir",
                            path: url.path,
                            code: errno
                        )
                    }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name: String? = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(to: CChar.self, capacity: length + 1) {
                        String(validatingCString: $0)
                    }
                }
                guard let name else {
                    throw JournalFileSystemError.invalidPath("<non-UTF8 directory entry>")
                }
                if name == "." || name == ".." { continue }
                children.append(url.appendingPathComponent(name))
            }
            return children
        }
    }

    public func readRegularFile(at url: URL) throws -> Data {
        try readRegularFile(at: url, maximumBytes: nil)
    }

    /// Descriptor-rooted bounded read used for untrusted shared artifacts.
    /// The retained descriptor is size-checked before reading, the loop stops
    /// at `limit + 1`, and descriptor identity/size are revalidated afterward
    /// so a sparse or concurrently growing file cannot cause an unbounded
    /// allocation or be accepted as a stable snapshot.
    public func readRegularFile(at url: URL, maximumBytes limit: Int) throws -> Data {
        guard limit >= 0, limit < Int.max else {
            throw JournalFileSystemError.invalidPath("<invalid read limit>")
        }
        return try readRegularFile(at: url, maximumBytes: Optional(limit))
    }

    private func readRegularFile(at url: URL, maximumBytes limit: Int?) throws -> Data {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        return try performValidated(anchor: anchor) {
            let opened = try journalOpenRegularFile(components: components, anchor: anchor)
            defer { _ = Darwin.close(opened.descriptor) }

            if let limit, opened.information.st_size > off_t(limit) {
                throw JournalFileSystemError.posix(
                    operation: "bounded read",
                    path: url.path,
                    code: EFBIG
                )
            }

            var data = Data()
            if opened.information.st_size > 0 {
                let safeInitialCapacity = min(
                    UInt64(opened.information.st_size),
                    UInt64(limit.map { $0 + 1 } ?? 1024 * 1024)
                )
                data.reserveCapacity(Int(safeInitialCapacity))
            }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let remaining = limit.map { max(0, $0 + 1 - data.count) }
                if remaining == 0 {
                    throw JournalFileSystemError.posix(
                        operation: "bounded read",
                        path: url.path,
                        code: EFBIG
                    )
                }
                let requestCount = min(buffer.count, remaining ?? buffer.count)
                let count = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                    Darwin.read(opened.descriptor, rawBuffer.baseAddress, requestCount)
                }
                if count == 0 {
                    var finalInformation = stat()
                    guard Darwin.fstat(opened.descriptor, &finalInformation) == 0 else {
                        throw JournalFileSystemError.posix(
                            operation: "fstat after read",
                            path: url.path,
                            code: errno
                        )
                    }
                    guard journalFileIdentity(finalInformation)
                            == journalFileIdentity(opened.information),
                          finalInformation.st_size == opened.information.st_size,
                          Int64(finalInformation.st_mtimespec.tv_sec)
                            == Int64(opened.information.st_mtimespec.tv_sec),
                          Int64(finalInformation.st_mtimespec.tv_nsec)
                            == Int64(opened.information.st_mtimespec.tv_nsec)
                    else {
                        throw JournalFileSystemError.rootIdentityChanged(url.path)
                    }
                    return data
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw JournalFileSystemError.posix(
                        operation: "read",
                        path: url.path,
                        code: errno
                    )
                }
                data.append(contentsOf: buffer.prefix(count))
                if let limit, data.count > limit {
                    throw JournalFileSystemError.posix(
                        operation: "bounded read",
                        path: url.path,
                        code: EFBIG
                    )
                }
            }
        }
    }

    /// Content modification time of a regular file, or nil when the item is
    /// missing or not a regular file. Used only as an age signal; it never
    /// authenticates content.
    public func modificationDate(at url: URL) throws -> Date? {
        switch try state.resolveForItemType(at: url) {
        case .terminal:
            return nil
        case .anchor(let anchor):
            let components = try journalRelativeComponents(
                for: url,
                rootURL: anchor.rootURL
            )
            return try performValidated(anchor: anchor) {
                guard !components.isEmpty else { return nil }
                let parent = try journalOpenDirectory(
                    components: Array(components.dropLast()),
                    anchor: anchor
                )
                defer { _ = Darwin.close(parent) }
                guard let information = try journalInspectAt(
                    parentDescriptor: parent,
                    name: components.last!,
                    diagnosticPath: url.path
                ), journalItemType(information) == .regularFile else {
                    return nil
                }
                return Date(
                    timeIntervalSince1970:
                        TimeInterval(information.st_mtimespec.tv_sec)
                        + TimeInterval(information.st_mtimespec.tv_nsec)
                        / 1_000_000_000
                )
            }
        }
    }

    public func writeNewRegularFile(_ data: Data, to url: URL) throws {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        try performValidated(anchor: anchor) {
            guard !components.isEmpty else {
                throw JournalFileSystemError.invalidPath(url.path)
            }
            let parent = try journalOpenDirectory(
                components: Array(components.dropLast()),
                anchor: anchor
            )
            defer { _ = Darwin.close(parent) }
            let name = components.last!
            let path = journalDiagnosticPath(rootURL: anchor.rootURL, components: components)
            var capturedErrno: Int32 = 0
            let descriptor = name.withCString { pointer -> Int32 in
                let descriptor = Darwin.openat(
                    parent,
                    pointer,
                    O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                    S_IRUSR | S_IWUSR
                )
                if descriptor < 0 { capturedErrno = errno }
                return descriptor
            }
            guard descriptor >= 0 else {
                throw JournalFileSystemError.posix(
                    operation: "openat create file",
                    path: path,
                    code: capturedErrno == 0 ? EIO : capturedErrno
                )
            }

            var descriptorNeedsClose = true
            do {
                let information = try journalRequireRegularDescriptor(
                    descriptor,
                    path: path,
                    anchor: anchor
                )
                try journalWriteAll(data, descriptor: descriptor, path: path)

                state.runBeforeDurableSync(url: url)
                let method = try journalDurablySynchronizeNewFile(
                    descriptor,
                    path: path,
                    fullSyncAttempt: state.fullSyncAttempt
                )
                state.recordDurability(
                    JournalFileDurabilityEvent(
                        method: method,
                        volumeDevice: journalDevice(information),
                        inode: UInt64(information.st_ino)
                    )
                )

                guard let installed = try journalInspectAt(
                    parentDescriptor: parent,
                    name: name,
                    diagnosticPath: path
                ), journalFileIdentity(installed) == journalFileIdentity(information) else {
                    throw JournalFileSystemError.rootIdentityChanged(path)
                }
                try journalValidateDirectoryPath(
                    components: Array(components.dropLast()),
                    retainedDescriptor: parent,
                    anchor: anchor
                )
                let closeResult = Darwin.close(descriptor)
                // Never retry `close`: after an error POSIX does not provide a
                // portable way to know whether the descriptor number is still
                // owned, and a retry could close an unrelated reused FD.
                descriptorNeedsClose = false
                guard closeResult == 0 else {
                    throw JournalFileSystemError.posix(
                        operation: "close durable file",
                        path: path,
                        code: errno
                    )
                }
            } catch {
                if descriptorNeedsClose {
                    _ = Darwin.close(descriptor)
                }
                throw error
            }
        }
    }

    public func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        let anchor = try state.requireAnchor(for: sourceURL)
        let sourceComponents = try journalRelativeComponents(
            for: sourceURL,
            rootURL: anchor.rootURL
        )
        let destinationComponents = try journalRelativeComponents(
            for: destinationURL,
            rootURL: anchor.rootURL
        )
        try performValidated(anchor: anchor) {
            guard !sourceComponents.isEmpty, !destinationComponents.isEmpty else {
                throw JournalFileSystemError.invalidPath(
                    "\(sourceURL.path) -> \(destinationURL.path)"
                )
            }
            if sourceComponents == destinationComponents {
                let opened = try journalOpenRegularFile(
                    components: sourceComponents,
                    anchor: anchor
                )
                _ = Darwin.close(opened.descriptor)
                return
            }

            let sourceParent = try journalOpenDirectory(
                components: Array(sourceComponents.dropLast()),
                anchor: anchor
            )
            defer { _ = Darwin.close(sourceParent) }
            let destinationParent = try journalOpenDirectory(
                components: Array(destinationComponents.dropLast()),
                anchor: anchor
            )
            defer { _ = Darwin.close(destinationParent) }
            let sourceName = sourceComponents.last!
            let destinationName = destinationComponents.last!
            let sourcePath = journalDiagnosticPath(
                rootURL: anchor.rootURL,
                components: sourceComponents
            )
            let destinationPath = journalDiagnosticPath(
                rootURL: anchor.rootURL,
                components: destinationComponents
            )

            let source = try journalOpenRegularFileAt(
                parentDescriptor: sourceParent,
                name: sourceName,
                diagnosticPath: sourcePath,
                anchor: anchor
            )
            defer { _ = Darwin.close(source.descriptor) }
            if let destination = try journalInspectAt(
                parentDescriptor: destinationParent,
                name: destinationName,
                diagnosticPath: destinationPath
            ) {
                guard journalItemType(destination) == .regularFile else {
                    throw JournalFileSystemError.unexpectedItem(
                        path: destinationPath,
                        expected: "missing or regular file",
                        actual: journalItemType(destination)
                    )
                }
                let openedDestination = try journalOpenRegularFileAt(
                    parentDescriptor: destinationParent,
                    name: destinationName,
                    diagnosticPath: destinationPath,
                    anchor: anchor
                )
                _ = Darwin.close(openedDestination.descriptor)
            }

            var capturedErrno: Int32 = 0
            let result = sourceName.withCString { sourcePointer in
                destinationName.withCString { destinationPointer -> Int32 in
                    let result = Darwin.renameat(
                        sourceParent,
                        sourcePointer,
                        destinationParent,
                        destinationPointer
                    )
                    if result != 0 { capturedErrno = errno }
                    return result
                }
            }
            guard result == 0 else {
                throw JournalFileSystemError.posix(
                    operation: "renameat",
                    path: "\(sourcePath) -> \(destinationPath)",
                    code: capturedErrno == 0 ? EIO : capturedErrno
                )
            }

            guard try journalInspectAt(
                parentDescriptor: sourceParent,
                name: sourceName,
                diagnosticPath: sourcePath
            ) == nil,
            let installed = try journalInspectAt(
                parentDescriptor: destinationParent,
                name: destinationName,
                diagnosticPath: destinationPath
            ), journalFileIdentity(installed) == journalFileIdentity(source.information) else {
                throw JournalFileSystemError.rootIdentityChanged(destinationPath)
            }
            try journalValidateDirectoryPath(
                components: Array(sourceComponents.dropLast()),
                retainedDescriptor: sourceParent,
                anchor: anchor
            )
            try journalValidateDirectoryPath(
                components: Array(destinationComponents.dropLast()),
                retainedDescriptor: destinationParent,
                anchor: anchor
            )
        }
    }

    public func removeRegularFile(at url: URL) throws {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        try performValidated(anchor: anchor) {
            guard !components.isEmpty else {
                throw JournalFileSystemError.invalidPath(url.path)
            }
            let parent = try journalOpenDirectory(
                components: Array(components.dropLast()),
                anchor: anchor
            )
            defer { _ = Darwin.close(parent) }
            let name = components.last!
            let path = journalDiagnosticPath(rootURL: anchor.rootURL, components: components)
            let opened = try journalOpenRegularFileAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path,
                anchor: anchor
            )
            defer { _ = Darwin.close(opened.descriptor) }

            try journalUnlinkAt(
                parentDescriptor: parent,
                name: name,
                flags: 0,
                operation: "unlinkat",
                path: path
            )
            guard try journalInspectAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path
            ) == nil else {
                throw JournalFileSystemError.rootIdentityChanged(path)
            }
            var after = stat()
            guard fstat(opened.descriptor, &after) == 0 else {
                throw JournalFileSystemError.posix(
                    operation: "fstat after unlink",
                    path: path,
                    code: errno
                )
            }
            guard journalFileIdentity(after) == journalFileIdentity(opened.information),
                  after.st_nlink == 0 else {
                throw JournalFileSystemError.rootIdentityChanged(path)
            }
            try journalValidateDirectoryPath(
                components: Array(components.dropLast()),
                retainedDescriptor: parent,
                anchor: anchor
            )
        }
    }

    public func removeEmptyDirectory(at url: URL) throws {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        try performValidated(anchor: anchor) {
            guard !components.isEmpty else {
                throw JournalFileSystemError.invalidPath(url.path)
            }
            let parent = try journalOpenDirectory(
                components: Array(components.dropLast()),
                anchor: anchor
            )
            defer { _ = Darwin.close(parent) }
            let name = components.last!
            let path = journalDiagnosticPath(rootURL: anchor.rootURL, components: components)
            guard let inspected = try journalInspectAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path
            ), journalItemType(inspected) == .directory else {
                throw JournalFileSystemError.unexpectedItem(
                    path: path,
                    expected: "directory",
                    actual: try journalInspectAt(
                        parentDescriptor: parent,
                        name: name,
                        diagnosticPath: path
                    ).map(journalItemType) ?? .missing
                )
            }
            let opened = try journalOpenDirectoryAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path,
                anchor: anchor,
                inspected: inspected
            )
            defer { _ = Darwin.close(opened) }
            try journalUnlinkAt(
                parentDescriptor: parent,
                name: name,
                flags: AT_REMOVEDIR,
                operation: "unlinkat directory",
                path: path
            )
            guard try journalInspectAt(
                parentDescriptor: parent,
                name: name,
                diagnosticPath: path
            ) == nil else {
                throw JournalFileSystemError.rootIdentityChanged(path)
            }
            try journalValidateDirectoryPath(
                components: Array(components.dropLast()),
                retainedDescriptor: parent,
                anchor: anchor
            )
        }
    }

    public func synchronizeRegularFile(at url: URL) throws {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        try performValidated(anchor: anchor) {
            let opened = try journalOpenRegularFile(components: components, anchor: anchor)
            defer { _ = Darwin.close(opened.descriptor) }
            try journalFSync(opened.descriptor, operation: "fsync file", path: url.path)
        }
    }

    public func synchronizeDirectory(at url: URL) throws {
        let anchor = try state.requireAnchor(for: url)
        let components = try journalRelativeComponents(for: url, rootURL: anchor.rootURL)
        try performValidated(anchor: anchor) {
            let descriptor = try journalOpenDirectory(components: components, anchor: anchor)
            defer { _ = Darwin.close(descriptor) }
            try journalFSync(descriptor, operation: "fsync directory", path: url.path)
        }
    }

    public func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        guard let anchor = try? state.requireAnchor(for: url),
              (try? journalRelativeComponents(for: url, rootURL: anchor.rootURL)) != nil,
              (try? state.validate(anchor)) != nil else {
            return nil
        }
        errno = 0
        let value = fpathconf(anchor.descriptor, _PC_CASE_SENSITIVE)
        guard (try? state.validate(anchor)) != nil else { return nil }
        if value == 1 { return true }
        if value == 0 { return false }
        return nil
    }

    private func performValidated<T>(
        anchor: JournalPOSIXRootAnchor,
        _ operation: () throws -> T
    ) throws -> T {
        try state.validate(anchor)
        let result: Result<T, Error>
        do {
            result = .success(try operation())
        } catch {
            result = .failure(error)
        }
        // A root swap is the higher-priority failure because continuing against
        // a replacement namespace would invalidate transaction assumptions.
        try state.validate(anchor)
        return try result.get()
    }
}

private enum JournalPOSIXRootResolution {
    case anchor(JournalPOSIXRootAnchor)
    case terminal(JournalFileSystemItemType)
}

private struct JournalPOSIXRootAnchor: Sendable {
    let rootURL: URL
    let descriptor: Int32
    let identity: JournalFileSystemRootIdentity
}

private enum JournalPOSIXOpenRootResult {
    case anchor(JournalPOSIXRootAnchor)
    case missing(URL)
    case nonDirectory(URL, JournalFileSystemItemType)
}

private final class JournalPOSIXRootState: @unchecked Sendable {
    private enum Binding {
        case unbound
        case missing(URL)
        case nonDirectory(URL, JournalFileSystemItemType)
        case anchored(JournalPOSIXRootAnchor)
    }

    private let lock = NSLock()
    private var binding: Binding = .unbound
    private var durabilityEvent: JournalFileDurabilityEvent?
    private let durabilityObserver: (@Sendable (JournalFileDurabilityEvent) -> Void)?
    private let beforeDurableSync: (@Sendable (URL) -> Void)?
    let fullSyncAttempt: @Sendable (Int32) -> Int32?
    private let ownerPID = getpid()

    init(
        durabilityObserver: (@Sendable (JournalFileDurabilityEvent) -> Void)? = nil,
        beforeDurableSync: (@Sendable (URL) -> Void)? = nil,
        fullSyncAttempt: (@Sendable (Int32) -> Int32?)? = nil
    ) {
        self.durabilityObserver = durabilityObserver
        self.beforeDurableSync = beforeDurableSync
        self.fullSyncAttempt = fullSyncAttempt ?? { descriptor in
            journalAttemptFullFSync(descriptor)
        }
    }

    deinit {
        let descriptor: Int32? = lock.withLock {
            guard case .anchored(let anchor) = binding else { return nil }
            return anchor.descriptor
        }
        if let descriptor { _ = Darwin.close(descriptor) }
    }

    var rootIdentity: JournalFileSystemRootIdentity? {
        lock.withLock {
            guard case .anchored(let anchor) = binding else { return nil }
            return anchor.identity
        }
    }

    var lastDurabilityEvent: JournalFileDurabilityEvent? {
        lock.withLock { durabilityEvent }
    }

    func bindExplicitly(to url: URL) throws {
        let result = try journalOpenRoot(url)
        try lock.withLock {
            guard case .unbound = binding else {
                throw JournalFileSystemError.rootIdentityChanged(url.path)
            }
            switch result {
            case .anchor(let anchor):
                binding = .anchored(anchor)
            case .missing(let normalizedURL):
                binding = .missing(normalizedURL)
                throw JournalFileSystemError.rootUnavailable(normalizedURL.path)
            case let .nonDirectory(normalizedURL, type):
                binding = .nonDirectory(normalizedURL, type)
                throw JournalFileSystemError.unexpectedItem(
                    path: normalizedURL.path,
                    expected: "existing directory",
                    actual: type
                )
            }
        }
        guard case .anchor(let anchor) = result else { return }
        do {
            try validate(anchor)
        } catch {
            lock.withLock { binding = .unbound }
            _ = Darwin.close(anchor.descriptor)
            throw error
        }
    }

    func resolveForItemType(at url: URL) throws -> JournalPOSIXRootResolution {
        let existing: Binding? = lock.withLock {
            if case .unbound = binding { return nil }
            return binding
        }
        if let existing {
            return try resolution(for: existing, candidateURL: url)
        }

        let opened = try journalOpenRoot(url)
        let installed: Binding = lock.withLock {
            if case .unbound = binding {
                switch opened {
                case .anchor(let anchor): binding = .anchored(anchor)
                case .missing(let normalizedURL): binding = .missing(normalizedURL)
                case let .nonDirectory(normalizedURL, type):
                    binding = .nonDirectory(normalizedURL, type)
                }
                return binding
            }
            // Another thread won the lazy bind. Its anchor is authoritative.
            if case .anchor(let losingAnchor) = opened {
                _ = Darwin.close(losingAnchor.descriptor)
            }
            return binding
        }
        return try resolution(for: installed, candidateURL: url)
    }

    func requireAnchor(for url: URL) throws -> JournalPOSIXRootAnchor {
        switch try resolveForItemType(at: url) {
        case .anchor(let anchor): return anchor
        case .terminal:
            let normalized = try journalNormalizedAbsoluteURL(url)
            throw JournalFileSystemError.rootUnavailable(normalized.path)
        }
    }

    func validate(_ anchor: JournalPOSIXRootAnchor) throws {
        guard getpid() == ownerPID else {
            throw JournalFileSystemError.rootIdentityChanged(anchor.rootURL.path)
        }
        var retainedInformation = stat()
        guard fstat(anchor.descriptor, &retainedInformation) == 0 else {
            throw JournalFileSystemError.posix(
                operation: "fstat retained root",
                path: anchor.rootURL.path,
                code: errno
            )
        }
        let retainedIdentity = try journalRootIdentity(
            descriptor: anchor.descriptor,
            information: retainedInformation,
            path: anchor.rootURL.path
        )
        guard retainedIdentity == anchor.identity else {
            throw JournalFileSystemError.rootIdentityChanged(anchor.rootURL.path)
        }

        switch try journalOpenRoot(anchor.rootURL) {
        case .anchor(let reopened):
            defer { _ = Darwin.close(reopened.descriptor) }
            guard reopened.identity == anchor.identity else {
                throw JournalFileSystemError.rootIdentityChanged(anchor.rootURL.path)
            }
        case .missing, .nonDirectory:
            throw JournalFileSystemError.rootIdentityChanged(anchor.rootURL.path)
        }
    }

    func runBeforeDurableSync(url: URL) {
        beforeDurableSync?(url)
    }

    func recordDurability(_ event: JournalFileDurabilityEvent) {
        lock.withLock { durabilityEvent = event }
        durabilityObserver?(event)
    }

    private func resolution(
        for binding: Binding,
        candidateURL: URL
    ) throws -> JournalPOSIXRootResolution {
        switch binding {
        case .unbound:
            throw JournalFileSystemError.rootUnavailable(candidateURL.path)
        case .anchored(let anchor):
            return .anchor(anchor)
        case .missing(let rootURL):
            let normalized = try journalNormalizedAbsoluteURL(candidateURL)
            guard normalized == rootURL else {
                throw JournalFileSystemError.pathEscapesRoot(
                    root: rootURL.path,
                    path: normalized.path
                )
            }
            return .terminal(.missing)
        case let .nonDirectory(rootURL, type):
            let normalized = try journalNormalizedAbsoluteURL(candidateURL)
            guard normalized == rootURL else {
                throw JournalFileSystemError.pathEscapesRoot(
                    root: rootURL.path,
                    path: normalized.path
                )
            }
            return .terminal(type)
        }
    }
}

private func journalNormalizedAbsoluteURL(_ suppliedURL: URL) throws -> URL {
    guard suppliedURL.isFileURL, suppliedURL.path.hasPrefix("/") else {
        throw JournalFileSystemError.invalidPath(suppliedURL.absoluteString)
    }
    let rawComponents = suppliedURL.pathComponents
    guard !rawComponents.contains("."), !rawComponents.contains(".."),
          !suppliedURL.path.unicodeScalars.contains("\0") else {
        throw JournalFileSystemError.invalidPath(suppliedURL.path)
    }

    let standardized = suppliedURL.standardizedFileURL
    let path = standardized.path
    let canonicalPath: String
    // Darwin exposes stable, root-owned compatibility symlinks for `/var` and
    // `/tmp`. FileManager and iOS container URLs commonly use `/var`; normalize
    // those two trusted aliases before component-by-component no-follow open.
    if path == "/var" || path.hasPrefix("/var/") {
        canonicalPath = "/private" + path
    } else if path == "/tmp" || path.hasPrefix("/tmp/") {
        canonicalPath = "/private" + path
    } else {
        canonicalPath = path
    }
    // Do not call `standardizedFileURL` again here: Foundation intentionally
    // rewrites `/private/var` back to the compatibility `/var` symlink.
    return URL(fileURLWithPath: canonicalPath, isDirectory: suppliedURL.hasDirectoryPath)
}

private func journalRelativeComponents(for url: URL, rootURL: URL) throws -> [String] {
    let normalized = try journalNormalizedAbsoluteURL(url)
    let root = try journalNormalizedAbsoluteURL(rootURL)
    let candidateComponents = normalized.pathComponents
    let rootComponents = root.pathComponents
    guard candidateComponents.count >= rootComponents.count,
          Array(candidateComponents.prefix(rootComponents.count)) == rootComponents else {
        throw JournalFileSystemError.pathEscapesRoot(
            root: root.path,
            path: normalized.path
        )
    }
    let relative = Array(candidateComponents.dropFirst(rootComponents.count))
    for component in relative {
        guard !component.isEmpty, component != ".", component != "..",
              !component.contains("/"), !component.unicodeScalars.contains("\0") else {
            throw JournalFileSystemError.invalidPath(normalized.path)
        }
    }
    return relative
}

/// `url(forUbiquityContainerIdentifier:)` is a round trip to the iCloud
/// daemon, and every validated file operation reopened the root through it
/// twice (about ten lookups for one cold entry read). The URL is only the
/// sandbox-authorized starting point of the walk; root identity is proven
/// by the reopened descriptor. So a resolved URL is reused for a moment:
/// nil is never cached, and the short lifetime keeps a vanished container
/// failing closed within seconds, as before.
final class JournalUbiquityContainerURLCache: @unchecked Sendable {
    static let shared = JournalUbiquityContainerURLCache()

    private let lock = NSLock()
    private let lifetimeNanoseconds: UInt64
    private let now: @Sendable () -> UInt64
    private var cached: (url: URL, resolvedAt: UInt64)?

    init(
        lifetimeNanoseconds: UInt64 = 2_000_000_000,
        now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.lifetimeNanoseconds = lifetimeNanoseconds
        self.now = now
    }

    func url(resolve: () -> URL?) -> URL? {
        let requestedAt = now()
        if let cached = lock.withLock({ cached }),
           requestedAt >= cached.resolvedAt,
           requestedAt - cached.resolvedAt < lifetimeNanoseconds {
            return cached.url
        }
        let resolved = resolve()
        lock.withLock {
            cached = resolved.map { ($0, requestedAt) }
        }
        return resolved
    }
}

private func journalOpenRoot(_ suppliedURL: URL) throws -> JournalPOSIXOpenRootResult {
    let rootURL = try journalNormalizedAbsoluteURL(suppliedURL)
    let appUbiquityDirectoryName = JournalStore
        .iCloudMobileDocumentsDirectoryName(
            for: JournalStore.iCloudContainerIdentifier
        )
    if rootURL.pathComponents.contains(appUbiquityDirectoryName),
       let ubiquityContainer = JournalUbiquityContainerURLCache.shared.url(resolve: {
           FileManager.default.url(
               forUbiquityContainerIdentifier: JournalStore.iCloudContainerIdentifier
           )
       }), let containerResult = try journalOpenAuthorizedContainerRootIfApplicable(
        rootURL,
        authorizedContainerURL: ubiquityContainer,
        operationLabel: "ubiquity container"
    ) {
        return containerResult
    }
    if let containerResult = try journalOpenAuthorizedContainerRootIfApplicable(
        rootURL,
        authorizedContainerURL: URL(
            fileURLWithPath: NSHomeDirectory(),
            isDirectory: true
        ),
        operationLabel: "app home"
    ) {
        return containerResult
    }
    let components = rootURL.pathComponents.filter { $0 != "/" }
    var capturedErrno: Int32 = 0
    var descriptor = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else {
        throw JournalFileSystemError.posix(
            operation: "open filesystem root",
            path: "/",
            code: errno
        )
    }

    if components.isEmpty {
        do {
            return .anchor(try journalMakeRootAnchor(rootURL: rootURL, descriptor: descriptor))
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    var traversed: [String] = []
    for (index, component) in components.enumerated() {
        traversed.append(component)
        let path = "/" + traversed.joined(separator: "/")
        guard let inspected = try journalInspectAt(
            parentDescriptor: descriptor,
            name: component,
            diagnosticPath: path
        ) else {
            _ = Darwin.close(descriptor)
            return .missing(rootURL)
        }
        let type = journalItemType(inspected)
        guard type == .directory else {
            _ = Darwin.close(descriptor)
            if index == components.count - 1 {
                return .nonDirectory(rootURL, type)
            }
            throw JournalFileSystemError.unsafeAncestor(path: path, actual: type)
        }

        let nextDescriptor = component.withCString { pointer -> Int32 in
            let result = Darwin.openat(
                descriptor,
                pointer,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            if result < 0 { capturedErrno = errno }
            return result
        }
        guard nextDescriptor >= 0 else {
            _ = Darwin.close(descriptor)
            throw JournalFileSystemError.posix(
                operation: "openat root component",
                path: path,
                code: capturedErrno == 0 ? EIO : capturedErrno
            )
        }
        do {
            var opened = stat()
            guard fstat(nextDescriptor, &opened) == 0 else {
                throw JournalFileSystemError.posix(
                    operation: "fstat root component",
                    path: path,
                    code: errno
                )
            }
            guard journalItemType(opened) == .directory,
                  journalFileIdentity(opened) == journalFileIdentity(inspected) else {
                throw JournalFileSystemError.rootIdentityChanged(path)
            }
        } catch {
            _ = Darwin.close(nextDescriptor)
            _ = Darwin.close(descriptor)
            throw error
        }
        _ = Darwin.close(descriptor)
        descriptor = nextDescriptor
    }

    do {
        return .anchor(try journalMakeRootAnchor(rootURL: rootURL, descriptor: descriptor))
    } catch {
        _ = Darwin.close(descriptor)
        throw error
    }
}

/// Sandboxed Apple-platform apps receive capabilities for their app home and
/// signed ubiquity container, but not for every ancestor from `/`. Start from
/// an exact OS-provided capability root and retain component-by-component
/// `O_NOFOLLOW` checks for every journal descendant. A caller-supplied path can
/// never select this path; the anchor always comes from Foundation.
private func journalOpenAuthorizedContainerRootIfApplicable(
    _ rootURL: URL,
    authorizedContainerURL: URL,
    operationLabel: String
) throws -> JournalPOSIXOpenRootResult? {
    let containerURL = try journalNormalizedAbsoluteURL(authorizedContainerURL)
    let containerPath = containerURL.path.hasSuffix("/")
        ? String(containerURL.path.dropLast())
        : containerURL.path
    guard rootURL.path == containerPath
            || rootURL.path.hasPrefix(containerPath + "/") else {
        return nil
    }

    let relativeComponents = Array(
        rootURL.pathComponents.dropFirst(containerURL.pathComponents.count)
    )
    var capturedErrno: Int32 = 0
    var descriptor = Darwin.open(
        containerURL.path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    )
    guard descriptor >= 0 else {
        throw JournalFileSystemError.posix(
            operation: "open \(operationLabel)",
            path: containerURL.path,
            code: errno
        )
    }

    if relativeComponents.isEmpty {
        do {
            return .anchor(
                try journalMakeRootAnchor(rootURL: rootURL, descriptor: descriptor)
            )
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    var traversed = containerURL.pathComponents.filter { $0 != "/" }
    for (index, component) in relativeComponents.enumerated() {
        traversed.append(component)
        let path = "/" + traversed.joined(separator: "/")
        guard let inspected = try journalInspectAt(
            parentDescriptor: descriptor,
            name: component,
            diagnosticPath: path
        ) else {
            _ = Darwin.close(descriptor)
            return .missing(rootURL)
        }
        let type = journalItemType(inspected)
        guard type == .directory else {
            _ = Darwin.close(descriptor)
            if index == relativeComponents.count - 1 {
                return .nonDirectory(rootURL, type)
            }
            throw JournalFileSystemError.unsafeAncestor(path: path, actual: type)
        }

        let nextDescriptor = component.withCString { pointer -> Int32 in
            let result = Darwin.openat(
                descriptor,
                pointer,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            if result < 0 { capturedErrno = errno }
            return result
        }
        guard nextDescriptor >= 0 else {
            _ = Darwin.close(descriptor)
            throw JournalFileSystemError.posix(
                operation: "openat \(operationLabel) root component",
                path: path,
                code: capturedErrno == 0 ? EIO : capturedErrno
            )
        }
        do {
            var opened = stat()
            guard fstat(nextDescriptor, &opened) == 0 else {
                throw JournalFileSystemError.posix(
                    operation: "fstat \(operationLabel) root component",
                    path: path,
                    code: errno
                )
            }
            guard journalItemType(opened) == .directory,
                  journalFileIdentity(opened) == journalFileIdentity(inspected) else {
                throw JournalFileSystemError.rootIdentityChanged(path)
            }
        } catch {
            _ = Darwin.close(nextDescriptor)
            _ = Darwin.close(descriptor)
            throw error
        }
        _ = Darwin.close(descriptor)
        descriptor = nextDescriptor
    }

    do {
        return .anchor(
            try journalMakeRootAnchor(rootURL: rootURL, descriptor: descriptor)
        )
    } catch {
        _ = Darwin.close(descriptor)
        throw error
    }
}

private func journalMakeRootAnchor(
    rootURL: URL,
    descriptor: Int32
) throws -> JournalPOSIXRootAnchor {
    var information = stat()
    guard fstat(descriptor, &information) == 0 else {
        throw JournalFileSystemError.posix(
            operation: "fstat journal root",
            path: rootURL.path,
            code: errno
        )
    }
    guard journalItemType(information) == .directory else {
        throw JournalFileSystemError.unexpectedItem(
            path: rootURL.path,
            expected: "directory",
            actual: journalItemType(information)
        )
    }
    return JournalPOSIXRootAnchor(
        rootURL: rootURL,
        descriptor: descriptor,
        identity: try journalRootIdentity(
            descriptor: descriptor,
            information: information,
            path: rootURL.path
        )
    )
}

private func journalRootIdentity(
    descriptor: Int32,
    information: stat,
    path: String
) throws -> JournalFileSystemRootIdentity {
    var fileSystem = statfs()
    guard fstatfs(descriptor, &fileSystem) == 0 else {
        throw JournalFileSystemError.posix(
            operation: "fstatfs journal root",
            path: path,
            code: errno
        )
    }
    return JournalFileSystemRootIdentity(
        volumeDevice: journalDevice(information),
        inode: UInt64(information.st_ino),
        fileSystemIDHigh: UInt32(bitPattern: fileSystem.f_fsid.val.0),
        fileSystemIDLow: UInt32(bitPattern: fileSystem.f_fsid.val.1),
        birthTimeSeconds: Int64(information.st_birthtimespec.tv_sec),
        birthTimeNanoseconds: Int64(information.st_birthtimespec.tv_nsec),
        generation: UInt32(information.st_gen)
    )
}

private func journalOpenDirectory(
    components: [String],
    anchor: JournalPOSIXRootAnchor
) throws -> Int32 {
    // `dup` shares the underlying open-file description, including a directory
    // stream's seek offset. Enumerating a duplicated root descriptor would
    // therefore advance the retained anchor and make every later root scan
    // appear empty. Re-open `.` relative to the retained descriptor so each
    // traversal owns an independent directory offset while remaining rooted at
    // the already-validated inode.
    var capturedErrno: Int32 = 0
    let rootTraversalDescriptor = ".".withCString { pointer -> Int32 in
        let opened = Darwin.openat(
            anchor.descriptor,
            pointer,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        if opened < 0 { capturedErrno = errno }
        return opened
    }
    guard rootTraversalDescriptor >= 0 else {
        throw JournalFileSystemError.posix(
            operation: "openat journal root",
            path: anchor.rootURL.path,
            code: capturedErrno == 0 ? EIO : capturedErrno
        )
    }
    do {
        var opened = stat()
        guard fstat(rootTraversalDescriptor, &opened) == 0 else {
            throw JournalFileSystemError.posix(
                operation: "fstat journal root traversal",
                path: anchor.rootURL.path,
                code: errno
            )
        }
        guard journalItemType(opened) == .directory,
              try journalRootIdentity(
                  descriptor: rootTraversalDescriptor,
                  information: opened,
                  path: anchor.rootURL.path
              ) == anchor.identity else {
            throw JournalFileSystemError.rootIdentityChanged(anchor.rootURL.path)
        }
    } catch {
        _ = Darwin.close(rootTraversalDescriptor)
        throw error
    }
    var descriptor = rootTraversalDescriptor
    if components.isEmpty { return descriptor }

    var traversed: [String] = []
    for component in components {
        traversed.append(component)
        let path = journalDiagnosticPath(rootURL: anchor.rootURL, components: traversed)
        do {
            guard let inspected = try journalInspectAt(
                parentDescriptor: descriptor,
                name: component,
                diagnosticPath: path
            ) else {
                throw JournalFileSystemError.unexpectedItem(
                    path: path,
                    expected: "directory",
                    actual: .missing
                )
            }
            guard journalItemType(inspected) == .directory else {
                throw JournalFileSystemError.unsafeAncestor(
                    path: path,
                    actual: journalItemType(inspected)
                )
            }
            let next = try journalOpenDirectoryAt(
                parentDescriptor: descriptor,
                name: component,
                diagnosticPath: path,
                anchor: anchor,
                inspected: inspected
            )
            _ = Darwin.close(descriptor)
            descriptor = next
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }
    return descriptor
}

private func journalOpenDirectoryAt(
    parentDescriptor: Int32,
    name: String,
    diagnosticPath: String,
    anchor: JournalPOSIXRootAnchor,
    inspected: stat
) throws -> Int32 {
    var capturedErrno: Int32 = 0
    let descriptor = name.withCString { pointer -> Int32 in
        let descriptor = Darwin.openat(
            parentDescriptor,
            pointer,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        if descriptor < 0 { capturedErrno = errno }
        return descriptor
    }
    guard descriptor >= 0 else {
        throw JournalFileSystemError.posix(
            operation: "openat directory",
            path: diagnosticPath,
            code: capturedErrno == 0 ? EIO : capturedErrno
        )
    }
    do {
        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else {
            throw JournalFileSystemError.posix(
                operation: "fstat directory",
                path: diagnosticPath,
                code: errno
            )
        }
        guard journalItemType(opened) == .directory,
              journalFileIdentity(opened) == journalFileIdentity(inspected) else {
            throw JournalFileSystemError.rootIdentityChanged(diagnosticPath)
        }
        try journalRequireRootVolume(opened, path: diagnosticPath, anchor: anchor)
        var fileSystem = statfs()
        guard fstatfs(descriptor, &fileSystem) == 0 else {
            throw JournalFileSystemError.posix(
                operation: "fstatfs directory",
                path: diagnosticPath,
                code: errno
            )
        }
        guard UInt32(bitPattern: fileSystem.f_fsid.val.0) == anchor.identity.fileSystemIDHigh,
              UInt32(bitPattern: fileSystem.f_fsid.val.1) == anchor.identity.fileSystemIDLow else {
            throw JournalFileSystemError.crossVolume(path: diagnosticPath)
        }
        return descriptor
    } catch {
        _ = Darwin.close(descriptor)
        throw error
    }
}

private func journalValidateDirectoryPath(
    components: [String],
    retainedDescriptor: Int32,
    anchor: JournalPOSIXRootAnchor
) throws {
    var retained = stat()
    guard fstat(retainedDescriptor, &retained) == 0 else {
        throw JournalFileSystemError.posix(
            operation: "fstat retained parent directory",
            path: journalDiagnosticPath(rootURL: anchor.rootURL, components: components),
            code: errno
        )
    }
    let reopenedDescriptor = try journalOpenDirectory(
        components: components,
        anchor: anchor
    )
    defer { _ = Darwin.close(reopenedDescriptor) }
    var reopened = stat()
    guard fstat(reopenedDescriptor, &reopened) == 0 else {
        throw JournalFileSystemError.posix(
            operation: "fstat reopened parent directory",
            path: journalDiagnosticPath(rootURL: anchor.rootURL, components: components),
            code: errno
        )
    }
    guard journalFileIdentity(retained) == journalFileIdentity(reopened) else {
        throw JournalFileSystemError.rootIdentityChanged(
            journalDiagnosticPath(rootURL: anchor.rootURL, components: components)
        )
    }
}

private func journalOpenRegularFile(
    components: [String],
    anchor: JournalPOSIXRootAnchor
) throws -> (descriptor: Int32, information: stat) {
    guard !components.isEmpty else {
        throw JournalFileSystemError.unexpectedItem(
            path: anchor.rootURL.path,
            expected: "regular file",
            actual: .directory
        )
    }
    let parent = try journalOpenDirectory(
        components: Array(components.dropLast()),
        anchor: anchor
    )
    defer { _ = Darwin.close(parent) }
    let path = journalDiagnosticPath(rootURL: anchor.rootURL, components: components)
    return try journalOpenRegularFileAt(
        parentDescriptor: parent,
        name: components.last!,
        diagnosticPath: path,
        anchor: anchor
    )
}

private func journalOpenRegularFileAt(
    parentDescriptor: Int32,
    name: String,
    diagnosticPath: String,
    anchor: JournalPOSIXRootAnchor
) throws -> (descriptor: Int32, information: stat) {
    guard let inspected = try journalInspectAt(
        parentDescriptor: parentDescriptor,
        name: name,
        diagnosticPath: diagnosticPath
    ) else {
        throw JournalFileSystemError.unexpectedItem(
            path: diagnosticPath,
            expected: "regular file",
            actual: .missing
        )
    }
    guard journalItemType(inspected) == .regularFile else {
        throw JournalFileSystemError.unexpectedItem(
            path: diagnosticPath,
            expected: "regular file",
            actual: journalItemType(inspected)
        )
    }
    try journalRequireSafeLinkCount(inspected, path: diagnosticPath)

    var capturedErrno: Int32 = 0
    let descriptor = name.withCString { pointer -> Int32 in
        let descriptor = Darwin.openat(
            parentDescriptor,
            pointer,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        )
        if descriptor < 0 { capturedErrno = errno }
        return descriptor
    }
    guard descriptor >= 0 else {
        throw JournalFileSystemError.posix(
            operation: "openat regular file",
            path: diagnosticPath,
            code: capturedErrno == 0 ? EIO : capturedErrno
        )
    }
    do {
        let opened = try journalRequireRegularDescriptor(
            descriptor,
            path: diagnosticPath,
            anchor: anchor
        )
        guard journalFileIdentity(opened) == journalFileIdentity(inspected) else {
            throw JournalFileSystemError.rootIdentityChanged(diagnosticPath)
        }
        return (descriptor, opened)
    } catch {
        _ = Darwin.close(descriptor)
        throw error
    }
}

private func journalRequireRegularDescriptor(
    _ descriptor: Int32,
    path: String,
    anchor: JournalPOSIXRootAnchor
) throws -> stat {
    var information = stat()
    guard fstat(descriptor, &information) == 0 else {
        throw JournalFileSystemError.posix(
            operation: "fstat regular file",
            path: path,
            code: errno
        )
    }
    guard journalItemType(information) == .regularFile else {
        throw JournalFileSystemError.unexpectedItem(
            path: path,
            expected: "regular file",
            actual: journalItemType(information)
        )
    }
    try journalRequireRootVolume(information, path: path, anchor: anchor)
    try journalRequireSafeLinkCount(information, path: path)
    return information
}

private func journalRequireRootVolume(
    _ information: stat,
    path: String,
    anchor: JournalPOSIXRootAnchor
) throws {
    guard journalDevice(information) == anchor.identity.volumeDevice else {
        throw JournalFileSystemError.crossVolume(path: path)
    }
}

private func journalRequireSafeLinkCount(_ information: stat, path: String) throws {
    guard UInt64(information.st_nlink) == 1 else {
        throw JournalFileSystemError.unsafeLinkCount(
            path: path,
            count: UInt64(information.st_nlink)
        )
    }
}

private func journalItemType(
    at components: [String],
    anchor: JournalPOSIXRootAnchor,
    diagnosticURL: URL
) throws -> JournalFileSystemItemType {
    if components.isEmpty { return .directory }
    let parent = try journalOpenDirectory(
        components: Array(components.dropLast()),
        anchor: anchor
    )
    defer { _ = Darwin.close(parent) }
    guard let information = try journalInspectAt(
        parentDescriptor: parent,
        name: components.last!,
        diagnosticPath: diagnosticURL.path
    ) else {
        return .missing
    }
    try journalRequireRootVolume(information, path: diagnosticURL.path, anchor: anchor)
    return journalItemType(information)
}

private func journalInspectAt(
    parentDescriptor: Int32,
    name: String,
    diagnosticPath: String
) throws -> stat? {
    var information = stat()
    var capturedErrno: Int32 = 0
    let result = name.withCString { pointer -> Int32 in
        let result = fstatat(
            parentDescriptor,
            pointer,
            &information,
            AT_SYMLINK_NOFOLLOW
        )
        if result != 0 { capturedErrno = errno }
        return result
    }
    if result == 0 { return information }
    if capturedErrno == ENOENT { return nil }
    throw JournalFileSystemError.posix(
        operation: "fstatat",
        path: diagnosticPath,
        code: capturedErrno == 0 ? EIO : capturedErrno
    )
}

private func journalItemType(_ information: stat) -> JournalFileSystemItemType {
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

private func journalDevice(_ information: stat) -> UInt64 {
    UInt64(bitPattern: Int64(information.st_dev))
}

private func journalFileIdentity(_ information: stat) -> (UInt64, UInt64) {
    (journalDevice(information), UInt64(information.st_ino))
}

private func journalDiagnosticPath(rootURL: URL, components: [String]) -> String {
    components.reduce(rootURL) { partial, component in
        partial.appendingPathComponent(component)
    }.path
}

private func journalDuplicateDescriptor(
    _ descriptor: Int32,
    diagnosticPath: String
) throws -> Int32 {
    let duplicate = Darwin.fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    guard duplicate >= 0 else {
        throw JournalFileSystemError.posix(
            operation: "duplicate descriptor",
            path: diagnosticPath,
            code: errno
        )
    }
    return duplicate
}

private func journalWriteAll(_ data: Data, descriptor: Int32, path: String) throws {
    try data.withUnsafeBytes { rawBuffer in
        var writtenBytes = 0
        while writtenBytes < rawBuffer.count {
            let result = Darwin.write(
                descriptor,
                rawBuffer.baseAddress?.advanced(by: writtenBytes),
                rawBuffer.count - writtenBytes
            )
            if result < 0 {
                if errno == EINTR { continue }
                throw JournalFileSystemError.posix(
                    operation: "write",
                    path: path,
                    code: errno
                )
            }
            if result == 0 {
                throw JournalFileSystemError.posix(
                    operation: "write",
                    path: path,
                    code: EIO
                )
            }
            writtenBytes += result
        }
    }
}

private func journalAttemptFullFSync(_ descriptor: Int32) -> Int32? {
    while Darwin.fcntl(descriptor, F_FULLFSYNC) != 0 {
        let code = errno
        if code == EINTR { continue }
        return code == 0 ? EIO : code
    }
    return nil
}

private func journalDurablySynchronizeNewFile(
    _ descriptor: Int32,
    path: String,
    fullSyncAttempt: @Sendable (Int32) -> Int32?
) throws -> JournalFileDurabilityMethod {
    guard let fullSyncError = fullSyncAttempt(descriptor) else {
        return .fullFSync
    }
    switch fullSyncError {
    case EINVAL, ENOTSUP, ENOTTY, ENOSYS:
        try journalFSync(
            descriptor,
            operation: "fsync fallback after unsupported F_FULLFSYNC",
            path: path
        )
        return .fsyncFallback(fullFSyncError: fullSyncError)
    default:
        throw JournalFileSystemError.posix(
            operation: "F_FULLFSYNC",
            path: path,
            code: fullSyncError
        )
    }
}

private func journalFSync(_ descriptor: Int32, operation: String, path: String) throws {
    while Darwin.fsync(descriptor) != 0 {
        let code = errno
        if code == EINTR { continue }
        throw JournalFileSystemError.posix(
            operation: operation,
            path: path,
            code: code == 0 ? EIO : code
        )
    }
}

private func journalUnlinkAt(
    parentDescriptor: Int32,
    name: String,
    flags: Int32,
    operation: String,
    path: String
) throws {
    var capturedErrno: Int32 = 0
    let result = name.withCString { pointer -> Int32 in
        let result = Darwin.unlinkat(parentDescriptor, pointer, flags)
        if result != 0 { capturedErrno = errno }
        return result
    }
    guard result == 0 else {
        throw JournalFileSystemError.posix(
            operation: operation,
            path: path,
            code: capturedErrno == 0 ? EIO : capturedErrno
        )
    }
}
