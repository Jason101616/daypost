import Foundation

/// A folder the user picked once, such as another app's backup folder, from
/// which new track files are taken in by themselves.
public enum FootprintLinkedFolder {
    public enum Resolution: Equatable {
        /// `refreshed` replaces a bookmark the system called stale.
        case ready(URL, refreshed: Data?)
        case lost
    }

    public static func bookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    public static func resolve(_ bookmark: Data) -> Resolution {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else { return .lost }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return .lost }
        guard isStale else { return .ready(url, refreshed: nil) }
        guard let fresh = try? self.bookmark(for: url) else { return .lost }
        return .ready(url, refreshed: fresh)
    }

    public struct Stamp: Codable, Equatable, Sendable {
        var modified: Double
        var size: Int
        var hash: UInt64
    }

    /// What has already been read, by path inside the folder.
    public typealias Ledger = [String: Stamp]

    public struct Report: Equatable, Sendable {
        public var filesRead = 0
        public var daysWritten = 0
        public var failed = 0
        /// A database backup this app does not read.
        public var foundRealm = false
    }

    static func isRealm(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "realm" { return true }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 20), head.count >= 20 else { return false }
        return head.subdata(in: 16..<20) == Data("T-DB".utf8)
    }

    /// Imports CSV, GPX and KML files that are new or have changed.
    public static func sync(
        folder: URL, ledger: inout Ledger, store: FootprintStore,
        database: FootprintPointDatabase, timeZone: TimeZone = .current
    ) throws -> Report {
        var report = Report()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else {
            throw FootprintImportError.unreadable
        }
        let base = folder.standardizedFileURL.pathComponents.count
        while let file = files.nextObject() as? URL {
            try Task.checkCancellation()
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            guard ["csv", "gpx", "kml"].contains(file.pathExtension.lowercased()) else {
                if isRealm(file) { report.foundRealm = true }
                continue
            }
            let name = file.standardizedFileURL.pathComponents.dropFirst(base).joined(separator: "/")
            let modified = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            let size = values.fileSize ?? 0
            if let known = ledger[name], known.modified == modified, known.size == size { continue }
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                report.failed += 1
                continue
            }
            let hash = data.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            let stamp = Stamp(modified: modified, size: size, hash: hash)
            if ledger[name]?.hash == hash {
                ledger[name] = stamp
                continue
            }
            do {
                let summary = try FootprintImporter.importFile(
                    at: file, store: store, database: database, timeZone: timeZone, origin: .automatic
                )
                report.filesRead += 1
                report.daysWritten += summary.daysWritten
                // A day that failed is tried again with the whole file.
                if summary.daysFailed == 0 { ledger[name] = stamp }
            } catch is FootprintImportError {
                // Not a track file; reading it again would not help.
                ledger[name] = stamp
            } catch {
                report.failed += 1
            }
        }
        return report
    }
}
