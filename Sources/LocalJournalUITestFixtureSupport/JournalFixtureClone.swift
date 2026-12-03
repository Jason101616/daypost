import Darwin
import Foundation

/// Fail-closed cloning for task-owned integration fixtures.
///
/// The destination is intentionally never replaced or removed. A caller that
/// needs a fresh fixture must provide a fresh path. This keeps a stale test
/// path, a symlink, or an unrelated directory from becoming the target of a
/// recursive cleanup before ownership has been established.
@_spi(LocalJournalUITestFixture)
public enum JournalFixtureCloneError: Error, Equatable, Sendable {
    case invalidSource
    case destinationAlreadyExists
    case inspectionFailed(code: Int32)
    case copyFailed
}

@_spi(LocalJournalUITestFixture)
public enum JournalFixtureClone {
    public static func copyExclusively(
        from sourceURL: URL,
        to destinationURL: URL,
        fileManager: FileManager = .default
    ) throws {
        let sourceStatus = try status(of: sourceURL)
        guard (sourceStatus.st_mode & S_IFMT) == S_IFDIR else {
            throw JournalFixtureCloneError.invalidSource
        }

        do {
            _ = try status(of: destinationURL)
            throw JournalFixtureCloneError.destinationAlreadyExists
        } catch JournalFixtureCloneError.inspectionFailed(let code)
            where code == ENOENT {
            // Absence was established with lstat, so a broken symlink also
            // counts as an existing destination and cannot be overwritten.
        }

        do {
            try fileManager.copyItem(at: sourceURL, to: destinationURL)
        } catch {
            throw JournalFixtureCloneError.copyFailed
        }
    }

    private static func status(of url: URL) throws -> stat {
        var information = stat()
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return lstat(path, &information)
        }
        guard result == 0 else {
            throw JournalFixtureCloneError.inspectionFailed(code: errno)
        }
        return information
    }
}
