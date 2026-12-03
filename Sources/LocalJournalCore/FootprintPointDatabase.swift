import Foundation
import SQLite3

/// Raw fixes, kept only on this device (Application Support, never iCloud
/// Drive). Day files are rebuilt from these.
public final class FootprintPointDatabase: @unchecked Sendable {
    public struct Failure: Error, Equatable {
        public var message: String
    }

    private var handle: OpaquePointer?
    private let lock = NSLock()
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        #if os(iOS)
        // Background recording must be able to write while the phone is locked.
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #endif
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw Failure(message: message)
        }
        sqlite3_busy_timeout(handle, 3_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS point(
                t REAL NOT NULL, src TEXT NOT NULL, lat REAL NOT NULL, lon REAL NOT NULL,
                hacc REAL, speed REAL, PRIMARY KEY(t, src)
            ) WITHOUT ROWID
            """)
        // Added after the first release; fails harmlessly once it exists.
        try? execute("ALTER TABLE point ADD COLUMN alt REAL")
    }

    deinit {
        sqlite3_close(handle)
    }

    /// Application Support, which neither iCloud Drive nor the journal sees.
    public static var directory: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("LocalJournal", isDirectory: true)
            .appendingPathComponent("Footprint", isDirectory: true)
    }

    /// One database per journal root, so separate journals never mix tracks.
    public static func defaultURL(journalRootURL: URL) -> URL {
        defaultURL(journalRootURL: journalRootURL, homeURL: URL(fileURLWithPath: NSHomeDirectory()))
    }

    static func defaultURL(journalRootURL: URL, homeURL: URL) -> URL {
        var identity = JournalStore.canonicalRootIdentity(for: journalRootURL)
        // iOS moves the app container on update; a journal inside it must
        // keep the same database.
        let home = JournalStore.canonicalRootIdentity(for: homeURL)
        if identity.hasPrefix(home + "/") { identity = "~" + identity.dropFirst(home.count) }
        // FNV-1a: stable across launches, unlike `hashValue`.
        let digest = identity.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        return directory.appendingPathComponent(String(format: "points-%016llx.sqlite", digest))
    }

    public func insert(_ points: [FootprintPoint]) throws {
        lock.lock()
        defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            let statement = try prepare(
                "INSERT OR REPLACE INTO point(t, src, lat, lon, hacc, speed, alt) VALUES(?,?,?,?,?,?,?)"
            )
            defer { sqlite3_finalize(statement) }
            for point in points where point.coordinate.isValid {
                sqlite3_reset(statement)
                sqlite3_bind_double(statement, 1, point.time.timeIntervalSince1970)
                bind(point.source.rawValue, to: statement, at: 2)
                sqlite3_bind_double(statement, 3, point.coordinate.latitude)
                sqlite3_bind_double(statement, 4, point.coordinate.longitude)
                bind(point.horizontalAccuracy, to: statement, at: 5)
                bind(point.speed, to: statement, at: 6)
                bind(point.altitude, to: statement, at: 7)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError() }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Fixes with `from <= time < to`, oldest first.
    public func points(from: Date, to: Date) throws -> [FootprintPoint] {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare(
            "SELECT t, src, lat, lon, hacc, speed, alt FROM point WHERE t >= ? AND t < ? ORDER BY t"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, from.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, to.timeIntervalSince1970)
        var result: [FootprintPoint] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 1),
                  let source = FootprintSource(rawValue: String(cString: text)) else { continue }
            result.append(FootprintPoint(
                time: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                latitude: sqlite3_column_double(statement, 2),
                longitude: sqlite3_column_double(statement, 3),
                horizontalAccuracy: optionalDouble(statement, 4),
                speed: optionalDouble(statement, 5),
                altitude: optionalDouble(statement, 6),
                source: source
            ))
        }
        return result
    }

    public func count(from: Date, to: Date) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare("SELECT COUNT(*) FROM point WHERE t >= ? AND t < ?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, from.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, to.timeIntervalSince1970)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw lastError() }
        return Int(sqlite3_column_int64(statement, 0))
    }

    public func lastPoint(source: FootprintSource) throws -> FootprintPoint? {
        try neighbour(of: .distantFuture, source: source, before: true)
    }

    /// The nearest fix of a source strictly before (or at and after) `time`,
    /// for stays that outlast the window being parsed.
    public func neighbour(of time: Date, source: FootprintSource, before: Bool) throws -> FootprintPoint? {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare(
            "SELECT t, lat, lon, hacc, speed FROM point WHERE src = ? AND t \(before ? "<" : ">=") ? "
                + "ORDER BY t \(before ? "DESC" : "ASC") LIMIT 1"
        )
        defer { sqlite3_finalize(statement) }
        bind(source.rawValue, to: statement, at: 1)
        sqlite3_bind_double(statement, 2, time.timeIntervalSince1970)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return FootprintPoint(
            time: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
            latitude: sqlite3_column_double(statement, 1),
            longitude: sqlite3_column_double(statement, 2),
            horizontalAccuracy: optionalDouble(statement, 3),
            speed: optionalDouble(statement, 4),
            source: source
        )
    }

    public func delete(from: Date, to: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare("DELETE FROM point WHERE t >= ? AND t < ?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, from.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, to.timeIntervalSince1970)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError() }
    }

    // MARK: SQLite

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError() }
        return statement
    }

    private func bind(_ value: String, to statement: OpaquePointer?, at index: Int32) {
        sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func bind(_ value: Double?, to statement: OpaquePointer?, at index: Int32) {
        if let value { sqlite3_bind_double(statement, index, value) } else { sqlite3_bind_null(statement, index) }
    }

    private func optionalDouble(_ statement: OpaquePointer?, _ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
    }

    private func lastError() -> Failure {
        Failure(message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite error")
    }
}
