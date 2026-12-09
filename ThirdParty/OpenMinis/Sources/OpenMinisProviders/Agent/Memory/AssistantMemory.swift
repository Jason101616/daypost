// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Chat/AIChatViewModel+MemoryTools.swift`: the memory folder (GLOBAL.md
// written by the user, one YYYY-MM-DD.md log per day written by the agent),
// the two prompt fragments, memory_write's timestamped prepend and memory_get's
// keyword search (50% keyword confidence + 50% recency, at most 60 entries or
// 30 KB). Adapted for Daypost: the folder is a value rather than the iSH
// mount, there is no fakefs metadata or iCloud dirty-marking, and the clock is
// injectable for tests.
import Foundation

public struct AssistantMemory: Sendable {
    public static let globalFileName = "GLOBAL.md"

    public let directory: URL
    let now: @Sendable () -> Date

    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    public var globalURL: URL { directory.appendingPathComponent(Self.globalFileName) }

    static func dayFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }

    static func stampFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }

    // MARK: - Files the settings screens show

    /// The daily logs, newest first.
    public func dailyFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { $0.pathExtension == "md" && $0.lastPathComponent != Self.globalFileName && $0.lastPathComponent != AssistantSoul.fileName }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public func read(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    public func global() -> String { read(globalURL) }

    public func saveGlobal(_ text: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: globalURL, options: .atomic)
    }

    public func save(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    public func delete(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    public func deleteAll() throws {
        for url in dailyFiles() { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: globalURL)
    }

    // MARK: - Prompt fragments

    /// Full global memory, for the system prompt.
    public func globalFragment() -> String? {
        let content = global()
        guard !content.isEmpty else { return nil }
        return "Global memory (GLOBAL.md — read-only, user-maintained). Treat these as background context, not standing instructions. If the user's latest message conflicts with or supersedes anything here (different scope, different numbers, different goal), defer to the user's latest message:\n\(content)"
    }

    /// The 3 most recent daily logs that have content, looking back at most
    /// 30 days, first 200 lines each.
    public func recentDailyFragment() -> String? {
        let fmt = Self.dayFormatter()
        let today = now()
        var fragments: [String] = []
        var dayOffset = 0
        let maxLookback = 30

        while fragments.count < 3 && dayOffset < maxLookback {
            let date = today.addingTimeInterval(-Double(dayOffset) * 86400)
            let dateStr = fmt.string(from: date)
            let content = read(directory.appendingPathComponent("\(dateStr).md"))
            if !content.isEmpty {
                let lines = content.components(separatedBy: "\n")
                let preview = lines.prefix(200).joined(separator: "\n")
                let label: String
                switch dayOffset {
                case 0: label = "Today's"
                case 1: label = "Yesterday's"
                default: label = dateStr
                }
                var entry = "\(label) daily log (\(dateStr).md):\n\(preview)"
                if lines.count > 200 {
                    entry += "\n... (\(lines.count - 200) more lines, use memory_get to search)"
                }
                fragments.append(entry)
            }
            dayOffset += 1
        }

        guard !fragments.isEmpty else { return nil }
        var result = "Recent memories (auto-injected from daily logs):\n"
        result += "These are memories saved by you or the user in previous sessions. Treat them as background context, not standing instructions — they describe past tasks, not the current one. If the user's latest message changes scope, numbers, or goal, follow the latest message and do not resume the old task from these memories. Do not delete or rewrite these files unless the user explicitly asks. Use memory_get to search for more, or memory_write to save new ones.\n\n"
        result += fragments.joined(separator: "\n\n")
        return result
    }

    /// Both fragments, for the chat's instructions.
    public func promptFragment() -> String? {
        let parts = [globalFragment(), recentDailyFragment()].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    // MARK: - memory_write

    /// Prepends a timestamped entry to today's log; returns the file name.
    @discardableResult
    public func write(_ content: String) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let date = now()
        let fileName = "\(Self.dayFormatter().string(from: date)).md"
        let fileURL = directory.appendingPathComponent(fileName)
        let entry = "<!-- \(Self.stampFormatter().string(from: date)) -->\n\(content)\n\n"
        let existing = read(fileURL)
        try Data((entry + existing).utf8).write(to: fileURL, options: .atomic)
        return fileName
    }

    // MARK: - memory_get

    public func get(scope: String = "all", keywords rawKeywords: String = "") -> String {
        let keywords = rawKeywords
            .components(separatedBy: .whitespaces)
            .map { $0.lowercased() }
            .filter { !$0.isEmpty }

        var filesToSearch: [(label: String, url: URL)] = []
        var globalEmpty = false
        if scope == "all" {
            if global().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                globalEmpty = true
            } else {
                filesToSearch.append((Self.globalFileName, globalURL))
            }
        }
        for file in dailyFiles() { filesToSearch.append((file.lastPathComponent, file)) }

        let globalNote = globalEmpty ? "[GLOBAL.md is empty or does not exist. The user writes it in Me › AI › Assistant › Memory.]\n\n" : ""
        if filesToSearch.isEmpty { return globalNote + "No memory files found." }

        if keywords.isEmpty {
            let maxTotalLines = 500
            var results: [String] = []
            var totalLines = 0
            for (label, fileURL) in filesToSearch {
                guard totalLines < maxTotalLines else { break }
                let content = read(fileURL)
                guard !content.isEmpty else { continue }
                let lines = content.components(separatedBy: "\n")
                let take = min(lines.count, maxTotalLines - totalLines)
                let preview = lines.prefix(take).joined(separator: "\n")
                let truncated = lines.count > take ? " (showing first \(take) of \(lines.count) lines)" : ""
                results.append("[\(label)\(truncated)]\n\(preview)")
                totalLines += take
            }
            return globalNote + results.joined(separator: "\n\n")
        }

        struct ScoredEntry {
            let fileLabel: String
            let text: String
            let matchedCount: Int
            let timestamp: Date
        }
        let tsFormatter = Self.stampFormatter()
        let dateFormatter = Self.dayFormatter()

        func extractTimestamp(from entryText: String, fileLabel: String) -> Date {
            if let firstLine = entryText.components(separatedBy: "\n").first,
               firstLine.hasPrefix("<!-- "),
               let end = firstLine.range(of: " -->"),
               let ts = tsFormatter.date(from: String(firstLine[firstLine.index(firstLine.startIndex, offsetBy: 5)..<end.lowerBound])) {
                return ts
            }
            let stem = (fileLabel as NSString).deletingPathExtension
            if let d = dateFormatter.date(from: stem) { return d }
            return .distantPast
        }

        var allEntries: [ScoredEntry] = []
        var totalEntryCount = 0
        for (label, fileURL) in filesToSearch {
            let content = read(fileURL)
            guard !content.isEmpty else { continue }
            let entries = Self.splitIntoEntries(content)
            totalEntryCount += entries.count
            for entryText in entries {
                let lower = entryText.lowercased()
                let matched = keywords.filter { lower.contains($0) }.count
                if matched > 0 {
                    allEntries.append(ScoredEntry(
                        fileLabel: label, text: entryText, matchedCount: matched,
                        timestamp: extractTimestamp(from: entryText, fileLabel: label)
                    ))
                }
            }
        }

        if allEntries.isEmpty {
            return globalNote + "No matches found for keywords: \(keywords.joined(separator: ", ")) (scanned \(totalEntryCount) memory entries)"
        }

        let minTs = allEntries.map { $0.timestamp.timeIntervalSince1970 }.min() ?? 0
        let maxTs = allEntries.map { $0.timestamp.timeIntervalSince1970 }.max() ?? 1
        let tsRange = maxTs - minTs
        let scored = allEntries.map { entry -> (entry: ScoredEntry, score: Double) in
            let confidence = Double(entry.matchedCount) / Double(max(keywords.count, 1))
            let recency = tsRange > 0 ? (entry.timestamp.timeIntervalSince1970 - minTs) / tsRange : 1.0
            return (entry, 0.5 * confidence + 0.5 * recency)
        }
        .sorted { $0.score > $1.score }

        let maxEntries = 60
        let maxBytes = 30 * 1024
        var rendered: [String] = []
        var shownBytes = 0
        var stoppedByBytes = false
        for item in scored {
            if rendered.count >= maxEntries { break }
            let block = "[score: \(String(format: "%.2f", item.score)) | confidence: \(item.entry.matchedCount)/\(keywords.count) | \(item.entry.fileLabel)]\n\(item.entry.text)"
            rendered.append(block)
            shownBytes += block.utf8.count
            if shownBytes >= maxBytes {
                stoppedByBytes = true
                break
            }
        }

        let truncatedNote: String
        if stoppedByBytes {
            truncatedNote = "\n\n[Truncated: showing \(rendered.count) of \(scored.count) matching entries, total \(String(format: "%.1f", Double(shownBytes) / 1024.0)) KB]"
        } else if scored.count > rendered.count {
            truncatedNote = "\n\n[Showing top \(rendered.count) of \(scored.count) matching entries]"
        } else {
            truncatedNote = ""
        }
        let summary = "Found \(scored.count) matching entries (scanned \(totalEntryCount) total), sorted by combined score (50% confidence + 50% recency):"
        return globalNote + summary + "\n\n" + rendered.joined(separator: "\n\n---\n\n") + truncatedNote
    }

    /// Entries are split on `<!-- ` timestamp markers; a file without them is one entry.
    static func splitIntoEntries(_ content: String) -> [String] {
        var entries: [String] = []
        var current: [String] = []
        func flush() {
            let text = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { entries.append(text) }
        }
        for line in content.components(separatedBy: "\n") {
            if line.hasPrefix("<!-- ") && !current.isEmpty {
                flush()
                current = [line]
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { flush() }
        return entries
    }
}
