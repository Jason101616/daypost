// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Chat/AIChatViewModel+Attachments.swift`: files the user attaches
// to a message are copied into the uploads folder under a unique name
// (upstream's `uniqueFileName`, name_1.ext, name_2.ext…) and listed for the
// model in a `<user-attached-files>` block with path, size and time, so it
// reads them with its file tools. Adapted for Daypost: the uploads folder is
// /attachments/uploads in the Assistant's workspace, there is no minis://
// URL, and photos keep going inline as images (upstream's image path).
import Foundation

public struct AssistantAttachedFile: Equatable, Sendable {
    /// The workspace path, e.g. /attachments/uploads/report.pdf.
    public let path: String
    public let size: Int
    public var name: String { (path as NSString).lastPathComponent }

    public init(path: String, size: Int) {
        self.path = path
        self.size = size
    }
}

public enum AssistantAttachments {
    public static let folder = "attachments/uploads"

    /// Copies a picked file into the uploads folder (the source may be
    /// security scoped). Nil when it cannot be read.
    public static func save(_ source: URL, into workspace: AssistantWorkspace) -> AssistantAttachedFile? {
        let manager = FileManager.default
        let uploads = workspace.root.appendingPathComponent(folder, isDirectory: true)
        try? manager.createDirectory(at: uploads, withIntermediateDirectories: true)
        let started = source.startAccessingSecurityScopedResource()
        defer { if started { source.stopAccessingSecurityScopedResource() } }
        let name = uniqueFileName(for: source.lastPathComponent, in: uploads)
        let target = uploads.appendingPathComponent(name)
        var copied = false
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [.forUploading], error: &coordinationError) { readable in
            copied = (try? manager.copyItem(at: readable, to: target)) != nil
        }
        guard copied else { return nil }
        let size = (try? manager.attributesOfItem(atPath: target.path)[.size] as? Int) ?? 0
        return AssistantAttachedFile(path: "/\(folder)/\(name)", size: size)
    }

    /// Upstream's rule: the name as it is, else name_1.ext, name_2.ext…
    public static func uniqueFileName(for name: String, in folder: URL) -> String {
        let manager = FileManager.default
        if !manager.fileExists(atPath: folder.appendingPathComponent(name).path) { return name }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 1
        while true {
            let candidate = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            if !manager.fileExists(atPath: folder.appendingPathComponent(candidate).path) { return candidate }
            counter += 1
        }
    }

    /// Upstream's block, appended to the user's message.
    public static func block(_ files: [AssistantAttachedFile], now: Date) -> String {
        guard !files.isEmpty else { return "" }
        let stamp = ISO8601DateFormatter().string(from: now)
        var xml = "\n\n<user-attached-files>\n"
        for file in files {
            xml += "  <file path=\"\(escape(file.path))\" size=\"\(file.size)\" modified=\"\(stamp)\" />\n"
        }
        return xml + "</user-attached-files>"
    }

    /// The files a message's text lists, for the bubble's chips.
    public static func files(in text: String) -> [AssistantAttachedFile] {
        guard let range = text.range(of: "<user-attached-files>") else { return [] }
        let block = text[range.upperBound...]
        let pattern = try! NSRegularExpression(pattern: "<file path=\"([^\"]*)\" size=\"(\\d+)\"")
        let ns = String(block) as NSString
        return pattern.matches(in: String(block), range: NSRange(location: 0, length: ns.length)).map {
            AssistantAttachedFile(path: unescape(ns.substring(with: $0.range(at: 1))), size: Int(ns.substring(with: $0.range(at: 2))) ?? 0)
        }
    }

    /// The text without the block, as the user typed it.
    public static func stripped(_ text: String) -> String {
        guard let range = text.range(of: "<user-attached-files>") else { return text }
        return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func unescape(_ value: String) -> String {
        value.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
    }
}
