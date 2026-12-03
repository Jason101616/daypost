import CloudKit
import Foundation
import LocalJournalCore

/// Syncs ThumbHash placeholders through the private database, in a zone of
/// its own that is separate from the (still disabled) managed replica.
///
/// Records are disposable derived data: record names are `ljph1_` plus the
/// opaque `MediaPlaceholderKey` digest, the hash lives in an encrypted field,
/// and no PhotoKit identifier, journal text, date or filename is written.
/// Every failure degrades to "no placeholder"; nothing here can fail a
/// journal read or write.
public final class CloudKitMediaPlaceholderStore: MediaPlaceholderRemoteStore, @unchecked Sendable {
    public static let containerIdentifier = DaypostIdentity.iCloudContainer
    public static let zoneName = "LocalJournalMediaPlaceholdersV1"
    public static let recordType = "LJMediaPlaceholderV1"
    static let recordNamePrefix = "ljph1_"
    static let schemaVersion: Int64 = 1
    static let maximumBatch = 200

    private let lock = NSLock()
    private var cachedDatabase: CKDatabase?
    private var zoneReady = false
    private let zoneID = CKRecordZone.ID(
        zoneName: CloudKitMediaPlaceholderStore.zoneName,
        ownerName: CKCurrentUserDefaultName
    )

    public init() {}

    public func fetchPlaceholders(
        for keys: [MediaPlaceholderKey]
    ) async -> [MediaPlaceholderKey: Data] {
        guard !keys.isEmpty, let database = await availableDatabase() else { return [:] }
        var found: [MediaPlaceholderKey: Data] = [:]
        for batch in Self.batches(of: Array(Set(keys))) {
            let ids = batch.map(recordID(for:))
            guard let results = try? await database.records(
                for: ids,
                desiredKeys: ["thumbHash", "schemaVersion"]
            ) else {
                // Zone missing, offline, or throttled: report nothing found.
                continue
            }
            for key in batch {
                guard case .success(let record)? = results[recordID(for: key)],
                      record.recordType == Self.recordType,
                      let hash = record.encryptedValues["thumbHash"] as? Data,
                      !hash.isEmpty,
                      hash.count <= MediaPlaceholderCache.maximumHashBytes
                else { continue }
                found[key] = hash
            }
        }
        return found
    }

    public func savePlaceholders(
        _ placeholders: [MediaPlaceholderKey: Data]
    ) async -> Set<MediaPlaceholderKey> {
        guard !placeholders.isEmpty, let database = await availableDatabase() else { return [] }
        guard await ensureZone(in: database) else { return [] }
        var stored: Set<MediaPlaceholderKey> = []
        for batch in Self.batches(of: Array(placeholders.keys)) {
            let records = batch.compactMap { key -> CKRecord? in
                guard let hash = placeholders[key] else { return nil }
                let record = CKRecord(recordType: Self.recordType, recordID: recordID(for: key))
                record["schemaVersion"] = Self.schemaVersion as CKRecordValue
                record.encryptedValues["thumbHash"] = hash as CKRecordValue
                return record
            }
            guard let result = try? await database.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            ) else { continue }
            for key in batch {
                switch result.saveResults[recordID(for: key)] {
                case .success?:
                    stored.insert(key)
                case .failure(let error as CKError)? where error.code == .serverRecordChanged:
                    // Another device already published this photo's placeholder.
                    stored.insert(key)
                case .failure(let error as CKError)? where error.code == .zoneNotFound:
                    markZoneMissing()
                default:
                    break
                }
            }
        }
        return stored
    }

    private func recordID(for key: MediaPlaceholderKey) -> CKRecord.ID {
        CKRecord.ID(recordName: Self.recordNamePrefix + key.rawValue, zoneID: zoneID)
    }

    private func availableDatabase() async -> CKDatabase? {
        let container = CKContainer(identifier: Self.containerIdentifier)
        guard let status = try? await container.accountStatus(), status == .available else {
            return nil
        }
        return lock.withLock { () -> CKDatabase in
            if let cachedDatabase { return cachedDatabase }
            let database = container.privateCloudDatabase
            cachedDatabase = database
            return database
        }
    }

    private func ensureZone(in database: CKDatabase) async -> Bool {
        if lock.withLock({ zoneReady }) { return true }
        do {
            _ = try await database.modifyRecordZones(
                saving: [CKRecordZone(zoneID: zoneID)],
                deleting: []
            )
            lock.withLock { zoneReady = true }
            return true
        } catch {
            return false
        }
    }

    private func markZoneMissing() {
        lock.withLock { zoneReady = false }
    }

    static func batches(of keys: [MediaPlaceholderKey]) -> [[MediaPlaceholderKey]] {
        stride(from: 0, to: keys.count, by: maximumBatch).map {
            Array(keys[$0..<min($0 + maximumBatch, keys.count)])
        }
    }
}
