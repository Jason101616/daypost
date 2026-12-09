// Backup and restore of the Assistant's data, after OpenMinis's
// Agent/Backup (GPL-3.0, commit 1a71df0): upstream's ZIP writer and
// extractor, its passphrase encryption (PBKDF2-SHA256 600k, HKDF subkeys,
// AES-GCM in 4 MiB segments bound to the member's path) and its manifest,
// which stays readable so the restore screen can show what a package holds
// before asking for the passphrase. Restore follows upstream's Merge mode:
// nothing local is deleted, identical files are skipped, a file changed here
// after the backup was made is kept, and the stores' lists (scheduled tasks,
// skills, sub agents, folders, thinking rules, MCP servers) are joined by id
// with the item here winning, as upstream's union-by-id mergers.
//
// Daypost keeps each kind of Assistant data in its own folder, so a category
// is a set of folders and a package member is a file of one of them. Sign-ins
// and API keys are not in the package: they live in iCloud Keychain, and a
// device without them shows "Needs sign-in".
import CryptoKit
import Foundation

public enum AssistantBackup {
    public enum Category: String, CaseIterable, Codable, Sendable, Identifiable {
        case chats
        case sharedFiles = "shared_files"
        case skills
        case memory
        case mcpServers = "mcp_servers"
        case subAgents = "sub_agents"
        case scheduled
        case thinkingRules = "thinking_rules"

        public var id: String { rawValue }

        /// The folders under Application Support this category is made of.
        public var folders: [String] {
            switch self {
            case .chats: return ["Assistant", "Assistant-Folders"]
            case .sharedFiles: return ["Assistant-Workspace"]
            case .skills: return ["Assistant-Skills"]
            case .memory: return ["Assistant-Memory"]
            case .mcpServers: return ["Assistant-MCP"]
            case .subAgents: return ["Assistant-SubAgents"]
            case .scheduled: return ["Assistant-Scheduled"]
            case .thinkingRules: return ["Assistant-Thinking"]
            }
        }

        public var title: String {
            switch self {
            case .chats: return "Chats"
            case .sharedFiles: return "Assistant Files"
            case .skills: return "Skills"
            case .memory: return "Memory & Soul"
            case .mcpServers: return "MCP Servers"
            case .subAgents: return "Sub Agents"
            case .scheduled: return "Scheduled Tasks"
            case .thinkingRules: return "Thinking Rules"
            }
        }
    }

    public enum Failure: LocalizedError, Equatable {
        case notABackup
        case newerFormat(String)
        case needsPassphrase
        case wrongPassphrase
        case damaged(String)
        case nothingSelected

        public var errorDescription: String? {
            switch self {
            case .notABackup: return "This file is not a Daypost Assistant backup."
            case .newerFormat(let f): return "This backup was made by a newer version of Daypost (\(f)). Update Daypost to restore it."
            case .needsPassphrase: return "This backup is encrypted. Enter its passphrase."
            case .wrongPassphrase: return "Incorrect passphrase."
            case .damaged(let p): return "The backup is damaged: \(p)"
            case .nothingSelected: return "Choose at least one kind of data."
            }
        }
    }

    /// What a package holds, read without the passphrase.
    public struct Summary: Sendable, Equatable {
        public var createdAt: Date
        public var deviceName: String
        public var appVersion: String
        public var encrypted: Bool
        /// Category → (files, bytes).
        public var categories: [Category: Count]
    }

    public struct Count: Sendable, Equatable {
        public var files: Int
        public var bytes: Int64
    }

    public struct Report: Sendable, Equatable {
        public var imported = 0
        public var updated = 0
        public var skipped = 0
        public var categories: [Category] = []
        /// Chats added or replaced, for the chat list and iCloud sync.
        public var chats: [UUID] = []

        public var summary: String {
            var parts = ["\(imported) added", "\(updated) updated"]
            if skipped > 0 { parts.append("\(skipped) unchanged or newer here") }
            return parts.joined(separator: ", ")
        }
    }

    /// One line of `files.index.json`: a member and the file it came from.
    struct Entry: Codable, Equatable {
        var category: String
        var path: String
        var size: Int64
        var sha256: String
        var modified: Date
    }

    static let indexName = "files.index.json"
    static let manifestName = "manifest.json"
    static let manifestMACName = "manifest.mac"

    // MARK: - Counting

    /// Files and bytes each category would put in a backup now.
    public static func counts(root: URL) -> [Category: Count] {
        var out: [Category: Count] = [:]
        for category in Category.allCases {
            let files = self.files(of: category, root: root)
            out[category] = Count(files: files.count, bytes: files.reduce(0) { $0 + $1.size })
        }
        return out
    }

    private struct Source {
        var url: URL
        var path: String
        var size: Int64
        var modified: Date
    }

    private static func files(of category: Category, root: URL) -> [Source] {
        let fm = FileManager.default
        var out: [Source] = []
        for folder in category.folders {
            let base = root.appendingPathComponent(folder, isDirectory: true)
            guard let walker = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]) else { continue }
            let prefix = base.standardizedFileURL.resolvingSymlinksInPath().path + "/"
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let full = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard full.hasPrefix(prefix) else { continue }
                let relative = String(full.dropFirst(prefix.count))
                guard url.lastPathComponent != ".DS_Store" else { continue }
                out.append(Source(url: url, path: folder + "/" + relative,
                                  size: Int64(values.fileSize ?? 0),
                                  modified: values.contentModificationDate ?? Date(timeIntervalSince1970: 0)))
            }
        }
        return out.sorted { $0.path < $1.path }
    }

    // MARK: - Export

    /// Writes a package of the chosen categories to `destination`. With a
    /// passphrase every member but the manifest is encrypted.
    @discardableResult
    public static func export(root: URL, categories: Set<Category>, passphrase: String?,
                              to destination: URL, deviceName: String, appVersion: String,
                              build: String, now: Date = Date()) throws -> Summary {
        guard !categories.isEmpty else { throw Failure.nothingSelected }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("assistant-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        var encryption: BackupManifest.Encryption?
        var keys: BackupCrypto.Keys?
        if let passphrase {
            let kdf = BackupCrypto.currentKDF(salt: BackupCrypto.makeSalt())
            let derived = try BackupCrypto.deriveKeys(passphrase: passphrase, kdf: kdf)
            keys = derived
            encryption = BackupManifest.Encryption(scheme: BackupCrypto.scheme, kdf: kdf, verifier: derived.verifier)
        }

        let writer = try BackupZipWriter(url: destination)
        var integrity: [String: String] = [:]
        var stats: [String: BackupManifest.CategoryStat] = [:]
        var entries: [Entry] = []
        var counts: [Category: Count] = [:]

        func add(_ source: URL, as name: String) throws {
            var stored = source
            var member = name
            if let keys {
                member = name + ".enc"
                stored = staging.appendingPathComponent(UUID().uuidString)
                try BackupCrypto.encryptFile(at: source, to: stored, key: keys.dataKey, path: member)
            }
            integrity[member] = try sha256(of: stored)
            _ = try writer.addFile(at: stored, name: member)
            if stored != source { try? fm.removeItem(at: stored) }
        }

        for category in Category.allCases where categories.contains(category) {
            let sources = files(of: category, root: root)
            for source in sources {
                let hash = try sha256(of: source.url)
                entries.append(Entry(category: category.rawValue, path: source.path, size: source.size,
                                     sha256: hash, modified: source.modified))
                try add(source.url, as: "data/" + source.path)
            }
            let bytes = sources.reduce(Int64(0)) { $0 + $1.size }
            counts[category] = Count(files: sources.count, bytes: bytes)
            stats[category.rawValue] = BackupManifest.CategoryStat(entries: sources.count, bytes: bytes, encrypted: keys != nil)
        }

        let index = staging.appendingPathComponent(indexName)
        try encoder().encode(entries).write(to: index)
        try add(index, as: indexName)

        var manifest = BackupManifest(
            createdAt: now, app: .init(platform: "ios", version: appVersion, build: build),
            deviceName: deviceName, backupId: UUID().uuidString, categories: stats,
            limits: .unlimited, encryption: encryption, integrity: integrity, manifestMac: nil,
            snapshotAt: now)
        if let keys { manifest.manifestMac = try BackupCrypto.manifestMAC(manifest, key: keys.macKey) }
        let manifestData = try encoder().encode(manifest)
        _ = try writer.addData(manifestData, name: manifestName)
        if let keys {
            let mac = BackupCrypto.manifestMAC(rawBytes: manifestData, key: keys.macKey)
            _ = try writer.addData(Data(mac.utf8), name: manifestMACName)
        }
        try writer.close()
        return Summary(createdAt: now, deviceName: deviceName, appVersion: appVersion,
                       encrypted: keys != nil, categories: counts)
    }

    // MARK: - Reading

    public static func summary(of package: URL) throws -> Summary {
        let manifest = try readManifest(package).manifest
        return summary(manifest)
    }

    private static func summary(_ manifest: BackupManifest) -> Summary {
        var counts: [Category: Count] = [:]
        for (key, stat) in manifest.categories {
            if let category = Category(rawValue: key) {
                counts[category] = Count(files: stat.entries, bytes: stat.bytes)
            }
        }
        return Summary(createdAt: manifest.createdAt, deviceName: manifest.deviceName,
                       appVersion: manifest.app.version, encrypted: manifest.encryption != nil,
                       categories: counts)
    }

    private static func readManifest(_ package: URL) throws -> (manifest: BackupManifest, raw: Data) {
        let names: [String]
        do { names = try BackupPackageReader.listEntries(at: package) } catch { throw Failure.notABackup }
        guard names.contains(manifestName),
              let raw = try? BackupPackageReader.readEntry(at: package, named: manifestName),
              let manifest = try? decoder().decode(BackupManifest.self, from: raw) else {
            throw Failure.notABackup
        }
        guard manifest.format.hasPrefix("daypostbak/") else { throw Failure.notABackup }
        guard manifest.format == BackupFormat.current else { throw Failure.newerFormat(manifest.format) }
        return (manifest, raw)
    }

    // MARK: - Restore

    /// Merges the chosen categories of `package` into `root`. Nothing local is
    /// deleted; a file that is the same is skipped, and so is one changed here
    /// after the backup was made.
    public static func restore(from package: URL, into root: URL, categories: Set<Category>?,
                               passphrase: String?) throws -> Report {
        let (manifest, raw) = try readManifest(package)
        let fm = FileManager.default

        var keys: BackupCrypto.Keys?
        if let encryption = manifest.encryption {
            guard encryption.scheme == BackupCrypto.scheme else { throw Failure.damaged("unknown encryption \(encryption.scheme)") }
            guard let passphrase, !passphrase.isEmpty else { throw Failure.needsPassphrase }
            let derived = try BackupCrypto.deriveKeys(passphrase: passphrase, kdf: encryption.kdf)
            guard BackupCrypto.verifierMatches(encryption.verifier, keys: derived) else { throw Failure.wrongPassphrase }
            guard let macData = try? BackupPackageReader.readEntry(at: package, named: manifestMACName),
                  let mac = String(data: macData, encoding: .utf8) else { throw Failure.damaged(manifestMACName) }
            do { try BackupCrypto.verifyManifestMAC(rawBytes: raw, expected: mac, key: derived.macKey) }
            catch { throw Failure.damaged(manifestName) }
            keys = derived
        }

        let staging = fm.temporaryDirectory.appendingPathComponent("assistant-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do { try BackupZipExtractor.extract(package, to: staging) } catch { throw Failure.damaged(error.localizedDescription) }

        // Every member is checked before anything is written.
        for (member, expected) in manifest.integrity {
            let url = staging.appendingPathComponent(member)
            guard fm.fileExists(atPath: url.path), (try? sha256(of: url)) == expected else {
                throw Failure.damaged(member)
            }
        }

        func plain(_ name: String) throws -> URL {
            guard let keys else { return staging.appendingPathComponent(name) }
            let member = name + ".enc"
            let out = staging.appendingPathComponent("plain-\(UUID().uuidString)")
            do { try BackupCrypto.decryptFile(at: staging.appendingPathComponent(member), to: out, key: keys.dataKey, path: member) }
            catch { throw Failure.damaged(member) }
            return out
        }

        let entries: [Entry]
        do { entries = try decoder().decode([Entry].self, from: Data(contentsOf: plain(indexName))) }
        catch let failure as Failure { throw failure }
        catch { throw Failure.damaged(indexName) }

        let wanted = categories ?? Set(Category.allCases)
        var report = Report()
        var touched: Set<Category> = []
        for entry in entries {
            guard let category = Category(rawValue: entry.category), wanted.contains(category) else { continue }
            guard let target = safeTarget(entry.path, category: category, root: root) else {
                throw Failure.damaged(entry.path)
            }
            let source = try plain("data/" + entry.path)
            guard (try? sha256(of: source)) == entry.sha256 else { throw Failure.damaged(entry.path) }
            touched.insert(category)
            if fm.fileExists(atPath: target.path) {
                if (try? sha256(of: target)) == entry.sha256 { report.skipped += 1; continue }
                if isList(entry.path) {
                    switch try mergeList(target: target, backup: source) {
                    case true: report.updated += 1
                    case false: report.skipped += 1
                    }
                    continue
                }
                let local = (try? target.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let local, local > entry.modified { report.skipped += 1; continue }
                try fm.removeItem(at: target)
                report.updated += 1
            } else {
                report.imported += 1
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: target)
            try? fm.setAttributes([.modificationDate: entry.modified], ofItemAtPath: target.path)
            if category == .chats, entry.path.hasPrefix("Assistant/"), target.pathExtension == "json",
               let id = UUID(uuidString: target.deletingPathExtension().lastPathComponent) {
                report.chats.append(id)
            }
        }
        report.categories = Category.allCases.filter { touched.contains($0) }
        return report
    }

    /// The file a member restores to, or nil if its path leaves its folder.
    static func safeTarget(_ path: String, category: Category, root: URL) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, category.folders.contains(parts[0]),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        let base = root.appendingPathComponent(parts[0], isDirectory: true).standardizedFileURL
        let target = parts.dropFirst().reduce(base) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard target.path.hasPrefix(base.path + "/") else { return nil }
        return target
    }

    /// Tells iCloud chat sync about the chats a restore wrote.
    public static func announce(_ report: Report) {
        for id in report.chats { AssistantStoreObserver.notify(.saved(id)) }
    }

    // MARK: - Lists

    /// The stores' own list files, joined by id rather than replaced.
    static let listFiles: Set<String> = ["jobs.json", "agents.json", "skills.json", "folders.json",
                                         "thinking-rules.json", "servers.json", "deleted.json", "tools.json"]

    static func isList(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count == 2 && parts[0] != "Assistant" && listFiles.contains(parts[1])
    }

    /// Joins the backup's list into the one here; true when something was added.
    static func mergeList(target: URL, backup: URL) throws -> Bool {
        guard let local = try? JSONSerialization.jsonObject(with: Data(contentsOf: target), options: [.fragmentsAllowed]),
              let theirs = try? JSONSerialization.jsonObject(with: Data(contentsOf: backup), options: [.fragmentsAllowed]) else {
            return false
        }
        let merged = join(local, theirs)
        let before = try JSONSerialization.data(withJSONObject: local, options: [.sortedKeys, .fragmentsAllowed])
        let after = try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys, .fragmentsAllowed])
        guard before != after else { return false }
        try after.write(to: target, options: .atomic)
        return true
    }

    /// Union by id (arrays of objects with an "id") or by key (objects); what
    /// is here wins, as upstream's mergers.
    static func join(_ local: Any, _ theirs: Any) -> Any {
        if let mine = local as? [Any], let other = theirs as? [Any] {
            let ids = mine.compactMap { ($0 as? [String: Any])?["id"].map { "\($0)" } }
            guard ids.count == mine.count,
                  other.allSatisfy({ ($0 as? [String: Any])?["id"] != nil }) else { return local }
            let known = Set(ids)
            return mine + other.filter { !known.contains("\(($0 as! [String: Any])["id"]!)") }
        }
        if var mine = local as? [String: Any], let other = theirs as? [String: Any] {
            for (key, value) in other {
                if let existing = mine[key] { mine[key] = join(existing, value) } else { mine[key] = value }
            }
            return mine
        }
        return local
    }

    // MARK: - Helpers

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// A name for a new package: `Daypost Assistant 2026-12-08.daypostbak`.
    public static func fileName(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmm"
        return "Daypost Assistant \(f.string(from: now)).\(BackupFormat.fileExtension)"
    }
}
