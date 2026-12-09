// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `WebApp/WebAppShortcut.swift` (one saved row per HTML
// file: id, path, title, creation time) and `WebAppHtmlMetadata.swift`
// (`<title>` from the first 64 KB, case-insensitive, common entities decoded).
// Adapted for Daypost: the path is a workspace path (mounted folders
// included), so the row survives container moves without upstream's scope
// classifier; rows live in one JSON file on the device.
import Foundation

public struct AssistantWebApp: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var title: String
    /// Workspace path of the HTML file, e.g. /apps/timer.html.
    public var path: String
    public let createdAt: Date

    public init(id: UUID = UUID(), title: String, path: String, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.path = path
        self.createdAt = createdAt
    }

    public static func isHTML(_ path: String) -> Bool {
        ["html", "htm"].contains((path as NSString).pathExtension.lowercased())
    }

    /// Upstream's `extractTitle` over the file's first 64 KB.
    public static func title(of url: URL, maxBytes: Int = 64 * 1024) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        guard let openStart = html.range(of: "<title", options: .caseInsensitive),
              let openEnd = html.range(of: ">", range: openStart.upperBound..<html.endIndex),
              let closeStart = html.range(of: "</title>", options: .caseInsensitive, range: openEnd.upperBound..<html.endIndex)
        else { return nil }
        var text = String(html[openEnd.upperBound..<closeStart.lowerBound])
        for (entity, character) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " ")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// The saved web apps, newest first.
public final class AssistantWebAppStore: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()

    public init(file: URL) { self.file = file }

    public func all() -> [AssistantWebApp] {
        lock.withLock { load() }.sorted { $0.createdAt > $1.createdAt }
    }

    public func app(_ id: UUID) -> AssistantWebApp? { all().first { $0.id == id } }

    /// Saves `path` as a web app; saving the same path again renames it.
    @discardableResult
    public func save(title: String, path: String, now: Date = Date()) -> AssistantWebApp {
        lock.withLock {
            var apps = load()
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = name.isEmpty ? ((path as NSString).lastPathComponent as NSString).deletingPathExtension : name
            if let index = apps.firstIndex(where: { $0.path == path }) {
                apps[index].title = title
                write(apps)
                return apps[index]
            }
            let app = AssistantWebApp(title: title, path: path, createdAt: now)
            apps.append(app)
            write(apps)
            return app
        }
    }

    public func rename(_ id: UUID, to title: String) {
        lock.withLock {
            var apps = load()
            guard let index = apps.firstIndex(where: { $0.id == id }) else { return }
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            apps[index].title = name
            write(apps)
        }
    }

    public func remove(_ id: UUID) {
        lock.withLock { write(load().filter { $0.id != id }) }
    }

    private func load() -> [AssistantWebApp] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([AssistantWebApp].self, from: data)) ?? []
    }

    private func write(_ apps: [AssistantWebApp]) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(apps).write(to: file, options: .atomic)
    }
}
