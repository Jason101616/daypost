import CryptoKit
import Foundation

public enum JournalTimelineCatalogError: Error, Equatable, Sendable {
    case invalidCatalog
    case catalogTooLarge
}

/// A small, non-authoritative outline of the journal used to paint a fresh
/// device's timeline while the canonical Markdown/sidecar pairs materialize.
/// It deliberately excludes MediaRef payloads and full entry bodies.
public struct JournalTimelineCatalog: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumEntryCount = 10_000

    public var schemaVersion: Int
    public var generatedAt: Date
    public var active: [JournalTimelineCatalogEntry]
    public var trash: [JournalTimelineCatalogEntry]
    public var payloadDigest: String

    public init(
        generatedAt: Date,
        active: [JournalTimelineCatalogEntry],
        trash: [JournalTimelineCatalogEntry],
        payloadDigest: String = ""
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.generatedAt = generatedAt
        self.active = active
        self.trash = trash
        self.payloadDigest = payloadDigest
    }
}

public struct JournalTimelineCatalogEntry: Codable, Equatable, Sendable, Identifiable {
    public static let maximumPreviewCharacters = 320

    public var id: EntryID
    public var entryID: String
    public var date: Date
    public var title: String
    public var bodyPreview: String
    public var isStarred: Bool
    public var isTrashed: Bool
    public var mediaCount: Int
    public var lastEditedDevice: String
    public var updatedAt: Date
    public var revision: Revision
    public var locator: StorageLocator

    public init(_ value: VersionedEntry) {
        id = value.id
        entryID = value.entry.entryID
        date = value.entry.date
        title = value.entry.sidecar.title
        bodyPreview = Self.prefix(
            value.entry.body,
            maximumCharacters: Self.maximumPreviewCharacters
        )
        isStarred = value.entry.sidecar.isStarred
        isTrashed = value.entry.sidecar.isTrashed
        mediaCount = value.entry.sidecar.mediaRefs.count
        lastEditedDevice = value.entry.sidecar.lastEditedDevice
        updatedAt = value.entry.sidecar.updatedAt
        revision = value.revision
        locator = value.locator
    }

    /// Produces a display-only row. Callers must not use this entry as a save
    /// base; the canonical pair and its authenticated Revision still gate all
    /// mutations.
    public var placeholderEntry: JournalEntry {
        let sidecar = JournalSidecar(
            schemaVersion: revision.isVersioned ? JournalSidecar.latestSupportedSchemaVersion : 2,
            entryID: entryID,
            date: locator.dateString,
            title: title,
            isStarred: isStarred,
            pinnedMedia: [],
            hiddenMedia: [],
            mediaRefs: [],
            isTrashed: isTrashed,
            lastEditedDevice: lastEditedDevice,
            updatedAt: updatedAt,
            logicalEntryID: revision.isVersioned ? id : nil,
            revision: revision.isVersioned
                ? PersistedRevision(
                    sequence: revision.sequence,
                    writerID: revision.writerID,
                    operationID: revision.operationID,
                    observedDigest: revision.observedDigest
                )
                : .legacy,
            markdownBodyDigest: revision.isVersioned ? revision.observedDigest : nil
        )
        return JournalEntry(
            date: date,
            body: bodyPreview,
            sidecar: sidecar,
            entryID: entryID
        )
    }

    private static func prefix(_ value: String, maximumCharacters: Int) -> String {
        guard value.count > maximumCharacters else { return value }
        return String(value.prefix(maximumCharacters))
    }
}

/// Owns the derived catalog file only. Canonical entry bytes remain exclusively
/// owned by JournalRepository and always supersede catalog projections.
public struct JournalTimelineCatalogStore: Sendable {
    public static let filename = "timeline-catalog-v1.json"
    public static let maximumEncodedBytes = 32 * 1024 * 1024

    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    public var catalogURL: URL {
        rootURL.appendingPathComponent(Self.filename, isDirectory: false)
    }

    @discardableResult
    public func publish(
        snapshot: JournalSnapshot,
        generatedAt: Date = Date()
    ) throws -> JournalTimelineCatalog {
        guard snapshot.active.count + snapshot.trash.count
                <= JournalTimelineCatalog.maximumEntryCount
        else {
            throw JournalTimelineCatalogError.catalogTooLarge
        }
        var catalog = JournalTimelineCatalog(
            generatedAt: generatedAt,
            active: snapshot.active
                .map(JournalTimelineCatalogEntry.init)
                .sorted(by: Self.entrySort),
            trash: snapshot.trash
                .map(JournalTimelineCatalogEntry.init)
                .sorted(by: Self.entrySort)
        )
        catalog.payloadDigest = try Self.digest(for: catalog)
        let data = try Self.encode(catalog)
        guard data.count <= Self.maximumEncodedBytes else {
            throw JournalTimelineCatalogError.catalogTooLarge
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: rootURL.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            // This derived cache must never recreate a missing canonical root.
            throw JournalTimelineCatalogError.invalidCatalog
        }
        try data.write(to: catalogURL, options: [.atomic])
        return catalog
    }

    public func load() throws -> JournalTimelineCatalog? {
        guard FileManager.default.fileExists(atPath: catalogURL.path) else {
            return nil
        }
        let values = try catalogURL.resourceValues(forKeys: [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize,
              size >= 0,
              size <= Self.maximumEncodedBytes
        else {
            throw JournalTimelineCatalogError.invalidCatalog
        }
        let data = try Data(contentsOf: catalogURL, options: .mappedIfSafe)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let catalog: JournalTimelineCatalog
        do {
            catalog = try decoder.decode(JournalTimelineCatalog.self, from: data)
        } catch {
            throw JournalTimelineCatalogError.invalidCatalog
        }
        try Self.validate(catalog)
        return catalog
    }

    private static func validate(_ catalog: JournalTimelineCatalog) throws {
        let entries = catalog.active + catalog.trash
        let expectedDigest = try digest(for: catalog)
        guard catalog.schemaVersion == JournalTimelineCatalog.currentSchemaVersion,
              entries.count <= JournalTimelineCatalog.maximumEntryCount,
              Set(entries.map(\.id)).count == entries.count,
              catalog.active.allSatisfy({ !$0.isTrashed }),
              catalog.trash.allSatisfy(\.isTrashed),
              entries.allSatisfy({
                  $0.mediaCount >= 0
                      && $0.bodyPreview.count
                          <= JournalTimelineCatalogEntry.maximumPreviewCharacters
                      && $0.entryID == $0.locator.storageBasename
              }),
              catalog.payloadDigest == expectedDigest
        else {
            throw JournalTimelineCatalogError.invalidCatalog
        }
    }

    private static func digest(for catalog: JournalTimelineCatalog) throws -> String {
        var payload = catalog
        payload.payloadDigest = ""
        let data = try encode(payload)
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func encode(_ catalog: JournalTimelineCatalog) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(catalog)
    }

    private static func entrySort(
        _ left: JournalTimelineCatalogEntry,
        _ right: JournalTimelineCatalogEntry
    ) -> Bool {
        if left.date != right.date { return left.date > right.date }
        return left.entryID < right.entryID
    }
}

/// Serializes derived-catalog publication and naturally coalesces bursts. If a
/// newer snapshot arrives during a write, only that latest snapshot is written
/// next; stale tasks can never overwrite it afterward.
public actor JournalTimelineCatalogPublisher {
    private let store: JournalTimelineCatalogStore
    private var pendingSnapshot: JournalSnapshot?
    private var isPublishing = false

    public init(rootURL: URL) {
        store = JournalTimelineCatalogStore(rootURL: rootURL)
    }

    public func submit(_ snapshot: JournalSnapshot) {
        pendingSnapshot = snapshot
        guard !isPublishing else { return }
        isPublishing = true
        while let next = pendingSnapshot {
            pendingSnapshot = nil
            _ = try? store.publish(snapshot: next)
        }
        isPublishing = false
    }
}
