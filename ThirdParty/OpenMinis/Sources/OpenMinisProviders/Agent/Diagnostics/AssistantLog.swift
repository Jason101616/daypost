// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `Shared/LoggingManager.swift`: daily log files (`minis-YYYY-MM-DD.log`),
// crash reports beside them (`crash-YYYYMMDD-HHmmss.log`), pruning after 15
// days, a size cap per file, listing / reading the tail / deleting, and its
// entry format `[HH:mm:ss] yyyy-MM-dd HH:mm:ss [LEVEL] [Category] message`.
// Adapted for Daypost: upstream captures the whole process's stderr; Daypost
// writes only the Assistant's own lines through `AssistantLog.write`, and
// those lines carry no message text, only what happened (provider, model,
// token counts, tool names, durations, errors). Every line passes through
// `LogRedaction.scrubTokens`. Nothing leaves the device unless the user
// exports or shares a file, and an export is sanitised again.
import Foundation

public final class AssistantLog: @unchecked Sendable {
    public static let shared = AssistantLog()

    public struct File: Identifiable, Hashable, Sendable {
        public enum Kind: String, Sendable { case running, crash }
        public var id: String { name }
        public let name: String
        public let url: URL
        public let date: Date
        public let size: Int64
        public let kind: Kind
    }

    /// Upstream's retention.
    public static let keepDays = 15
    /// A daily file past this is cut to its newer half.
    public static let maxFileBytes: Int64 = 10 * 1024 * 1024

    private let queue = DispatchQueue(label: "daypost.assistant.log")
    private var directory: URL?
    private var enabled = true

    public init() {}

    /// Called once at launch. Without a directory every write is dropped,
    /// which keeps tests and previews off the disk.
    public func configure(directory: URL, enabled: Bool) {
        queue.sync {
            self.directory = directory
            self.enabled = enabled
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        prune()
    }

    public func setEnabled(_ on: Bool) {
        queue.sync { enabled = on }
    }

    public var isEnabled: Bool { queue.sync { enabled } }

    public func write(_ category: String, _ message: String, level: String = "INFO", at date: Date = Date()) {
        queue.async { [self] in
            guard enabled, let directory else { return }
            let line = Self.entry(category: category, level: level, message: LogRedaction.scrubTokens(message), at: date)
            let url = directory.appendingPathComponent(Self.dailyName(for: date))
            append(line, to: url)
            truncateIfNeeded(url)
        }
    }

    /// A crash report beside the logs, as upstream names it. Written even
    /// with logging off: it is the system's report of the app's own crash.
    @discardableResult
    public func writeCrash(_ text: String, at date: Date) -> URL? {
        queue.sync {
            guard let directory else { return nil }
            let url = directory.appendingPathComponent("crash-\(Self.stamp(date)).log")
            try? Data(text.utf8).write(to: url, options: .atomic)
            return url
        }
    }

    /// Waits for queued writes; for tests and before an export.
    public func flush() { queue.sync {} }

    public func files() -> [File] {
        queue.sync {
            guard let directory,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
            return names.compactMap { name -> File? in
                guard name.hasSuffix(".log") else { return nil }
                let url = directory.appendingPathComponent(name)
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                let modified = attributes?[.modificationDate] as? Date ?? Date.distantPast
                let kind: File.Kind = name.hasPrefix("crash-") ? .crash : .running
                return File(name: name, url: url, date: Self.logDate(of: name) ?? modified, size: size, kind: kind)
            }
            .sorted { $0.date > $1.date }
        }
    }

    public func totalSize() -> Int64 { files().reduce(0) { $0 + $1.size } }

    /// Upstream reads at most the newest 2 MB of a file.
    public func read(_ file: File, maxBytes: Int = 2 * 1024 * 1024) -> String {
        flush()
        return CrashDiagnosticsExport.tail(of: file.url, maxBytes: maxBytes) ?? ""
    }

    public func delete(_ file: File) {
        queue.sync { try? FileManager.default.removeItem(at: file.url) }
    }

    public func deleteAll() {
        for file in files() { delete(file) }
    }

    /// Deletes files older than `keepDays`, crash reports included.
    public func prune(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
        for file in files() where file.date < cutoff { delete(file) }
    }

    // MARK: - Format

    static func entry(category: String, level: String, message: String, at date: Date) -> String {
        let flat = message.replacingOccurrences(of: "\r", with: " ")
        return "[\(format(date, "HH:mm:ss"))] \(format(date, "yyyy-MM-dd HH:mm:ss")) [\(level)] [\(category)] \(flat)\n"
    }

    static func dailyName(for date: Date) -> String { "assistant-\(format(date, "yyyy-MM-dd")).log" }

    static func stamp(_ date: Date) -> String { format(date, "yyyyMMdd-HHmmss") }

    static func logDate(of name: String) -> Date? {
        let base = (name as NSString).deletingPathExtension
        if base.hasPrefix("assistant-") { return parse(String(base.dropFirst("assistant-".count)), "yyyy-MM-dd") }
        if base.hasPrefix("crash-") { return parse(String(base.dropFirst("crash-".count)), "yyyyMMdd-HHmmss") }
        return nil
    }

    private static func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter
    }

    private static func format(_ date: Date, _ pattern: String) -> String { formatter(pattern).string(from: date) }
    private static func parse(_ text: String, _ pattern: String) -> Date? { formatter(pattern).date(from: text) }

    // MARK: - Files (on the queue)

    private func append(_ line: String, to url: URL) {
        let data = Data(line.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func truncateIfNeeded(_ url: URL) {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > Self.maxFileBytes,
              let tail = CrashDiagnosticsExport.tail(of: url, maxBytes: Int(Self.maxFileBytes / 2)) else { return }
        try? Data(("[log truncated]\n" + tail).utf8).write(to: url, options: .atomic)
    }
}
