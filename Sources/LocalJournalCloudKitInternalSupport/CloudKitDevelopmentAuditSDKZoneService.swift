import CloudKit
import CryptoKit
import Foundation

import LocalJournalCloudKit
public enum CloudKitDevelopmentAuditSDKZoneServiceError: Error, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible
{
    case authorizationRejected
    case operationNotAuthorized
    case invalidRecordSet
    case namespacePreservationRequired
    case operationFailed
    case unexpectedBackendEvidence
    case deletionNotConfirmed

    public var description: String {
        let category: String
        switch self {
        case .authorizationRejected: category = "authorization-rejected"
        case .operationNotAuthorized: category = "operation-not-authorized"
        case .invalidRecordSet: category = "invalid-record-set"
        case .namespacePreservationRequired:
            category = "namespace-preservation-required"
        case .operationFailed: category = "operation-failed"
        case .unexpectedBackendEvidence:
            category = "unexpected-backend-evidence"
        case .deletionNotConfirmed: category = "deletion-unconfirmed"
        }
        return "CloudKitDevelopmentAuditSDKZoneServiceError(\(category))"
    }

    public var debugDescription: String { description }
}

/// Per-ID SDK fetch state. Backend errors deliberately carry no `Error` value
/// across this boundary so the audit layer cannot accidentally print CloudKit
/// descriptions containing account, container, zone, or record identifiers.
public enum CloudKitDevelopmentAuditSDKRecordFetchState: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case found(CKRecord)
    case missing
    case failed

    public var description: String {
        switch self {
        case .found:
            return "CloudKitDevelopmentAuditSDKRecordFetchState.found(redacted)"
        case .missing:
            return "CloudKitDevelopmentAuditSDKRecordFetchState.missing"
        case .failed:
            return "CloudKitDevelopmentAuditSDKRecordFetchState.failed"
        }
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditSDKRecordFetchItem:
    @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible
{
    public let recordID: CKRecord.ID
    public let state: CloudKitDevelopmentAuditSDKRecordFetchState

    public init(
        recordID: CKRecord.ID,
        state: CloudKitDevelopmentAuditSDKRecordFetchState
    ) {
        self.recordID = recordID
        self.state = state
    }

    public var description: String {
        "CloudKitDevelopmentAuditSDKRecordFetchItem(redacted)"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditSDKRecordDeletionState: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case deleted
    case notFound
    case failed

    public var description: String {
        switch self {
        case .deleted:
            return "CloudKitDevelopmentAuditSDKRecordDeletionState.deleted"
        case .notFound:
            return "CloudKitDevelopmentAuditSDKRecordDeletionState.notFound"
        case .failed:
            return "CloudKitDevelopmentAuditSDKRecordDeletionState.failed"
        }
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditSDKRecordDeletionItem:
    @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible
{
    public let recordID: CKRecord.ID
    public let state: CloudKitDevelopmentAuditSDKRecordDeletionState

    public init(
        recordID: CKRecord.ID,
        state: CloudKitDevelopmentAuditSDKRecordDeletionState
    ) {
        self.recordID = recordID
        self.state = state
    }

    public var description: String {
        "CloudKitDevelopmentAuditSDKRecordDeletionItem(redacted)"
    }

    public var debugDescription: String { description }
}

/// Narrow SDK seam used by offline tests. The production implementation below
/// is the only implementation in this file that owns a `CKDatabase`.
public protocol CloudKitDevelopmentAuditSDKZoneBackend: Sendable {
    func saveZone(_ zone: CKRecordZone) async throws -> CKRecordZone
    func fetchZone(_ zoneID: CKRecordZone.ID) async throws -> CKRecordZone?
    func deleteZone(_ zoneID: CKRecordZone.ID) async throws
    func saveRecord(_ record: CKRecord) async throws -> CKRecord
    func fetchRecords(
        _ recordIDs: [CKRecord.ID]
    ) async throws -> [CloudKitDevelopmentAuditSDKRecordFetchItem]
    func deleteRecords(
        _ recordIDs: [CKRecord.ID]
    ) async throws -> [CloudKitDevelopmentAuditSDKRecordDeletionItem]
}

/// Exact-ID CloudKit bridge for the Phase 6 Development-only audit lane.
/// It never performs a query, broad zone enumeration, or broad record delete.
public final class CloudKitDevelopmentAuditSDKZoneService:
    CloudKitDevelopmentAuditZoneService,
    @unchecked Sendable
{
    /// Dedicated schema type for the temporary-zone ownership record. It is
    /// intentionally outside the managed journal codec record-type allowlist.
    public static let markerRecordType =
        "LJDevelopmentAuditOwnershipMarkerV1"
    /// Audit-only synthetic ownership field. Task-created fixed-zone fixtures
    /// must write it explicitly. Shipping codec records intentionally do not,
    /// so this service's pre-delete verification rejects them.
    public static let ownerMarkerFieldName =
        "ljDevelopmentAuditOwnerMarkerV1"
    public static let markerVersionFieldName =
        "ljDevelopmentAuditMarkerVersion"

    private static let expectedContainerIdentifier =
        CloudKitDevelopmentAuditZoneCoordinator.expectedContainerIdentifier
    private static let markerVersion = 1
    private static let fixedNamespaceRecordType = "LJNamespaceV1"

    private let authorization: CloudKitDevelopmentAuditAuthorization
    private let backend: any CloudKitDevelopmentAuditSDKZoneBackend
    private let zoneID: CKRecordZone.ID

    private init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        backend: any CloudKitDevelopmentAuditSDKZoneBackend
    ) {
        self.authorization = authorization
        self.backend = backend
        zoneID = CKRecordZone.ID(
            zoneName: authorization.zoneName,
            ownerName: CKCurrentUserDefaultName
        )
    }

    /// Builds a service factory whose backend construction is unreachable until
    /// the supplied authorization has been reproduced by the pure Guard and
    /// exactly matches the frozen Development/private scope.
    public static func factory(
        makeBackend: @escaping @Sendable (
            CloudKitDevelopmentAuditAuthorization
        ) throws -> any CloudKitDevelopmentAuditSDKZoneBackend
    ) -> CloudKitDevelopmentAuditZoneServiceFactory {
        { supplied in
            let guarded = try reauthorizeExactly(supplied)
            let backend = try makeBackend(guarded)
            return CloudKitDevelopmentAuditSDKZoneService(
                authorization: guarded,
                backend: backend
            )
        }
    }

    /// The production tuple is constructed lazily inside the already-guarded
    /// backend closure. Merely referencing this factory performs no SDK work.
    public static let productionFactory:
        CloudKitDevelopmentAuditZoneServiceFactory = factory { authorization in
            let container = CKContainer(
                identifier: authorization.containerIdentifier
            )
            return CloudKitDevelopmentAuditSDKProductionZoneBackend(
                database: container.privateCloudDatabase
            )
        }

    /// Deterministic opaque marker name bound to the shared server scope.
    /// `deviceIdentifier` remains local authorization/receipt evidence and is
    /// deliberately excluded so Mac and iPhone address one exact run marker.
    /// Length-prefixing prevents component-boundary ambiguity before hashing.
    public static func markerRecordName(
        for authorization: CloudKitDevelopmentAuditAuthorization
    ) -> String {
        let components = [
            authorization.containerIdentifier,
            authorization.accountAlias,
            authorization.teamIdentifier,
            authorization.runID.uuidString,
            authorization.zoneName,
            authorization.taskOwnershipMarker,
        ]
        var hasher = SHA256()
        for component in components {
            let bytes = Data(component.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { hasher.update(data: Data($0)) }
            hasher.update(data: bytes)
        }
        let digest = hasher.finalize().map {
            String(format: "%02x", $0)
        }.joined()
        return "LJDA1-\(digest)"
    }

    public func createZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditCreatedZoneEvidence {
        try requireExactZone(zoneName)
        guard authorization.isPerRunZone else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .operationNotAuthorized
        }

        let savedZone: CKRecordZone
        do {
            savedZone = try await backend.saveZone(
                CKRecordZone(zoneID: zoneID)
            )
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        guard savedZone.zoneID == zoneID else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }

        let marker = makeOwnershipMarkerRecord()
        do {
            let savedMarker = try await backend.saveRecord(marker)
            try validateOwnershipMarker(savedMarker)
            try await requireRefetchedOwnershipMarker()
        } catch {
            // Zone creation has already succeeded. A marker failure cannot
            // produce ownership evidence, so best-effort remove this exact
            // per-run zone and always refetch the exact zone before failing.
            _ = await rollbackIncompleteTemporaryZone()
            if let scoped = error
                as? CloudKitDevelopmentAuditSDKZoneServiceError {
                throw scoped
            }
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }

        return CloudKitDevelopmentAuditCreatedZoneEvidence(
            zoneName: authorization.zoneName,
            serverCreationIdentifier: marker.recordID.recordName
        )
    }

    public func fetchZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditZoneObservation {
        try requireExactZone(zoneName)
        guard authorization.isPerRunZone else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .operationNotAuthorized
        }

        let fetched: CKRecordZone?
        do {
            fetched = try await backend.fetchZone(zoneID)
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        guard let fetched else {
            return .absent(zoneName: authorization.zoneName)
        }
        guard fetched.zoneID == zoneID else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
        try await requireRefetchedOwnershipMarker()
        return .present(
            zoneName: authorization.zoneName,
            serverCreationIdentifier: Self.markerRecordName(
                for: authorization
            )
        )
    }

    public func deleteZone(named zoneName: String) async throws {
        try requireExactZone(zoneName)
        guard authorization.isPerRunZone else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .operationNotAuthorized
        }

        guard case .present = try await fetchZone(named: zoneName) else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
        do {
            try await backend.deleteZone(zoneID)
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        let postDelete: CKRecordZone?
        do {
            postDelete = try await backend.fetchZone(zoneID)
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        guard postDelete == nil else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .deletionNotConfirmed
        }
    }

    /// Audit-only fixed-zone fixture creation. The caller supplies a fresh
    /// record in the exact authorized zone; this seam injects the task owner
    /// marker and returns evidence only after both the save response and an
    /// exact-ID server refetch reproduce the same ID, type, and owner.
    public func saveRunOwnedFixedRecord(
        _ record: CKRecord,
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordObservation {
        try requireFixedRecordLane(zoneName)
        let recordName = record.recordID.recordName
        _ = try requireExplicitRecordNames([recordName])
        guard record.recordID.zoneID == zoneID,
              !record.recordType.isEmpty,
              record.recordType != Self.fixedNamespaceRecordType,
              recordName
                != CloudKitDevelopmentAuditZoneCoordinator
                    .fixedNamespaceRecordName,
              record.recordChangeTag == nil,
              record[Self.ownerMarkerFieldName] == nil else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .invalidRecordSet
        }

        let expectedID = record.recordID
        let expectedType = record.recordType
        record[Self.ownerMarkerFieldName] =
            authorization.taskOwnershipMarker as CKRecordValue

        let saved: CKRecord
        do {
            saved = try await backend.saveRecord(record)
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        try validateRunOwnedFixedRecord(
            saved,
            expectedID: expectedID,
            expectedType: expectedType
        )

        let items: [CloudKitDevelopmentAuditSDKRecordFetchItem]
        do {
            items = try await backend.fetchRecords([expectedID])
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        let states = try exactFetchStates(ids: [expectedID], items: items)
        guard let state = states[expectedID] else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
        switch state {
        case .found(let refetched):
            try validateRunOwnedFixedRecord(
                refetched,
                expectedID: expectedID,
                expectedType: expectedType
            )
        case .missing:
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        case .failed:
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }

        return .present(.init(
            zoneName: authorization.zoneName,
            recordName: recordName,
            recordType: expectedType,
            syntheticOwnerMarker: authorization.taskOwnershipMarker
        ))
    }

    public func fetchRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation] {
        try requireFixedRecordLane(zoneName)
        let names = try requireExplicitRecordNames(recordNames)
        let ids = names.map { recordID(named: $0) }
        let items: [CloudKitDevelopmentAuditSDKRecordFetchItem]
        do {
            items = try await backend.fetchRecords(ids)
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        let states = try exactFetchStates(ids: ids, items: items)

        return try zip(names, ids).map { name, id in
            guard let state = states[id] else {
                throw CloudKitDevelopmentAuditSDKZoneServiceError
                    .unexpectedBackendEvidence
            }
            switch state {
            case .missing:
                return .absent(
                    zoneName: authorization.zoneName,
                    recordName: name
                )
            case .failed:
                throw CloudKitDevelopmentAuditSDKZoneServiceError
                    .operationFailed
            case .found(let record):
                guard record.recordID == id,
                      record.recordID.zoneID == zoneID,
                      !record.recordType.isEmpty,
                      let owner = record[Self.ownerMarkerFieldName]
                        as? String,
                      owner == authorization.taskOwnershipMarker else {
                    throw CloudKitDevelopmentAuditSDKZoneServiceError
                        .unexpectedBackendEvidence
                }
                return .present(.init(
                    zoneName: authorization.zoneName,
                    recordName: name,
                    recordType: record.recordType,
                    syntheticOwnerMarker: owner
                ))
            }
        }
    }

    public func deleteRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordDeletionOutcome {
        try requireFixedRecordLane(zoneName)
        let names = try requireExplicitRecordNames(recordNames)
        guard !names.contains(
            CloudKitDevelopmentAuditZoneCoordinator.fixedNamespaceRecordName
        ) else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .namespacePreservationRequired
        }
        let ids = names.map { recordID(named: $0) }

        // Revalidate the audit-only field immediately before mutation. The
        // coordinator also verifies durable receipts and type policy, but this
        // SDK boundary independently prevents a directly supplied shipping
        // codec record ID (which lacks the field) from reaching delete.
        let ownership = try await fetchRecords(
            named: names,
            inZone: zoneName
        )
        guard ownership.count == names.count,
              ownership.allSatisfy({ observation in
                  guard case .present(let fetched) = observation else {
                      return false
                  }
                  return fetched.zoneName == authorization.zoneName
                      && fetched.syntheticOwnerMarker
                        == authorization.taskOwnershipMarker
              }) else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }

        let deletionItems: [CloudKitDevelopmentAuditSDKRecordDeletionItem]
        do {
            deletionItems = try await backend.deleteRecords(ids)
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        let deletionStates = try deletionStates(
            ids: ids,
            items: deletionItems
        )

        let refetchItems: [CloudKitDevelopmentAuditSDKRecordFetchItem]
        do {
            refetchItems = try await backend.fetchRecords(ids)
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        let refetchStates = try exactFetchStates(
            ids: ids,
            items: refetchItems
        )

        var deleted: [String] = []
        var failed: [String] = []
        var unknown: [String] = []
        for (name, id) in zip(names, ids) {
            guard let deletionState = deletionStates[id] else {
                unknown.append(name)
                continue
            }
            guard let refetchState = refetchStates[id] else {
                unknown.append(name)
                continue
            }
            switch (deletionState, refetchState) {
            case (.deleted, .missing):
                deleted.append(name)
            case (.failed, _), (.deleted, .found), (.deleted, .failed):
                failed.append(name)
            case (.notFound, _):
                unknown.append(name)
            }
        }
        return CloudKitDevelopmentAuditRecordDeletionOutcome(
            zoneName: authorization.zoneName,
            requestedRecordNames: names,
            deletedRecordNames: deleted,
            failedRecordNames: failed,
            unknownRecordNames: unknown
        )
    }

    private static func reauthorizeExactly(
        _ supplied: CloudKitDevelopmentAuditAuthorization
    ) throws -> CloudKitDevelopmentAuditAuthorization {
        guard supplied.containerIdentifier == expectedContainerIdentifier else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .authorizationRejected
        }
        let guarded: CloudKitDevelopmentAuditAuthorization
        do {
            guarded = try CloudKitDevelopmentAuditGuard.authorize(.init(
                allowRealDevelopmentAudit: true,
                authorizedContainerIdentifier: expectedContainerIdentifier,
                containerIdentifier: supplied.containerIdentifier,
                authorizedTaskOwnershipMarker:
                    supplied.taskOwnershipMarker,
                environment: .development,
                databaseScope: .privateDatabase,
                accountAlias: supplied.accountAlias,
                teamIdentifier: supplied.teamIdentifier,
                deviceIdentifier: supplied.deviceIdentifier,
                runID: supplied.runID,
                zoneName: supplied.zoneName,
                taskOwnershipMarker: supplied.taskOwnershipMarker
            ))
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .authorizationRejected
        }
        guard guarded == supplied else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .authorizationRejected
        }
        return guarded
    }

    private func requireExactZone(_ zoneName: String) throws {
        guard zoneName == authorization.zoneName else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .operationNotAuthorized
        }
    }

    private func requireFixedRecordLane(_ zoneName: String) throws {
        try requireExactZone(zoneName)
        guard !authorization.isPerRunZone,
              zoneName
                == CloudKitDevelopmentAuditZoneCoordinator
                    .fixedManagedZoneName else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .operationNotAuthorized
        }
    }

    private func requireExplicitRecordNames(
        _ names: [String]
    ) throws -> [String] {
        guard !names.isEmpty,
              names.allSatisfy({ !$0.isEmpty }),
              Set(names).count == names.count else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .invalidRecordSet
        }
        return names
    }

    private func recordID(named recordName: String) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: zoneID)
    }

    private func makeOwnershipMarkerRecord() -> CKRecord {
        let record = CKRecord(
            recordType: Self.markerRecordType,
            recordID: recordID(named: Self.markerRecordName(
                for: authorization
            ))
        )
        record[Self.ownerMarkerFieldName] =
            authorization.taskOwnershipMarker as CKRecordValue
        record[Self.markerVersionFieldName] =
            NSNumber(value: Self.markerVersion)
        return record
    }

    private func validateOwnershipMarker(_ record: CKRecord) throws {
        guard record.recordID
                == recordID(named: Self.markerRecordName(for: authorization)),
              record.recordID.zoneID == zoneID,
              record.recordType == Self.markerRecordType,
              record[Self.ownerMarkerFieldName] as? String
                == authorization.taskOwnershipMarker,
              (record[Self.markerVersionFieldName] as? NSNumber)?.intValue
                == Self.markerVersion else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
    }

    private func validateRunOwnedFixedRecord(
        _ record: CKRecord,
        expectedID: CKRecord.ID,
        expectedType: String
    ) throws {
        guard record.recordID == expectedID,
              record.recordID.zoneID == zoneID,
              record.recordType == expectedType,
              expectedType != Self.fixedNamespaceRecordType,
              record[Self.ownerMarkerFieldName] as? String
                == authorization.taskOwnershipMarker else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
    }

    private func requireRefetchedOwnershipMarker() async throws {
        let markerID = recordID(named: Self.markerRecordName(
            for: authorization
        ))
        let items: [CloudKitDevelopmentAuditSDKRecordFetchItem]
        do {
            items = try await backend.fetchRecords([markerID])
        } catch {
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
        let states = try exactFetchStates(ids: [markerID], items: items)
        guard let state = states[markerID] else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
        switch state {
        case .found(let record):
            try validateOwnershipMarker(record)
        case .missing:
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        case .failed:
            throw CloudKitDevelopmentAuditSDKZoneServiceError.operationFailed
        }
    }

    /// Never throws and never returns evidence. Its only purpose is to reduce
    /// orphan risk after the exact temporary zone was saved but ownership could
    /// not be established. Cross-process recovery intent belongs above this
    /// stateless bridge.
    private func rollbackIncompleteTemporaryZone() async -> Bool {
        do {
            try await backend.deleteZone(zoneID)
        } catch {
            // Continue to the read-only absence check even if delete reported
            // failure; the operation may have reached the server.
        }
        do {
            return try await backend.fetchZone(zoneID) == nil
        } catch {
            // The original creation attempt still fails without a receipt.
            return false
        }
    }

    private func exactFetchStates(
        ids: [CKRecord.ID],
        items: [CloudKitDevelopmentAuditSDKRecordFetchItem]
    ) throws -> [CKRecord.ID: CloudKitDevelopmentAuditSDKRecordFetchState] {
        let requested = Set(ids)
        guard requested.count == ids.count,
              items.count == ids.count else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
        var states: [
            CKRecord.ID: CloudKitDevelopmentAuditSDKRecordFetchState
        ] = [:]
        for item in items {
            guard requested.contains(item.recordID),
                  item.recordID.zoneID == zoneID,
                  states[item.recordID] == nil else {
                throw CloudKitDevelopmentAuditSDKZoneServiceError
                    .unexpectedBackendEvidence
            }
            states[item.recordID] = item.state
        }
        return states
    }

    private func deletionStates(
        ids: [CKRecord.ID],
        items: [CloudKitDevelopmentAuditSDKRecordDeletionItem]
    ) throws -> [
        CKRecord.ID: CloudKitDevelopmentAuditSDKRecordDeletionState
    ] {
        let requested = Set(ids)
        guard items.count <= ids.count else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
        var states: [
            CKRecord.ID: CloudKitDevelopmentAuditSDKRecordDeletionState
        ] = [:]
        for item in items {
            guard requested.contains(item.recordID),
                  item.recordID.zoneID == zoneID,
                  states[item.recordID] == nil else {
                throw CloudKitDevelopmentAuditSDKZoneServiceError
                    .unexpectedBackendEvidence
            }
            states[item.recordID] = item.state
        }
        return states
    }
}

private final class CloudKitDevelopmentAuditSDKProductionZoneBackend:
    CloudKitDevelopmentAuditSDKZoneBackend,
    @unchecked Sendable
{
    private let database: CKDatabase

    init(database: CKDatabase) {
        self.database = database
    }

    func saveZone(_ zone: CKRecordZone) async throws -> CKRecordZone {
        try await database.save(zone)
    }

    func fetchZone(
        _ zoneID: CKRecordZone.ID
    ) async throws -> CKRecordZone? {
        do {
            return try await database.recordZone(for: zoneID)
        } catch {
            guard Self.isUnknownItem(error) else { throw error }
            return nil
        }
    }

    func deleteZone(_ zoneID: CKRecordZone.ID) async throws {
        let deletedID = try await database.deleteRecordZone(withID: zoneID)
        guard deletedID == zoneID else {
            throw CloudKitDevelopmentAuditSDKZoneServiceError
                .unexpectedBackendEvidence
        }
    }

    func saveRecord(_ record: CKRecord) async throws -> CKRecord {
        try await database.save(record)
    }

    func fetchRecords(
        _ recordIDs: [CKRecord.ID]
    ) async throws -> [CloudKitDevelopmentAuditSDKRecordFetchItem] {
        let results = try await database.records(for: recordIDs)
        return results.map { id, result in
            switch result {
            case .success(let record):
                return .init(recordID: id, state: .found(record))
            case .failure(let error) where Self.isUnknownItem(error):
                return .init(recordID: id, state: .missing)
            case .failure:
                return .init(recordID: id, state: .failed)
            }
        }
    }

    func deleteRecords(
        _ recordIDs: [CKRecord.ID]
    ) async throws -> [CloudKitDevelopmentAuditSDKRecordDeletionItem] {
        let results = try await database.modifyRecords(
            saving: [],
            deleting: recordIDs,
            savePolicy: .ifServerRecordUnchanged,
            atomically: false
        ).deleteResults
        return results.map { id, result in
            switch result {
            case .success:
                return .init(recordID: id, state: .deleted)
            case .failure(let error) where Self.isUnknownItem(error):
                return .init(recordID: id, state: .notFound)
            case .failure:
                return .init(recordID: id, state: .failed)
            }
        }
    }

    private static func isUnknownItem(_ error: any Error) -> Bool {
        (error as? CKError)?.code == .unknownItem
    }
}

