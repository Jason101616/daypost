import CryptoKit
import Darwin
import Foundation

public enum JournalAppInstallIdentityError: Error, LocalizedError, Equatable, Sendable {
    case invalidBundleIdentity
    case unavailableApplicationSupport
    case unsafeIdentityDirectory
    case unsafeIdentityFile
    case corruptIdentity
    case ioFailure(code: Int32)
    case backupExclusionFailed

    public var errorDescription: String? {
        switch self {
        case .invalidBundleIdentity:
            return "The app installation identity namespace is invalid."
        case .unavailableApplicationSupport:
            return "Application Support is unavailable."
        case .unsafeIdentityDirectory, .unsafeIdentityFile:
            return "The app installation identity storage is unsafe."
        case .corruptIdentity:
            return "The app installation identity is corrupt."
        case .ioFailure:
            return "The app installation identity could not be read."
        case .backupExclusionFailed:
            return "The app installation identity could not be excluded from backup."
        }
    }
}

/// Stable, app-local writer identity. Raw UUID, bundle identity, paths, and
/// device names are never exposed through the runtime writer context.
public struct JournalAppInstallIdentity: Equatable, Sendable {
    public let writerID: String
    public let deviceIdentityDigest: String
    private static let processLock = NSLock()

    private init(installationUUID: UUID) {
        let material = Data(installationUUID.uuidString.lowercased().utf8)
        writerID = "writer-" + Self.digest(
            domain: "LocalJournalWriterIdentityV1\0",
            material: material
        )
        deviceIdentityDigest = Self.digest(
            domain: "LocalJournalDeviceIdentityV1\0",
            material: material
        )
    }

    public static func loadOrCreate(
        bundleIdentifier: String,
        applicationSupportBaseURL: URL,
        fileManager: FileManager = .default
    ) throws -> JournalAppInstallIdentity {
        let bundle = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty,
              !bundle.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else {
            throw JournalAppInstallIdentityError.invalidBundleIdentity
        }
        // Preserve the caller's lexical path for the descriptor walk.
        // `standardizedFileURL` can rewrite an existing `/private/tmp/...`
        // path to `/tmp/...`; because `/tmp` is a symlink on macOS, that
        // creates an alias that the O_NOFOLLOW walk must (and does) reject.
        // The walker below performs its own component validation, so
        // Foundation path rewriting is both unnecessary and unsafe here.
        #if os(iOS)
        let base = descriptorSafeApplicationSupportBaseURL(
            applicationSupportBaseURL,
            acceptsIOSContainerAlias: true
        )
        #else
        let base = applicationSupportBaseURL
        #endif
        guard applicationSupportBaseURL.isFileURL, base.path.hasPrefix("/") else {
            throw JournalAppInstallIdentityError.unavailableApplicationSupport
        }
        processLock.lock()
        defer { processLock.unlock() }
        _ = fileManager // Retained for API compatibility; POSIX owns I/O.

        // Establish the complete absolute path one descriptor at a time. A
        // path-based recursive create can follow an ancestor symlink and write
        // identity state outside Application Support before a later
        // O_NOFOLLOW check notices the final component.
        let baseDescriptor = try openOrCreateApplicationSupportDirectory(at: base)
        defer { _ = Darwin.close(baseDescriptor) }
        let localJournalDescriptor = try prepareDirectory(
            named: "LocalJournal",
            parentDescriptor: baseDescriptor
        )
        defer { _ = Darwin.close(localJournalDescriptor) }
        let identitiesDescriptor = try prepareDirectory(
            named: "InstallIdentities",
            parentDescriptor: localJournalDescriptor
        )
        defer { _ = Darwin.close(identitiesDescriptor) }

        try excludeFromBackup(descriptor: identitiesDescriptor)

        let namespace = digest(
            domain: "LocalJournalBundleIdentityNamespaceV1\0",
            material: Data(bundle.utf8)
        )
        let namespaceDescriptor = try prepareDirectory(
            named: namespace,
            parentDescriptor: identitiesDescriptor
        )
        defer { _ = Darwin.close(namespaceDescriptor) }

        let lockDescriptor = try openLockFile(parentDescriptor: namespaceDescriptor)
        defer { _ = Darwin.close(lockDescriptor) }
        guard Darwin.lockf(lockDescriptor, F_LOCK, 0) == 0 else {
            throw JournalAppInstallIdentityError.ioFailure(code: errno)
        }
        defer { _ = Darwin.lockf(lockDescriptor, F_ULOCK, 0) }

        let installationUUID = try loadOrCreateUUID(parentDescriptor: namespaceDescriptor)
        return JournalAppInstallIdentity(installationUUID: installationUUID)
    }

    /// iOS exposes an app container through `/var/mobile/...`, while `/var`
    /// itself is Apple's system alias for `/private/var`. The descriptor walk
    /// must not follow arbitrary ancestor symlinks, but rejecting this one
    /// platform-owned alias makes every physical iPhone/iPad installation
    /// identity unavailable. Rewrite only the exact app-container namespace;
    /// all other lexical paths retain the strict `O_NOFOLLOW` behavior.
    static func descriptorSafeApplicationSupportBaseURL(
        _ url: URL,
        acceptsIOSContainerAlias: Bool
    ) -> URL {
        guard acceptsIOSContainerAlias,
              url.isFileURL,
              url.path.hasPrefix("/var/mobile/Containers/Data/Application/")
        else { return url }
        return URL(
            fileURLWithPath: "/private" + url.path,
            isDirectory: true
        )
    }

    static func identityFileURL(
        bundleIdentifier: String,
        applicationSupportBaseURL: URL
    ) throws -> URL {
        let bundle = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            throw JournalAppInstallIdentityError.invalidBundleIdentity
        }
        let namespace = digest(
            domain: "LocalJournalBundleIdentityNamespaceV1\0",
            material: Data(bundle.utf8)
        )
        return applicationSupportBaseURL
            .appendingPathComponent("LocalJournal", isDirectory: true)
            .appendingPathComponent("InstallIdentities", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent("install-id", isDirectory: false)
    }

    private static func openOrCreateAbsoluteDirectory(at url: URL) throws -> Int32 {
        let components = url.pathComponents
        guard components.first == "/", components.count > 1 else {
            throw JournalAppInstallIdentityError.unavailableApplicationSupport
        }
        var parent = Darwin.open(
            "/",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard parent >= 0 else {
            throw JournalAppInstallIdentityError.unavailableApplicationSupport
        }

        do {
            for component in components.dropFirst() {
                guard !component.isEmpty,
                      component != ".",
                      component != "..",
                      !component.contains("/") else {
                    throw JournalAppInstallIdentityError.unavailableApplicationSupport
                }

                var inspected = stat()
                var inspectResult = component.withCString {
                    Darwin.fstatat(parent, $0, &inspected, AT_SYMLINK_NOFOLLOW)
                }
                var created = false
                if inspectResult != 0 {
                    guard errno == ENOENT else {
                        throw JournalAppInstallIdentityError.unsafeIdentityDirectory
                    }
                    let mkdirResult = component.withCString {
                        Darwin.mkdirat(parent, $0, mode_t(0o700))
                    }
                    if mkdirResult == 0 {
                        created = true
                    } else if errno != EEXIST {
                        throw JournalAppInstallIdentityError.ioFailure(code: errno)
                    }
                    inspectResult = component.withCString {
                        Darwin.fstatat(parent, $0, &inspected, AT_SYMLINK_NOFOLLOW)
                    }
                }
                guard inspectResult == 0,
                      inspected.st_mode & S_IFMT == S_IFDIR else {
                    throw JournalAppInstallIdentityError.unsafeIdentityDirectory
                }

                let child = component.withCString {
                    Darwin.openat(
                        parent,
                        $0,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                    )
                }
                guard child >= 0 else {
                    throw JournalAppInstallIdentityError.unsafeIdentityDirectory
                }
                do {
                    var opened = stat()
                    guard Darwin.fstat(child, &opened) == 0,
                          opened.st_mode & S_IFMT == S_IFDIR,
                          opened.st_dev == inspected.st_dev,
                          opened.st_ino == inspected.st_ino else {
                        throw JournalAppInstallIdentityError.unsafeIdentityDirectory
                    }
                    if created {
                        guard Darwin.fsync(child) == 0,
                              Darwin.fsync(parent) == 0 else {
                            throw JournalAppInstallIdentityError.ioFailure(code: errno)
                        }
                    }
                } catch {
                    _ = Darwin.close(child)
                    throw error
                }
                _ = Darwin.close(parent)
                parent = child
            }
            return parent
        } catch {
            _ = Darwin.close(parent)
            throw error
        }
    }

    private static func openOrCreateApplicationSupportDirectory(
        at url: URL
    ) throws -> Int32 {
        if let descriptor = try openPlatformApplicationSupportDirectoryIfExact(
            at: url
        ) {
            return descriptor
        }
        return try openOrCreateAbsoluteDirectory(at: url)
    }

    /// A sandboxed Apple-platform app cannot necessarily capability-walk from
    /// `/` through system container ancestors even though its own home is
    /// accessible. Use the OS-provided home directory as the descriptor root
    /// only for the exact OS-provided Application Support location. Arbitrary
    /// caller paths still use the full absolute O_NOFOLLOW walk below.
    private static func openPlatformApplicationSupportDirectoryIfExact(
        at url: URL
    ) throws -> Int32? {
        guard let expected = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw JournalAppInstallIdentityError.unavailableApplicationSupport
        }
        let actualSafe = descriptorSafeApplicationSupportBaseURL(
            url,
            acceptsIOSContainerAlias: true
        )
        let expectedSafe = descriptorSafeApplicationSupportBaseURL(
            expected,
            acceptsIOSContainerAlias: true
        )
        guard actualSafe.path == expectedSafe.path else { return nil }

        let home = descriptorSafeApplicationSupportBaseURL(
            URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
            acceptsIOSContainerAlias: true
        )
        let expectedFromHome = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
        guard expectedSafe.path == expectedFromHome.path else { return nil }
        let homeDescriptor = Darwin.open(
            home.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard homeDescriptor >= 0 else {
            throw JournalAppInstallIdentityError.unavailableApplicationSupport
        }
        defer { _ = Darwin.close(homeDescriptor) }
        guard try descriptorIsDirectory(homeDescriptor) else {
            throw JournalAppInstallIdentityError.unsafeIdentityDirectory
        }
        let libraryDescriptor = try openOrCreateDirectoryWithoutFollowing(
            named: "Library",
            parentDescriptor: homeDescriptor
        )
        defer { _ = Darwin.close(libraryDescriptor) }
        return try openOrCreateDirectoryWithoutFollowing(
            named: "Application Support",
            parentDescriptor: libraryDescriptor
        )
    }

    private static func openOrCreateDirectoryWithoutFollowing(
        named name: String,
        parentDescriptor: Int32
    ) throws -> Int32 {
        var inspected = stat()
        var inspectResult = name.withCString {
            Darwin.fstatat(parentDescriptor, $0, &inspected, AT_SYMLINK_NOFOLLOW)
        }
        var created = false
        if inspectResult != 0 {
            guard errno == ENOENT else {
                throw JournalAppInstallIdentityError.unsafeIdentityDirectory
            }
            let mkdirResult = name.withCString {
                Darwin.mkdirat(parentDescriptor, $0, mode_t(0o700))
            }
            if mkdirResult == 0 {
                created = true
            } else if errno != EEXIST {
                throw JournalAppInstallIdentityError.ioFailure(code: errno)
            }
            inspectResult = name.withCString {
                Darwin.fstatat(parentDescriptor, $0, &inspected, AT_SYMLINK_NOFOLLOW)
            }
        }
        guard inspectResult == 0,
              inspected.st_mode & S_IFMT == S_IFDIR else {
            throw JournalAppInstallIdentityError.unsafeIdentityDirectory
        }

        let descriptor = name.withCString {
            Darwin.openat(
                parentDescriptor,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalAppInstallIdentityError.unsafeIdentityDirectory
        }
        do {
            var opened = stat()
            guard Darwin.fstat(descriptor, &opened) == 0,
                  opened.st_mode & S_IFMT == S_IFDIR,
                  opened.st_dev == inspected.st_dev,
                  opened.st_ino == inspected.st_ino else {
                throw JournalAppInstallIdentityError.unsafeIdentityDirectory
            }
            if created {
                guard Darwin.fsync(descriptor) == 0,
                      Darwin.fsync(parentDescriptor) == 0 else {
                    throw JournalAppInstallIdentityError.ioFailure(code: errno)
                }
            }
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func prepareDirectory(
        named name: String,
        parentDescriptor: Int32
    ) throws -> Int32 {
        let mkdirResult = name.withCString {
            Darwin.mkdirat(parentDescriptor, $0, mode_t(0o700))
        }
        if mkdirResult != 0, errno != EEXIST {
            throw JournalAppInstallIdentityError.ioFailure(code: errno)
        }
        let descriptor = name.withCString { value -> Int32 in
            let result = Darwin.openat(
                parentDescriptor,
                value,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            return result
        }
        guard descriptor >= 0 else {
            throw JournalAppInstallIdentityError.unsafeIdentityDirectory
        }
        guard try descriptorIsDirectory(descriptor), Darwin.fchmod(descriptor, 0o700) == 0 else {
            let code = errno
            _ = Darwin.close(descriptor)
            throw JournalAppInstallIdentityError.ioFailure(code: code)
        }
        return descriptor
    }

    private static func descriptorIsDirectory(_ descriptor: Int32) throws -> Bool {
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            throw JournalAppInstallIdentityError.ioFailure(code: errno)
        }
        return information.st_mode & S_IFMT == S_IFDIR
    }

    private static func openLockFile(parentDescriptor: Int32) throws -> Int32 {
        let descriptor = ".install-id.lock".withCString { name -> Int32 in
            let value = Darwin.openat(
                parentDescriptor,
                name,
                O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
                mode_t(0o600)
            )
            return value
        }
        guard descriptor >= 0 else {
            throw JournalAppInstallIdentityError.unsafeIdentityFile
        }
        do {
            try validateRegularOneLink(descriptor)
            guard Darwin.fchmod(descriptor, 0o600) == 0 else {
                throw JournalAppInstallIdentityError.ioFailure(code: errno)
            }
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func loadOrCreateUUID(parentDescriptor: Int32) throws -> UUID {
        let existing = openIdentityFile(parentDescriptor: parentDescriptor, flags: O_RDONLY)
        if existing.descriptor >= 0 {
            defer { _ = Darwin.close(existing.descriptor) }
            return try readAndValidateUUID(existing.descriptor)
        }
        guard existing.error == ENOENT else {
            throw JournalAppInstallIdentityError.unsafeIdentityFile
        }

        let created = openIdentityFile(
            parentDescriptor: parentDescriptor,
            flags: O_RDWR | O_CREAT | O_EXCL,
            mode: 0o600
        )
        if created.descriptor < 0 {
            if created.error == EEXIST {
                let raced = openIdentityFile(parentDescriptor: parentDescriptor, flags: O_RDONLY)
                guard raced.descriptor >= 0 else {
                    throw JournalAppInstallIdentityError.unsafeIdentityFile
                }
                defer { _ = Darwin.close(raced.descriptor) }
                return try readAndValidateUUID(raced.descriptor)
            }
            throw JournalAppInstallIdentityError.ioFailure(code: created.error)
        }
        defer { _ = Darwin.close(created.descriptor) }
        var createdInformation = stat()
        guard Darwin.fstat(created.descriptor, &createdInformation) == 0,
              createdInformation.st_mode & S_IFMT == S_IFREG,
              createdInformation.st_nlink == 1 else {
            throw JournalAppInstallIdentityError.unsafeIdentityFile
        }

        do {
            let installationUUID = UUID()
            let data = Data(installationUUID.uuidString.lowercased().utf8)
            try writeAll(data, descriptor: created.descriptor)
            guard Darwin.fchmod(created.descriptor, 0o600) == 0,
                  Darwin.fsync(created.descriptor) == 0,
                  Darwin.fsync(parentDescriptor) == 0 else {
                throw JournalAppInstallIdentityError.ioFailure(code: errno)
            }
            _ = try readAndValidateUUID(created.descriptor)
            return installationUUID
        } catch {
            cleanupCreatedIdentity(
                parentDescriptor: parentDescriptor,
                expected: createdInformation
            )
            throw error
        }
    }

    private static func openIdentityFile(
        parentDescriptor: Int32,
        flags: Int32,
        mode: mode_t? = nil
    ) -> (descriptor: Int32, error: Int32) {
        var capturedErrno: Int32 = 0
        let descriptor = "install-id".withCString { name -> Int32 in
            let value: Int32
            if let mode {
                value = Darwin.openat(
                    parentDescriptor,
                    name,
                    flags | O_CLOEXEC | O_NOFOLLOW,
                    mode
                )
            } else {
                value = Darwin.openat(
                    parentDescriptor,
                    name,
                    flags | O_CLOEXEC | O_NOFOLLOW
                )
            }
            if value < 0 { capturedErrno = errno }
            return value
        }
        return (descriptor, capturedErrno)
    }

    private static func readAndValidateUUID(_ descriptor: Int32) throws -> UUID {
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            throw JournalAppInstallIdentityError.ioFailure(code: errno)
        }
        guard information.st_mode & S_IFMT == S_IFREG,
              information.st_nlink == 1,
              information.st_size == 36,
              information.st_mode & 0o777 == 0o600 else {
            throw JournalAppInstallIdentityError.unsafeIdentityFile
        }
        var data = Data(count: 36)
        let bytesRead = data.withUnsafeMutableBytes { buffer -> Int in
            guard let baseAddress = buffer.baseAddress else { return -1 }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.pread(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    buffer.count - offset,
                    off_t(offset)
                )
                if count <= 0 { return count == 0 ? offset : -1 }
                offset += count
            }
            return offset
        }
        guard bytesRead == 36,
              let value = String(data: data, encoding: .utf8),
              value == value.lowercased(),
              let uuid = UUID(uuidString: value),
              uuid.uuidString.lowercased() == value else {
            throw JournalAppInstallIdentityError.corruptIdentity
        }
        return uuid
    }

    private static func validateRegularOneLink(_ descriptor: Int32) throws {
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            throw JournalAppInstallIdentityError.ioFailure(code: errno)
        }
        guard information.st_mode & S_IFMT == S_IFREG, information.st_nlink == 1 else {
            throw JournalAppInstallIdentityError.unsafeIdentityFile
        }
    }

    /// Cleanup is permitted only for the inode created by this call. Existing
    /// corrupt identities are intentionally never rotated or deleted.
    private static func cleanupCreatedIdentity(
        parentDescriptor: Int32,
        expected: stat
    ) {
        var current = stat()
        let inspected = "install-id".withCString {
            Darwin.fstatat(parentDescriptor, $0, &current, AT_SYMLINK_NOFOLLOW)
        }
        guard inspected == 0,
              current.st_mode & S_IFMT == S_IFREG,
              current.st_nlink == 1,
              current.st_dev == expected.st_dev,
              current.st_ino == expected.st_ino else {
            return
        }
        let unlinked = "install-id".withCString {
            Darwin.unlinkat(parentDescriptor, $0, 0)
        }
        if unlinked == 0 {
            _ = Darwin.fsync(parentDescriptor)
        }
    }

    private static func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    buffer.count - offset
                )
                guard count > 0 else {
                    throw JournalAppInstallIdentityError.ioFailure(code: errno)
                }
                offset += count
            }
        }
    }

    private static func excludeFromBackup(descriptor: Int32) throws {
        do {
            let propertyList = try PropertyListSerialization.data(
                fromPropertyList: "com.apple.backupd",
                format: .binary,
                options: 0
            )
            let attribute = "com.apple.metadata:com_apple_backup_excludeItem"
            let writeResult = attribute.withCString { name in
                propertyList.withUnsafeBytes { bytes in
                    Darwin.fsetxattr(
                        descriptor,
                        name,
                        bytes.baseAddress,
                        bytes.count,
                        0,
                        0
                    )
                }
            }
            guard writeResult == 0 else {
                throw JournalAppInstallIdentityError.backupExclusionFailed
            }
            let observedSize = attribute.withCString {
                Darwin.fgetxattr(descriptor, $0, nil, 0, 0, 0)
            }
            guard observedSize == propertyList.count else {
                throw JournalAppInstallIdentityError.backupExclusionFailed
            }
            var observed = Data(count: observedSize)
            let readSize = attribute.withCString { name in
                observed.withUnsafeMutableBytes { bytes in
                    Darwin.fgetxattr(
                        descriptor,
                        name,
                        bytes.baseAddress,
                        bytes.count,
                        0,
                        0
                    )
                }
            }
            guard readSize == propertyList.count, observed == propertyList else {
                throw JournalAppInstallIdentityError.backupExclusionFailed
            }
        } catch let error as JournalAppInstallIdentityError {
            throw error
        } catch {
            throw JournalAppInstallIdentityError.backupExclusionFailed
        }
    }

    private static func digest(domain: String, material: Data) -> String {
        var data = Data(domain.utf8)
        data.append(material)
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
