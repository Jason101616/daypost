// Written for Daypost, after OpenMinis's `@` file mentions
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0, `FileMentionIndex`,
// `AIChatViewModel+MentionMenu`): typing "@" in the composer lists the
// Assistant's own files, ranked with upstream's tiers (exact name, stem,
// prefix, word start, contains, folder, path; then a recency nudge), and
// picking one puts "@/path " in the message for the model to read with its
// file tools. Daypost's Assistant has one folder of files (upstream's
// workspace), so there are no other scopes to scan.
import Foundation

public struct AssistantFileMention: Identifiable, Equatable, Hashable, Sendable {
    /// As the Assistant writes it ("/trip/plan.md").
    public var path: String
    public var isDirectory: Bool
    public var modifiedAt: Date

    public var id: String { path }
    public var basename: String { (path as NSString).lastPathComponent }

    public init(path: String, isDirectory: Bool, modifiedAt: Date) {
        self.path = path
        self.isDirectory = isDirectory
        self.modifiedAt = modifiedAt
    }
}

public enum AssistantFileMentions {
    /// Upstream's bounded scan: depth 3, newest first, files before folders.
    public static func scan(_ workspace: AssistantWorkspace, maxDepth: Int = 3, limit: Int = 2000) -> [AssistantFileMention] {
        let root = workspace.root.standardizedFileURL.resolvingSymlinksInPath()
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var found: [AssistantFileMention] = []
        for case let url as URL in walker {
            if walker.level > maxDepth { walker.skipDescendants(); continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            found.append(AssistantFileMention(
                path: workspace.display(url), isDirectory: values?.isDirectory ?? false,
                modifiedAt: values?.contentModificationDate ?? .distantPast
            ))
            if found.count >= limit { break }
        }
        return found.sorted { a, b in
            if a.isDirectory != b.isDirectory { return !a.isDirectory }
            return a.modifiedAt > b.modifiedAt
        }
    }

    /// Upstream's ranking: the strongest name tier, then a recency nudge of
    /// at most 80 over eight weeks; ties go to the newer, then shorter path.
    public static func matches(_ entries: [AssistantFileMention], query: String, now: Date, limit: Int = 50) -> [AssistantFileMention] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(entries.prefix(limit)) }
        let scored: [(AssistantFileMention, Int)] = entries.compactMap { entry in
            let base = entry.basename.lowercased()
            let path = entry.path.lowercased()
            let stem = (entry.basename as NSString).deletingPathExtension.lowercased()
            let name: Int
            if base == q { name = 10_000 }
            else if !stem.isEmpty, stem == q { name = 9_000 }
            else if base.hasPrefix(q) { name = 7_000 }
            else if wordStartContains(base, q) { name = 6_000 }
            else if base.contains(q) { name = 4_000 }
            else if path.split(separator: "/").contains(where: { $0.contains(q) }) { name = 2_000 }
            else if path.contains(q) { name = 1_000 }
            else { return nil }
            let age = max(0, now.timeIntervalSince(entry.modifiedAt))
            let recency = max(0, Int(80 * (1 - min(1, age / (56 * 86_400)))))
            return (entry, name + recency)
        }
        return scored.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.modifiedAt != b.0.modifiedAt { return a.0.modifiedAt > b.0.modifiedAt }
            return a.0.path.count < b.0.path.count
        }.prefix(limit).map(\.0)
    }

    /// Upstream's word-boundary match: the query starts a fragment after
    /// `_ - . /` or a space.
    static func wordStartContains(_ base: String, _ query: String) -> Bool {
        let separators: Set<Character> = ["_", "-", " ", ".", "/"]
        var index = base.startIndex
        while index < base.endIndex {
            if base[index...].hasPrefix(query) { return true }
            guard let separator = base[index...].firstIndex(where: { separators.contains($0) }) else { return false }
            index = base.index(after: separator)
        }
        return false
    }

    /// The query while the message ends in "@<query>" with the "@" at the
    /// start or after a space (so "me@example.com" opens nothing); nil
    /// otherwise. The composer's end stands in for upstream's caret.
    public static func query(in text: String) -> String? {
        let start = text.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        let token = text[start...]
        guard token.hasPrefix("@") else { return nil }
        return String(token.dropFirst())
    }

    /// Replaces the trailing "@<query>" with "@<path> ", as upstream.
    public static func inserting(_ mention: AssistantFileMention, into text: String) -> String {
        guard let query = query(in: text) else { return text + "@\(mention.path) " }
        return String(text.dropLast(query.count + 1)) + "@\(mention.path) "
    }
}
