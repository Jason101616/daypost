import Foundation
import LocalJournalCore

import LocalJournalCloudKit
public enum CloudKitDevelopmentAuditZoneCoordinatorError: Error, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case authorizationRejected
    case temporaryZoneRequired
    case fixedManagedZoneRequired
    case invalidReceiptExpiry
    case preexistingZoneReceipt
    case missingZoneReceipt
    case duplicateZoneReceipt
    case staleReceipt
    case receiptScopeMismatch
    case receiptPersistenceNotConfirmed
    case serviceConstructionFailed
    case serviceOperationFailed
    case unexpectedServiceEvidence
    case cleanupNotConfirmed
    case invalidCleanupPolicy
    case invalidRecordSet
    case duplicateRecordName
    case namespacePreservationRequired
    case missingRecordReceipt
    case duplicateRecordReceipt
    case recordOwnershipMismatch
    case unsupportedRecordType
    case partialOrUnknownDeletion
    case receiptStoreFailure

    public var description: String {
        let category: String
        switch self {
        case .authorizationRejected: category = "authorization-rejected"
        case .temporaryZoneRequired: category = "temporary-zone-required"
        case .fixedManagedZoneRequired: category = "fixed-zone-required"
        case .invalidReceiptExpiry: category = "invalid-receipt-expiry"
        case .preexistingZoneReceipt: category = "preexisting-zone-receipt"
        case .missingZoneReceipt: category = "missing-zone-receipt"
        case .duplicateZoneReceipt: category = "duplicate-zone-receipt"
        case .staleReceipt: category = "stale-receipt"
        case .receiptScopeMismatch: category = "receipt-scope-mismatch"
        case .receiptPersistenceNotConfirmed:
            category = "receipt-persistence-unconfirmed"
        case .serviceConstructionFailed:
            category = "service-construction-failed"
        case .serviceOperationFailed: category = "service-operation-failed"
        case .unexpectedServiceEvidence:
            category = "unexpected-service-evidence"
        case .cleanupNotConfirmed: category = "cleanup-unconfirmed"
        case .invalidCleanupPolicy: category = "invalid-cleanup-policy"
        case .invalidRecordSet: category = "invalid-record-set"
        case .duplicateRecordName: category = "duplicate-record-name"
        case .namespacePreservationRequired:
            category = "namespace-preservation-required"
        case .missingRecordReceipt: category = "missing-record-receipt"
        case .duplicateRecordReceipt: category = "duplicate-record-receipt"
        case .recordOwnershipMismatch:
            category = "record-ownership-mismatch"
        case .unsupportedRecordType: category = "unsupported-record-type"
        case .partialOrUnknownDeletion:
            category = "partial-or-unknown-deletion"
        case .receiptStoreFailure: category = "receipt-store-failure"
        }
        return "CloudKitDevelopmentAuditZoneCoordinatorError(\(category))"
    }

    public var debugDescription: String { description }
}

/// Caller-supplied Phase 6 cleanup bounds. The caller must derive the exact
/// allowlist from its versioned record codec and inject a Development-measured
/// batch bound. This seam intentionally contains no remembered service limit.
public struct CloudKitDevelopmentAuditFixedZoneCleanupPolicy: Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let policyVersion: Int
    public let maximumRecordCount: Int
    public let allowedRecordTypes: Set<String>

    public init(
        policyVersion: Int,
        maximumRecordCount: Int,
        allowedRecordTypes: Set<String>
    ) {
        self.policyVersion = policyVersion
        self.maximumRecordCount = maximumRecordCount
        self.allowedRecordTypes = allowedRecordTypes
    }

    public var description: String {
        "CloudKitDevelopmentAuditFixedZoneCleanupPolicy(version: \(policyVersion), bound: \(maximumRecordCount), typeCount: \(allowedRecordTypes.count))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditZoneCoordinatorAction: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case createTemporaryZone(receiptExpiresAt: Date)
    case cleanupTemporaryZone
    case cleanupFixedManagedZone(
        recordNames: [String],
        policy: CloudKitDevelopmentAuditFixedZoneCleanupPolicy
    )

    public var description: String {
        switch self {
        case .createTemporaryZone:
            return "CloudKitDevelopmentAuditZoneCoordinatorAction.createTemporaryZone(redacted)"
        case .cleanupTemporaryZone:
            return "CloudKitDevelopmentAuditZoneCoordinatorAction.cleanupTemporaryZone(redacted)"
        case .cleanupFixedManagedZone(let recordNames, _):
            return "CloudKitDevelopmentAuditZoneCoordinatorAction.cleanupFixedManagedZone(count: \(recordNames.count))"
        }
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditZoneCoordinatorResult: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case temporaryZoneOwnershipPersisted
    case temporaryZoneDeletionConfirmed
    case fixedRecordDeletionConfirmed(count: Int)

    public var description: String {
        switch self {
        case .temporaryZoneOwnershipPersisted:
            return "CloudKitDevelopmentAuditZoneCoordinatorResult.temporaryZoneOwnershipPersisted"
        case .temporaryZoneDeletionConfirmed:
            return "CloudKitDevelopmentAuditZoneCoordinatorResult.temporaryZoneDeletionConfirmed"
        case .fixedRecordDeletionConfirmed(let count):
            return "CloudKitDevelopmentAuditZoneCoordinatorResult.fixedRecordDeletionConfirmed(count: \(count))"
        }
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditCreatedZoneEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let zoneName: String
    /// Opaque identity of the synthetic ownership-marker record that the live
    /// service created inside the zone and can refetch. This is not a
    /// CKRecordZone field; CloudKit zones expose no immutable creation ID.
    public let serverCreationIdentifier: String

    public init(zoneName: String, serverCreationIdentifier: String) {
        self.zoneName = zoneName
        self.serverCreationIdentifier = serverCreationIdentifier
    }

    public var description: String {
        "CloudKitDevelopmentAuditCreatedZoneEvidence(redacted)"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditZoneObservation: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    /// `serverCreationIdentifier` is the refetched synthetic ownership-marker
    /// record identity, not a property of CKRecordZone.
    case present(zoneName: String, serverCreationIdentifier: String)
    case absent(zoneName: String)

    public var description: String {
        switch self {
        case .present:
            return "CloudKitDevelopmentAuditZoneObservation.present(redacted)"
        case .absent:
            return "CloudKitDevelopmentAuditZoneObservation.absent(redacted)"
        }
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditFetchedRecordOwnership: Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let zoneName: String
    public let recordName: String
    public let recordType: String
    public let syntheticOwnerMarker: String

    public init(
        zoneName: String,
        recordName: String,
        recordType: String,
        syntheticOwnerMarker: String
    ) {
        self.zoneName = zoneName
        self.recordName = recordName
        self.recordType = recordType
        self.syntheticOwnerMarker = syntheticOwnerMarker
    }

    public var description: String {
        "CloudKitDevelopmentAuditFetchedRecordOwnership(redacted)"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditRecordObservation: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case present(CloudKitDevelopmentAuditFetchedRecordOwnership)
    case absent(zoneName: String, recordName: String)

    public var description: String {
        switch self {
        case .present:
            return "CloudKitDevelopmentAuditRecordObservation.present(redacted)"
        case .absent:
            return "CloudKitDevelopmentAuditRecordObservation.absent(redacted)"
        }
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditRecordDeletionOutcome: Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let zoneName: String
    public let requestedRecordNames: [String]
    public let deletedRecordNames: [String]
    public let failedRecordNames: [String]
    public let unknownRecordNames: [String]

    public init(
        zoneName: String,
        requestedRecordNames: [String],
        deletedRecordNames: [String],
        failedRecordNames: [String],
        unknownRecordNames: [String]
    ) {
        self.zoneName = zoneName
        self.requestedRecordNames = requestedRecordNames
        self.deletedRecordNames = deletedRecordNames
        self.failedRecordNames = failedRecordNames
        self.unknownRecordNames = unknownRecordNames
    }

    public var description: String {
        "CloudKitDevelopmentAuditRecordDeletionOutcome(requested: \(requestedRecordNames.count), deleted: \(deletedRecordNames.count), failed: \(failedRecordNames.count), unknown: \(unknownRecordNames.count))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditZoneOwnershipReceipt: Sendable,
    Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let containerIdentifier: String
    public let environment: CloudKitAuditEnvironment
    public let databaseScope: CloudKitAuditDatabaseScope
    public let accountAlias: String
    public let teamIdentifier: String
    public let deviceIdentifier: String
    public let runID: UUID
    public let zoneName: String
    public let taskOwnershipMarker: String
    /// Durable binding to the server-refetched synthetic ownership marker.
    /// This never represents a CKRecordZone creation/change tag.
    public let serverCreationIdentifier: String
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        containerIdentifier: String,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        accountAlias: String,
        teamIdentifier: String,
        deviceIdentifier: String,
        runID: UUID,
        zoneName: String,
        taskOwnershipMarker: String,
        serverCreationIdentifier: String,
        createdAt: Date,
        expiresAt: Date
    ) {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.databaseScope = databaseScope
        self.accountAlias = accountAlias
        self.teamIdentifier = teamIdentifier
        self.deviceIdentifier = deviceIdentifier
        self.runID = runID
        self.zoneName = zoneName
        self.taskOwnershipMarker = taskOwnershipMarker
        self.serverCreationIdentifier = serverCreationIdentifier
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public static func == (
        lhs: CloudKitDevelopmentAuditZoneOwnershipReceipt,
        rhs: CloudKitDevelopmentAuditZoneOwnershipReceipt
    ) -> Bool {
        lhs.containerIdentifier == rhs.containerIdentifier
            && lhs.environment.rawValue == rhs.environment.rawValue
            && lhs.databaseScope.rawValue == rhs.databaseScope.rawValue
            && lhs.accountAlias == rhs.accountAlias
            && lhs.teamIdentifier == rhs.teamIdentifier
            && lhs.deviceIdentifier == rhs.deviceIdentifier
            && lhs.runID == rhs.runID
            && lhs.zoneName == rhs.zoneName
            && lhs.taskOwnershipMarker == rhs.taskOwnershipMarker
            && lhs.serverCreationIdentifier == rhs.serverCreationIdentifier
            && lhs.createdAt == rhs.createdAt
            && lhs.expiresAt == rhs.expiresAt
    }

    public var description: String {
        "CloudKitDevelopmentAuditZoneOwnershipReceipt(redacted)"
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditRecordOwnershipReceipt: Sendable,
    Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let containerIdentifier: String
    public let environment: CloudKitAuditEnvironment
    public let databaseScope: CloudKitAuditDatabaseScope
    public let accountAlias: String
    public let teamIdentifier: String
    public let deviceIdentifier: String
    public let runID: UUID
    public let zoneName: String
    public let taskOwnershipMarker: String
    public let recordName: String
    public let recordType: String
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        containerIdentifier: String,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        accountAlias: String,
        teamIdentifier: String,
        deviceIdentifier: String,
        runID: UUID,
        zoneName: String,
        taskOwnershipMarker: String,
        recordName: String,
        recordType: String,
        createdAt: Date,
        expiresAt: Date
    ) {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.databaseScope = databaseScope
        self.accountAlias = accountAlias
        self.teamIdentifier = teamIdentifier
        self.deviceIdentifier = deviceIdentifier
        self.runID = runID
        self.zoneName = zoneName
        self.taskOwnershipMarker = taskOwnershipMarker
        self.recordName = recordName
        self.recordType = recordType
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public static func == (
        lhs: CloudKitDevelopmentAuditRecordOwnershipReceipt,
        rhs: CloudKitDevelopmentAuditRecordOwnershipReceipt
    ) -> Bool {
        lhs.containerIdentifier == rhs.containerIdentifier
            && lhs.environment.rawValue == rhs.environment.rawValue
            && lhs.databaseScope.rawValue == rhs.databaseScope.rawValue
            && lhs.accountAlias == rhs.accountAlias
            && lhs.teamIdentifier == rhs.teamIdentifier
            && lhs.deviceIdentifier == rhs.deviceIdentifier
            && lhs.runID == rhs.runID
            && lhs.zoneName == rhs.zoneName
            && lhs.taskOwnershipMarker == rhs.taskOwnershipMarker
            && lhs.recordName == rhs.recordName
            && lhs.recordType == rhs.recordType
            && lhs.createdAt == rhs.createdAt
            && lhs.expiresAt == rhs.expiresAt
    }

    public var description: String {
        "CloudKitDevelopmentAuditRecordOwnershipReceipt(redacted)"
    }

    public var debugDescription: String { description }
}

public protocol CloudKitDevelopmentAuditZoneService: Sendable {
    func createZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditCreatedZoneEvidence

    func fetchZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditZoneObservation

    func deleteZone(named zoneName: String) async throws

    func fetchRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation]

    func deleteRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordDeletionOutcome
}

public protocol CloudKitDevelopmentAuditReceiptStore: Sendable {
    func zoneOwnershipReceipts(
        zoneName: String
    ) async throws -> [CloudKitDevelopmentAuditZoneOwnershipReceipt]

    func persistZoneOwnershipReceipt(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt
    ) async throws

    func markZoneDeletionConfirmed(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt
    ) async throws

    func recordOwnershipReceipts(
        zoneName: String,
        recordNames: [String]
    ) async throws -> [CloudKitDevelopmentAuditRecordOwnershipReceipt]

    func markRecordDeletionsConfirmed(
        _ receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
    ) async throws
}

public typealias CloudKitDevelopmentAuditZoneServiceFactory = @Sendable (
    CloudKitDevelopmentAuditAuthorization
) throws -> any CloudKitDevelopmentAuditZoneService

/// A pure orchestration seam for the two Phase 6 Development audit zones.
/// It contains no CloudKit, Keychain, persistence, or networking implementation.
/// The external service factory is invoked only after the exact preflight and
/// all locally available ownership evidence have passed fail-closed checks.
public enum CloudKitDevelopmentAuditZoneCoordinator {
    public static let expectedContainerIdentifier =
        DaypostIdentity.iCloudContainer
    public static let fixedManagedZoneName = "LocalJournalManagedV1"
    public static let fixedNamespaceRecordName = "LJNamespaceV1"

    private static let maximumIdentityByteCount = 512
    private static let currentCleanupPolicyVersion = 1

    /// Exact v1 non-namespace record types derived from the shipping codec.
    /// A codec change therefore cannot silently widen fixed-zone cleanup.
    public static func currentCodecCleanupRecordTypes() throws -> Set<String> {
        do {
            return Set(
                try SyncComponentKind.allCases.map {
                    try CloudKitRecordCodec.recordType(for: $0)
                }
            ).subtracting([fixedNamespaceRecordName])
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .invalidCleanupPolicy
        }
    }

    public static func execute(
        preflight: CloudKitDevelopmentAuditPreflight,
        action: CloudKitDevelopmentAuditZoneCoordinatorAction,
        now: Date,
        receiptStore: any CloudKitDevelopmentAuditReceiptStore,
        makeService: CloudKitDevelopmentAuditZoneServiceFactory
    ) async throws -> CloudKitDevelopmentAuditZoneCoordinatorResult {
        let authorization = try authorizeExactly(preflight)

        switch action {
        case .createTemporaryZone(let receiptExpiresAt):
            guard authorization.isPerRunZone else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .temporaryZoneRequired
            }
            guard receiptExpiresAt > now else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .invalidReceiptExpiry
            }
            return try await createTemporaryZone(
                authorization: authorization,
                now: now,
                receiptExpiresAt: receiptExpiresAt,
                receiptStore: receiptStore,
                makeService: makeService
            )

        case .cleanupTemporaryZone:
            guard authorization.isPerRunZone else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .temporaryZoneRequired
            }
            return try await cleanupTemporaryZone(
                authorization: authorization,
                now: now,
                receiptStore: receiptStore,
                makeService: makeService
            )

        case .cleanupFixedManagedZone(let recordNames, let policy):
            guard !authorization.isPerRunZone,
                  authorization.zoneName == fixedManagedZoneName else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .fixedManagedZoneRequired
            }
            try validateCleanupPolicy(policy)
            let names = try validateAndSortRecordNames(
                recordNames,
                maximumRecordCount: policy.maximumRecordCount
            )
            return try await cleanupFixedManagedZone(
                authorization: authorization,
                now: now,
                recordNames: names,
                policy: policy,
                receiptStore: receiptStore,
                makeService: makeService
            )
        }
    }

    private static func authorizeExactly(
        _ preflight: CloudKitDevelopmentAuditPreflight
    ) throws -> CloudKitDevelopmentAuditAuthorization {
        guard preflight.authorizedContainerIdentifier
                == expectedContainerIdentifier,
              preflight.containerIdentifier == expectedContainerIdentifier,
              preflight.environment == .development,
              preflight.databaseScope == .privateDatabase else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .authorizationRejected
        }

        let authorization: CloudKitDevelopmentAuditAuthorization
        do {
            authorization = try CloudKitDevelopmentAuditGuard.authorize(
                preflight
            )
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .authorizationRejected
        }

        guard isExactIdentity(authorization.containerIdentifier),
              isExactIdentity(authorization.accountAlias),
              isExactIdentity(authorization.teamIdentifier),
              isExactIdentity(authorization.deviceIdentifier),
              isExactIdentity(authorization.taskOwnershipMarker),
              isExactIdentity(authorization.zoneName),
              authorization.containerIdentifier
                == preflight.authorizedContainerIdentifier,
              authorization.taskOwnershipMarker
                == preflight.authorizedTaskOwnershipMarker,
              authorization.taskOwnershipMarker
                == "localjournal.task-owned.\(authorization.runID.uuidString)"
        else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .authorizationRejected
        }

        return authorization
    }

    private static func createTemporaryZone(
        authorization: CloudKitDevelopmentAuditAuthorization,
        now: Date,
        receiptExpiresAt: Date,
        receiptStore: any CloudKitDevelopmentAuditReceiptStore,
        makeService: CloudKitDevelopmentAuditZoneServiceFactory
    ) async throws -> CloudKitDevelopmentAuditZoneCoordinatorResult {
        let existing = try await loadZoneReceipts(
            zoneName: authorization.zoneName,
            receiptStore: receiptStore
        )
        guard existing.isEmpty else {
            throw existing.count == 1
                ? CloudKitDevelopmentAuditZoneCoordinatorError
                    .preexistingZoneReceipt
                : CloudKitDevelopmentAuditZoneCoordinatorError
                    .duplicateZoneReceipt
        }

        let service = try makeAuthorizedService(
            authorization: authorization,
            makeService: makeService
        )
        let evidence: CloudKitDevelopmentAuditCreatedZoneEvidence
        do {
            evidence = try await service.createZone(
                named: authorization.zoneName
            )
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .serviceOperationFailed
        }
        guard evidence.zoneName == authorization.zoneName,
              isExactIdentity(evidence.serverCreationIdentifier) else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .unexpectedServiceEvidence
        }

        let receipt = CloudKitDevelopmentAuditZoneOwnershipReceipt(
            containerIdentifier: authorization.containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: authorization.accountAlias,
            teamIdentifier: authorization.teamIdentifier,
            deviceIdentifier: authorization.deviceIdentifier,
            runID: authorization.runID,
            zoneName: authorization.zoneName,
            taskOwnershipMarker: authorization.taskOwnershipMarker,
            serverCreationIdentifier: evidence.serverCreationIdentifier,
            createdAt: now,
            expiresAt: receiptExpiresAt
        )
        do {
            try await receiptStore.persistZoneOwnershipReceipt(receipt)
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptStoreFailure
        }

        let durable = try await loadZoneReceipts(
            zoneName: authorization.zoneName,
            receiptStore: receiptStore
        )
        guard durable.count == 1, durable[0] == receipt else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptPersistenceNotConfirmed
        }
        return .temporaryZoneOwnershipPersisted
    }

    private static func cleanupTemporaryZone(
        authorization: CloudKitDevelopmentAuditAuthorization,
        now: Date,
        receiptStore: any CloudKitDevelopmentAuditReceiptStore,
        makeService: CloudKitDevelopmentAuditZoneServiceFactory
    ) async throws -> CloudKitDevelopmentAuditZoneCoordinatorResult {
        let receipts = try await loadZoneReceipts(
            zoneName: authorization.zoneName,
            receiptStore: receiptStore
        )
        guard !receipts.isEmpty else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .missingZoneReceipt
        }
        guard receipts.count == 1 else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .duplicateZoneReceipt
        }
        let receipt = receipts[0]
        try validateZoneReceipt(
            receipt,
            authorization: authorization,
            now: now
        )

        let service = try makeAuthorizedService(
            authorization: authorization,
            makeService: makeService
        )
        let before = try await fetchZone(
            authorization.zoneName,
            service: service
        )
        guard case .present(
            let observedZone,
            let serverCreationIdentifier
        ) = before,
              observedZone == authorization.zoneName,
              serverCreationIdentifier
                == receipt.serverCreationIdentifier else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptScopeMismatch
        }

        do {
            try await service.deleteZone(named: authorization.zoneName)
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .serviceOperationFailed
        }

        let after = try await fetchZone(
            authorization.zoneName,
            service: service
        )
        guard case .absent(let observedZone) = after,
              observedZone == authorization.zoneName else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .cleanupNotConfirmed
        }

        do {
            try await receiptStore.markZoneDeletionConfirmed(receipt)
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptStoreFailure
        }
        return .temporaryZoneDeletionConfirmed
    }

    private static func cleanupFixedManagedZone(
        authorization: CloudKitDevelopmentAuditAuthorization,
        now: Date,
        recordNames: [String],
        policy: CloudKitDevelopmentAuditFixedZoneCleanupPolicy,
        receiptStore: any CloudKitDevelopmentAuditReceiptStore,
        makeService: CloudKitDevelopmentAuditZoneServiceFactory
    ) async throws -> CloudKitDevelopmentAuditZoneCoordinatorResult {
        let receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
        do {
            receipts = try await receiptStore.recordOwnershipReceipts(
                zoneName: authorization.zoneName,
                recordNames: recordNames
            )
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptStoreFailure
        }
        let exactReceipts = try validateRecordReceipts(
            receipts,
            recordNames: recordNames,
            authorization: authorization,
            now: now,
            allowedRecordTypes: policy.allowedRecordTypes
        )

        let service = try makeAuthorizedService(
            authorization: authorization,
            makeService: makeService
        )
        let before = try await fetchRecords(
            recordNames,
            zoneName: authorization.zoneName,
            service: service
        )
        try validateFetchedRecordOwnership(
            before,
            receipts: exactReceipts,
            recordNames: recordNames,
            authorization: authorization,
            allowedRecordTypes: policy.allowedRecordTypes
        )

        let outcome: CloudKitDevelopmentAuditRecordDeletionOutcome
        do {
            outcome = try await service.deleteRecords(
                named: recordNames,
                inZone: authorization.zoneName
            )
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .serviceOperationFailed
        }
        guard outcome.zoneName == authorization.zoneName,
              outcome.requestedRecordNames == recordNames,
              outcome.deletedRecordNames == recordNames,
              outcome.failedRecordNames.isEmpty,
              outcome.unknownRecordNames.isEmpty else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .partialOrUnknownDeletion
        }

        let after = try await fetchRecords(
            recordNames,
            zoneName: authorization.zoneName,
            service: service
        )
        try validateRecordsAbsent(
            after,
            recordNames: recordNames,
            authorization: authorization
        )

        do {
            try await receiptStore.markRecordDeletionsConfirmed(exactReceipts)
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptStoreFailure
        }
        return .fixedRecordDeletionConfirmed(count: recordNames.count)
    }

    private static func validateZoneReceipt(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt,
        authorization: CloudKitDevelopmentAuditAuthorization,
        now: Date
    ) throws {
        guard receipt.createdAt <= now, now < receipt.expiresAt else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError.staleReceipt
        }
        guard receipt.containerIdentifier == authorization.containerIdentifier,
              receipt.environment.rawValue
                == CloudKitAuditEnvironment.development.rawValue,
              receipt.databaseScope.rawValue
                == CloudKitAuditDatabaseScope.privateDatabase.rawValue,
              receipt.accountAlias == authorization.accountAlias,
              receipt.teamIdentifier == authorization.teamIdentifier,
              receipt.deviceIdentifier == authorization.deviceIdentifier,
              receipt.runID == authorization.runID,
              receipt.zoneName == authorization.zoneName,
              receipt.taskOwnershipMarker
                == authorization.taskOwnershipMarker,
              isExactIdentity(receipt.serverCreationIdentifier) else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptScopeMismatch
        }
    }

    private static func validateRecordReceipts(
        _ receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt],
        recordNames: [String],
        authorization: CloudKitDevelopmentAuditAuthorization,
        now: Date,
        allowedRecordTypes: Set<String>
    ) throws -> [CloudKitDevelopmentAuditRecordOwnershipReceipt] {
        guard !receipts.isEmpty else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .missingRecordReceipt
        }
        let receiptNames = receipts.map(\.recordName)
        guard Set(receiptNames).count == receiptNames.count else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .duplicateRecordReceipt
        }
        guard receipts.count == recordNames.count,
              Set(receiptNames) == Set(recordNames) else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .missingRecordReceipt
        }

        let byName = Dictionary(uniqueKeysWithValues: receipts.map {
            ($0.recordName, $0)
        })
        var sorted: [CloudKitDevelopmentAuditRecordOwnershipReceipt] = []
        sorted.reserveCapacity(recordNames.count)
        for name in recordNames {
            guard let receipt = byName[name] else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .missingRecordReceipt
            }
            guard receipt.createdAt <= now, now < receipt.expiresAt else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .staleReceipt
            }
            guard receipt.containerIdentifier
                    == authorization.containerIdentifier,
                  receipt.environment.rawValue
                    == CloudKitAuditEnvironment.development.rawValue,
                  receipt.databaseScope.rawValue
                    == CloudKitAuditDatabaseScope.privateDatabase.rawValue,
                  receipt.accountAlias == authorization.accountAlias,
                  receipt.teamIdentifier == authorization.teamIdentifier,
                  receipt.deviceIdentifier == authorization.deviceIdentifier,
                  receipt.runID == authorization.runID,
                  receipt.zoneName == fixedManagedZoneName,
                  receipt.taskOwnershipMarker
                    == authorization.taskOwnershipMarker else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .receiptScopeMismatch
            }
            guard receipt.recordName != fixedNamespaceRecordName,
                  receipt.recordType != fixedNamespaceRecordName else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .namespacePreservationRequired
            }
            guard allowedRecordTypes.contains(receipt.recordType) else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .unsupportedRecordType
            }
            sorted.append(receipt)
        }
        return sorted
    }

    private static func validateFetchedRecordOwnership(
        _ observations: [CloudKitDevelopmentAuditRecordObservation],
        receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt],
        recordNames: [String],
        authorization: CloudKitDevelopmentAuditAuthorization,
        allowedRecordTypes: Set<String>
    ) throws {
        guard observations.count == recordNames.count else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .recordOwnershipMismatch
        }
        let receiptsByName = Dictionary(uniqueKeysWithValues: receipts.map {
            ($0.recordName, $0)
        })
        var observedNames = Set<String>()
        for observation in observations {
            guard case .present(let fetched) = observation,
                  observedNames.insert(fetched.recordName).inserted,
                  recordNames.contains(fetched.recordName),
                  let receipt = receiptsByName[fetched.recordName],
                  fetched.zoneName == authorization.zoneName,
                  fetched.recordName != fixedNamespaceRecordName,
                  fetched.recordType != fixedNamespaceRecordName,
                  allowedRecordTypes.contains(fetched.recordType),
                  fetched.recordType == receipt.recordType,
                  fetched.syntheticOwnerMarker
                    == authorization.taskOwnershipMarker,
                  fetched.syntheticOwnerMarker
                    == receipt.taskOwnershipMarker else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .recordOwnershipMismatch
            }
        }
        guard observedNames == Set(recordNames) else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .recordOwnershipMismatch
        }
    }

    private static func validateRecordsAbsent(
        _ observations: [CloudKitDevelopmentAuditRecordObservation],
        recordNames: [String],
        authorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        guard observations.count == recordNames.count else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .cleanupNotConfirmed
        }
        var absentNames = Set<String>()
        for observation in observations {
            guard case .absent(let zoneName, let recordName) = observation,
                  zoneName == authorization.zoneName,
                  recordName != fixedNamespaceRecordName,
                  recordNames.contains(recordName),
                  absentNames.insert(recordName).inserted else {
                throw CloudKitDevelopmentAuditZoneCoordinatorError
                    .cleanupNotConfirmed
            }
        }
        guard absentNames == Set(recordNames) else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .cleanupNotConfirmed
        }
    }

    private static func validateCleanupPolicy(
        _ policy: CloudKitDevelopmentAuditFixedZoneCleanupPolicy
    ) throws {
        let currentRecordTypes = try currentCodecCleanupRecordTypes()
        guard policy.policyVersion == currentCleanupPolicyVersion,
              policy.maximumRecordCount > 0,
              policy.allowedRecordTypes == currentRecordTypes else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .invalidCleanupPolicy
        }
    }

    private static func validateAndSortRecordNames(
        _ recordNames: [String],
        maximumRecordCount: Int
    ) throws -> [String] {
        guard !recordNames.isEmpty,
              recordNames.count <= maximumRecordCount else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .invalidRecordSet
        }
        guard recordNames.allSatisfy(isExactIdentity) else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .invalidRecordSet
        }
        guard !recordNames.contains(fixedNamespaceRecordName) else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .namespacePreservationRequired
        }
        let unique = Set(recordNames)
        guard unique.count == recordNames.count else {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .duplicateRecordName
        }
        return recordNames.sorted()
    }

    private static func loadZoneReceipts(
        zoneName: String,
        receiptStore: any CloudKitDevelopmentAuditReceiptStore
    ) async throws -> [CloudKitDevelopmentAuditZoneOwnershipReceipt] {
        do {
            return try await receiptStore.zoneOwnershipReceipts(
                zoneName: zoneName
            )
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .receiptStoreFailure
        }
    }

    private static func makeAuthorizedService(
        authorization: CloudKitDevelopmentAuditAuthorization,
        makeService: CloudKitDevelopmentAuditZoneServiceFactory
    ) throws -> any CloudKitDevelopmentAuditZoneService {
        do {
            return try makeService(authorization)
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .serviceConstructionFailed
        }
    }

    private static func fetchZone(
        _ zoneName: String,
        service: any CloudKitDevelopmentAuditZoneService
    ) async throws -> CloudKitDevelopmentAuditZoneObservation {
        do {
            return try await service.fetchZone(named: zoneName)
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .serviceOperationFailed
        }
    }

    private static func fetchRecords(
        _ recordNames: [String],
        zoneName: String,
        service: any CloudKitDevelopmentAuditZoneService
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation] {
        do {
            return try await service.fetchRecords(
                named: recordNames,
                inZone: zoneName
            )
        } catch {
            throw CloudKitDevelopmentAuditZoneCoordinatorError
                .serviceOperationFailed
        }
    }

    private static func isExactIdentity(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumIdentityByteCount
            && value == value.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
    }
}

