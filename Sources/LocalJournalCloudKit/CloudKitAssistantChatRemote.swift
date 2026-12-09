// Assistant chat sync over the private CloudKit database, adapted from
// OpenMinis's Agent/Sync/CloudSyncEngine.swift (https://github.com/OpenMinis/OpenMinis,
// GPL-3.0): one CKSyncEngine with its state saved between launches, server
// record system fields kept so saves reuse the server's change tag, and a
// `serverRecordChanged` answered by merging the server copy and sending the
// result again. Daypost differs from upstream in three ways: one zone in
// Daypost's own container instead of a zone per device, one record per
// conversation (the merge rules live in `AssistantChatSync`), and the
// conversation in an encrypted field (or, when large, an asset, which CloudKit
// also encrypts in the private database).
import CloudKit
import Foundation
import LocalJournalCore

public final class CloudKitAssistantChatRemote: AssistantChatRemote, CKSyncEngineDelegate, @unchecked Sendable {
    public static let containerIdentifier = DaypostIdentity.iCloudContainer
    public static let zoneName = "LocalJournalAssistantChatsV1"
    public static let recordType = "LJAssistantConversationV1"
    static let recordNamePrefix = "ljac1_"
    /// The settings record (the MCP server list without secrets): the same
    /// record type and fields as a conversation, so no schema change; older
    /// builds skip it, since it has no conversation prefix.
    static let settingsRecordName = "ljas1_mcp-servers"
    static let schemaVersion: Int64 = 1
    /// Larger conversations (photos) go in an asset; a record holds at most 1 MB.
    static let inlineLimit = 700_000

    private let lock = NSLock()
    private let folder: URL
    private var engine: CKSyncEngine?
    private weak var sync: AssistantChatSync?
    private var systemFields: [String: Data]
    private let zoneID = CKRecordZone.ID(zoneName: CloudKitAssistantChatRemote.zoneName, ownerName: CKCurrentUserDefaultName)

    /// `folder` keeps the engine state and the server records' system fields.
    public init(folder: URL) {
        self.folder = folder
        systemFields = (try? Data(contentsOf: folder.appendingPathComponent("fields.plist")))
            .flatMap { try? PropertyListDecoder().decode([String: Data].self, from: $0) } ?? [:]
    }

    // MARK: AssistantChatRemote

    public func start(_ sync: AssistantChatSync) async {
        guard await accountAvailable() else { return }
        let saved = (try? Data(contentsOf: stateURL))
            .flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let container = CKContainer(identifier: Self.containerIdentifier)
        let engine = CKSyncEngine(CKSyncEngine.Configuration(
            database: container.privateCloudDatabase, stateSerialization: saved, delegate: self
        ))
        lock.withLock {
            self.sync = sync
            self.engine = engine
        }
        engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        // The first start sends everything; later starts resume the engine's
        // own pending list, which it saved with its state.
        if saved == nil { queueEverything() }
    }

    public func enqueueSaves(_ ids: [UUID]) async {
        engineNow?.state.add(pendingRecordZoneChanges: ids.map { .saveRecord(recordID($0)) })
    }

    public func enqueueDeletions(_ ids: [UUID]) async {
        engineNow?.state.add(pendingRecordZoneChanges: ids.map { .deleteRecord(recordID($0)) })
    }

    public func enqueueSettings() async {
        engineNow?.state.add(pendingRecordZoneChanges: [.saveRecord(settingsRecordID)])
    }

    public func syncNow() async {
        guard let engine = engineNow else { return }
        try? await engine.sendChanges()
        try? await engine.fetchChanges()
    }

    public func stop() async {
        lock.withLock {
            engine = nil
            sync = nil
        }
    }

    // MARK: CKSyncEngineDelegate

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case let .stateUpdate(update):
            saveState(update.stateSerialization)

        case let .accountChange(change):
            switch change.changeType {
            case .signIn:
                queueEverything()
            case .signOut, .switchAccounts:
                // Another account's server records mean nothing here. Local
                // chats stay; they go to the new account on its first sync.
                forgetServer()
            @unknown default:
                break
            }

        case let .fetchedDatabaseChanges(changes):
            // The zone was deleted (iCloud data removed in Settings): forget
            // the server's records and do not send everything back
            // (upstream's zone-delete resurrect guard).
            if changes.deletions.contains(where: { $0.zoneID == zoneID }) { forgetServer(keepState: true) }

        case let .fetchedRecordZoneChanges(changes):
            for modification in changes.modifications {
                received(modification.record)
            }
            for deletion in changes.deletions where deletion.recordID.zoneID == zoneID {
                guard let id = conversationID(deletion.recordID) else { continue }
                forget(deletion.recordID)
                currentSync?.applyRemoteDeletion(id)
            }

        case let .sentRecordZoneChanges(sent):
            for record in sent.savedRecords { remember(record) }
            for recordID in sent.deletedRecordIDs { forget(recordID) }
            var retry: [CKSyncEngine.PendingRecordZoneChange] = []
            for failure in sent.failedRecordSaves {
                let recordID = failure.record.recordID
                switch failure.error.code {
                case .serverRecordChanged:
                    // Merge the server's copy, then send the merge on its tag.
                    if let server = failure.error.serverRecord { received(server) }
                    retry.append(.saveRecord(recordID))
                case .zoneNotFound:
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                    retry.append(.saveRecord(recordID))
                case .unknownItem:
                    forget(recordID)
                    retry.append(.saveRecord(recordID))
                default:
                    // Network, quota and throttling: the engine tries again itself.
                    break
                }
            }
            if !retry.isEmpty { syncEngine.state.add(pendingRecordZoneChanges: retry) }

        default:
            break
        }
    }

    public func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { [weak self] recordID in
            self?.record(for: recordID)
        }
    }

    // MARK: Records

    private func record(for recordID: CKRecord.ID) -> CKRecord? {
        let payload: Data?
        if recordID.recordName == Self.settingsRecordName {
            payload = currentSync?.settings?.syncedPayload()
        } else {
            payload = conversationID(recordID).flatMap { currentSync?.payload(for: $0) }
        }
        guard let payload else {
            // Gone here: nothing to send, and the engine drops the change.
            return nil
        }
        let record = lock.withLock { systemFields[recordID.recordName] }.flatMap(Self.record(fromSystemFields:))
            ?? CKRecord(recordType: Self.recordType, recordID: recordID)
        record["schemaVersion"] = Self.schemaVersion as CKRecordValue
        if payload.count <= Self.inlineLimit {
            record.encryptedValues["payload"] = payload as CKRecordValue
            record["payloadAsset"] = nil
        } else {
            let file = folder.appendingPathComponent("outgoing", isDirectory: true)
                .appendingPathComponent(recordID.recordName)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? payload.write(to: file, options: .atomic)) != nil else { return nil }
            record.encryptedValues["payload"] = nil
            record["payloadAsset"] = CKAsset(fileURL: file)
        }
        return record
    }

    /// A record from the server, merged into the local store.
    private func received(_ record: CKRecord) {
        if record.recordType == Self.recordType, record.recordID.zoneID == zoneID,
           record.recordID.recordName == Self.settingsRecordName {
            remember(record)
            let payload = (record.encryptedValues["payload"] as? Data)
                ?? (record["payloadAsset"] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
            if let payload, currentSync?.settings?.applySynced(payload) == true {
                engineNow?.state.add(pendingRecordZoneChanges: [.saveRecord(settingsRecordID)])
            }
            return
        }
        guard record.recordType == Self.recordType, record.recordID.zoneID == zoneID,
              let id = conversationID(record.recordID), let sync = currentSync
        else { return }
        remember(record)
        let payload = (record.encryptedValues["payload"] as? Data)
            ?? (record["payloadAsset"] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
        guard let payload else { return }
        if !sync.applyRemote(payload) {
            // Deleted here: delete it there too.
            engineNow?.state.add(pendingRecordZoneChanges: [.deleteRecord(record.recordID)])
        } else if sync.needsUpload(after: payload) {
            // The merge kept messages the server lacked.
            engineNow?.state.add(pendingRecordZoneChanges: [.saveRecord(recordID(id))])
        }
    }

    private func queueEverything() {
        guard let sync = currentSync, let engine = engineNow else { return }
        let all = sync.everything()
        engine.state.add(pendingRecordZoneChanges:
            all.saves.map { .saveRecord(recordID($0)) } + all.deletions.map { .deleteRecord(recordID($0)) }
            + (sync.settings == nil ? [] : [.saveRecord(settingsRecordID)]))
    }

    var settingsRecordID: CKRecord.ID {
        CKRecord.ID(recordName: Self.settingsRecordName, zoneID: zoneID)
    }

    func recordID(_ id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: Self.recordNamePrefix + id.uuidString.lowercased(), zoneID: zoneID)
    }

    func conversationID(_ recordID: CKRecord.ID) -> UUID? {
        let name = recordID.recordName
        guard name.hasPrefix(Self.recordNamePrefix) else { return nil }
        return UUID(uuidString: String(name.dropFirst(Self.recordNamePrefix.count)))
    }

    // MARK: Saved state

    private var engineNow: CKSyncEngine? { lock.withLock { engine } }
    private var currentSync: AssistantChatSync? { lock.withLock { sync } }
    private var stateURL: URL { folder.appendingPathComponent("engine-state.json") }

    private func saveState(_ state: CKSyncEngine.State.Serialization) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    private func remember(_ record: CKRecord) {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        let snapshot = lock.withLock {
            systemFields[record.recordID.recordName] = archiver.encodedData
            return systemFields
        }
        saveFields(snapshot)
    }

    private func forget(_ recordID: CKRecord.ID) {
        let snapshot = lock.withLock {
            systemFields[recordID.recordName] = nil
            return systemFields
        }
        saveFields(snapshot)
    }

    private func forgetServer(keepState: Bool = false) {
        lock.withLock { systemFields = [:] }
        saveFields([:])
        if !keepState { try? FileManager.default.removeItem(at: stateURL) }
    }

    private func saveFields(_ fields: [String: Data]) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? PropertyListEncoder().encode(fields).write(to: folder.appendingPathComponent("fields.plist"), options: .atomic)
    }

    private static func record(fromSystemFields data: Data) -> CKRecord? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = true
        return CKRecord(coder: unarchiver)
    }

    private func accountAvailable() async -> Bool {
        (try? await CKContainer(identifier: Self.containerIdentifier).accountStatus()) == .available
    }
}
