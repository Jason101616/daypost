import CryptoKit
import Darwin
import Foundation
import LocalJournalCore

@_silgen_name("flock")
private func journalMigrationManifestFileStoreFlock(
    _ descriptor: Int32,
    _ operation: Int32
) -> Int32

enum JournalMigrationManifestFileStoreError:
    Error,
    Equatable,
    Sendable
{
    case fixtureAuthorityRejected
    case manifestBoundaryRejected
    case unsafeParentDirectory
    case unsafeManifestFile
    case existingManifestMismatch
    case invalidCanonicalManifest
    case temporarilyUnavailable
}

enum JournalMigrationManifestFileStoreCheckpoint:
    Equatable,
    Sendable
{
    case afterTemporaryFileCreatedBeforeWrite
    case afterTemporaryFileSynchronized
    case afterRenameBeforeParentDirectorySynchronized
    case afterManifestFileSynchronizedBeforeParentDirectory
    case afterParentDirectorySynchronizedBeforeReadBack
    case afterManifestBytesReadBeforeFinalIdentityValidation
}

/// A process-retained proof that the exact canonical manifest was installed
/// and read back through the same task-owned parent directory domain. This is
/// deliberately non-Codable and is not restart or cutover authority.
final class JournalMigrationManifestDurableFileProofV1:
    @unchecked Sendable
{
    let migrationManifestDigest: String
    let manifestFileIdentityDigest: String
    let isCutoverEligible = false

    private let verifiedManifest: JournalMigrationVerifiedManifestV1
    private let runVerification: JournalTaskOwnedFixtureRunVerification
    private let anchor: JournalMigrationManifestFileStoreAnchor
    private let manifestIdentity: JournalMigrationManifestFileIdentity
    private let canonicalBytes: Data

    fileprivate init(
        verifiedManifest: JournalMigrationVerifiedManifestV1,
        runVerification: JournalTaskOwnedFixtureRunVerification,
        anchor: JournalMigrationManifestFileStoreAnchor,
        manifestIdentity: JournalMigrationManifestFileIdentity,
        canonicalBytes: Data
    ) throws {
        guard let retainedAnchor = try? anchor.duplicate() else {
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
        self.verifiedManifest = verifiedManifest
        self.runVerification = runVerification
        self.anchor = retainedAnchor
        self.manifestIdentity = manifestIdentity
        self.canonicalBytes = canonicalBytes
        migrationManifestDigest =
            verifiedManifest.manifest.migrationManifestDigest
        manifestFileIdentityDigest = manifestIdentity.opaqueDigest
    }

    func revalidateHeldBoundary() throws -> JournalMigrationManifestV1 {
        do {
            try runVerification.revalidate()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .fixtureAuthorityRejected
        }
        do {
            try verifiedManifest.revalidateHeldBoundary()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .manifestBoundaryRejected
        }
        let authorityDigest: String
        do {
            authorityDigest =
                try runVerification.fixtureRunAuthorityDigest()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .fixtureAuthorityRejected
        }
        guard authorityDigest
                == verifiedManifest.manifest.legacyRootFingerprint else {
            throw JournalMigrationManifestFileStoreError
                .manifestBoundaryRejected
        }
        let readBack = try anchor.readStableManifest(
            maximumBytes:
                JournalMigrationManifestV1.maximumCanonicalByteCount,
            afterRead: {}
        )
        try anchor.rejectUnexpectedManifestTemporaries()
        guard readBack.identity == manifestIdentity,
              readBack.bytes == canonicalBytes,
              try JournalMigrationManifestV1.decodeCanonicalJSONData(
                readBack.bytes
              ) == verifiedManifest.manifest else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        try anchor.revalidate()
        try runVerification.revalidate()
        try verifiedManifest.revalidateHeldBoundary()
        return verifiedManifest.manifest
    }
}

/// Durable, immutable storage for the task-owned MigrationManifestV1. The
/// exact path comes only from the consumed fixture-run verification. Portable
/// bytes reopened later are structural evidence; only the returned retained
/// proof continues to carry the in-process authority boundary.
final class JournalMigrationManifestFileStore: @unchecked Sendable {
    typealias FaultInjector =
        @Sendable (
            JournalMigrationManifestFileStoreCheckpoint
        ) throws -> Void

    let manifestURL: URL

    fileprivate static let destinationName = "manifest.json"
    private static let processLock = NSRecursiveLock()

    private let runVerification: JournalTaskOwnedFixtureRunVerification
    private let anchor: JournalMigrationManifestFileStoreAnchor
    private let faultInjector: FaultInjector

    init(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        faultInjector: @escaping FaultInjector = { _ in }
    ) throws {
        do {
            try runVerification.revalidate()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .fixtureAuthorityRejected
        }
        let artifactsRootURL =
            runVerification.migrationManifestArtifactsRootURL
                .standardizedFileURL
        let manifestURL = runVerification.migrationManifestURL
            .standardizedFileURL
        let expectedURL = artifactsRootURL.appendingPathComponent(
            Self.destinationName,
            isDirectory: false
        ).standardizedFileURL
        guard manifestURL == expectedURL,
              manifestURL.deletingLastPathComponent()
                == artifactsRootURL else {
            throw JournalMigrationManifestFileStoreError
                .fixtureAuthorityRejected
        }

        self.runVerification = runVerification
        self.manifestURL = manifestURL
        self.faultInjector = faultInjector
        anchor = try JournalMigrationManifestFileStoreAnchor(
            parentURL: artifactsRootURL
        )
        try validateFixtureBoundary()
    }

    func loadStructuralManifest() throws -> JournalMigrationManifestV1? {
        try withExclusiveParentLock {
            try validateFixtureBoundary()
            try anchor.rejectUnexpectedManifestTemporaries()
            let result: JournalMigrationManifestV1?
            do {
                let readBack = try anchor.readStableManifestIfPresent(
                    maximumBytes:
                        JournalMigrationManifestV1.maximumCanonicalByteCount,
                    afterRead: {
                        try faultInjector(
                            .afterManifestBytesReadBeforeFinalIdentityValidation
                        )
                    }
                )
                if let readBack {
                    result = try Self.decodeCanonical(readBack.bytes)
                } else {
                    result = nil
                }
            } catch let error
                as JournalMigrationManifestFileStoreError {
                throw error
            } catch {
                throw JournalMigrationManifestFileStoreError
                    .invalidCanonicalManifest
            }
            try validateFixtureBoundary()
            return result
        }
    }

    func persist(
        _ verifiedManifest: JournalMigrationVerifiedManifestV1
    ) throws -> JournalMigrationManifestDurableFileProofV1 {
        let canonicalBytes: Data
        do {
            canonicalBytes =
                try verifiedManifest.manifest.canonicalJSONData()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .invalidCanonicalManifest
        }
        guard !canonicalBytes.isEmpty,
              canonicalBytes.count
                <= JournalMigrationManifestV1.maximumCanonicalByteCount else {
            throw JournalMigrationManifestFileStoreError
                .invalidCanonicalManifest
        }

        return try withExclusiveParentLock {
            try validateManifestBoundary(verifiedManifest)
            try anchor.rejectUnexpectedManifestTemporaries()

            if let existing = try anchor.readStableManifestIfPresent(
                maximumBytes:
                    JournalMigrationManifestV1.maximumCanonicalByteCount,
                afterRead: {}
            ) {
                guard existing.bytes == canonicalBytes,
                      try Self.decodeCanonical(existing.bytes)
                        == verifiedManifest.manifest else {
                    throw JournalMigrationManifestFileStoreError
                        .existingManifestMismatch
                }
                // A prior attempt may have installed the exact immutable
                // manifest and failed before synchronizing its directory
                // entry. Every idempotent retry closes that durability gap.
                try anchor.synchronizeStableManifest(
                    expectedIdentity: existing.identity,
                    expectedBytes: canonicalBytes,
                    maximumBytes:
                        JournalMigrationManifestV1
                            .maximumCanonicalByteCount
                )
                try faultInjector(
                    .afterManifestFileSynchronizedBeforeParentDirectory
                )
                try anchor.synchronizeParent()
                try faultInjector(
                    .afterParentDirectorySynchronizedBeforeReadBack
                )
                try validateManifestBoundary(verifiedManifest)
                let readBack = try anchor.readStableManifest(
                    maximumBytes:
                        JournalMigrationManifestV1
                            .maximumCanonicalByteCount,
                    afterRead: {
                        try faultInjector(
                            .afterManifestBytesReadBeforeFinalIdentityValidation
                        )
                    }
                )
                return try makeProof(
                    verifiedManifest: verifiedManifest,
                    expectedBytes: canonicalBytes,
                    readBack: readBack
                )
            }

            let temporaryName =
                ".manifest-\(UUID().uuidString.lowercased()).tmp"
            var installed = false
            var temporaryExists = false
            do {
                temporaryExists = true
                let temporaryIdentity =
                    try anchor.writeExclusiveSynchronized(
                    canonicalBytes,
                    name: temporaryName,
                    afterCreate: {
                        try faultInjector(
                            .afterTemporaryFileCreatedBeforeWrite
                        )
                    }
                )
                try faultInjector(.afterTemporaryFileSynchronized)
                try validateManifestBoundary(verifiedManifest)

                let destinationIdentity:
                    JournalMigrationManifestFileIdentity
                installed = try anchor.installExclusive(
                    temporaryName: temporaryName
                )
                if installed {
                    temporaryExists = false
                    destinationIdentity = temporaryIdentity
                    try faultInjector(
                        .afterRenameBeforeParentDirectorySynchronized
                    )
                } else {
                    let winner = try anchor.readStableManifest(
                        maximumBytes:
                            JournalMigrationManifestV1
                                .maximumCanonicalByteCount,
                        afterRead: {}
                    )
                    guard winner.bytes == canonicalBytes,
                          try Self.decodeCanonical(winner.bytes)
                            == verifiedManifest.manifest else {
                        throw JournalMigrationManifestFileStoreError
                            .existingManifestMismatch
                    }
                    destinationIdentity = winner.identity
                    try anchor.removeTemporary(name: temporaryName)
                    temporaryExists = false
                }

                try validateManifestBoundary(verifiedManifest)
                try anchor.synchronizeStableManifest(
                    expectedIdentity: destinationIdentity,
                    expectedBytes: canonicalBytes,
                    maximumBytes:
                        JournalMigrationManifestV1
                            .maximumCanonicalByteCount
                )
                try faultInjector(
                    .afterManifestFileSynchronizedBeforeParentDirectory
                )
                try anchor.synchronizeParent()
                try faultInjector(
                    .afterParentDirectorySynchronizedBeforeReadBack
                )
                try validateManifestBoundary(verifiedManifest)
                let readBack = try anchor.readStableManifest(
                    maximumBytes:
                        JournalMigrationManifestV1
                            .maximumCanonicalByteCount,
                    afterRead: {
                        try faultInjector(
                            .afterManifestBytesReadBeforeFinalIdentityValidation
                        )
                    }
                )
                return try makeProof(
                    verifiedManifest: verifiedManifest,
                    expectedBytes: canonicalBytes,
                    readBack: readBack
                )
            } catch {
                if temporaryExists && !installed {
                    try? anchor.removeTemporary(name: temporaryName)
                    try? anchor.synchronizeParent()
                }
                throw error
            }
        }
    }

    private func makeProof(
        verifiedManifest: JournalMigrationVerifiedManifestV1,
        expectedBytes: Data,
        readBack: JournalMigrationManifestFileReadBack
    ) throws -> JournalMigrationManifestDurableFileProofV1 {
        guard readBack.bytes == expectedBytes,
              try Self.decodeCanonical(readBack.bytes)
                == verifiedManifest.manifest else {
            throw JournalMigrationManifestFileStoreError
                .invalidCanonicalManifest
        }
        try validateManifestBoundary(verifiedManifest)
        try anchor.rejectUnexpectedManifestTemporaries()
        return try JournalMigrationManifestDurableFileProofV1(
            verifiedManifest: verifiedManifest,
            runVerification: runVerification,
            anchor: anchor,
            manifestIdentity: readBack.identity,
            canonicalBytes: expectedBytes
        )
    }

    private func validateFixtureBoundary() throws {
        do {
            try runVerification.revalidate()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .fixtureAuthorityRejected
        }
        try anchor.revalidate()
        guard anchor.parentURL.standardizedFileURL
                == runVerification.migrationManifestArtifactsRootURL
                    .standardizedFileURL,
              manifestURL
                == runVerification.migrationManifestURL
                    .standardizedFileURL else {
            throw JournalMigrationManifestFileStoreError
                .fixtureAuthorityRejected
        }
    }

    private func validateManifestBoundary(
        _ verifiedManifest: JournalMigrationVerifiedManifestV1
    ) throws {
        try validateFixtureBoundary()
        do {
            try verifiedManifest.revalidateHeldBoundary()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .manifestBoundaryRejected
        }
        let authorityDigest: String
        do {
            authorityDigest =
                try runVerification.fixtureRunAuthorityDigest()
        } catch {
            throw JournalMigrationManifestFileStoreError
                .fixtureAuthorityRejected
        }
        guard authorityDigest
                == verifiedManifest.manifest.legacyRootFingerprint else {
            throw JournalMigrationManifestFileStoreError
                .manifestBoundaryRejected
        }
    }

    private func withExclusiveParentLock<Value>(
        _ body: () throws -> Value
    ) throws -> Value {
        try Self.processLock.withLock {
            try anchor.lockExclusive()
            let result: Result<Value, Error>
            do {
                result = .success(try body())
            } catch {
                result = .failure(error)
            }
            do {
                try anchor.unlock()
            } catch {
                throw JournalMigrationManifestFileStoreError
                    .temporarilyUnavailable
            }
            return try result.get()
        }
    }

    private static func decodeCanonical(
        _ bytes: Data
    ) throws -> JournalMigrationManifestV1 {
        do {
            let manifest =
                try JournalMigrationManifestV1.decodeCanonicalJSONData(bytes)
            guard try manifest.canonicalJSONData() == bytes else {
                throw JournalMigrationManifestFileStoreError
                    .invalidCanonicalManifest
            }
            return manifest
        } catch let error
            as JournalMigrationManifestFileStoreError {
            throw error
        } catch {
            throw JournalMigrationManifestFileStoreError
                .invalidCanonicalManifest
        }
    }
}

private struct JournalMigrationManifestFileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let changeSeconds: Int64
    let changeNanoseconds: Int64

    init(_ information: stat) {
        device = UInt64(bitPattern: Int64(information.st_dev))
        inode = UInt64(information.st_ino)
        size = Int64(information.st_size)
        modificationSeconds = Int64(information.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(
            information.st_mtimespec.tv_nsec
        )
        changeSeconds = Int64(information.st_ctimespec.tv_sec)
        changeNanoseconds = Int64(information.st_ctimespec.tv_nsec)
    }

    var opaqueDigest: String {
        let value =
            "\(device):\(inode):\(size):\(modificationSeconds):"
                + "\(modificationNanoseconds):\(changeSeconds):"
                + "\(changeNanoseconds)"
        return SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func isSameObjectAndSize(
        as other: JournalMigrationManifestFileIdentity
    ) -> Bool {
        device == other.device
            && inode == other.inode
            && size == other.size
    }
}

private struct JournalMigrationManifestDirectoryIdentity:
    Equatable,
    Sendable
{
    let device: UInt64
    let inode: UInt64
    let ownerUID: UInt32
    let permissionMode: UInt16

    init(_ information: stat) {
        device = UInt64(bitPattern: Int64(information.st_dev))
        inode = UInt64(information.st_ino)
        ownerUID = information.st_uid
        permissionMode = UInt16(information.st_mode & 0o777)
    }
}

private struct JournalMigrationManifestFileReadBack: Sendable {
    let bytes: Data
    let identity: JournalMigrationManifestFileIdentity
}

private final class JournalMigrationManifestFileStoreAnchor:
    @unchecked Sendable
{
    let parentURL: URL

    private let descriptor: Int32
    private let ownerPID: Int32
    private let expectedParentIdentity:
        JournalMigrationManifestDirectoryIdentity

    init(parentURL: URL) throws {
        let standardized = parentURL.standardizedFileURL
        let opened = standardized.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(
                path,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard opened >= 0 else {
            throw JournalMigrationManifestFileStoreError
                .unsafeParentDirectory
        }

        var descriptorInformation = stat()
        var pathInformation = stat()
        let pathStatus = standardized
            .withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.lstat(path, &pathInformation)
            }
        guard Darwin.fstat(opened, &descriptorInformation) == 0,
              pathStatus == 0,
              Self.isSafePrivateDirectory(descriptorInformation),
              Self.isSafePrivateDirectory(pathInformation),
              Self.sameObject(
                descriptorInformation,
                pathInformation
              ) else {
            _ = Darwin.close(opened)
            throw JournalMigrationManifestFileStoreError
                .unsafeParentDirectory
        }
        self.parentURL = standardized
        descriptor = opened
        ownerPID = getpid()
        expectedParentIdentity =
            JournalMigrationManifestDirectoryIdentity(
                descriptorInformation
            )
    }

    private init(
        parentURL: URL,
        descriptor: Int32,
        ownerPID: Int32,
        expectedParentIdentity:
            JournalMigrationManifestDirectoryIdentity
    ) {
        self.parentURL = parentURL
        self.descriptor = descriptor
        self.ownerPID = ownerPID
        self.expectedParentIdentity = expectedParentIdentity
    }

    deinit {
        _ = Darwin.close(descriptor)
    }

    func duplicate() throws -> JournalMigrationManifestFileStoreAnchor {
        try checkProcess()
        let duplicated = Darwin.fcntl(
            descriptor,
            F_DUPFD_CLOEXEC,
            0
        )
        guard duplicated >= 0 else {
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
        return JournalMigrationManifestFileStoreAnchor(
            parentURL: parentURL,
            descriptor: duplicated,
            ownerPID: ownerPID,
            expectedParentIdentity: expectedParentIdentity
        )
    }

    func revalidate() throws {
        try checkProcess()
        var descriptorInformation = stat()
        var pathInformation = stat()
        let pathStatus = parentURL
            .withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.lstat(path, &pathInformation)
            }
        guard Darwin.fstat(descriptor, &descriptorInformation) == 0,
              pathStatus == 0,
              Self.isSafePrivateDirectory(descriptorInformation),
              Self.isSafePrivateDirectory(pathInformation),
              JournalMigrationManifestDirectoryIdentity(
                descriptorInformation
              )
                == expectedParentIdentity,
              JournalMigrationManifestDirectoryIdentity(pathInformation)
                == expectedParentIdentity else {
            throw JournalMigrationManifestFileStoreError
                .unsafeParentDirectory
        }
    }

    func lockExclusive() throws {
        try checkProcess()
        try revalidate()
        while journalMigrationManifestFileStoreFlock(
            descriptor,
            LOCK_EX
        ) != 0 {
            if errno == EINTR { continue }
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
        do {
            try revalidate()
        } catch {
            _ = journalMigrationManifestFileStoreFlock(
                descriptor,
                LOCK_UN
            )
            throw error
        }
    }

    func unlock() throws {
        try checkProcess()
        while journalMigrationManifestFileStoreFlock(
            descriptor,
            LOCK_UN
        ) != 0 {
            if errno == EINTR { continue }
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
        try revalidate()
    }

    func writeExclusiveSynchronized(
        _ bytes: Data,
        name: String,
        afterCreate: () throws -> Void
    ) throws -> JournalMigrationManifestFileIdentity {
        try validateTemporaryName(name)
        try revalidate()
        let opened = name.withCString {
            Darwin.openat(
                descriptor,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                mode_t(0o600)
            )
        }
        guard opened >= 0 else {
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
        var shouldClose = true
        defer {
            if shouldClose {
                _ = Darwin.close(opened)
            }
        }
        var information = stat()
        guard Darwin.fstat(opened, &information) == 0,
              Self.isSafePrivateRegularFile(information),
              information.st_nlink == 1 else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        try afterCreate()
        try bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let count = Darwin.write(
                    opened,
                    base.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if count < 0 {
                    if errno == EINTR { continue }
                    throw JournalMigrationManifestFileStoreError
                        .temporarilyUnavailable
                }
                guard count > 0 else {
                    throw JournalMigrationManifestFileStoreError
                        .temporarilyUnavailable
                }
                offset += count
            }
        }
        try Self.synchronizeFile(opened)
        guard Darwin.fstat(opened, &information) == 0,
              Self.isSafePrivateRegularFile(information),
              information.st_nlink == 1,
              information.st_size == off_t(bytes.count) else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        guard Darwin.close(opened) == 0 else {
            shouldClose = false
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
        shouldClose = false
        try revalidate()
        return JournalMigrationManifestFileIdentity(information)
    }

    func installExclusive(temporaryName: String) throws -> Bool {
        try validateTemporaryName(temporaryName)
        try revalidate()
        var capturedErrno: Int32 = 0
        let result = temporaryName.withCString { temporaryPointer in
            JournalMigrationManifestFileStore.destinationName.withCString {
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
        throw JournalMigrationManifestFileStoreError
            .temporarilyUnavailable
    }

    func removeTemporary(name: String) throws {
        try validateTemporaryName(name)
        if name.withCString({
            Darwin.unlinkat(descriptor, $0, 0)
        }) == 0 {
            return
        }
        if errno == ENOENT { return }
        throw JournalMigrationManifestFileStoreError
            .temporarilyUnavailable
    }

    func synchronizeParent() throws {
        try revalidate()
        try Self.synchronizeFile(descriptor)
        try revalidate()
    }

    func synchronizeStableManifest(
        expectedIdentity: JournalMigrationManifestFileIdentity,
        expectedBytes: Data,
        maximumBytes: Int
    ) throws {
        let before = try readStableManifest(
            maximumBytes: maximumBytes,
            afterRead: {}
        )
        guard before.identity.isSameObjectAndSize(
                as: expectedIdentity
              ),
              before.bytes == expectedBytes else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }

        let opened =
            JournalMigrationManifestFileStore.destinationName.withCString {
                Darwin.openat(
                    descriptor,
                    $0,
                    O_RDWR | O_CLOEXEC | O_NOFOLLOW
                )
            }
        guard opened >= 0 else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        defer { _ = Darwin.close(opened) }

        var openedInformation = stat()
        guard Darwin.fstat(opened, &openedInformation) == 0,
              Self.isSafePrivateRegularFile(openedInformation),
              openedInformation.st_nlink == 1,
              JournalMigrationManifestFileIdentity(openedInformation)
                .isSameObjectAndSize(as: expectedIdentity) else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        try Self.synchronizeFile(opened)

        var finalDescriptorInformation = stat()
        var finalPathInformation = stat()
        let finalPathStatus =
            JournalMigrationManifestFileStore.destinationName.withCString {
                Darwin.fstatat(
                    descriptor,
                    $0,
                    &finalPathInformation,
                    AT_SYMLINK_NOFOLLOW
                )
            }
        guard Darwin.fstat(
                opened,
                &finalDescriptorInformation
              ) == 0,
              finalPathStatus == 0,
              Self.isSafePrivateRegularFile(finalDescriptorInformation),
              Self.isSafePrivateRegularFile(finalPathInformation),
              finalDescriptorInformation.st_nlink == 1,
              finalPathInformation.st_nlink == 1,
              JournalMigrationManifestFileIdentity(
                finalDescriptorInformation
              ).isSameObjectAndSize(as: expectedIdentity),
              JournalMigrationManifestFileIdentity(finalPathInformation)
                .isSameObjectAndSize(as: expectedIdentity) else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        try revalidate()
    }

    func rejectUnexpectedManifestTemporaries() throws {
        try revalidate()
        let directoryDescriptor = ".".withCString {
            Darwin.openat(
                descriptor,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard directoryDescriptor >= 0 else {
            throw JournalMigrationManifestFileStoreError
                .unsafeParentDirectory
        }
        guard let stream = Darwin.fdopendir(directoryDescriptor) else {
            _ = Darwin.close(directoryDescriptor)
            throw JournalMigrationManifestFileStoreError
                .unsafeParentDirectory
        }
        defer { _ = Darwin.closedir(stream) }

        errno = 0
        while let entry = Darwin.readdir(stream) {
            var nameBytes = entry.pointee.d_name
            let name = withUnsafeBytes(of: &nameBytes) { rawBuffer in
                String(
                    cString: rawBuffer.baseAddress!
                        .assumingMemoryBound(to: CChar.self)
                )
            }
            if name.hasPrefix(".manifest-"),
               name.hasSuffix(".tmp") {
                throw JournalMigrationManifestFileStoreError
                    .unsafeManifestFile
            }
            errno = 0
        }
        guard errno == 0 else {
            throw JournalMigrationManifestFileStoreError
                .unsafeParentDirectory
        }
        try revalidate()
    }

    func readStableManifestIfPresent(
        maximumBytes: Int,
        afterRead: () throws -> Void
    ) throws -> JournalMigrationManifestFileReadBack? {
        var information = stat()
        let status =
            JournalMigrationManifestFileStore.destinationName.withCString {
            Darwin.fstatat(
                descriptor,
                $0,
                &information,
                AT_SYMLINK_NOFOLLOW
            )
        }
        if status != 0 {
            if errno == ENOENT { return nil }
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        return try readStableManifest(
            maximumBytes: maximumBytes,
            afterRead: afterRead
        )
    }

    func readStableManifest(
        maximumBytes: Int,
        afterRead: () throws -> Void
    ) throws -> JournalMigrationManifestFileReadBack {
        try revalidate()
        guard maximumBytes >= 0,
              maximumBytes < Int.max else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        var inspected = stat()
        let inspectedStatus =
            JournalMigrationManifestFileStore.destinationName.withCString {
            Darwin.fstatat(
                descriptor,
                $0,
                &inspected,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard inspectedStatus == 0,
              Self.isSafePrivateRegularFile(inspected),
              inspected.st_nlink == 1,
              inspected.st_size >= 0,
              inspected.st_size <= off_t(maximumBytes) else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }

        let opened =
            JournalMigrationManifestFileStore.destinationName.withCString {
            Darwin.openat(
                descriptor,
                $0,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard opened >= 0 else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        defer { _ = Darwin.close(opened) }

        var openedInformation = stat()
        guard Darwin.fstat(opened, &openedInformation) == 0,
              Self.isSafePrivateRegularFile(openedInformation),
              openedInformation.st_nlink == 1,
              Self.sameStableFile(openedInformation, inspected) else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }

        var bytes = Data()
        if openedInformation.st_size > 0 {
            bytes.reserveCapacity(Int(openedInformation.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let remaining = maximumBytes + 1 - bytes.count
            guard remaining > 0 else {
                throw JournalMigrationManifestFileStoreError
                    .unsafeManifestFile
            }
            let requestCount = min(buffer.count, remaining)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(opened, $0.baseAddress, requestCount)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw JournalMigrationManifestFileStoreError
                    .unsafeManifestFile
            }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count <= maximumBytes else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }

        try afterRead()

        var finalDescriptorInformation = stat()
        var finalPathInformation = stat()
        let finalPathStatus =
            JournalMigrationManifestFileStore.destinationName.withCString {
            Darwin.fstatat(
                descriptor,
                $0,
                &finalPathInformation,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard Darwin.fstat(
                opened,
                &finalDescriptorInformation
              ) == 0,
              finalPathStatus == 0,
              Self.isSafePrivateRegularFile(finalDescriptorInformation),
              Self.isSafePrivateRegularFile(finalPathInformation),
              finalDescriptorInformation.st_nlink == 1,
              finalPathInformation.st_nlink == 1,
              Self.sameStableFile(
                finalDescriptorInformation,
                openedInformation
              ),
              Self.sameStableFile(
                finalPathInformation,
                openedInformation
              ),
              bytes.count == Int(finalDescriptorInformation.st_size) else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
        try revalidate()
        return JournalMigrationManifestFileReadBack(
            bytes: bytes,
            identity:
                JournalMigrationManifestFileIdentity(
                    finalDescriptorInformation
                )
        )
    }

    private func checkProcess() throws {
        guard getpid() == ownerPID else {
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
    }

    private func validateTemporaryName(_ name: String) throws {
        guard name.hasPrefix(".manifest-"),
              name.hasSuffix(".tmp"),
              !name.contains("/"),
              name.utf8.count <= 128 else {
            throw JournalMigrationManifestFileStoreError
                .unsafeManifestFile
        }
    }

    private static func synchronizeFile(_ descriptor: Int32) throws {
        while Darwin.fsync(descriptor) != 0 {
            if errno == EINTR { continue }
            throw JournalMigrationManifestFileStoreError
                .temporarilyUnavailable
        }
    }

    private static func sameObject(
        _ lhs: stat,
        _ rhs: stat
    ) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func sameStableFile(
        _ lhs: stat,
        _ rhs: stat
    ) -> Bool {
        sameObject(lhs, rhs)
            && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private static func isSafePrivateDirectory(
        _ information: stat
    ) -> Bool {
        (information.st_mode & S_IFMT) == S_IFDIR
            && information.st_uid == geteuid()
            && (information.st_mode & 0o077) == 0
    }

    private static func isSafePrivateRegularFile(
        _ information: stat
    ) -> Bool {
        (information.st_mode & S_IFMT) == S_IFREG
            && information.st_uid == geteuid()
            && (information.st_mode & 0o077) == 0
    }
}
