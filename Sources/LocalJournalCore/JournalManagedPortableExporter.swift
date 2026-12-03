import CryptoKit
import Foundation

public enum JournalManagedPortableExportOutcome: Equatable, Sendable {
    case exported(JournalManagedPortableExportReceipt)
    case externalChangeDetected
}

public struct JournalManagedPortableExportReceipt: Equatable, Codable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let namespaceID: String
    public let entryCount: Int
    public let visibleHeadCount: Int
    public let manifestDigest: String
    public let exportDigest: String
    public let exportTargetDigest: String
    public let completeHeadSetDigests: [String]
    public let observedAtMilliseconds: Int64
    public let files: [JournalManagedPortableExportFileReceipt]
}

public struct JournalManagedPortableExportFileReceipt: Equatable, Codable,
    Sendable {
    public enum Kind: String, Codable, Sendable {
        case markdown
        case entryEnvelope
    }

    public let entryIdentity: String
    public let relativeLocation: String
    public let kind: Kind
    public let byteCount: Int
    public let sha256: String
}

public struct JournalManagedPortableExportRoundTrip: Equatable, Sendable {
    public let activeEntryIDs: [String]
    public let trashEntryIDs: [String]
    public let timelineEntryIDs: [String]
    public let headSnapshotsByEntryID: [String: [JournalManagedSnapshotV1]]
    public let conflictHeadEventHashesByEntryID: [String: [String]]
}

public enum JournalManagedPortableExportError: Error, Equatable, Sendable {
    case invalidReceipt
    case invalidDestination
    case invalidManagedProjection
    case destinationOverlapsLegacyAuthorityRoot
}

/// One-way, comparison-phase managed export. It never imports destination
/// bytes and never mutates canonical events, projections, or outbox evidence.
public actor JournalManagedPortableExporter {
    private let store: JournalManagedStore
    private let destinationRootURL: URL
    private let legacyAuthorityRootURL: URL?
    private let fileManager: FileManager
    private let manifestName = "managed-export-manifest.json"

    public init(
        store: JournalManagedStore,
        destinationRootURL: URL,
        legacyAuthorityRootURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.store = store
        self.destinationRootURL = destinationRootURL.standardizedFileURL
        self.legacyAuthorityRootURL = legacyAuthorityRootURL?
            .standardizedFileURL
        self.fileManager = fileManager
    }

    public func exportPending(
        observedAtMilliseconds: Int64
    ) async throws -> JournalManagedPortableExportOutcome {
        guard observedAtMilliseconds >= 0 else {
            throw JournalManagedPortableExportError.invalidDestination
        }
        if let legacyAuthorityRootURL,
           pathsOverlap(
            destinationRootURL,
            legacyAuthorityRootURL
           ) {
            throw JournalManagedPortableExportError
                .destinationOverlapsLegacyAuthorityRoot
        }
        if try fileManager.itemExists(at: destinationRootURL) {
            guard try fileManager.isDirectory(at: destinationRootURL) else {
                throw JournalManagedPortableExportError.invalidDestination
            }
            let manifestURL = destinationRootURL.appendingPathComponent(
                manifestName,
                isDirectory: false
            )
            if fileManager.fileExists(atPath: manifestURL.path) {
                guard let prior = try? decodeReceipt(at: manifestURL),
                      try verifyFileSet(prior) else {
                    return .externalChangeDetected
                }
            } else {
                let contents = try fileManager.contentsOfDirectory(
                    at: destinationRootURL,
                    includingPropertiesForKeys: nil
                )
                guard contents.isEmpty else { return .externalChangeDetected }
            }
        }

        let namespaceID = try await store.journalNamespaceID()
        let entries = try await exportEntries()
        guard let pendingWork = try await store.nextPendingManagedExportWork()
        else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        let currentHeads = Dictionary(
            uniqueKeysWithValues: entries.map {
                ($0.entryIdentity, $0.completeHeadSetDigest)
            }
        )
        let completedItems = pendingWork.items.filter {
            currentHeads[$0.entryID] == $0.completeHeadSetDigest
        }
        guard !completedItems.isEmpty else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        let parent = destinationRootURL.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(
            ".localjournal-managed-export-\(UUID().uuidString.lowercased()).staging",
            isDirectory: true
        )
        var published = false
        defer {
            if !published { try? fileManager.removeItem(at: staging) }
        }
        try fileManager.createDirectory(
            at: staging,
            withIntermediateDirectories: false
        )

        var fileReceipts: [JournalManagedPortableExportFileReceipt] = []
        for entry in entries {
            let components = entry.journalDay.split(separator: "-")
            guard components.count == 3 else {
                throw JournalManagedPortableExportError.invalidManagedProjection
            }
            let directory = "entries/\(components[0])/\(components[1])"
            let markdownLocation = "\(directory)/\(entry.entryIdentity).md"
            let envelopeLocation = "\(directory)/\(entry.entryIdentity).json"
            let markdownURL = try safeURL(markdownLocation, under: staging)
            try fileManager.createDirectory(
                at: markdownURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let markdown = Data(
                "# \(entry.selectedTitle)\n\n\(entry.selectedBody)\n".utf8
            )
            let envelope = try canonicalData(entry)
            try markdown.write(to: markdownURL, options: .atomic)
            try envelope.write(
                to: try safeURL(envelopeLocation, under: staging),
                options: .atomic
            )
            fileReceipts.append(
                fileReceipt(
                    entryIdentity: entry.entryIdentity,
                    relativeLocation: markdownLocation,
                    kind: .markdown,
                    data: markdown
                )
            )
            fileReceipts.append(
                fileReceipt(
                    entryIdentity: entry.entryIdentity,
                    relativeLocation: envelopeLocation,
                    kind: .entryEnvelope,
                    data: envelope
                )
            )
        }
        fileReceipts.sort { $0.relativeLocation < $1.relativeLocation }
        let headSetDigests = entries.map(\.completeHeadSetDigest).sorted()
        let manifestDigest = digest(
            domain: "LocalJournal.ManagedPortableExport.Manifest.v1",
            records: fileReceipts.map(fileReceiptRecord)
        )
        let exportDigest = digest(
            domain: "LocalJournal.ManagedPortableExport.Receipt.v1",
            records: [
                namespaceID,
                String(entries.count),
                String(entries.reduce(0) { $0 + $1.heads.count }),
                manifestDigest,
                pendingWork.exportTargetDigest,
                headSetDigests.joined(separator: ","),
                String(observedAtMilliseconds),
            ]
        )
        let receipt = JournalManagedPortableExportReceipt(
            schemaVersion: JournalManagedPortableExportReceipt.currentSchemaVersion,
            namespaceID: namespaceID,
            entryCount: entries.count,
            visibleHeadCount: entries.reduce(0) { $0 + $1.heads.count },
            manifestDigest: manifestDigest,
            exportDigest: exportDigest,
            exportTargetDigest: pendingWork.exportTargetDigest,
            completeHeadSetDigests: headSetDigests,
            observedAtMilliseconds: observedAtMilliseconds,
            files: fileReceipts
        )
        try canonicalData(receipt).write(
            to: staging.appendingPathComponent(manifestName),
            options: .atomic
        )

        if try fileManager.itemExists(at: destinationRootURL) {
            _ = try fileManager.replaceItemAt(
                destinationRootURL,
                withItemAt: staging,
                backupItemName: nil,
                options: []
            )
        } else {
            try fileManager.moveItem(at: staging, to: destinationRootURL)
        }
        published = true
        guard try verifyFileSet(receipt) else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        let publishedManifestURL = destinationRootURL.appendingPathComponent(
            manifestName,
            isDirectory: false
        )
        guard fileManager.fileExists(atPath: publishedManifestURL.path),
              let publishedBytes = try? Data(contentsOf: publishedManifestURL),
              publishedBytes == (try canonicalData(receipt)),
              let publishedReceipt = try? JSONDecoder().decode(
                JournalManagedPortableExportReceipt.self,
                from: publishedBytes
              ),
              publishedReceipt == receipt else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        try await store.completeManagedExport(
            exactHeads: completedItems,
            exportTargetDigest: pendingWork.exportTargetDigest,
            exportDigest: receipt.exportDigest,
            exportedAtMilliseconds: observedAtMilliseconds
        )
        return .exported(receipt)
    }

    public func verify(
        receipt: JournalManagedPortableExportReceipt
    ) async throws -> Bool {
        guard try validateReceipt(receipt),
              receipt.namespaceID == (try await store.journalNamespaceID()) else {
            return false
        }
        let manifestURL = destinationRootURL.appendingPathComponent(manifestName)
        guard let stored = try? decodeReceipt(at: manifestURL),
              stored == receipt else { return false }
        return try verifyFileSet(receipt)
    }

    public func markdownURL(
        entryID: String,
        receipt: JournalManagedPortableExportReceipt
    ) async throws -> URL {
        guard try validateReceipt(receipt),
              let file = receipt.files.first(where: {
                  $0.entryIdentity == entryID && $0.kind == .markdown
              }) else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        return try safeURL(file.relativeLocation, under: destinationRootURL)
    }

    public func roundTrip(
        receipt: JournalManagedPortableExportReceipt
    ) async throws -> JournalManagedPortableExportRoundTrip {
        guard try await verify(receipt: receipt) else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        var envelopes: [PortableEntryEnvelope] = []
        for file in receipt.files where file.kind == .entryEnvelope {
            let data = try Data(
                contentsOf: safeURL(
                    file.relativeLocation,
                    under: destinationRootURL
                )
            )
            envelopes.append(try JSONDecoder().decode(
                PortableEntryEnvelope.self,
                from: data
            ))
        }
        envelopes.sort { $0.timelineOrdinal < $1.timelineOrdinal }
        var snapshots: [String: [JournalManagedSnapshotV1]] = [:]
        var conflicts: [String: [String]] = [:]
        for envelope in envelopes {
            snapshots[envelope.entryIdentity] = envelope.heads
                .compactMap(\.snapshot)
            if envelope.conflictState != 0 {
                conflicts[envelope.entryIdentity] = envelope.heads
                    .map(\.eventHash).sorted()
            }
        }
        return JournalManagedPortableExportRoundTrip(
            activeEntryIDs: envelopes.filter { $0.lifecycleState == 0 }
                .map(\.entryIdentity),
            trashEntryIDs: envelopes.filter { $0.lifecycleState == 1 }
                .map(\.entryIdentity),
            timelineEntryIDs: envelopes.map(\.entryIdentity),
            headSnapshotsByEntryID: snapshots,
            conflictHeadEventHashesByEntryID: conflicts
        )
    }

    private func exportEntries() async throws -> [PortableEntryEnvelope] {
        var offset = 0
        var values: [PortableEntryEnvelope] = []
        while true {
            let window = try await store.projectionWindow(
                limit: 1_000,
                offset: offset
            )
            for summary in window.summaries {
                let hashes = try await store.headEventHashes(
                    entryID: summary.entryID
                )
                var heads: [PortableHeadEnvelope] = []
                for hash in hashes {
                    guard let event = try await store.canonicalManagedEvent(
                        eventHash: hash
                    ) else {
                        throw JournalManagedPortableExportError.invalidManagedProjection
                    }
                    let snapshot: JournalManagedSnapshotV1?
                    if case .snapshot(let value) = event.payload {
                        snapshot = value
                    } else {
                        snapshot = nil
                    }
                    heads.append(
                        PortableHeadEnvelope(eventHash: hash, snapshot: snapshot)
                    )
                }
                guard !heads.isEmpty else {
                    throw JournalManagedPortableExportError.invalidManagedProjection
                }
                let selected = heads.first {
                    $0.eventHash == summary.selectedEventHash
                }?.snapshot ?? heads.compactMap(\.snapshot).max {
                    $0.updatedAtMilliseconds < $1.updatedAtMilliseconds
                }
                let journalDay = selected?.journalDay ?? "1970-01-01"
                values.append(
                    PortableEntryEnvelope(
                        schemaVersion: 1,
                        entryIdentity: summary.entryID,
                        journalDay: journalDay,
                        lifecycleState: summary.lifecycleState,
                        conflictState: summary.conflictState,
                        completeHeadSetDigest: summary.completeHeadSetDigest,
                        timelineOrdinal: values.count,
                        selectedTitle: selected?.title ?? "",
                        selectedBody: selected?.body ?? "",
                        heads: heads.sorted { $0.eventHash < $1.eventHash }
                    )
                )
            }
            offset += window.summaries.count
            if offset >= window.totalMatchingCount || window.summaries.isEmpty {
                break
            }
        }
        return values
    }

    private func validateReceipt(
        _ receipt: JournalManagedPortableExportReceipt
    ) throws -> Bool {
        guard receipt.schemaVersion
                == JournalManagedPortableExportReceipt.currentSchemaVersion,
              receipt.entryCount >= 0,
              receipt.visibleHeadCount >= 0,
              isDigest(receipt.namespaceID),
              isDigest(receipt.manifestDigest),
              isDigest(receipt.exportDigest),
              isDigest(receipt.exportTargetDigest),
              receipt.completeHeadSetDigests.allSatisfy(isDigest),
              receipt.files.allSatisfy({
                  $0.byteCount >= 0 && isDigest($0.sha256)
                      && safeRelativeLocation($0.relativeLocation)
              }) else { return false }
        let manifest = digest(
            domain: "LocalJournal.ManagedPortableExport.Manifest.v1",
            records: receipt.files.sorted {
                $0.relativeLocation < $1.relativeLocation
            }.map(fileReceiptRecord)
        )
        let export = digest(
            domain: "LocalJournal.ManagedPortableExport.Receipt.v1",
            records: [
                receipt.namespaceID,
                String(receipt.entryCount),
                String(receipt.visibleHeadCount),
                receipt.manifestDigest,
                receipt.exportTargetDigest,
                receipt.completeHeadSetDigests.joined(separator: ","),
                String(receipt.observedAtMilliseconds),
            ]
        )
        return manifest == receipt.manifestDigest
            && export == receipt.exportDigest
    }

    private func pathsOverlap(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = lhs.standardizedFileURL.resolvingSymlinksInPath().path
        let right = rhs.standardizedFileURL.resolvingSymlinksInPath().path
        if left == right { return true }
        let leftPrefix = left.hasSuffix("/") ? left : left + "/"
        let rightPrefix = right.hasSuffix("/") ? right : right + "/"
        return left.hasPrefix(rightPrefix) || right.hasPrefix(leftPrefix)
    }

    private func verifyFileSet(
        _ receipt: JournalManagedPortableExportReceipt
    ) throws -> Bool {
        guard try validateReceipt(receipt) else { return false }
        for file in receipt.files {
            let url = try safeURL(file.relativeLocation, under: destinationRootURL)
            guard fileManager.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  data.count == file.byteCount,
                  sha256(data) == file.sha256 else { return false }
        }
        return true
    }

    private func decodeReceipt(
        at url: URL
    ) throws -> JournalManagedPortableExportReceipt {
        try JSONDecoder().decode(
            JournalManagedPortableExportReceipt.self,
            from: Data(contentsOf: url)
        )
    }

    private func fileReceipt(
        entryIdentity: String,
        relativeLocation: String,
        kind: JournalManagedPortableExportFileReceipt.Kind,
        data: Data
    ) -> JournalManagedPortableExportFileReceipt {
        JournalManagedPortableExportFileReceipt(
            entryIdentity: entryIdentity,
            relativeLocation: relativeLocation,
            kind: kind,
            byteCount: data.count,
            sha256: sha256(data)
        )
    }

    private func fileReceiptRecord(
        _ file: JournalManagedPortableExportFileReceipt
    ) -> String {
        [
            file.entryIdentity,
            file.relativeLocation,
            file.kind.rawValue,
            String(file.byteCount),
            file.sha256,
        ].joined(separator: "|")
    }

    private func safeURL(_ relative: String, under root: URL) throws -> URL {
        guard safeRelativeLocation(relative) else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        let candidate = root.appendingPathComponent(relative).standardizedFileURL
        let rootPath = root.standardizedFileURL.path + "/"
        guard candidate.path.hasPrefix(rootPath) else {
            throw JournalManagedPortableExportError.invalidReceipt
        }
        return candidate
    }

    private func safeRelativeLocation(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("/") else { return false }
        return !value.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private func canonicalData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func digest(domain: String, records: [String]) -> String {
        var data = Data(domain.utf8)
        data.append(0)
        for record in records {
            var count = UInt64(record.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(Data(record.utf8))
        }
        return sha256(data)
    }

    private func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

private struct PortableEntryEnvelope: Equatable, Codable {
    let schemaVersion: Int
    let entryIdentity: String
    let journalDay: String
    let lifecycleState: Int
    let conflictState: Int
    let completeHeadSetDigest: String
    let timelineOrdinal: Int
    let selectedTitle: String
    let selectedBody: String
    let heads: [PortableHeadEnvelope]
}

private struct PortableHeadEnvelope: Equatable, Codable {
    let eventHash: String
    let snapshot: JournalManagedSnapshotV1?
}

private extension FileManager {
    func itemExists(at url: URL) throws -> Bool {
        var isDirectory: ObjCBool = false
        return fileExists(atPath: url.path, isDirectory: &isDirectory)
    }

    func isDirectory(at url: URL) throws -> Bool {
        var isDirectory: ObjCBool = false
        guard fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }
}
