import Foundation
import SQLite3

public struct SearchResult: Identifiable, Equatable, Sendable {
    public var id: String { entryID }
    public var entryID: String
    public var date: String
    public var title: String
    public var snippet: String
    public var mediaCount: Int
}

public final class SearchCache: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let timestampFormatter = ISO8601DateFormatter()
    private var db: OpaquePointer?

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            throw SQLiteError(message: "Unable to open cache")
        }
        try execute("""
        CREATE TABLE IF NOT EXISTS entries (
          date TEXT PRIMARY KEY,
          title TEXT NOT NULL,
          body TEXT NOT NULL,
          updatedAt TEXT NOT NULL,
          mediaCount INTEGER NOT NULL
        );
        """)
        try execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS entry_fts USING fts5(date, title, body);
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS cache_owner (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        """)
    }

    deinit {
        sqlite3_close(db)
    }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("LocalJournal/cache.sqlite")
    }

    public func rebuild(from entries: [JournalEntry]) throws {
        let signpostID = JournalPerformanceTelemetry.signposter.makeSignpostID()
        let interval = JournalPerformanceTelemetry.signposter.beginInterval(
            "SearchRebuild",
            id: signpostID,
            "count=\(entries.count)"
        )
        let started = ContinuousClock.now
        defer {
            JournalPerformanceTelemetry.signposter.endInterval(
                "SearchRebuild",
                interval,
                "count=\(entries.count)"
            )
            JournalPerformanceTelemetry.logger.debug(
                "search_rebuild count=\(entries.count, privacy: .public) latency_ms=\(JournalPerformanceTelemetry.milliseconds(from: started), privacy: .public)"
            )
        }
        try locked {
            try transaction {
                try execute("DELETE FROM entries;")
                try execute("DELETE FROM entry_fts;")
                try withUpsertStatements { entryStatement, deleteFTSStatement, insertFTSStatement in
                    for entry in entries {
                        try upsert(
                            entry,
                            entryStatement: entryStatement,
                            deleteFTSStatement: deleteFTSStatement,
                            insertFTSStatement: insertFTSStatement
                        )
                    }
                }
            }
        }
    }

    /// The opaque account-and-journal key the rows were indexed for, or nil
    /// for an index written before owners existed. Every row holds a private
    /// entry body, and this one database serves every Apple Account and
    /// journal folder the app has used, so rows must never reach a reader
    /// that cannot prove it is the same owner.
    public func owner() throws -> String? {
        try locked { try storedOwner() }
    }

    /// Makes `owner` the index's owner, wiping every row that belonged to
    /// anyone else (including an unowned legacy index). Returns true when it
    /// wiped rows.
    @discardableResult
    public func claim(owner: String) throws -> Bool {
        try locked {
            try transaction { try claimUnlocked(owner: owner) }
        }
    }

    /// Replaces the whole index for `owner` in one transaction.
    public func rebuild(from entries: [JournalEntry], owner: String) throws {
        try locked {
            try transaction {
                try claimUnlocked(owner: owner)
                try execute("DELETE FROM entries;")
                try execute("DELETE FROM entry_fts;")
                try withUpsertStatements { entryStatement, deleteFTSStatement, insertFTSStatement in
                    for entry in entries {
                        try upsert(
                            entry,
                            entryStatement: entryStatement,
                            deleteFTSStatement: deleteFTSStatement,
                            insertFTSStatement: insertFTSStatement
                        )
                    }
                }
            }
        }
    }

    /// Applies one streamed batch for `owner` in a single transaction: one
    /// commit and one set of prepared statements per batch instead of per
    /// entry. Rows of a different previous owner are wiped first.
    public func apply(
        upserts: [JournalEntry],
        removals: [String],
        owner: String
    ) throws {
        try locked {
            try transaction {
                try claimUnlocked(owner: owner)
                if !removals.isEmpty {
                    try withStatement("DELETE FROM entries WHERE date = ?;") { entriesStatement in
                        try withStatement("DELETE FROM entry_fts WHERE date = ?;") { ftsStatement in
                            for entryID in removals {
                                try reset(entriesStatement)
                                bind(entryID, at: 1, in: entriesStatement)
                                try stepDone(entriesStatement)
                                try reset(ftsStatement)
                                bind(entryID, at: 1, in: ftsStatement)
                                try stepDone(ftsStatement)
                            }
                        }
                    }
                }
                guard !upserts.isEmpty else { return }
                try withUpsertStatements { entryStatement, deleteFTSStatement, insertFTSStatement in
                    for entry in upserts {
                        try upsert(
                            entry,
                            entryStatement: entryStatement,
                            deleteFTSStatement: deleteFTSStatement,
                            insertFTSStatement: insertFTSStatement
                        )
                    }
                }
            }
        }
    }

    public func upsert(_ entry: JournalEntry) throws {
        try locked {
            try transaction {
                try withUpsertStatements { entryStatement, deleteFTSStatement, insertFTSStatement in
                    try upsert(
                        entry,
                        entryStatement: entryStatement,
                        deleteFTSStatement: deleteFTSStatement,
                        insertFTSStatement: insertFTSStatement
                    )
                }
            }
        }
    }

    public func remove(entryID: String) throws {
        try locked {
            try transaction {
                try withStatement("DELETE FROM entries WHERE date = ?;") { statement in
                    bind(entryID, at: 1, in: statement)
                    try stepDone(statement)
                }
                try withStatement("DELETE FROM entry_fts WHERE date = ?;") { statement in
                    bind(entryID, at: 1, in: statement)
                    try stepDone(statement)
                }
            }
        }
    }

    public func search(_ query: String, limit: Int = 50) throws -> [SearchResult] {
        let signpostID = JournalPerformanceTelemetry.signposter.makeSignpostID()
        let interval = JournalPerformanceTelemetry.signposter.beginInterval(
            "SearchQuery",
            id: signpostID,
            "limit=\(limit)"
        )
        let started = ContinuousClock.now
        let rows = try locked {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return try latest(limit: limit)
            }
            guard limit > 0 else { return [] }
            let ftsQuery = normalizedFTSQuery(trimmed)
            let ftsRows = try withStatement("""
            SELECT entries.date, entries.title, snippet(entry_fts, 2, '[', ']', '...', 10), entries.mediaCount
            FROM entry_fts
            JOIN entries ON entries.date = entry_fts.date
            WHERE entry_fts MATCH ?
            ORDER BY entries.date DESC
            LIMIT ?;
            """) { statement in
                bind(ftsQuery, at: 1, in: statement)
                sqlite3_bind_int64(statement, 2, Int64(limit))
                return collect(statement)
            }
            // The default FTS5 tokenizer keeps a run of Han characters as one
            // token, so a word in the middle of a sentence never matches a
            // prefix query. Non-ASCII queries also get a literal substring
            // pass over the same cache table.
            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard tokens.contains(where: { $0.unicodeScalars.contains { !$0.isASCII } }) else {
                return ftsRows
            }
            let substringRows = try substringRows(for: tokens, limit: limit)
            var seen = Set<String>()
            let merged = (ftsRows + substringRows).filter { seen.insert($0.entryID).inserted }
            return Array(merged.sorted { $0.entryID > $1.entryID }.prefix(limit))
        }
        JournalPerformanceTelemetry.signposter.endInterval(
            "SearchQuery",
            interval,
            "results=\(rows.count)"
        )
        JournalPerformanceTelemetry.logger.debug(
            "search_query results=\(rows.count, privacy: .public) limit=\(limit, privacy: .public) latency_ms=\(JournalPerformanceTelemetry.milliseconds(from: started), privacy: .public)"
        )
        return rows
    }

    /// Returns the last locally indexed entry text for an immediate, read-only
    /// startup projection while the live repository is reconnecting.
    ///
    /// SearchCache intentionally does not contain authoritative revisions,
    /// trash state, or media references, so callers must never use these
    /// entries as a mutation source. A successful live repository snapshot
    /// replaces this projection wholesale.
    ///
    /// Returns nothing unless the rows were indexed for exactly `owner`: an
    /// index from another Apple Account, or an unowned legacy one, must
    /// never paint at launch.
    public func startupProjection(
        owner: String,
        limit: Int = 5_000
    ) throws -> [JournalEntry] {
        guard limit > 0 else { return [] }
        return try locked {
            guard try storedOwner() == owner else { return [] }
            return try withStatement("""
            SELECT date, title, body, updatedAt
            FROM entries
            ORDER BY date DESC
            LIMIT ?;
            """) { statement in
                sqlite3_bind_int64(statement, 1, Int64(limit))
                var entries: [JournalEntry] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    let entryID = columnText(statement, 0)
                    let dateString = String(entryID.prefix(10))
                    guard let date = DateFormatting.day(from: dateString) else {
                        continue
                    }
                    let title = columnText(statement, 1)
                    let body = columnText(statement, 2)
                    let updatedAt = timestampFormatter.date(
                        from: columnText(statement, 3)
                    ) ?? date
                    let sidecar = JournalSidecar(
                        entryID: entryID,
                        date: dateString,
                        title: title,
                        updatedAt: updatedAt
                    )
                    entries.append(JournalEntry(
                        date: date,
                        body: body,
                        sidecar: sidecar,
                        entryID: entryID
                    ))
                }
                return entries
            }
        }
    }

    private func storedOwner() throws -> String? {
        try withStatement(
            "SELECT value FROM cache_owner WHERE key = 'owner';"
        ) { statement in
            sqlite3_step(statement) == SQLITE_ROW
                ? columnText(statement, 0)
                : nil
        }
    }

    @discardableResult
    private func claimUnlocked(owner: String) throws -> Bool {
        guard try storedOwner() != owner else { return false }
        try execute("DELETE FROM entries;")
        try execute("DELETE FROM entry_fts;")
        try withStatement("""
        INSERT INTO cache_owner(key, value) VALUES('owner', ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value;
        """) { statement in
            bind(owner, at: 1, in: statement)
            try stepDone(statement)
        }
        return true
    }

    private func withUpsertStatements<T>(
        _ body: (
            OpaquePointer?,
            OpaquePointer?,
            OpaquePointer?
        ) throws -> T
    ) throws -> T {
        try withStatement("""
        INSERT INTO entries(date, title, body, updatedAt, mediaCount)
        VALUES(?, ?, ?, ?, ?)
        ON CONFLICT(date) DO UPDATE SET
          title = excluded.title,
          body = excluded.body,
          updatedAt = excluded.updatedAt,
          mediaCount = excluded.mediaCount;
        """) { entryStatement in
            try withStatement("DELETE FROM entry_fts WHERE date = ?;") { deleteFTSStatement in
                try withStatement(
                    "INSERT INTO entry_fts(date, title, body) VALUES(?, ?, ?);"
                ) { insertFTSStatement in
                    try body(entryStatement, deleteFTSStatement, insertFTSStatement)
                }
            }
        }
    }

    private func upsert(
        _ entry: JournalEntry,
        entryStatement: OpaquePointer?,
        deleteFTSStatement: OpaquePointer?,
        insertFTSStatement: OpaquePointer?
    ) throws {
        try reset(entryStatement)
        bind(entry.id, at: 1, in: entryStatement)
        bind(entry.title, at: 2, in: entryStatement)
        bind(entry.body, at: 3, in: entryStatement)
        bind(
            timestampFormatter.string(from: entry.sidecar.updatedAt),
            at: 4,
            in: entryStatement
        )
        sqlite3_bind_int64(
            entryStatement,
            5,
            Int64(entry.sidecar.mediaRefs.count)
        )
        try stepDone(entryStatement)

        try reset(deleteFTSStatement)
        bind(entry.id, at: 1, in: deleteFTSStatement)
        try stepDone(deleteFTSStatement)

        try reset(insertFTSStatement)
        bind(entry.id, at: 1, in: insertFTSStatement)
        bind(entry.title, at: 2, in: insertFTSStatement)
        bind(entry.body, at: 3, in: insertFTSStatement)
        try stepDone(insertFTSStatement)
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    /// Literal substring match: every token must appear in the title or body.
    /// `%`, `_` and `\` in user text are escaped so they stay literal.
    private func substringRows(for tokens: [String], limit: Int) throws -> [SearchResult] {
        let clause = tokens
            .map { _ in "(title LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\')" }
            .joined(separator: " AND ")
        return try withStatement("""
        SELECT date, title, body, mediaCount
        FROM entries
        WHERE \(clause)
        ORDER BY date DESC
        LIMIT ?;
        """) { statement in
            var index: Int32 = 1
            for token in tokens {
                let escaped = token
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                for _ in 0..<2 {
                    bind("%\(escaped)%", at: index, in: statement)
                    index += 1
                }
            }
            sqlite3_bind_int64(statement, index, Int64(limit))
            var rows: [SearchResult] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append(SearchResult(
                    entryID: columnText(statement, 0),
                    date: String(columnText(statement, 0).prefix(10)),
                    title: columnText(statement, 1),
                    snippet: substringSnippet(for: tokens, in: columnText(statement, 2)),
                    mediaCount: Int(sqlite3_column_int(statement, 3))
                ))
            }
            return rows
        }
    }

    private func substringSnippet(for tokens: [String], in body: String) -> String {
        for token in tokens {
            guard let range = body.range(of: token) else { continue }
            let start = body.index(range.lowerBound, offsetBy: -10, limitedBy: body.startIndex)
                ?? body.startIndex
            let end = body.index(range.upperBound, offsetBy: 10, limitedBy: body.endIndex)
                ?? body.endIndex
            return (start > body.startIndex ? "..." : "")
                + body[start..<range.lowerBound]
                + "[" + body[range] + "]"
                + body[range.upperBound..<end]
                + (end < body.endIndex ? "..." : "")
        }
        return String(body.prefix(40))
    }

    private func normalizedFTSQuery(_ query: String) -> String {
        query.split(whereSeparator: { $0.isWhitespace })
            .map { token in
                let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }
            .joined(separator: " AND ")
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func latest(limit: Int) throws -> [SearchResult] {
        guard limit > 0 else { return [] }
        return try withStatement("""
        SELECT date, title, substr(body, 1, 160), mediaCount
        FROM entries
        ORDER BY date DESC
        LIMIT ?;
        """) { statement in
            sqlite3_bind_int64(statement, 1, Int64(limit))
            return collect(statement)
        }
    }

    private func reset(_ statement: OpaquePointer?) throws {
        guard sqlite3_reset(statement) == SQLITE_OK,
              sqlite3_clear_bindings(statement) == SQLITE_OK else {
            throw SQLiteError(message: lastError)
        }
    }

    private func collect(_ statement: OpaquePointer?) -> [SearchResult] {
        var rows: [SearchResult] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(SearchResult(
                entryID: columnText(statement, 0),
                date: String(columnText(statement, 0).prefix(10)),
                title: columnText(statement, 1),
                snippet: columnText(statement, 2),
                mediaCount: Int(sqlite3_column_int(statement, 3))
            ))
        }
        return rows
    }

    private func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "Unknown SQLite error"
            sqlite3_free(error)
            throw SQLiteError(message: message)
        }
    }

    private func withStatement<T>(_ sql: String, body: (OpaquePointer?) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteError(message: lastError)
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private var lastError: String {
        db.flatMap { sqlite3_errmsg($0).map { String(cString: $0) } } ?? "Unknown SQLite error"
    }

    private func stepDone(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteError(message: lastError)
        }
    }

    private func bind(_ value: String, at index: Int32, in statement: OpaquePointer?) {
        sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
    }

    private func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let raw = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: raw)
    }
}

public struct SQLiteError: Error, LocalizedError {
    public var message: String
    public var errorDescription: String? { message }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
