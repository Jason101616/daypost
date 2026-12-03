import Darwin
import Foundation
import LocalJournalCore

@_silgen_name("flock")
private func journalManagedWitnessFlock(
    _ descriptor: Int32,
    _ operation: Int32
) -> Int32

enum JournalManagedAuthorityWitnessStoreCheckpoint: Equatable, Sendable {
    case afterTemporaryFileSynchronized
    case afterRenameBeforeDirectorySync
    case afterDirectorySynchronizedBeforeReadBack
    case afterWitnessBytesReadBeforeFinalIdentityValidation
}

/// Durable, root-bound storage for the content-free managed-authority witness.
///
/// Construction takes a prepared repository support location rather than a
/// separate root identifier, so the persisted witness can only validate
/// against the opaque root identity that owns the exact support directory.
/// This type is production-capable but is not itself authority selection or a
/// shipping composition switch.
final class FileJournalManagedAuthorityWitnessStore:
    JournalManagedAuthorityWitnessStore,
    @unchecked Sendable
{
    private static let maximumWitnessBytes = 128 * 1_024
    private static let maximumLocalStoreIDBytes = 256

    private let rootID: JournalRootID
    private let fileSystem: POSIXJournalFileSystem
    let witnessURL: URL
    let lockFileURL: URL
    private let witnessLock: JournalManagedAuthorityWitnessFileLock
    private let interruption:
        @Sendable (JournalManagedAuthorityWitnessStoreCheckpoint) throws -> Void

    init(
        supportLocation: JournalRepositorySupportLocation,
        interruption:
            @escaping @Sendable (
                JournalManagedAuthorityWitnessStoreCheckpoint
            ) throws -> Void = { _ in }
    ) throws {
        let supportRoot = try supportLocation.prepare()
        let fileSystem = try POSIXJournalFileSystem(rootURL: supportRoot)
        let witnessURL = supportRoot.appendingPathComponent(
            "managed-authority-witness-v1.json",
            isDirectory: false
        )
        let lockFileURL = supportRoot.appendingPathComponent(
            "managed-authority-witness-v1.lock",
            isDirectory: false
        )
        let witnessLock = try JournalManagedAuthorityWitnessFileLock(
            lockFileURL: lockFileURL,
            fileSystem: fileSystem
        )

        self.rootID = supportLocation.rootID
        self.fileSystem = fileSystem
        self.witnessURL = witnessURL
        self.lockFileURL = lockFileURL
        self.witnessLock = witnessLock
        self.interruption = interruption
    }

    func load() throws -> JournalManagedAuthorityWitness? {
        try witnessLock.withLock {
            try loadLocked()
        }
    }

    func persist(_ witness: JournalManagedAuthorityWitness) throws {
        let proposed = try validateProposed(witness)
        let bytes = try Self.encode(proposed)
        guard !bytes.isEmpty,
              bytes.count <= Self.maximumWitnessBytes else {
            throw JournalManagedAuthorityError.invalidRecord
        }

        try witnessLock.withLock {
            if let existing = try loadLocked() {
                guard existing == proposed else {
                    throw JournalManagedAuthorityError.mirrorDisagreement
                }
                // A prior attempt may have installed the exact destination and
                // then failed before the directory entry was synchronized.
                // Idempotent success must therefore close the durability gap,
                // execute the same read-back checkpoint, and re-read the
                // canonical bytes instead of returning from the first compare.
                let parent = witnessURL.deletingLastPathComponent()
                try fileSystem.synchronizeDirectory(at: parent)
                try interruption(
                    .afterDirectorySynchronizedBeforeReadBack
                )
                guard try loadLocked() == proposed else {
                    throw JournalManagedAuthorityError.temporarilyUnavailable
                }
                return
            }

            let parent = witnessURL.deletingLastPathComponent()
            let temporary = parent.appendingPathComponent(
                ".managed-authority-witness-\(UUID().uuidString.lowercased()).tmp",
                isDirectory: false
            )
            do {
                // writeNewRegularFile creates with O_EXCL | O_NOFOLLOW and
                // durably synchronizes the exact new descriptor before close.
                try fileSystem.writeNewRegularFile(bytes, to: temporary)
                try interruption(.afterTemporaryFileSynchronized)

                let installed = try witnessLock.installExclusive(
                    temporary: temporary,
                    destination: witnessURL
                )
                if installed {
                    try interruption(.afterRenameBeforeDirectorySync)
                } else {
                    // A cooperating or uncooperative writer won the
                    // absent-to-present race. Never replace it. Only the exact
                    // same immutable witness can reconcile idempotently.
                    guard try loadLocked() == proposed else {
                        throw JournalManagedAuthorityError.mirrorDisagreement
                    }
                    try fileSystem.removeRegularFile(at: temporary)
                }

                try fileSystem.synchronizeDirectory(at: parent)
                try interruption(
                    .afterDirectorySynchronizedBeforeReadBack
                )

                guard try loadLocked() == proposed else {
                    throw JournalManagedAuthorityError.temporarilyUnavailable
                }
            } catch {
                // Remove only this call's still-uninstalled exclusive temp.
                // If rename already succeeded, the destination is retained
                // and a same-witness retry reconciles it idempotently.
                if (try? fileSystem.itemType(at: temporary)) == .regularFile {
                    try? fileSystem.removeRegularFile(at: temporary)
                    try? fileSystem.synchronizeDirectory(at: parent)
                }
                throw error
            }
        }
    }

    private func loadLocked() throws -> JournalManagedAuthorityWitness? {
        switch try fileSystem.itemType(at: witnessURL) {
        case .missing:
            return nil
        case .regularFile:
            break
        default:
            throw JournalManagedAuthorityError.unsafeMirror
        }

        let bytes: Data
        do {
            bytes = try witnessLock.readStableRegularFile(
                at: witnessURL,
                maximumBytes: Self.maximumWitnessBytes,
                afterRead: {
                    try interruption(
                        .afterWitnessBytesReadBeforeFinalIdentityValidation
                    )
                }
            )
        } catch {
            throw JournalManagedAuthorityError.unsafeMirror
        }
        guard !bytes.isEmpty,
              bytes.count <= Self.maximumWitnessBytes,
              let decoded = try? JSONDecoder().decode(
                JournalManagedAuthorityWitness.self,
                from: bytes
              ) else {
            throw JournalManagedAuthorityError.invalidRecord
        }

        try Self.validateVariableFields(decoded)
        let validated: JournalManagedAuthorityWitness
        do {
            validated = try decoded.validated(rootID: rootID)
        } catch {
            throw JournalManagedAuthorityError.invalidRecord
        }
        guard try Self.encode(validated) == bytes else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        return validated
    }

    private func validateProposed(
        _ witness: JournalManagedAuthorityWitness
    ) throws -> JournalManagedAuthorityWitness {
        guard witness.rootIdentityDigest == rootID.opaqueValue else {
            throw JournalManagedAuthorityError.rootMismatch
        }
        do {
            try Self.validateVariableFields(witness)
            return try witness.validated(rootID: rootID)
        } catch {
            throw JournalManagedAuthorityError.invalidRecord
        }
    }

    private static func encode(
        _ witness: JournalManagedAuthorityWitness
    ) throws -> Data {
        try validateVariableFields(witness)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(witness)
        } catch {
            throw JournalManagedAuthorityError.invalidRecord
        }
    }

    /// Reject every variable-length witness field before any store-owned
    /// JSON encoding or write allocation. Digests have one exact lowercase
    /// ASCII representation; the only non-digest identifier is bounded in
    /// UTF-8 bytes and restricted to visible ASCII.
    private static func validateVariableFields(
        _ witness: JournalManagedAuthorityWitness
    ) throws {
        let digests = [
            witness.rootIdentityDigest,
            witness.namespaceID,
            witness.migrationEpochDigest,
            witness.manifestDigest,
            witness.lineageDigest,
            witness.parityDigest,
            witness.backupDigest,
            witness.writerLockDigest,
            witness.fixtureRunAuthorityDigest,
            witness.databaseIdentityDigest,
            witness.selfDigest,
        ]
        let localStoreIDBytes = witness.localStoreID.utf8
        guard digests.allSatisfy(isLowercaseSHA256),
              !localStoreIDBytes.isEmpty,
              localStoreIDBytes.count <= maximumLocalStoreIDBytes,
              localStoreIDBytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e })
        else {
            throw JournalManagedAuthorityError.invalidRecord
        }
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        let bytes = value.utf8
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
        }
    }
}

/// Cross-process critical section for read/compare/install. It is separate
/// from the repository mutation lock so a coordinator that already owns the
/// writer lease cannot deadlock by recursively taking that lease.
private final class JournalManagedAuthorityWitnessFileLock:
    @unchecked Sendable
{
    private static let processLock = NSRecursiveLock()

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64

        init(_ information: stat) {
            device = UInt64(bitPattern: Int64(information.st_dev))
            inode = UInt64(information.st_ino)
        }
    }

    private let descriptor: Int32
    private let lockDescriptor: Int32
    private let ownerPID: Int32
    private let rootURL: URL
    private let lockFileURL: URL
    private let fileSystem: POSIXJournalFileSystem
    private let expectedRootIdentity: FileIdentity
    private let expectedLockIdentity: FileIdentity

    init(
        lockFileURL: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        switch try fileSystem.itemType(at: lockFileURL) {
        case .missing:
            do {
                try fileSystem.writeNewRegularFile(
                    Data([0]),
                    to: lockFileURL
                )
                try fileSystem.synchronizeDirectory(
                    at: lockFileURL.deletingLastPathComponent()
                )
            } catch {
                guard try fileSystem.itemType(at: lockFileURL)
                        == .regularFile else {
                    throw JournalManagedAuthorityError.temporarilyUnavailable
                }
            }
        case .regularFile:
            break
        default:
            throw JournalManagedAuthorityError.unsafeMirror
        }

        let rootURL = lockFileURL.deletingLastPathComponent()
        let openedRoot = rootURL.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(
                path,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard openedRoot >= 0 else {
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }

        let openedLock = lockFileURL.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(
                path,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard openedLock >= 0 else {
            _ = Darwin.close(openedRoot)
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }

        var rootDescriptorInformation = stat()
        var rootPathInformation = stat()
        let rootPathStatus = rootURL.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &rootPathInformation)
        }
        var lockDescriptorInformation = stat()
        var lockPathInformation = stat()
        let lockPathStatus = lockFileURL.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &lockPathInformation)
        }
        guard Darwin.fstat(openedRoot, &rootDescriptorInformation) == 0,
              rootPathStatus == 0,
              Self.isSafeDirectory(rootDescriptorInformation),
              Self.isSafeDirectory(rootPathInformation),
              FileIdentity(rootDescriptorInformation)
                == FileIdentity(rootPathInformation),
              Darwin.fstat(openedLock, &lockDescriptorInformation) == 0,
              lockPathStatus == 0,
              Self.isSafeRegularFile(lockDescriptorInformation),
              Self.isSafeRegularFile(lockPathInformation),
              FileIdentity(lockDescriptorInformation)
                == FileIdentity(lockPathInformation),
              (try? fileSystem.itemType(at: lockFileURL)) == .regularFile else {
            _ = Darwin.close(openedLock)
            _ = Darwin.close(openedRoot)
            throw JournalManagedAuthorityError.unsafeMirror
        }

        descriptor = openedRoot
        lockDescriptor = openedLock
        ownerPID = getpid()
        self.rootURL = rootURL
        self.lockFileURL = lockFileURL
        self.fileSystem = fileSystem
        expectedRootIdentity = FileIdentity(rootDescriptorInformation)
        expectedLockIdentity = FileIdentity(lockDescriptorInformation)
    }

    deinit {
        _ = Darwin.close(lockDescriptor)
        _ = Darwin.close(descriptor)
    }

    func withLock<Value>(
        _ operation: () throws -> Value
    ) throws -> Value {
        guard getpid() == ownerPID else {
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
        return try Self.processLock.withLock {
            try Task.checkCancellation()
            try validateAnchor()
            try perform(LOCK_EX)

            let result: Result<Value, Error>
            do {
                try validateAnchor()
                try Task.checkCancellation()
                result = .success(try operation())
            } catch {
                result = .failure(error)
            }

            do {
                try perform(LOCK_UN)
                try validateAnchor()
            } catch {
                throw JournalManagedAuthorityError.temporarilyUnavailable
            }
            return try result.get()
        }
    }

    /// Installs one immutable destination without replacing a competing
    /// directory entry. The root directory descriptor is also the flock
    /// descriptor, so every cooperating process uses the same non-replace
    /// namespace and lock domain even if the marker lock file is replaced.
    func installExclusive(
        temporary: URL,
        destination: URL
    ) throws -> Bool {
        guard temporary.deletingLastPathComponent().standardizedFileURL
                == rootURL.standardizedFileURL,
              destination.deletingLastPathComponent().standardizedFileURL
                == rootURL.standardizedFileURL,
              !temporary.lastPathComponent.contains("/"),
              !destination.lastPathComponent.contains("/") else {
            throw JournalManagedAuthorityError.unsafeMirror
        }
        var capturedErrno: Int32 = 0
        let result = temporary.lastPathComponent.withCString {
            temporaryPointer in
            destination.lastPathComponent.withCString {
                destinationPointer -> Int32 in
                let value = Darwin.renameatx_np(
                    descriptor,
                    temporaryPointer,
                    descriptor,
                    destinationPointer,
                    UInt32(RENAME_EXCL)
                )
                if value != 0 { capturedErrno = errno }
                return value
            }
        }
        if result == 0 { return true }
        if capturedErrno == EEXIST { return false }
        throw JournalManagedAuthorityError.temporarilyUnavailable
    }

    /// Reads through a descriptor retained until a second pathname check.
    /// The returned bytes therefore come from the same safe inode that still
    /// occupies the exact destination name after EOF and the injected
    /// replacement checkpoint.
    func readStableRegularFile(
        at url: URL,
        maximumBytes: Int,
        afterRead: () throws -> Void
    ) throws -> Data {
        guard maximumBytes >= 0,
              maximumBytes < Int.max,
              url.deletingLastPathComponent().standardizedFileURL
                == rootURL.standardizedFileURL,
              !url.lastPathComponent.contains("/") else {
            throw JournalManagedAuthorityError.unsafeMirror
        }
        let name = url.lastPathComponent
        var inspected = stat()
        let inspectedStatus = name.withCString {
            Darwin.fstatat(
                descriptor,
                $0,
                &inspected,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard inspectedStatus == 0,
              Self.isSafeRegularFile(inspected),
              inspected.st_size >= 0,
              inspected.st_size <= off_t(maximumBytes) else {
            throw JournalManagedAuthorityError.unsafeMirror
        }

        let openedDescriptor = name.withCString { pointer -> Int32 in
            Darwin.openat(
                descriptor,
                pointer,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard openedDescriptor >= 0 else {
            throw JournalManagedAuthorityError.unsafeMirror
        }
        defer { _ = Darwin.close(openedDescriptor) }

        var opened = stat()
        guard Darwin.fstat(openedDescriptor, &opened) == 0,
              Self.isSafeRegularFile(opened),
              FileIdentity(opened) == FileIdentity(inspected),
              Self.sameStableRegularFile(opened, inspected) else {
            throw JournalManagedAuthorityError.unsafeMirror
        }

        var bytes = Data()
        if opened.st_size > 0 {
            bytes.reserveCapacity(Int(opened.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let remaining = maximumBytes + 1 - bytes.count
            guard remaining > 0 else {
                throw JournalManagedAuthorityError.unsafeMirror
            }
            let requestCount = min(buffer.count, remaining)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(
                    openedDescriptor,
                    $0.baseAddress,
                    requestCount
                )
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw JournalManagedAuthorityError.unsafeMirror
            }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count <= maximumBytes else {
            throw JournalManagedAuthorityError.unsafeMirror
        }

        try afterRead()

        var finalDescriptorInformation = stat()
        var finalPathInformation = stat()
        let finalPathStatus = name.withCString {
            Darwin.fstatat(
                descriptor,
                $0,
                &finalPathInformation,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard Darwin.fstat(
                openedDescriptor,
                &finalDescriptorInformation
              ) == 0,
              finalPathStatus == 0,
              Self.isSafeRegularFile(finalDescriptorInformation),
              Self.isSafeRegularFile(finalPathInformation),
              FileIdentity(finalDescriptorInformation) == FileIdentity(opened),
              FileIdentity(finalPathInformation) == FileIdentity(opened),
              Self.sameStableRegularFile(
                finalDescriptorInformation,
                opened
              ),
              Self.sameStableRegularFile(
                finalPathInformation,
                opened
              ) else {
            throw JournalManagedAuthorityError.unsafeMirror
        }
        return bytes
    }

    private func perform(_ operation: Int32) throws {
        while journalManagedWitnessFlock(descriptor, operation) != 0 {
            if errno == EINTR { continue }
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
    }

    private func validateAnchor() throws {
        var rootDescriptorInformation = stat()
        var rootPathInformation = stat()
        let rootPathStatus = rootURL.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &rootPathInformation)
        }
        var lockDescriptorInformation = stat()
        var lockPathInformation = stat()
        let lockPathStatus = lockFileURL.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &lockPathInformation)
        }
        guard Darwin.fstat(descriptor, &rootDescriptorInformation) == 0,
              rootPathStatus == 0,
              Self.isSafeDirectory(rootDescriptorInformation),
              Self.isSafeDirectory(rootPathInformation),
              FileIdentity(rootDescriptorInformation) == expectedRootIdentity,
              FileIdentity(rootPathInformation) == expectedRootIdentity,
              Darwin.fstat(lockDescriptor, &lockDescriptorInformation) == 0,
              lockPathStatus == 0,
              Self.isSafeRegularFile(lockDescriptorInformation),
              Self.isSafeRegularFile(lockPathInformation),
              FileIdentity(lockDescriptorInformation) == expectedLockIdentity,
              FileIdentity(lockPathInformation) == expectedLockIdentity,
              (try? fileSystem.itemType(at: lockFileURL)) == .regularFile else {
            throw JournalManagedAuthorityError.unsafeMirror
        }
    }

    private static func isSafeRegularFile(
        _ information: stat
    ) -> Bool {
        information.st_mode & S_IFMT == S_IFREG
            && information.st_nlink == 1
    }

    private static func isSafeDirectory(
        _ information: stat
    ) -> Bool {
        information.st_mode & S_IFMT == S_IFDIR
    }

    private static func sameStableRegularFile(
        _ lhs: stat,
        _ rhs: stat
    ) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_mode == rhs.st_mode
            && lhs.st_nlink == rhs.st_nlink
            && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
            && lhs.st_birthtimespec.tv_sec == rhs.st_birthtimespec.tv_sec
            && lhs.st_birthtimespec.tv_nsec == rhs.st_birthtimespec.tv_nsec
            && lhs.st_gen == rhs.st_gen
    }
}
