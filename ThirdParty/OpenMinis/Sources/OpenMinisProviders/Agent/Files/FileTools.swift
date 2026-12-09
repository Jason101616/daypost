// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Chat/AIChatViewModel+FileTools.swift` and the file tool definitions:
// file_read (offset / lines / tail, binary detection, the 80 000-character
// cap and the truncation header with next_offset), file_write (append,
// create_dirs) and file_edit (exact, then normalized matching), with
// upstream's tool descriptions and result text. Adapted for Daypost: the
// files live in the Assistant's own workspace folder on this device rather
// than an iSH Linux file system, paths are relative to it and cannot leave
// it, and since there is no shell to list or remove files there are also
// file_list and file_delete (delete asks first).
import Foundation

/// The Assistant's own folder of files (OpenMinis's /var/minis/workspace).
public struct AssistantWorkspace: Sendable {
    public let root: URL
    public static let maxEditBytes = 8 * 1024 * 1024
    static let maxReadChars = 80_000
    static let defaultReadChars = 15_000

    /// Folders the user added in Files (upstream's mounted folders), at /mounts/<name>.
    public let mounts: @Sendable () -> [AssistantMount]
    static let mountsFolder = "mounts"

    public init(root: URL, mounts: @escaping @Sendable () -> [AssistantMount] = { [] }) {
        self.root = root
        self.mounts = mounts
    }

    /// The added folder a path is in: "/mounts/Vault/a.md" (or upstream's
    /// "/var/minis/mounts/Vault/a.md") → Vault and "a.md".
    public func mount(for path: String) -> (mount: AssistantMount, relative: String)? {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["/var/minis/mounts/", "/mounts/", "mounts/"] where trimmed.hasPrefix(prefix) {
            trimmed = String(trimmed.dropFirst(prefix.count))
            let parts = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = parts.first.map(String.init), !name.isEmpty,
                  let mount = mounts().first(where: { $0.name == name }) else { return nil }
            return (mount, parts.count > 1 ? String(parts[1]) : "")
        }
        return nil
    }

    /// Whether a path names /mounts itself (the list of added folders).
    func isMountsRoot(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
        return (trimmed == Self.mountsFolder || trimmed == "var/minis/mounts") && !mounts().isEmpty
    }

    /// Whether a path is inside a folder the user added.
    public func isInMount(_ path: String) -> Bool { mount(for: path) != nil || isMountsRoot(path) }

    /// "notes.md", "/notes.md", "/workspace/trip/plan.md" → inside the root;
    /// "/mounts/<name>/…" → inside that added folder; nil for anything that
    /// would leave them.
    public func resolve(_ path: String) -> URL? {
        if let (mount, relative) = mount(for: path) {
            return Self.contained(relative, in: mount.url)
        }
        var relative = path.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["/var/minis/workspace", "/workspace", "workspace/"] where relative.hasPrefix(prefix) {
            relative = String(relative.dropFirst(prefix.count))
        }
        return Self.contained(relative, in: root)
    }

    private static func contained(_ path: String, in folder: URL) -> URL? {
        var relative = path
        while relative.hasPrefix("/") { relative.removeFirst() }
        let base = folder.standardizedFileURL.resolvingSymlinksInPath()
        let url = (relative.isEmpty ? base : base.appendingPathComponent(relative)).standardizedFileURL
        // Resolve links in the deepest part that exists, so a linked folder
        // cannot carry a new file out of the workspace.
        var existing = url
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for part in rest { resolved.appendPathComponent(part) }
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard resolved.path == base.path || resolved.path.hasPrefix(basePath) else { return nil }
        return resolved
    }

    /// The path the Assistant uses for a file: "/" + relative to the root,
    /// or "/mounts/<name>/…" in an added folder.
    public func display(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        func relative(_ folder: URL) -> String? {
            let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
            guard path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { return nil }
            return path.dropFirst(base.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        for mount in mounts() {
            if let rest = relative(mount.url) {
                return "/\(Self.mountsFolder)/\(mount.name)" + (rest.isEmpty ? "" : "/" + rest)
            }
        }
        return relative(root).map { "/" + $0 } ?? path
    }

    /// Fails with upstream's wording when a path is in a folder the
    /// Assistant may not change.
    func readOnlyError(_ path: String) -> AssistantToolOutput? {
        if isMountsRoot(path) { return .failure("Error: \(path) lists the folders you added; it cannot be changed.") }
        guard let (mount, _) = mount(for: path), !mount.writable else { return nil }
        return .failure("Error: Permission denied: \(path) is in a read-only mounted folder (/mounts/\(mount.name)).")
    }

    public struct Entry: Identifiable, Hashable, Sendable {
        public var id: String { path }
        public let path: String
        public let name: String
        public let isDirectory: Bool
        public let size: Int
        public let modified: Date
    }

    public func list(_ path: String = "/") -> [Entry]? {
        if isMountsRoot(path) {
            return mounts().map { mount in
                Entry(path: "/\(Self.mountsFolder)/\(mount.name)", name: mount.name, isDirectory: true, size: 0,
                      modified: (try? mount.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }.sorted { $0.name.lowercased() < $1.name.lowercased() }
        }
        guard let url = resolve(path) else { return nil }
        let atRoot = url.standardizedFileURL.resolvingSymlinksInPath().path == root.standardizedFileURL.resolvingSymlinksInPath().path
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return nil }
        let found: [Entry] = urls.compactMap { item in
            let values = try? item.resourceValues(forKeys: Set(keys))
            return Entry(path: display(item), name: item.lastPathComponent, isDirectory: values?.isDirectory ?? false,
                         size: values?.fileSize ?? 0, modified: values?.contentModificationDate ?? .distantPast)
        }
        let virtual = atRoot && !mounts().isEmpty
        return (found.filter { !(virtual && $0.name == Self.mountsFolder) }
            + (virtual ? [Entry(path: "/\(Self.mountsFolder)", name: Self.mountsFolder, isDirectory: true, size: 0, modified: .distantPast)] : []))
        .sorted { ($0.isDirectory ? 0 : 1, $0.name.lowercased()) < ($1.isDirectory ? 0 : 1, $1.name.lowercased()) }
    }

    public func delete(_ path: String) throws {
        if readOnlyError(path) != nil { throw CocoaError(.fileWriteNoPermission) }
        guard let url = resolve(path), !isFolderRoot(url) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.removeItem(at: url)
    }

    /// The workspace itself or an added folder's top, which are never removed or overwritten.
    func isFolderRoot(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return ([root] + mounts().map(\.url)).contains { $0.standardizedFileURL.resolvingSymlinksInPath().path == path }
    }

    /// Reads a file, through file coordination in an added folder so a
    /// provider (iCloud Drive and the like) can download it first.
    func contents(of url: URL, path: String) -> Data? {
        guard mount(for: path) != nil else { return try? Data(contentsOf: url) }
        var data: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { data = try? Data(contentsOf: $0) }
        return data
    }

    // MARK: - file_read (upstream's paging and header)

    func read(path: String, offset rawOffset: Int?, lines maxLines: Int?, maxLength requested: Int?, direction rawDirection: String?) -> AssistantToolOutput {
        guard let url = resolve(path) else { return .failure(invalidPath(path)) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return .failure("Error: No such file: \(path)") }
        if isDirectory.boolValue { return .failure("Error: \(path) is a folder. Use file_list to see what it holds.") }
        let offset = max(1, rawOffset ?? 1)
        let maxLength = min(requested ?? Self.defaultReadChars, Self.maxReadChars)
        let direction = rawDirection?.lowercased() ?? "head"
        guard let fileData = contents(of: url, path: path) else { return .failure("Error reading \(path)") }
        let ext = url.pathExtension.lowercased()
        // [Daypost] No shell (pdftotext) here: a PDF reads as its text, page by page.
        if ext == "pdf" || fileData.starts(with: Data("%PDF-".utf8)) {
            guard let text = AssistantDocumentText.pdf(fileData) else {
                return .failure("Error: \(path) is a PDF with no text to read (it may be scanned images).")
            }
            return page(text, path: path, byteCount: fileData.count, offset: offset, maxLines: maxLines, maxLength: maxLength, direction: direction)
        }
        if fileData.prefix(512).contains(0) {
            if AssistantDocumentText.audioExtensions.contains(ext) {
                return AssistantToolOutput("[\(path) | \(fileData.count) bytes | audio file]\nUse audio_transcribe to turn it into text on this device.")
            }
            let hex = fileData.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            return AssistantToolOutput("[\(path) | \(fileData.count) bytes | binary file]\nHex preview: \(hex)")
        }
        guard let fullText = String(data: fileData, encoding: .utf8) else { return .failure("Error: \(path) is not valid UTF-8 text") }
        return page(fullText, path: path, byteCount: fileData.count, offset: offset, maxLines: maxLines, maxLength: maxLength, direction: direction)
    }

    /// Upstream's paging and header over a file's text.
    private func page(_ fullText: String, path: String, byteCount: Int, offset: Int, maxLines: Int?, maxLength: Int, direction: String) -> AssistantToolOutput {
        let allLines = fullText.components(separatedBy: "\n")
        let totalLines = allLines.count
        let selected: ArraySlice<String>
        let displayStart: Int
        let displayEnd: Int
        if direction == "tail" {
            let sliced = allLines.suffix(maxLines ?? allLines.count)
            selected = sliced
            displayStart = allLines.count - sliced.count + 1
            displayEnd = allLines.count
        } else {
            let startIndex = min(offset - 1, allLines.count)
            let endIndex = min(startIndex + (maxLines ?? (allLines.count - startIndex)), allLines.count)
            selected = allLines[startIndex..<endIndex]
            displayStart = startIndex + 1
            displayEnd = endIndex
        }
        var content = selected.joined(separator: "\n")
        var truncated = false
        var effectiveStart = displayStart
        var effectiveEnd = displayEnd
        var nextOffset: Int?
        if content.count > maxLength {
            truncated = true
            if direction == "tail" {
                content = String(content.suffix(maxLength))
                if let newline = content.firstIndex(of: "\n"),
                   content.distance(from: content.startIndex, to: newline) < content.count - 1 {
                    content = String(content[content.index(after: newline)...])
                }
                effectiveStart = displayEnd - content.components(separatedBy: "\n").count + 1
            } else {
                content = String(content.prefix(maxLength))
                if let newline = content.lastIndex(of: "\n") { content = String(content[content.startIndex..<newline]) }
                effectiveEnd = displayStart + content.components(separatedBy: "\n").count - 1
                if effectiveEnd < totalLines { nextOffset = effectiveEnd + 1 }
            }
        }
        var header = "[\(path) | \(byteCount) bytes | \(totalLines) lines | showing lines \(effectiveStart)-\(effectiveEnd) of \(totalLines)"
        if truncated {
            header += " | truncated at \(maxLength) chars"
            header += nextOffset.map { ", next_offset=\($0)" } ?? ", retry with a smaller lines value"
        }
        return AssistantToolOutput(header + "]\n" + content)
    }

    func invalidPath(_ path: String) -> String {
        "Error: Invalid path: \(path). Paths are inside the Assistant's workspace" + (mounts().isEmpty ? "." : " or a folder under /mounts.")
    }

    func write(path: String, content: String, append: Bool, createDirs: Bool) -> AssistantToolOutput {
        if let error = readOnlyError(path) { return error }
        guard let url = resolve(path), !isFolderRoot(url) else {
            return .failure(invalidPath(path))
        }
        let data = Data(content.utf8)
        let parent = url.deletingLastPathComponent()
        do {
            if !FileManager.default.fileExists(atPath: parent.path) {
                guard createDirs || isFolderRoot(parent) else {
                    return .failure("Error writing \(path): the folder does not exist. Pass create_dirs: true to create it.")
                }
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            if append, FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            return .failure("Error writing \(path): \(error.localizedDescription)")
        }
        return AssistantToolOutput("\(append ? "Appended" : "Wrote") to \(path) (\(data.count) bytes)")
    }

    func edit(path: String, oldString: String, newString: String, replaceAll: Bool) -> AssistantToolOutput {
        if let error = readOnlyError(path) { return error }
        guard let url = resolve(path) else { return .failure(invalidPath(path)) }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .failure("Error: File does not exist: \(path). Use file_write to create new files.")
        }
        guard !oldString.isEmpty else { return .failure("Error: old_string must not be empty. Use file_write to create or overwrite files.") }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size > Self.maxEditBytes {
            return .failure("Error: \(path) is \(size) bytes; file_edit handles files up to \(Self.maxEditBytes) bytes.")
        }
        guard let data = contents(of: url, path: path), let text = String(data: data, encoding: .utf8) else {
            return .failure("Error: Could not read \(path) as UTF-8 text")
        }
        switch FileEditMatching.applyEdit(fileContent: text, oldString: oldString, newString: newString, replaceAll: replaceAll, path: path) {
        case .failure(let failure):
            return .failure(failure.message)
        case .success(let edit):
            let updated = Data(edit.updated.utf8)
            do { try updated.write(to: url, options: .atomic) } catch { return .failure("Error writing \(path): \(error.localizedDescription)") }
            let replacements = edit.replacements == 1 ? "1 replacement" : "\(edit.replacements) replacements"
            var result = "Edited \(path) (\(replacements), \(updated.count) bytes)"
            if let note = edit.fuzzyNote { result += " — \(note)" }
            return AssistantToolOutput(result)
        }
    }
}

private let workspaceNote = "Paths are inside your own workspace folder on this device (e.g. /notes/plan.md); the user can see, share and delete these files in Me › AI › Assistant › Files. Folders the user added appear under /mounts/<name> (list /mounts to see them); some are read-only, and changes there ask the user."

public struct FileReadTool: AssistantTool {
    let workspace: AssistantWorkspace
    public init(workspace: AssistantWorkspace) { self.workspace = workspace }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "file_read",
            description: "Read a file from your workspace. Returns file content with metadata. Rejects binary files. " + workspaceNote,
            parameters: [
                .init("path", .string, "Path to read (e.g. /data.csv)", required: true),
                .init("offset", .integer, "1-based line number to start reading from (default: 1). Ignored when direction is 'tail'. If a previous read was truncated, its header ends with next_offset=N — pass that as offset to continue from where it stopped."),
                .init("lines", .integer, "Maximum number of lines to return (default: all lines up to max_length)"),
                .init("direction", .string, "Read direction: 'head' (from start, default) or 'tail' (from end of file)", enumValues: ["head", "tail"]),
                .init("max_length", .integer, "Maximum character length of returned content (default: 15000)"),
            ],
            scope: .none, effect: .read
        )
    }

    /// Reading a folder the user added is asked once per conversation.
    public func readScope(_ arguments: AssistantArguments) -> AssistantScope {
        workspace.isInMount(arguments.string("path") ?? "") ? .folders : .none
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let path = arguments.string("path") else { return .failure("Error: Missing required 'path' parameter") }
        return workspace.read(path: path, offset: arguments.int("offset"), lines: arguments.int("lines"),
                              maxLength: arguments.int("max_length"), direction: arguments.string("direction"))
    }
}

public struct FileListTool: AssistantTool {
    let workspace: AssistantWorkspace
    public init(workspace: AssistantWorkspace) { self.workspace = workspace }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "file_list",
            description: "List the files and folders in a folder of your workspace (default: the top). " + workspaceNote,
            parameters: [.init("path", .string, "Folder to list (default: /)")],
            scope: .none, effect: .read
        )
    }

    /// Listing a folder the user added is asked once per conversation.
    public func readScope(_ arguments: AssistantArguments) -> AssistantScope {
        workspace.isInMount(arguments.string("path") ?? "/") ? .folders : .none
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let path = arguments.string("path") ?? "/"
        guard let entries = workspace.list(path) else { return .failure("Error: No such folder: \(path)") }
        guard !entries.isEmpty else { return AssistantToolOutput("\(path) is empty.") }
        return AssistantToolOutput(entries.map { $0.isDirectory ? "\($0.path)/" : "\($0.path) (\($0.size) bytes)" }.joined(separator: "\n"))
    }
}

public struct FileWriteTool: AssistantTool {
    let workspace: AssistantWorkspace
    let asks: @Sendable () -> Bool
    public init(workspace: AssistantWorkspace, asks: @escaping @Sendable () -> Bool = { false }) {
        self.workspace = workspace
        self.asks = asks
    }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "file_write",
            description: "Write content to a file in your workspace. Creates the file if it doesn't exist. Use append mode to add to existing files. " + workspaceNote + "\n\nIMPORTANT for large files (roughly >8KB): do NOT emit it as one call. Every byte of `content` is generated and streamed as tool arguments, so one huge call is slow and frequently dies mid-request. Write the first chunk, then extend it with further calls using append: true.",
            parameters: [
                .init("path", .string, "Path to write (e.g. /notes/plan.md)", required: true),
                .init("content", .string, "The text content to write to the file. For large content prefer several appending calls over one huge one.", required: true),
                .init("append", .boolean, "If true, append to existing file instead of overwriting (default: false)"),
                .init("create_dirs", .boolean, "If true, create parent directories if they don't exist (default: false)"),
            ],
            scope: .none, effect: .writeDaypost
        )
    }

    /// A change in a folder the user added always asks.
    public func needsConfirmation(_ arguments: AssistantArguments) async -> Bool {
        workspace.isInMount(arguments.string("path") ?? "") || asks()
    }

    public func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let path = arguments.string("path"), let content = arguments.raw["content"] as? String else { return nil }
        let mounted = workspace.isInMount(path)
        return AssistantActionPreview(verb: arguments.bool("append") == true ? (mounted ? "Add to a file in your folder" : "Add to a file")
                                                                             : (mounted ? "Save a file in your folder" : "Save a file"),
                                      fields: [.init("File", path)], body: String(content.prefix(4000)))
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let path = arguments.string("path"), let content = arguments.raw["content"] as? String else {
            return .failure("Error: Missing required 'path' and/or 'content' parameters")
        }
        return workspace.write(path: path, content: content, append: arguments.bool("append") ?? false, createDirs: arguments.bool("create_dirs") ?? false)
    }
}

public struct FileEditTool: AssistantTool {
    let workspace: AssistantWorkspace
    let asks: @Sendable () -> Bool
    public init(workspace: AssistantWorkspace, asks: @escaping @Sendable () -> Bool = { false }) {
        self.workspace = workspace
        self.asks = asks
    }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "file_edit",
            description: "Make targeted edits to an existing file in your workspace using exact string replacement. ALWAYS use file_read first to see the current file contents before editing. Prefer file_edit over file_write when modifying existing files — only the changed part needs to be specified. The old_string must match exactly one location in the file (including whitespace/indentation), unless replace_all is true.",
            parameters: [
                .init("path", .string, "Path of the file to edit (e.g. /notes/plan.md)", required: true),
                .init("old_string", .string, "The exact text to find in the file. Must match precisely including whitespace and indentation. Must be unique in the file unless replace_all is true.", required: true),
                .init("new_string", .string, "The replacement text. Use empty string to delete old_string.", required: true),
                .init("replace_all", .boolean, "If true, replace ALL occurrences of old_string (default: false)"),
            ],
            scope: .none, effect: .writeDaypost
        )
    }

    /// A change in a folder the user added always asks.
    public func needsConfirmation(_ arguments: AssistantArguments) async -> Bool {
        workspace.isInMount(arguments.string("path") ?? "") || asks()
    }

    public func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let path = arguments.string("path"), let old = arguments.raw["old_string"] as? String,
              let new = arguments.raw["new_string"] as? String else { return nil }
        return AssistantActionPreview(verb: workspace.isInMount(path) ? "Edit a file in your folder" : "Edit a file", fields: [.init("File", path)], body: "− \(old.prefix(1500))\n+ \(new.prefix(1500))")
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let path = arguments.string("path"), let old = arguments.raw["old_string"] as? String,
              let new = arguments.raw["new_string"] as? String else {
            return .failure("Error: Missing required parameters (path, old_string, new_string)")
        }
        return workspace.edit(path: path, oldString: old, newString: new, replaceAll: arguments.bool("replace_all") ?? false)
    }
}

public struct FileDeleteTool: AssistantTool {
    let workspace: AssistantWorkspace
    public init(workspace: AssistantWorkspace) { self.workspace = workspace }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "file_delete",
            description: "Delete a file or folder (with everything in it) from your workspace. The user is asked first.",
            parameters: [.init("path", .string, "Path to delete", required: true)],
            scope: .none, effect: .writeDaypost
        )
    }

    public func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let path = arguments.string("path") else { return nil }
        return AssistantActionPreview(verb: workspace.isInMount(path) ? "Delete from your folder" : "Delete from the Assistant's files",
                                      fields: [.init("Path", path)])
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let path = arguments.string("path") else { return .failure("Error: Missing required 'path' parameter") }
        do {
            try workspace.delete(path)
            return AssistantToolOutput("Deleted \(path)")
        } catch {
            return .failure("Error: Could not delete \(path)")
        }
    }
}
