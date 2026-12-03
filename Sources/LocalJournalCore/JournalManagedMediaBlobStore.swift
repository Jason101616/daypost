import CryptoKit
import Darwin
import Foundation

public enum JournalManagedMediaImportConsent: Equatable, Sendable {
    case explicitlyGranted
    case denied
}

public enum JournalManagedMediaBlobStoreFault:
    Equatable,
    Sendable,
    CustomStringConvertible
{
    case beforePublish
    case writeFailure(afterByteCount: Int64)

    public var description: String {
        switch self {
        case .beforePublish:
            return "before-publish"
        case .writeFailure(let byteCount):
            return "write-\(byteCount)"
        }
    }
}

public enum JournalManagedMediaBlobIOStage: Equatable, Sendable {
    case inspectRoot
    case openRoot
    case openSource
    case inspectFile
    case createStaging
    case read
    case write
    case synchronize
    case close
    case removeStaging
    case publish
}

public enum JournalManagedMediaBlobStoreError: Error, Equatable, Sendable {
    case invalidIdentity
    case consentRequired
    case invalidRelativePath
    case unsafeSourceRoot
    case unsafeStoreRoot
    case unsafeRestoreRoot
    case sourceRejected
    case sourceNotRegularFile
    case destinationRejected
    case destinationAlreadyExists
    case blobMissing
    case blobMismatch
    case readLimitExceeded
    case injectedFailure(JournalManagedMediaBlobStoreFault)
    case ioFailure(JournalManagedMediaBlobIOStage)
}

public struct JournalManagedMediaBlobIdentity:
    Hashable,
    Sendable,
    CustomStringConvertible
{
    public let sha256: String
    public let byteCount: Int64

    public init(sha256: String, byteCount: Int64) throws {
        let normalized = sha256.lowercased()
        guard byteCount >= 0,
              normalized.count == 64,
              normalized.utf8.allSatisfy({ byte in
                  (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
              }) else {
            throw JournalManagedMediaBlobStoreError.invalidIdentity
        }
        self.sha256 = normalized
        self.byteCount = byteCount
    }

    public var fileName: String {
        "\(sha256)-\(byteCount)"
    }

    public var description: String {
        "JournalManagedMediaBlobIdentity(bytes: \(byteCount))"
    }
}

/// Task- or app-owned content-addressed media storage.
///
/// The caller must provide the exact authorized source and store roots. This
/// type does not discover Photos, journal roots, security-scoped bookmarks, or
/// any production location. All caller paths below those roots are relative and
/// walked with `openat(O_NOFOLLOW)`.
public struct JournalManagedMediaBlobStore: Sendable {
    private static let stagingPrefix = ".localjournal-managed-media-"
    private static let stagingSuffix = ".staging"
    private static let bufferByteCount = 64 * 1024

    public let authorizedSourceRoot: URL
    public let storeRoot: URL

    public init(
        authorizedSourceRoot: URL,
        storeRoot: URL
    ) throws {
        let source = authorizedSourceRoot.standardizedFileURL
        let store = storeRoot.standardizedFileURL
        let sourceDescriptor = try Self.openRoot(
            source,
            rejection: .unsafeSourceRoot
        )
        defer { _ = Darwin.close(sourceDescriptor) }
        let storeDescriptor = try Self.openRoot(
            store,
            rejection: .unsafeStoreRoot
        )
        defer { _ = Darwin.close(storeDescriptor) }

        self.authorizedSourceRoot = source
        self.storeRoot = store
    }

    @discardableResult
    public func importBlob(
        relativeSourcePath: String,
        consent: JournalManagedMediaImportConsent,
        fault: JournalManagedMediaBlobStoreFault? = nil
    ) throws -> JournalManagedMediaBlobIdentity {
        guard consent == .explicitlyGranted else {
            throw JournalManagedMediaBlobStoreError.consentRequired
        }
        let sourceComponents = try Self.relativeComponents(
            relativeSourcePath
        )
        let sourceRootDescriptor = try Self.openRoot(
            authorizedSourceRoot,
            rejection: .unsafeSourceRoot
        )
        defer { _ = Darwin.close(sourceRootDescriptor) }
        let sourceDescriptor = try Self.openSource(
            components: sourceComponents,
            rootDescriptor: sourceRootDescriptor
        )
        defer { _ = Darwin.close(sourceDescriptor) }
        let sourceBefore = try Self.requireRegularFile(
            sourceDescriptor,
            singleLink: false,
            rejection: .sourceNotRegularFile
        )

        let storeDescriptor = try Self.openRoot(
            storeRoot,
            rejection: .unsafeStoreRoot
        )
        defer { _ = Darwin.close(storeDescriptor) }
        let stagingName = Self.stagingName()
        var stagingExists = true
        defer {
            if stagingExists {
                _ = Self.unlink(stagingName, from: storeDescriptor)
            }
        }
        var stagingDescriptor = try Self.createStaging(
            name: stagingName,
            parentDescriptor: storeDescriptor
        )
        defer {
            if stagingDescriptor >= 0 {
                _ = Darwin.close(stagingDescriptor)
            }
        }

        let copied = try Self.copyAndHash(
            sourceDescriptor: sourceDescriptor,
            destinationDescriptor: stagingDescriptor,
            fault: fault
        )
        let sourceAfter = try Self.requireRegularFile(
            sourceDescriptor,
            singleLink: false,
            rejection: .sourceNotRegularFile
        )
        guard Self.sameStableFile(sourceBefore, sourceAfter),
              copied.byteCount == Int64(sourceBefore.st_size) else {
            throw JournalManagedMediaBlobStoreError.sourceRejected
        }
        try Self.makeDurableReadOnly(stagingDescriptor)
        guard Darwin.close(stagingDescriptor) == 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.close)
        }
        stagingDescriptor = -1

        let identity = try JournalManagedMediaBlobIdentity(
            sha256: copied.sha256,
            byteCount: copied.byteCount
        )
        try Self.verifyFile(
            name: stagingName,
            parentDescriptor: storeDescriptor,
            expected: identity,
            missing: .ioFailure(.inspectFile)
        )
        if fault == .beforePublish {
            throw JournalManagedMediaBlobStoreError.injectedFailure(
                .beforePublish
            )
        }

        if try Self.destinationExists(
            name: identity.fileName,
            parentDescriptor: storeDescriptor
        ) {
            try Self.verifyFile(
                name: identity.fileName,
                parentDescriptor: storeDescriptor,
                expected: identity,
                missing: .blobMissing
            )
            try Self.removeStaging(
                stagingName,
                parentDescriptor: storeDescriptor
            )
            stagingExists = false
            return identity
        }

        do {
            try Self.publishExclusive(
                stagingName,
                as: identity.fileName,
                parentDescriptor: storeDescriptor
            )
            stagingExists = false
        } catch JournalManagedMediaBlobStoreError.destinationAlreadyExists {
            try Self.verifyFile(
                name: identity.fileName,
                parentDescriptor: storeDescriptor,
                expected: identity,
                missing: .blobMissing
            )
            try Self.removeStaging(
                stagingName,
                parentDescriptor: storeDescriptor
            )
            stagingExists = false
        }
        try Self.synchronizeDirectory(storeDescriptor)
        return identity
    }

    public func verifyBlob(
        _ identity: JournalManagedMediaBlobIdentity
    ) throws {
        let storeDescriptor = try Self.openRoot(
            storeRoot,
            rejection: .unsafeStoreRoot
        )
        defer { _ = Darwin.close(storeDescriptor) }
        try Self.verifyFile(
            name: identity.fileName,
            parentDescriptor: storeDescriptor,
            expected: identity,
            missing: .blobMissing
        )
    }

    public func readBlob(
        _ identity: JournalManagedMediaBlobIdentity,
        maximumByteCount: Int64
    ) throws -> Data {
        guard maximumByteCount >= 0,
              identity.byteCount <= maximumByteCount,
              identity.byteCount <= Int64(Int.max) else {
            throw JournalManagedMediaBlobStoreError.readLimitExceeded
        }
        let storeDescriptor = try Self.openRoot(
            storeRoot,
            rejection: .unsafeStoreRoot
        )
        defer { _ = Darwin.close(storeDescriptor) }
        let descriptor = try Self.openBlob(
            name: identity.fileName,
            parentDescriptor: storeDescriptor,
            missing: .blobMissing
        )
        defer { _ = Darwin.close(descriptor) }
        let result = try Self.readAndHash(
            descriptor,
            collectingBytes: true
        )
        guard result.sha256 == identity.sha256,
              result.byteCount == identity.byteCount else {
            throw JournalManagedMediaBlobStoreError.blobMismatch
        }
        return result.data
    }

    /// Restores a verified blob to a new, explicitly authorized task-owned
    /// location. Every destination directory must already exist. The final file
    /// is published with an exclusive atomic rename only after a second hash of
    /// the staged bytes matches the content identity.
    @discardableResult
    public func restoreBlob(
        _ identity: JournalManagedMediaBlobIdentity,
        toAuthorizedRoot destinationRoot: URL,
        relativeDestinationPath: String,
        fault: JournalManagedMediaBlobStoreFault? = nil
    ) throws -> URL {
        let destinationComponents = try Self.relativeComponents(
            relativeDestinationPath
        )
        let normalizedRoot = destinationRoot.standardizedFileURL
        let destinationRootDescriptor = try Self.openRoot(
            normalizedRoot,
            rejection: .unsafeRestoreRoot
        )
        defer { _ = Darwin.close(destinationRootDescriptor) }
        let destinationParent = try Self.openDirectoryPath(
            Array(destinationComponents.dropLast()),
            rootDescriptor: destinationRootDescriptor
        )
        defer { _ = Darwin.close(destinationParent) }
        let destinationName = destinationComponents.last!
        try Self.requireNewDestination(
            name: destinationName,
            parentDescriptor: destinationParent
        )

        let storeDescriptor = try Self.openRoot(
            storeRoot,
            rejection: .unsafeStoreRoot
        )
        defer { _ = Darwin.close(storeDescriptor) }
        let blobDescriptor = try Self.openBlob(
            name: identity.fileName,
            parentDescriptor: storeDescriptor,
            missing: .blobMissing
        )
        defer { _ = Darwin.close(blobDescriptor) }
        let blobBefore = try Self.requireRegularFile(
            blobDescriptor,
            singleLink: true,
            rejection: .blobMismatch
        )

        let stagingName = Self.stagingName()
        var stagingExists = true
        defer {
            if stagingExists {
                _ = Self.unlink(stagingName, from: destinationParent)
            }
        }
        var stagingDescriptor = try Self.createStaging(
            name: stagingName,
            parentDescriptor: destinationParent
        )
        defer {
            if stagingDescriptor >= 0 {
                _ = Darwin.close(stagingDescriptor)
            }
        }
        let copied = try Self.copyAndHash(
            sourceDescriptor: blobDescriptor,
            destinationDescriptor: stagingDescriptor,
            fault: fault
        )
        let blobAfter = try Self.requireRegularFile(
            blobDescriptor,
            singleLink: true,
            rejection: .blobMismatch
        )
        guard Self.sameStableFile(blobBefore, blobAfter),
              copied.sha256 == identity.sha256,
              copied.byteCount == identity.byteCount else {
            throw JournalManagedMediaBlobStoreError.blobMismatch
        }
        try Self.makeDurableReadOnly(stagingDescriptor)
        guard Darwin.close(stagingDescriptor) == 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.close)
        }
        stagingDescriptor = -1

        try Self.verifyFile(
            name: stagingName,
            parentDescriptor: destinationParent,
            expected: identity,
            missing: .ioFailure(.inspectFile)
        )
        if fault == .beforePublish {
            throw JournalManagedMediaBlobStoreError.injectedFailure(
                .beforePublish
            )
        }
        try Self.publishExclusive(
            stagingName,
            as: destinationName,
            parentDescriptor: destinationParent
        )
        stagingExists = false
        try Self.synchronizeDirectory(destinationParent)

        return destinationComponents.reduce(normalizedRoot) {
            $0.appendingPathComponent($1)
        }
    }

    private static func relativeComponents(
        _ path: String
    ) throws -> [String] {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\0") else {
            throw JournalManagedMediaBlobStoreError.invalidRelativePath
        }
        let components = path.split(
            separator: "/",
            omittingEmptySubsequences: false
        ).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw JournalManagedMediaBlobStoreError.invalidRelativePath
        }
        return components
    }

    private static func openRoot(
        _ url: URL,
        rejection: JournalManagedMediaBlobStoreError
    ) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw rejection
        }
        var inspected = stat()
        guard Darwin.lstat(url.path, &inspected) == 0,
              inspected.st_mode & S_IFMT == S_IFDIR else {
            throw rejection
        }
        let descriptor = Darwin.open(
            url.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard descriptor >= 0 else {
            throw rejection
        }
        var opened = stat()
        guard Darwin.fstat(descriptor, &opened) == 0,
              opened.st_mode & S_IFMT == S_IFDIR,
              opened.st_dev == inspected.st_dev,
              opened.st_ino == inspected.st_ino else {
            _ = Darwin.close(descriptor)
            throw rejection
        }
        return descriptor
    }

    private static func openSource(
        components: [String],
        rootDescriptor: Int32
    ) throws -> Int32 {
        var parentDescriptor = rootDescriptor
        var ownsParent = false
        defer {
            if ownsParent {
                _ = Darwin.close(parentDescriptor)
            }
        }
        for component in components.dropLast() {
            let next = component.withCString {
                Darwin.openat(
                    parentDescriptor,
                    $0,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                )
            }
            guard next >= 0 else {
                throw JournalManagedMediaBlobStoreError.sourceRejected
            }
            if ownsParent {
                _ = Darwin.close(parentDescriptor)
            }
            parentDescriptor = next
            ownsParent = true
        }
        let descriptor = components.last!.withCString {
            Darwin.openat(
                parentDescriptor,
                $0,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalManagedMediaBlobStoreError.sourceRejected
        }
        do {
            _ = try requireRegularFile(
                descriptor,
                singleLink: false,
                rejection: .sourceNotRegularFile
            )
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func openDirectoryPath(
        _ components: [String],
        rootDescriptor: Int32
    ) throws -> Int32 {
        let initial = Darwin.dup(rootDescriptor)
        guard initial >= 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.openRoot)
        }
        var current = initial
        do {
            for component in components {
                let next = component.withCString {
                    Darwin.openat(
                        current,
                        $0,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                    )
                }
                guard next >= 0 else {
                    throw JournalManagedMediaBlobStoreError
                        .destinationRejected
                }
                _ = Darwin.close(current)
                current = next
            }
            return current
        } catch {
            _ = Darwin.close(current)
            throw error
        }
    }

    private static func createStaging(
        name: String,
        parentDescriptor: Int32
    ) throws -> Int32 {
        let descriptor = name.withCString {
            Darwin.openat(
                parentDescriptor,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                S_IRUSR | S_IWUSR
            )
        }
        guard descriptor >= 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.createStaging)
        }
        do {
            _ = try requireRegularFile(
                descriptor,
                singleLink: true,
                rejection: .ioFailure(.createStaging)
            )
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            _ = unlink(name, from: parentDescriptor)
            throw error
        }
    }

    private static func copyAndHash(
        sourceDescriptor: Int32,
        destinationDescriptor: Int32,
        fault: JournalManagedMediaBlobStoreFault?
    ) throws -> DigestResult {
        var hasher = SHA256()
        var total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: bufferByteCount)

        while true {
            let readCount: Int
            while true {
                let result = Darwin.read(
                    sourceDescriptor,
                    &buffer,
                    buffer.count
                )
                if result < 0, errno == EINTR { continue }
                guard result >= 0 else {
                    throw JournalManagedMediaBlobStoreError.ioFailure(.read)
                }
                readCount = result
                break
            }
            if readCount == 0 { break }
            let chunk = Data(buffer.prefix(readCount))
            hasher.update(data: chunk)
            try writeAll(
                buffer,
                count: readCount,
                descriptor: destinationDescriptor
            )
            total += Int64(readCount)
            if case .writeFailure(let afterByteCount) = fault,
               afterByteCount >= 0,
               total >= afterByteCount {
                throw JournalManagedMediaBlobStoreError.injectedFailure(
                    .writeFailure(afterByteCount: afterByteCount)
                )
            }
        }
        return DigestResult(
            sha256: hasher.finalize().map {
                String(format: "%02x", $0)
            }.joined(),
            byteCount: total,
            data: Data()
        )
    }

    private static func writeAll(
        _ buffer: [UInt8],
        count: Int,
        descriptor: Int32
    ) throws {
        var offset = 0
        while offset < count {
            let written = buffer.withUnsafeBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    count - offset
                )
            }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else {
                throw JournalManagedMediaBlobStoreError.ioFailure(.write)
            }
            offset += written
        }
    }

    private static func readAndHash(
        _ descriptor: Int32,
        collectingBytes: Bool
    ) throws -> DigestResult {
        guard Darwin.lseek(descriptor, 0, SEEK_SET) >= 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.read)
        }
        var hasher = SHA256()
        var total: Int64 = 0
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: bufferByteCount)
        while true {
            let readCount: Int
            while true {
                let result = Darwin.read(descriptor, &buffer, buffer.count)
                if result < 0, errno == EINTR { continue }
                guard result >= 0 else {
                    throw JournalManagedMediaBlobStoreError.ioFailure(.read)
                }
                readCount = result
                break
            }
            if readCount == 0 { break }
            let chunk = Data(buffer.prefix(readCount))
            hasher.update(data: chunk)
            if collectingBytes {
                data.append(chunk)
            }
            total += Int64(readCount)
        }
        return DigestResult(
            sha256: hasher.finalize().map {
                String(format: "%02x", $0)
            }.joined(),
            byteCount: total,
            data: data
        )
    }

    private static func verifyFile(
        name: String,
        parentDescriptor: Int32,
        expected: JournalManagedMediaBlobIdentity,
        missing: JournalManagedMediaBlobStoreError
    ) throws {
        let descriptor = try openBlob(
            name: name,
            parentDescriptor: parentDescriptor,
            missing: missing
        )
        defer { _ = Darwin.close(descriptor) }
        let result = try readAndHash(descriptor, collectingBytes: false)
        guard result.sha256 == expected.sha256,
              result.byteCount == expected.byteCount else {
            throw JournalManagedMediaBlobStoreError.blobMismatch
        }
    }

    private static func openBlob(
        name: String,
        parentDescriptor: Int32,
        missing: JournalManagedMediaBlobStoreError
    ) throws -> Int32 {
        var capturedErrno: Int32 = 0
        let descriptor = name.withCString { pointer -> Int32 in
            let value = Darwin.openat(
                parentDescriptor,
                pointer,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            )
            if value < 0 { capturedErrno = errno }
            return value
        }
        guard descriptor >= 0 else {
            if capturedErrno == ENOENT {
                throw missing
            }
            throw JournalManagedMediaBlobStoreError.destinationRejected
        }
        do {
            _ = try requireRegularFile(
                descriptor,
                singleLink: true,
                rejection: .destinationRejected
            )
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func destinationExists(
        name: String,
        parentDescriptor: Int32
    ) throws -> Bool {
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
        if result != 0 {
            if capturedErrno == ENOENT { return false }
            throw JournalManagedMediaBlobStoreError.destinationRejected
        }
        guard information.st_mode & S_IFMT == S_IFREG,
              information.st_nlink == 1 else {
            throw JournalManagedMediaBlobStoreError.destinationRejected
        }
        return true
    }

    private static func requireNewDestination(
        name: String,
        parentDescriptor: Int32
    ) throws {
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
        if result != 0 {
            guard capturedErrno == ENOENT else {
                throw JournalManagedMediaBlobStoreError.destinationRejected
            }
            return
        }
        guard information.st_mode & S_IFMT != S_IFLNK else {
            throw JournalManagedMediaBlobStoreError.destinationRejected
        }
        throw JournalManagedMediaBlobStoreError.destinationAlreadyExists
    }

    private static func publishExclusive(
        _ stagingName: String,
        as destinationName: String,
        parentDescriptor: Int32
    ) throws {
        var capturedErrno: Int32 = 0
        let result = stagingName.withCString { stagingPointer in
            destinationName.withCString { destinationPointer -> Int32 in
                let value = Darwin.renameatx_np(
                    parentDescriptor,
                    stagingPointer,
                    parentDescriptor,
                    destinationPointer,
                    UInt32(RENAME_EXCL)
                )
                if value != 0 { capturedErrno = errno }
                return value
            }
        }
        guard result == 0 else {
            if capturedErrno == EEXIST {
                throw JournalManagedMediaBlobStoreError
                    .destinationAlreadyExists
            }
            throw JournalManagedMediaBlobStoreError.ioFailure(.publish)
        }
    }

    private static func removeStaging(
        _ name: String,
        parentDescriptor: Int32
    ) throws {
        guard unlink(name, from: parentDescriptor) else {
            throw JournalManagedMediaBlobStoreError
                .ioFailure(.removeStaging)
        }
    }

    private static func unlink(
        _ name: String,
        from parentDescriptor: Int32
    ) -> Bool {
        name.withCString {
            Darwin.unlinkat(parentDescriptor, $0, 0) == 0
        }
    }

    private static func makeDurableReadOnly(
        _ descriptor: Int32
    ) throws {
        guard Darwin.fchmod(descriptor, S_IRUSR) == 0,
              Darwin.fsync(descriptor) == 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.synchronize)
        }
    }

    private static func synchronizeDirectory(
        _ descriptor: Int32
    ) throws {
        guard Darwin.fsync(descriptor) == 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.synchronize)
        }
    }

    private static func requireRegularFile(
        _ descriptor: Int32,
        singleLink: Bool,
        rejection: JournalManagedMediaBlobStoreError
    ) throws -> stat {
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            throw JournalManagedMediaBlobStoreError.ioFailure(.inspectFile)
        }
        guard information.st_mode & S_IFMT == S_IFREG,
              !singleLink || information.st_nlink == 1 else {
            throw rejection
        }
        return information
    }

    private static func sameStableFile(
        _ lhs: stat,
        _ rhs: stat
    ) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
    }

    private static func stagingName() -> String {
        "\(stagingPrefix)\(UUID().uuidString.lowercased())\(stagingSuffix)"
    }

    private struct DigestResult {
        let sha256: String
        let byteCount: Int64
        let data: Data
    }
}
