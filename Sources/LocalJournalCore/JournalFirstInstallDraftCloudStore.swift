import Foundation

/// Non-canonical iCloud staging for drafts created before production writer
/// activation finishes. Each app installation owns one publisher file, so it
/// never overwrites another device's pending work. The canonical journal still
/// changes only through JournalRepositoryMutationService.
public final class JournalFirstInstallDraftCloudStore: @unchecked Sendable {
    private struct Payload: Codable {
        static let currentSchemaVersion = 1

        var schemaVersion: Int
        var publisherIdentityDigest: String
        var iCloudIdentityFingerprint: String
        var records: [JournalFirstInstallDraftRecord]
        var removalFloorsByEntryID: [String: UInt64]
    }

    private static let maximumPublisherFiles = 128
    private static let maximumRecordsPerPublisher =
        JournalFirstInstallDraftStore.maximumRecordCount
    private static let maximumRecordsAcrossPublishers = 1_024
    private static let maximumEncodedBytes = 36 * 1024 * 1024

    public let rootURL: URL
    public let publisherIdentityDigest: String
    private let fileManager: FileManager
    private let uploadStateReader: @Sendable (URL) -> JournalICloudUploadScanner.FileUploadState?
    private let lock = NSLock()

    public init(
        rootURL: URL,
        publisherIdentityDigest: String,
        fileManager: FileManager = .default,
        uploadStateReader: @escaping @Sendable (URL) -> JournalICloudUploadScanner.FileUploadState? = {
            JournalICloudUploadScanner.fileUploadState(of: $0)
        }
    ) throws {
        guard Self.isLowercaseDigest(publisherIdentityDigest) else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        self.rootURL = rootURL.standardizedFileURL
        self.publisherIdentityDigest = publisherIdentityDigest
        self.fileManager = fileManager
        self.uploadStateReader = uploadStateReader
    }

    /// Whether iCloud reports this install's publisher file, as last written,
    /// uploaded. Writing the file only puts a copy in the local ubiquity
    /// container; until it uploads, deleting the app or losing the phone loses
    /// it with the app-local draft. Missing, non-ubiquitous, failed or
    /// unreadable states are never "uploaded".
    public func isPublisherUploaded() -> Bool {
        lock.withLock {
            guard fileManager.fileExists(atPath: publisherURL.path),
                  let state = uploadStateReader(publisherURL)
            else { return false }
            return state.isUbiquitous
                && state.isUploaded
                && state.uploadError == nil
        }
    }

    public var namespaceURL: URL {
        rootURL
            .appendingPathComponent(".localjournal", isDirectory: true)
            .appendingPathComponent("offline-drafts", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
    }

    public var publishersURL: URL {
        namespaceURL.appendingPathComponent("publishers", isDirectory: true)
    }

    public var publisherURL: URL {
        publishersURL.appendingPathComponent(
            "\(publisherIdentityDigest).json",
            isDirectory: false
        )
    }

    /// Starts only the staging namespace and its small publisher payloads.
    /// Missing placeholders are retried by metadata notifications; this method
    /// never requests canonical entry pairs or media.
    public func requestDownloads(limit: Int = 64) {
        func request(_ url: URL) {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
        }
        request(rootURL)
        request(namespaceURL)
        request(publishersURL)
        request(publisherURL)
        guard limit > 0,
              let files = try? fileManager.contentsOfDirectory(
                at: publishersURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else { return }
        for url in files.prefix(limit) where Self.isPublisherURL(url) {
            request(url)
        }
    }

    /// Merges every materialized publisher, then applies cross-install removal
    /// floors so a promoted or explicitly deleted draft cannot resurrect after
    /// a later reinstall.
    public func loadAvailableRecords(
        iCloudIdentityFingerprint: String
    ) throws -> [JournalFirstInstallDraftRecord] {
        guard Self.isLowercaseDigest(iCloudIdentityFingerprint) else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        return try lock.withLock {
            let payloads = try loadAvailablePayloads(
                iCloudIdentityFingerprint: iCloudIdentityFingerprint
            )
            var removalFloors: [String: UInt64] = [:]
            for payload in payloads {
                for (entryID, generation) in payload.removalFloorsByEntryID {
                    removalFloors[entryID] = max(
                        removalFloors[entryID] ?? 0,
                        generation
                    )
                }
            }

            var newestByEntryID: [EntryID: JournalFirstInstallDraftRecord] = [:]
            for record in payloads.flatMap(\.records) {
                guard record.iCloudIdentityFingerprint
                        == iCloudIdentityFingerprint,
                      record.generation
                        > (removalFloors[record.entryID.description] ?? 0)
                else { continue }
                if let current = newestByEntryID[record.entryID] {
                    if current.generation > record.generation
                        || (current.generation == record.generation
                            && current.updatedAt >= record.updatedAt) {
                        continue
                    }
                }
                newestByEntryID[record.entryID] = record
                guard newestByEntryID.count
                        <= Self.maximumRecordsAcrossPublishers else {
                    throw JournalFirstInstallDraftError.capacityExceeded
                }
            }
            return newestByEntryID.values.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.entryID.description < rhs.entryID.description
            }
        }
    }

    public func publish(
        records: [JournalFirstInstallDraftRecord],
        iCloudIdentityFingerprint: String
    ) throws {
        guard Self.isLowercaseDigest(iCloudIdentityFingerprint),
              records.count <= Self.maximumRecordsPerPublisher else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        try records.forEach(JournalFirstInstallDraftStore.validate)
        guard records.allSatisfy({
            $0.iCloudIdentityFingerprint == iCloudIdentityFingerprint
        }) else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        try lock.withLock {
            let previous = try loadPublisherPayloadIfAvailable(
                iCloudIdentityFingerprint: iCloudIdentityFingerprint
            )
            let payload = Payload(
                schemaVersion: Payload.currentSchemaVersion,
                publisherIdentityDigest: publisherIdentityDigest,
                iCloudIdentityFingerprint: iCloudIdentityFingerprint,
                records: records.sorted {
                    $0.entryID.description < $1.entryID.description
                },
                removalFloorsByEntryID: previous?.removalFloorsByEntryID ?? [:]
            )
            try write(payload)
        }
    }

    public func recordRemoval(
        entryID: EntryID,
        throughGeneration: UInt64,
        iCloudIdentityFingerprint: String
    ) throws {
        guard throughGeneration > 0,
              Self.isLowercaseDigest(iCloudIdentityFingerprint) else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        try lock.withLock {
            var payload = try loadPublisherPayloadIfAvailable(
                iCloudIdentityFingerprint: iCloudIdentityFingerprint
            ) ?? Payload(
                schemaVersion: Payload.currentSchemaVersion,
                publisherIdentityDigest: publisherIdentityDigest,
                iCloudIdentityFingerprint: iCloudIdentityFingerprint,
                records: [],
                removalFloorsByEntryID: [:]
            )
            let key = entryID.description
            payload.removalFloorsByEntryID[key] = max(
                payload.removalFloorsByEntryID[key] ?? 0,
                throughGeneration
            )
            payload.records.removeAll {
                $0.entryID == entryID && $0.generation <= throughGeneration
            }
            try write(payload)
        }
    }

    private func loadAvailablePayloads(
        iCloudIdentityFingerprint: String
    ) throws -> [Payload] {
        guard fileManager.fileExists(atPath: publishersURL.path) else {
            return []
        }
        let directoryValues = try publishersURL.resourceValues(forKeys: [
            .isDirectoryKey,
            .isSymbolicLinkKey,
        ])
        guard directoryValues.isDirectory == true,
              directoryValues.isSymbolicLink != true else {
            throw JournalFirstInstallDraftError.unsafeStorage
        }
        let urls = try fileManager.contentsOfDirectory(
            at: publishersURL,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
            ],
            options: [.skipsHiddenFiles]
        ).filter(Self.isPublisherURL).sorted { $0.path < $1.path }
        guard urls.count <= Self.maximumPublisherFiles else {
            throw JournalFirstInstallDraftError.capacityExceeded
        }
        return urls.compactMap { url in
            guard let payload = try? decodePayload(at: url),
                  payload.iCloudIdentityFingerprint
                    == iCloudIdentityFingerprint else { return nil }
            return payload
        }
    }

    private func loadPublisherPayloadIfAvailable(
        iCloudIdentityFingerprint: String
    ) throws -> Payload? {
        guard fileManager.fileExists(atPath: publisherURL.path) else {
            return nil
        }
        let payload = try decodePayload(at: publisherURL)
        guard payload.iCloudIdentityFingerprint == iCloudIdentityFingerprint
        else {
            throw JournalFirstInstallDraftError.invalidRecord
        }
        return payload
    }

    private func decodePayload(at url: URL) throws -> Payload {
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize,
              size >= 0,
              size <= Self.maximumEncodedBytes else {
            throw JournalFirstInstallDraftError.unsafeStorage
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.schemaVersion == Payload.currentSchemaVersion,
              payload.publisherIdentityDigest
                == url.deletingPathExtension().lastPathComponent,
              Self.isLowercaseDigest(payload.publisherIdentityDigest),
              Self.isLowercaseDigest(payload.iCloudIdentityFingerprint),
              payload.records.count <= Self.maximumRecordsPerPublisher,
              Set(payload.records.map(\.entryID)).count
                == payload.records.count,
              payload.removalFloorsByEntryID.values.allSatisfy({ $0 > 0 })
        else {
            throw JournalFirstInstallDraftError.corruptStorage
        }
        try payload.records.forEach(JournalFirstInstallDraftStore.validate)
        return payload
    }

    private func write(_ payload: Payload) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        guard data.count <= Self.maximumEncodedBytes else {
            throw JournalFirstInstallDraftError.capacityExceeded
        }
        do {
            try fileManager.createDirectory(
                at: publishersURL,
                withIntermediateDirectories: true
            )
            let values = try publishersURL.resourceValues(forKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
            ])
            guard values.isDirectory == true,
                  values.isSymbolicLink != true else {
                throw JournalFirstInstallDraftError.unsafeStorage
            }
            if fileManager.fileExists(atPath: publisherURL.path) {
                let existing = try publisherURL.resourceValues(forKeys: [
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                ])
                guard existing.isRegularFile == true,
                      existing.isSymbolicLink != true else {
                    throw JournalFirstInstallDraftError.unsafeStorage
                }
                // Every reconciliation pass republishes. Replacing identical
                // bytes still uploads a new version (resetting its uploaded
                // state, so the copy could never be observed as safely in
                // iCloud), wakes every peer's metadata query (which starts
                // another pass) and can fail a recovery backup capturing the
                // root with `sourceChanged`.
                if (try? Data(contentsOf: publisherURL)) == data {
                    return
                }
            }
            try data.write(to: publisherURL, options: [.atomic])
        } catch let error as JournalFirstInstallDraftError {
            throw error
        } catch {
            throw JournalFirstInstallDraftError.ioFailure
        }
    }

    private static func isPublisherURL(_ url: URL) -> Bool {
        url.pathExtension == "json"
            && isLowercaseDigest(url.deletingPathExtension().lastPathComponent)
    }

    private static func isLowercaseDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}
