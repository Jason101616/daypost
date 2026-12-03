import CryptoKit
import Darwin
import Foundation

public struct ExternalMediaCandidate: Codable, Hashable, Sendable {
    public var url: URL
    public var mediaRef: MediaRef
}

public struct ExternalMediaScanResult: Sendable {
    public var candidates: [ExternalMediaCandidate]
    public var reusedCandidateCount: Int
    public var hashedCandidateCount: Int
    public var wasLimited: Bool

    public init(
        candidates: [ExternalMediaCandidate],
        reusedCandidateCount: Int,
        hashedCandidateCount: Int,
        wasLimited: Bool
    ) {
        self.candidates = candidates
        self.reusedCandidateCount = reusedCandidateCount
        self.hashedCandidateCount = hashedCandidateCount
        self.wasLimited = wasLimited
    }
}

public final class ExternalMediaIndex: @unchecked Sendable {
    private struct Fingerprint: Equatable, Sendable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64

        init?(url: URL) {
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG else { return nil }
            device = UInt64(metadata.st_dev)
            inode = UInt64(metadata.st_ino)
            size = Int64(metadata.st_size)
            modifiedSeconds = Int64(metadata.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(metadata.st_mtimespec.tv_nsec)
            changedSeconds = Int64(metadata.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(metadata.st_ctimespec.tv_nsec)
        }
    }

    private struct CachedCandidate: Sendable {
        var fingerprint: Fingerprint
        var candidate: ExternalMediaCandidate
    }

    private let fileManager: FileManager
    private let mediaExtensions: Set<String> = ["heic", "jpg", "jpeg", "png", "mov", "mp4"]
    private let cacheLock = NSLock()
    private var cacheByRoot: [String: [String: CachedCandidate]] = [:]

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func scan(root: URL, limit: Int? = nil) throws -> [ExternalMediaCandidate] {
        try scanIncrementally(root: root, limit: limit).candidates
    }

    public func scanIncrementally(
        root: URL,
        limit: Int? = nil
    ) throws -> ExternalMediaScanResult {
        try Task.checkCancellation()
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return ExternalMediaScanResult(
                candidates: [],
                reusedCandidateCount: 0,
                hashedCandidateCount: 0,
                wasLimited: false
            )
        }

        let rootKey = root.standardizedFileURL.path
        let prior = cacheLock.withLock { cacheByRoot[rootKey] ?? [:] }
        var next: [String: CachedCandidate] = [:]
        var candidates: [ExternalMediaCandidate] = []
        var reusedCandidateCount = 0
        var hashedCandidateCount = 0
        var wasLimited = false
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            if let limit, candidates.count >= limit {
                wasLimited = true
                break
            }
            guard mediaExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { continue }
            guard let fingerprint = Fingerprint(url: url) else { continue }
            let pathKey = url.standardizedFileURL.path
            if let cached = prior[pathKey], cached.fingerprint == fingerprint {
                next[pathKey] = cached
                candidates.append(cached.candidate)
                reusedCandidateCount += 1
                continue
            }
            let fileSize = Int64(values.fileSize ?? 0)
            let creationDate = values.creationDate ?? values.contentModificationDate
            let hash = try quickHash(url: url, fileSize: fileSize)
            hashedCandidateCount += 1
            #if os(macOS)
            let bookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            #else
            let bookmark: Data? = nil
            #endif

            let type: JournalMediaType = ["mov", "mp4"].contains(url.pathExtension.lowercased()) ? .video : .photo
            let ref = MediaRef(
                creationDate: creationDate,
                mediaType: type,
                filename: url.lastPathComponent,
                externalPath: url.path,
                externalBookmark: bookmark,
                externalFileSize: fileSize,
                externalContentHash: hash
            )
            let candidate = ExternalMediaCandidate(url: url, mediaRef: ref)
            next[pathKey] = CachedCandidate(
                fingerprint: fingerprint,
                candidate: candidate
            )
            candidates.append(candidate)
        }
        try Task.checkCancellation()
        cacheLock.withLock {
            if wasLimited {
                var merged = prior
                for (key, value) in next {
                    merged[key] = value
                }
                cacheByRoot[rootKey] = merged
            } else {
                cacheByRoot[rootKey] = next
            }
            if cacheByRoot.count > 4,
               let oldestOtherRoot = cacheByRoot.keys
                .filter({ $0 != rootKey })
                .sorted()
                .first {
                cacheByRoot.removeValue(forKey: oldestOtherRoot)
            }
        }
        return ExternalMediaScanResult(
            candidates: candidates,
            reusedCandidateCount: reusedCandidateCount,
            hashedCandidateCount: hashedCandidateCount,
            wasLimited: wasLimited
        )
    }

    private func quickHash(url: URL, fileSize: Int64) throws -> String {
        try Task.checkCancellation()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        let first = try handle.read(upToCount: 1024 * 1024) ?? Data()
        hasher.update(data: first)
        try Task.checkCancellation()
        if fileSize > 2 * 1024 * 1024 {
            try handle.seek(toOffset: UInt64(max(fileSize - 1024 * 1024, 0)))
            let last = try handle.read(upToCount: 1024 * 1024) ?? Data()
            hasher.update(data: last)
        }
        try Task.checkCancellation()
        hasher.update(data: Data(String(fileSize).utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
