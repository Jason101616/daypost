import CryptoKit
import Darwin
import Foundation

/// Caller-owned local safety bounds. These values are not CloudKit service
/// limits and must not be presented as measured CKAsset limits.
public struct CloudKitAssetIntegrityBounds: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let maximumFileByteCount: Int64
    public let maximumChunkCount: Int
    public let chunkByteCount: Int

    public init(
        maximumFileByteCount: Int64,
        maximumChunkCount: Int,
        chunkByteCount: Int
    ) {
        precondition(maximumFileByteCount >= 0)
        precondition(maximumChunkCount >= 0)
        precondition(chunkByteCount > 0)
        self.maximumFileByteCount = maximumFileByteCount
        self.maximumChunkCount = maximumChunkCount
        self.chunkByteCount = chunkByteCount
    }

    public var description: String {
        "CloudKitAssetIntegrityBounds"
    }

    public var debugDescription: String { description }
}

public struct CloudKitAssetChunkDigest: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let ordinal: Int
    public let byteCount: Int
    public let sha256: String

    public init(ordinal: Int, byteCount: Int, sha256: String) {
        self.ordinal = ordinal
        self.byteCount = byteCount
        self.sha256 = sha256
    }

    public var description: String {
        "CloudKitAssetChunkDigest(ordinal: \(ordinal), bytes: \(byteCount))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitAssetIntegrityManifest: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let byteCount: Int64
    public let chunkByteCount: Int
    public let chunkCount: Int
    public let wholeFileSHA256: String
    public let orderedChunkRootSHA256: String
    public let chunks: [CloudKitAssetChunkDigest]

    public init(
        byteCount: Int64,
        chunkByteCount: Int,
        chunkCount: Int,
        wholeFileSHA256: String,
        orderedChunkRootSHA256: String,
        chunks: [CloudKitAssetChunkDigest]
    ) {
        self.byteCount = byteCount
        self.chunkByteCount = chunkByteCount
        self.chunkCount = chunkCount
        self.wholeFileSHA256 = wholeFileSHA256
        self.orderedChunkRootSHA256 = orderedChunkRootSHA256
        self.chunks = chunks
    }

    public var description: String {
        "CloudKitAssetIntegrityManifest(bytes: \(byteCount), chunks: \(chunkCount))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitAssetIntegrityError: Error, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case invalidManifest(field: String)
    case fileByteCountExceedsLimit(advertised: Int64, limit: Int64)
    case chunkCountExceedsLimit(advertised: Int, limit: Int)
    case chunkByteCountConfigurationMismatch(advertised: Int, expected: Int)
    case fileByteCountMismatch(advertised: Int64, actual: Int64)
    case chunkCountMismatch(advertised: Int, actual: Int)
    case missingChunk(ordinal: Int)
    case duplicateChunk(ordinal: Int)
    case chunkOrdinalOutOfRange(ordinal: Int, chunkCount: Int)
    case chunkOrderMismatch(expected: Int, actual: Int)
    case chunkByteCountMismatch(ordinal: Int, advertised: Int, actual: Int)
    case chunkDigestMismatch(ordinal: Int)
    case wholeFileDigestMismatch
    case orderedChunkRootDigestMismatch
    case symbolicLinkRejected
    case nonRegularFileRejected
    case hardLinkRejected(linkCount: UInt64)
    case fileIdentityChanged
    case fileUnavailable
    case fileReadFailed
    case promotionParentRejected
    case promotionFailed

    public var description: String {
        switch self {
        case .invalidManifest:
            return "CloudKitAssetIntegrityError.invalidManifest"
        case .fileByteCountExceedsLimit:
            return "CloudKitAssetIntegrityError.fileByteCountExceedsLimit"
        case .chunkCountExceedsLimit:
            return "CloudKitAssetIntegrityError.chunkCountExceedsLimit"
        case .chunkByteCountConfigurationMismatch:
            return "CloudKitAssetIntegrityError.chunkByteCountConfigurationMismatch"
        case .fileByteCountMismatch:
            return "CloudKitAssetIntegrityError.fileByteCountMismatch"
        case .chunkCountMismatch:
            return "CloudKitAssetIntegrityError.chunkCountMismatch"
        case .missingChunk:
            return "CloudKitAssetIntegrityError.missingChunk"
        case .duplicateChunk:
            return "CloudKitAssetIntegrityError.duplicateChunk"
        case .chunkOrdinalOutOfRange:
            return "CloudKitAssetIntegrityError.chunkOrdinalOutOfRange"
        case .chunkOrderMismatch:
            return "CloudKitAssetIntegrityError.chunkOrderMismatch"
        case .chunkByteCountMismatch:
            return "CloudKitAssetIntegrityError.chunkByteCountMismatch"
        case .chunkDigestMismatch:
            return "CloudKitAssetIntegrityError.chunkDigestMismatch"
        case .wholeFileDigestMismatch:
            return "CloudKitAssetIntegrityError.wholeFileDigestMismatch"
        case .orderedChunkRootDigestMismatch:
            return "CloudKitAssetIntegrityError.orderedChunkRootDigestMismatch"
        case .symbolicLinkRejected:
            return "CloudKitAssetIntegrityError.symbolicLinkRejected"
        case .nonRegularFileRejected:
            return "CloudKitAssetIntegrityError.nonRegularFileRejected"
        case .hardLinkRejected:
            return "CloudKitAssetIntegrityError.hardLinkRejected"
        case .fileIdentityChanged:
            return "CloudKitAssetIntegrityError.fileIdentityChanged"
        case .fileUnavailable:
            return "CloudKitAssetIntegrityError.fileUnavailable"
        case .fileReadFailed:
            return "CloudKitAssetIntegrityError.fileReadFailed"
        case .promotionParentRejected:
            return "CloudKitAssetIntegrityError.promotionParentRejected"
        case .promotionFailed:
            return "CloudKitAssetIntegrityError.promotionFailed"
        }
    }

    public var debugDescription: String { description }
}

/// Streams task- or app-owned files through a bounded integrity check. It does
/// not construct CKAsset, CKContainer, CKDatabase, or any network service.
public struct CloudKitAssetIntegrityVerifier: CustomStringConvertible,
    CustomDebugStringConvertible
{
    public let bounds: CloudKitAssetIntegrityBounds

    private let afterFileOpenBeforeRead: () throws -> Void

    public init(bounds: CloudKitAssetIntegrityBounds) {
        self.bounds = bounds
        afterFileOpenBeforeRead = {}
    }

    init(
        bounds: CloudKitAssetIntegrityBounds,
        afterFileOpenBeforeRead: @escaping () throws -> Void
    ) {
        self.bounds = bounds
        self.afterFileOpenBeforeRead = afterFileOpenBeforeRead
    }

    public var description: String {
        "CloudKitAssetIntegrityVerifier"
    }

    public var debugDescription: String { description }

    public func makeManifest(
        for fileURL: URL
    ) throws -> CloudKitAssetIntegrityManifest {
        try streamManifest(fileURL: fileURL, expectedByteCount: nil)
    }

    @discardableResult
    public func verify(
        fileAt fileURL: URL,
        against expected: CloudKitAssetIntegrityManifest
    ) throws -> CloudKitAssetIntegrityManifest {
        try validateManifestStructure(expected)
        let actual = try streamManifest(
            fileURL: fileURL,
            expectedByteCount: expected.byteCount
        )

        guard actual.chunkCount == expected.chunkCount else {
            throw CloudKitAssetIntegrityError.chunkCountMismatch(
                advertised: expected.chunkCount,
                actual: actual.chunkCount
            )
        }
        for (expectedChunk, actualChunk) in zip(expected.chunks, actual.chunks) {
            guard expectedChunk.byteCount == actualChunk.byteCount else {
                throw CloudKitAssetIntegrityError.chunkByteCountMismatch(
                    ordinal: expectedChunk.ordinal,
                    advertised: expectedChunk.byteCount,
                    actual: actualChunk.byteCount
                )
            }
            guard expectedChunk.sha256 == actualChunk.sha256 else {
                throw CloudKitAssetIntegrityError.chunkDigestMismatch(
                    ordinal: expectedChunk.ordinal
                )
            }
        }
        guard expected.wholeFileSHA256 == actual.wholeFileSHA256 else {
            throw CloudKitAssetIntegrityError.wholeFileDigestMismatch
        }
        guard expected.orderedChunkRootSHA256
                == actual.orderedChunkRootSHA256 else {
            throw CloudKitAssetIntegrityError.orderedChunkRootDigestMismatch
        }
        return actual
    }

    /// Verifies before the destination is touched, moves into a same-filesystem
    /// candidate, verifies again, then atomically renames the verified candidate
    /// over the destination. The destination is never exposed to an unverified
    /// staged file.
    public func verifyAndPromote(
        stagedURL: URL,
        destinationURL: URL,
        against expected: CloudKitAssetIntegrityManifest
    ) throws {
        _ = try verify(fileAt: stagedURL, against: expected)

        let parentURL = destinationURL.deletingLastPathComponent()
        try requireDirectRegularDirectory(parentURL)
        let candidateURL = parentURL.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).verified-candidate-\(UUID().uuidString)"
        )
        guard !Self.pathExists(candidateURL) else {
            throw CloudKitAssetIntegrityError.promotionFailed
        }

        try Self.renameItem(from: stagedURL, to: candidateURL)
        var candidateExists = true
        do {
            _ = try verify(fileAt: candidateURL, against: expected)
            try Self.renameItem(from: candidateURL, to: destinationURL)
            candidateExists = false
            _ = try verify(fileAt: destinationURL, against: expected)
        } catch {
            if candidateExists, !Self.pathExists(stagedURL) {
                try? Self.renameItem(from: candidateURL, to: stagedURL)
            }
            throw error
        }
    }

    private func validateManifestStructure(
        _ manifest: CloudKitAssetIntegrityManifest
    ) throws {
        guard manifest.byteCount >= 0 else {
            throw CloudKitAssetIntegrityError.invalidManifest(
                field: "byteCount"
            )
        }
        guard manifest.byteCount <= bounds.maximumFileByteCount else {
            throw CloudKitAssetIntegrityError.fileByteCountExceedsLimit(
                advertised: manifest.byteCount,
                limit: bounds.maximumFileByteCount
            )
        }
        guard manifest.chunkCount >= 0 else {
            throw CloudKitAssetIntegrityError.invalidManifest(
                field: "chunkCount"
            )
        }
        guard manifest.chunkCount <= bounds.maximumChunkCount else {
            throw CloudKitAssetIntegrityError.chunkCountExceedsLimit(
                advertised: manifest.chunkCount,
                limit: bounds.maximumChunkCount
            )
        }
        guard manifest.chunkByteCount == bounds.chunkByteCount else {
            throw CloudKitAssetIntegrityError
                .chunkByteCountConfigurationMismatch(
                    advertised: manifest.chunkByteCount,
                    expected: bounds.chunkByteCount
                )
        }
        guard Self.isLowercaseSHA256(manifest.wholeFileSHA256) else {
            throw CloudKitAssetIntegrityError.invalidManifest(
                field: "wholeFileSHA256"
            )
        }
        guard Self.isLowercaseSHA256(manifest.orderedChunkRootSHA256) else {
            throw CloudKitAssetIntegrityError.invalidManifest(
                field: "orderedChunkRootSHA256"
            )
        }

        let derivedCount = try chunkCount(for: manifest.byteCount)
        guard manifest.chunkCount == derivedCount else {
            throw CloudKitAssetIntegrityError.chunkCountMismatch(
                advertised: manifest.chunkCount,
                actual: derivedCount
            )
        }

        var seen = Set<Int>()
        for (index, chunk) in manifest.chunks.enumerated() {
            guard chunk.ordinal >= 0,
                  chunk.ordinal < manifest.chunkCount else {
                throw CloudKitAssetIntegrityError.chunkOrdinalOutOfRange(
                    ordinal: chunk.ordinal,
                    chunkCount: manifest.chunkCount
                )
            }
            guard seen.insert(chunk.ordinal).inserted else {
                throw CloudKitAssetIntegrityError.duplicateChunk(
                    ordinal: chunk.ordinal
                )
            }
            if chunk.ordinal != index {
                if chunk.ordinal > index,
                   !manifest.chunks.contains(where: { $0.ordinal == index }) {
                    throw CloudKitAssetIntegrityError.missingChunk(
                        ordinal: index
                    )
                }
                throw CloudKitAssetIntegrityError.chunkOrderMismatch(
                    expected: index,
                    actual: chunk.ordinal
                )
            }
            let expectedByteCount = Self.expectedChunkByteCount(
                ordinal: index,
                manifestByteCount: manifest.byteCount,
                chunkByteCount: manifest.chunkByteCount,
                chunkCount: manifest.chunkCount
            )
            guard chunk.byteCount == expectedByteCount else {
                throw CloudKitAssetIntegrityError.chunkByteCountMismatch(
                    ordinal: index,
                    advertised: chunk.byteCount,
                    actual: expectedByteCount
                )
            }
            guard Self.isLowercaseSHA256(chunk.sha256) else {
                throw CloudKitAssetIntegrityError.invalidManifest(
                    field: "chunkSHA256"
                )
            }
        }
        if manifest.chunks.count < manifest.chunkCount {
            let missing = (0..<manifest.chunkCount).first {
                !seen.contains($0)
            } ?? manifest.chunks.count
            throw CloudKitAssetIntegrityError.missingChunk(ordinal: missing)
        }
        guard manifest.chunks.count == manifest.chunkCount else {
            throw CloudKitAssetIntegrityError.chunkCountMismatch(
                advertised: manifest.chunkCount,
                actual: manifest.chunks.count
            )
        }
    }

    private func streamManifest(
        fileURL: URL,
        expectedByteCount: Int64?
    ) throws -> CloudKitAssetIntegrityManifest {
        let pathStatus = try Self.securePathStatus(fileURL)
        let descriptor = try Self.openReadOnlyNoFollow(fileURL)
        defer { Darwin.close(descriptor) }

        let openedStatus = try Self.descriptorStatus(descriptor)
        try Self.requireSecureRegularFile(openedStatus)
        guard Self.sameIdentity(pathStatus, openedStatus) else {
            throw CloudKitAssetIntegrityError.fileIdentityChanged
        }

        let actualByteCount = Int64(openedStatus.st_size)
        guard actualByteCount >= 0 else {
            throw CloudKitAssetIntegrityError.nonRegularFileRejected
        }
        guard actualByteCount <= bounds.maximumFileByteCount else {
            throw CloudKitAssetIntegrityError.fileByteCountExceedsLimit(
                advertised: actualByteCount,
                limit: bounds.maximumFileByteCount
            )
        }
        _ = try chunkCount(for: actualByteCount)
        if let expectedByteCount,
           expectedByteCount != actualByteCount {
            throw CloudKitAssetIntegrityError.fileByteCountMismatch(
                advertised: expectedByteCount,
                actual: actualByteCount
            )
        }

        do {
            try afterFileOpenBeforeRead()
        } catch {
            throw CloudKitAssetIntegrityError.fileReadFailed
        }
        let beforeReadPathStatus = try Self.securePathStatus(fileURL)
        guard Self.sameIdentity(openedStatus, beforeReadPathStatus) else {
            throw CloudKitAssetIntegrityError.fileIdentityChanged
        }

        var wholeFileHasher = SHA256()
        var chunks: [CloudKitAssetChunkDigest] = []
        chunks.reserveCapacity(try chunkCount(for: actualByteCount))
        var streamedByteCount: Int64 = 0

        while true {
            let bytes = try Self.read(
                descriptor: descriptor,
                maximumByteCount: bounds.chunkByteCount
            )
            guard !bytes.isEmpty else { break }
            wholeFileHasher.update(data: bytes)
            let ordinal = chunks.count
            chunks.append(
                CloudKitAssetChunkDigest(
                    ordinal: ordinal,
                    byteCount: bytes.count,
                    sha256: Self.sha256(bytes)
                )
            )
            streamedByteCount += Int64(bytes.count)
            guard streamedByteCount <= bounds.maximumFileByteCount else {
                throw CloudKitAssetIntegrityError.fileByteCountExceedsLimit(
                    advertised: streamedByteCount,
                    limit: bounds.maximumFileByteCount
                )
            }
            guard chunks.count <= bounds.maximumChunkCount else {
                throw CloudKitAssetIntegrityError.chunkCountExceedsLimit(
                    advertised: chunks.count,
                    limit: bounds.maximumChunkCount
                )
            }
        }

        let afterReadDescriptorStatus = try Self.descriptorStatus(descriptor)
        try Self.requireSecureRegularFile(afterReadDescriptorStatus)
        let afterReadPathStatus = try Self.securePathStatus(fileURL)
        guard Self.sameIdentity(openedStatus, afterReadDescriptorStatus),
              Self.sameIdentity(openedStatus, afterReadPathStatus),
              streamedByteCount == actualByteCount,
              afterReadDescriptorStatus.st_size == openedStatus.st_size,
              afterReadDescriptorStatus.st_mtimespec.tv_sec
                == openedStatus.st_mtimespec.tv_sec,
              afterReadDescriptorStatus.st_mtimespec.tv_nsec
                == openedStatus.st_mtimespec.tv_nsec,
              afterReadDescriptorStatus.st_ctimespec.tv_sec
                == openedStatus.st_ctimespec.tv_sec,
              afterReadDescriptorStatus.st_ctimespec.tv_nsec
                == openedStatus.st_ctimespec.tv_nsec else {
            throw CloudKitAssetIntegrityError.fileIdentityChanged
        }

        let wholeFileSHA256 = Self.hexDigest(wholeFileHasher.finalize())
        return CloudKitAssetIntegrityManifest(
            byteCount: streamedByteCount,
            chunkByteCount: bounds.chunkByteCount,
            chunkCount: chunks.count,
            wholeFileSHA256: wholeFileSHA256,
            orderedChunkRootSHA256: Self.orderedChunkRoot(chunks),
            chunks: chunks
        )
    }

    private func chunkCount(for byteCount: Int64) throws -> Int {
        let calculated: Int64
        if byteCount == 0 {
            calculated = 0
        } else {
            calculated = ((byteCount - 1) / Int64(bounds.chunkByteCount)) + 1
        }
        guard calculated <= Int64(bounds.maximumChunkCount) else {
            throw CloudKitAssetIntegrityError.chunkCountExceedsLimit(
                advertised: calculated > Int64(Int.max)
                    ? Int.max
                    : Int(calculated),
                limit: bounds.maximumChunkCount
            )
        }
        return Int(calculated)
    }

    private func requireDirectRegularDirectory(_ directoryURL: URL) throws {
        let status: stat
        do {
            status = try Self.pathStatus(directoryURL)
        } catch {
            throw CloudKitAssetIntegrityError.promotionParentRejected
        }
        guard (status.st_mode & S_IFMT) == S_IFDIR else {
            throw CloudKitAssetIntegrityError.promotionParentRejected
        }
    }

    private static func securePathStatus(_ url: URL) throws -> stat {
        let status = try pathStatus(url)
        if (status.st_mode & S_IFMT) == S_IFLNK {
            throw CloudKitAssetIntegrityError.symbolicLinkRejected
        }
        try requireSecureRegularFile(status)
        return status
    }

    private static func pathStatus(_ url: URL) throws -> stat {
        var status = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.lstat(path, &status)
        }
        guard result == 0 else {
            throw CloudKitAssetIntegrityError.fileUnavailable
        }
        return status
    }

    private static func openReadOnlyNoFollow(_ url: URL) throws -> Int32 {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else {
            throw CloudKitAssetIntegrityError.fileUnavailable
        }
        return descriptor
    }

    private static func descriptorStatus(_ descriptor: Int32) throws -> stat {
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0 else {
            throw CloudKitAssetIntegrityError.fileReadFailed
        }
        return status
    }

    private static func requireSecureRegularFile(_ status: stat) throws {
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            throw CloudKitAssetIntegrityError.nonRegularFileRejected
        }
        let linkCount = UInt64(status.st_nlink)
        guard linkCount == 1 else {
            throw CloudKitAssetIntegrityError.hardLinkRejected(
                linkCount: linkCount
            )
        }
    }

    private static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func read(
        descriptor: Int32,
        maximumByteCount: Int
    ) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: maximumByteCount)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(descriptor, rawBuffer.baseAddress, maximumByteCount)
            }
            if count >= 0 {
                return Data(buffer.prefix(count))
            }
            if errno != EINTR {
                throw CloudKitAssetIntegrityError.fileReadFailed
            }
        }
    }

    private static func expectedChunkByteCount(
        ordinal: Int,
        manifestByteCount: Int64,
        chunkByteCount: Int,
        chunkCount: Int
    ) -> Int {
        guard chunkCount > 0, ordinal == chunkCount - 1 else {
            return chunkByteCount
        }
        let preceding = Int64(ordinal) * Int64(chunkByteCount)
        return Int(manifestByteCount - preceding)
    }

    private static func orderedChunkRoot(
        _ chunks: [CloudKitAssetChunkDigest]
    ) -> String {
        var hasher = SHA256()
        hasher.update(
            data: Data("LocalJournal.CloudKitAssetChunkRoot.v1\u{0}".utf8)
        )
        hasher.update(data: bigEndianBytes(UInt64(chunks.count)))
        for chunk in chunks {
            hasher.update(data: bigEndianBytes(UInt64(chunk.ordinal)))
            hasher.update(data: bigEndianBytes(UInt64(chunk.byteCount)))
            hasher.update(data: Data(chunk.sha256.utf8))
        }
        return hexDigest(hasher.finalize())
    }

    private static func sha256(_ data: Data) -> String {
        hexDigest(SHA256.hash(data: data))
    }

    private static func hexDigest<D: Sequence>(_ digest: D) -> String
    where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    private static func bigEndianBytes(_ value: UInt64) -> Data {
        var encoded = value.bigEndian
        return withUnsafeBytes(of: &encoded) { Data($0) }
    }

    private static func pathExists(_ url: URL) -> Bool {
        var status = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return Darwin.lstat(path, &status) == 0
        }
    }

    private static func renameItem(from source: URL, to destination: URL) throws {
        let result = source.withUnsafeFileSystemRepresentation { sourcePath in
            destination.withUnsafeFileSystemRepresentation { destinationPath in
                guard let sourcePath, let destinationPath else {
                    return Int32(-1)
                }
                return Darwin.rename(sourcePath, destinationPath)
            }
        }
        guard result == 0 else {
            throw CloudKitAssetIntegrityError.promotionFailed
        }
    }
}
