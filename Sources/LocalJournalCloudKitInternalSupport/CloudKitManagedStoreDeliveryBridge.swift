import Foundation
import LocalJournalCore

import LocalJournalCloudKit
public enum CloudKitManagedStoreDeliveryBridgeError:
    Error,
    Equatable,
    Sendable
{
    case invalidConfiguration
    case callbackScopeMismatch
    case managedAuthorityMismatch
    case duplicateManagedAuthority
    case callbackAuthorityMismatch
    case timestampInvalid
    case retryScheduleOverflow
}

private struct CloudKitManagedStoreAuthorityIdentity: Hashable {
    let namespaceID: String
    let changeID: String
    let operationID: String
    let ownerKind: Int
    let ownerDigest: String
    let logicalDigest: String
    let recordType: String
    let recordName: String
    let eventHash: String?
    let accountScopeDigest: String
    let engineGeneration: Int64
    let attemptCount: Int64
    let leaseToken: String

    init(_ change: JournalManagedPendingRemoteChange) {
        namespaceID = change.namespaceID
        changeID = change.changeID
        operationID = change.operationID
        ownerKind = change.ownerKind.rawValue
        ownerDigest = change.ownerDigest
        logicalDigest = change.logicalDigest
        recordType = change.recordType
        recordName = change.recordName
        eventHash = change.eventHash
        accountScopeDigest = change.lease.accountScopeDigest
        engineGeneration = change.lease.engineGeneration
        attemptCount = change.lease.attemptCount
        leaseToken = change.lease.token
    }
}

/// Converts exact durable SQLite delivery leases into CKSyncEngine due work and
/// expands each accepted transport callback back to every owner requirement in
/// one managed-store result transaction. It owns no CloudKit service object.
public actor CloudKitManagedStoreDeliveryBridge {
    public typealias Claim = @Sendable (
        _ accountScopeDigest: String,
        _ engineGeneration: Int64,
        _ nowMilliseconds: Int64,
        _ leaseDurationMilliseconds: Int64,
        _ maximumOperationCount: Int
    ) async throws -> [JournalManagedPendingRemoteChange]

    public typealias Apply = @Sendable (
        _ results: [JournalManagedRemoteRecordResult]
    ) async throws -> Void

    public nonisolated let scope: CloudKitSyncEngineServiceScope
    public nonisolated let leaseDurationMilliseconds: Int64
    public nonisolated let maximumOperationCount: Int

    private let nowMilliseconds: @Sendable () -> Int64
    private let claim: Claim
    private let apply: Apply
    private var currentPendingByRecordName: [String: PendingRemoteChange] = [:]
    private var managedAuthoritiesByPending:
        [PendingRemoteChange: [JournalManagedPendingRemoteChange]] = [:]

    public init(
        scope: CloudKitSyncEngineServiceScope,
        leaseDurationMilliseconds: Int64,
        maximumOperationCount: Int,
        nowMilliseconds: @escaping @Sendable () -> Int64,
        claim: @escaping Claim,
        apply: @escaping Apply
    ) {
        self.scope = scope
        self.leaseDurationMilliseconds = leaseDurationMilliseconds
        self.maximumOperationCount = maximumOperationCount
        self.nowMilliseconds = nowMilliseconds
        self.claim = claim
        self.apply = apply
    }

    public func duePendingChanges(
        callbackScope: CloudKitSyncEngineServiceScope
    ) async throws -> [CloudKitConcreteDuePendingChange] {
        guard callbackScope == scope else {
            throw CloudKitManagedStoreDeliveryBridgeError.callbackScopeMismatch
        }
        guard leaseDurationMilliseconds > 0,
              maximumOperationCount > 0,
              scope.engineGeneration > 0 else {
            throw CloudKitManagedStoreDeliveryBridgeError.invalidConfiguration
        }
        let observedAt = nowMilliseconds()
        guard observedAt >= 0 else {
            throw CloudKitManagedStoreDeliveryBridgeError.timestampInvalid
        }

        let claimed = try await claim(
            scope.accountSession.accountScopeDigest,
            scope.engineGeneration,
            observedAt,
            leaseDurationMilliseconds,
            maximumOperationCount
        )

        var grouped: [PendingRemoteChange: [JournalManagedPendingRemoteChange]] = [:]
        var uniqueByRecordName: [String: PendingRemoteChange] = [:]
        var seenManagedAuthorities =
            Set<CloudKitManagedStoreAuthorityIdentity>()
        for managed in claimed {
            guard seenManagedAuthorities.insert(
                CloudKitManagedStoreAuthorityIdentity(managed)
            ).inserted else {
                throw CloudKitManagedStoreDeliveryBridgeError
                    .duplicateManagedAuthority
            }
            let pending = try pendingRemoteChange(from: managed)
            let recordName = pending.binding.opaqueRecordName
            if let existing = uniqueByRecordName[recordName],
               existing != pending {
                throw CloudKitManagedStoreDeliveryBridgeError
                    .duplicateManagedAuthority
            }
            uniqueByRecordName[recordName] = pending
            grouped[pending, default: []].append(managed)
        }

        let pendingChanges = uniqueByRecordName.values.sorted {
            $0.binding.opaqueRecordName < $1.binding.opaqueRecordName
        }
        for pending in pendingChanges {
            let recordName = pending.binding.opaqueRecordName
            if let previous = currentPendingByRecordName[recordName],
               previous != pending {
                managedAuthoritiesByPending.removeValue(forKey: previous)
            }
            currentPendingByRecordName[recordName] = pending
            managedAuthoritiesByPending[pending] =
                (grouped[pending] ?? []).sorted(by: Self.managedAuthorityOrder)
        }

        return pendingChanges.map {
            CloudKitConcreteDuePendingChange(
                action: .save,
                namespaceID: scope.namespaceID,
                accountScopeDigest: scope.accountSession.accountScopeDigest,
                zoneName: scope.zoneName,
                change: $0
            )
        }
    }

    public func applyOutboundResults(
        _ results: [RemoteRecordResult]
    ) async throws {
        guard !results.isEmpty else { return }
        let observedAt = nowMilliseconds()
        guard observedAt >= 0 else {
            throw CloudKitManagedStoreDeliveryBridgeError.timestampInvalid
        }

        var seenRecordNames = Set<String>()
        var managedResults: [JournalManagedRemoteRecordResult] = []
        for result in results.sorted(by: {
            $0.binding.opaqueRecordName < $1.binding.opaqueRecordName
        }) {
            let recordName = result.binding.opaqueRecordName
            guard seenRecordNames.insert(recordName).inserted,
                  let pending = currentPendingByRecordName[recordName],
                  pending.binding == result.binding,
                  result.callbackAccountGeneration
                    == scope.accountSession.generation,
                  pending.binding.accountGeneration
                    == scope.accountSession.generation,
                  pending.attempt == result.attempt,
                  pending.leaseToken == result.leaseToken,
                  let authorities = managedAuthoritiesByPending[pending],
                  !authorities.isEmpty else {
                throw CloudKitManagedStoreDeliveryBridgeError
                    .callbackAuthorityMismatch
            }

            let disposition = try managedDisposition(
                result.outcome,
                attempt: result.attempt,
                observedAtMilliseconds: observedAt
            )
            managedResults.append(
                contentsOf: authorities.map {
                    JournalManagedRemoteRecordResult(
                        change: $0,
                        disposition: disposition,
                        observedAtMilliseconds: observedAt
                    )
                }
            )
        }
        try await apply(managedResults)
    }

    private func pendingRemoteChange(
        from managed: JournalManagedPendingRemoteChange
    ) throws -> PendingRemoteChange {
        guard managed.namespaceID == scope.namespaceID,
              managed.lease.accountScopeDigest
                == scope.accountSession.accountScopeDigest,
              managed.lease.engineGeneration == scope.engineGeneration,
              managed.lease.attemptCount > 0,
              managed.lease.attemptCount <= Int64(UInt32.max),
              Self.isCanonicalDigest(managed.operationLogicalDigest),
              Self.isCanonicalDigest(managed.operationSemanticDigest),
              !managed.changeID.isEmpty,
              let operationID = UUID(uuidString: managed.operationID),
              operationID.uuidString.lowercased() == managed.operationID,
              let leaseUUID = UUID(uuidString: managed.lease.token),
              leaseUUID.uuidString.lowercased() == managed.lease.token,
              let componentKind = Self.componentKind(
                forExactRecordType: managed.recordType
              ) else {
            throw CloudKitManagedStoreDeliveryBridgeError
                .managedAuthorityMismatch
        }
        do {
            let component = try SyncComponentID(
                kind: componentKind,
                logicalDigest: managed.logicalDigest
            )
            let binding = try SyncRecordBinding(
                component: component,
                opaqueRecordName: managed.recordName,
                accountGeneration: scope.accountSession.generation
            )
            return PendingRemoteChange(
                operationID: operationID,
                semanticDigest: managed.operationSemanticDigest,
                binding: binding,
                attempt: UInt32(managed.lease.attemptCount),
                leaseToken: SyncAttemptLeaseToken(leaseUUID)
            )
        } catch {
            throw CloudKitManagedStoreDeliveryBridgeError
                .managedAuthorityMismatch
        }
    }

    private func managedDisposition(
        _ outcome: RemoteRecordOutcome,
        attempt: UInt32,
        observedAtMilliseconds: Int64
    ) throws -> JournalManagedRemoteRecordDisposition {
        switch outcome {
        case .success:
            return .success(serverChangeTag: nil)
        case .failure(let failure):
            let decision = JournalCloudKitFailurePolicy.decision(
                for: failure,
                currentTick: UInt64(observedAtMilliseconds),
                attempt: attempt,
                requestedJitterTicks: 0
            )
            let failureClass = Self.managedFailureClass(failure)
            switch decision.disposition {
            case .retryScheduled(let tick),
                 .tokenRefetchRequired(let tick):
                guard tick <= UInt64(Int64.max) else {
                    throw CloudKitManagedStoreDeliveryBridgeError
                        .retryScheduleOverflow
                }
                return .retryable(
                    failure: failureClass,
                    nextAttemptAtMilliseconds: Int64(tick)
                )
            case .accountActionRequired,
                 .quotaBlocked,
                 .remoteResetRequired,
                 .quarantined:
                return .terminal(failure: failureClass)
            }
        }
    }

    private static func componentKind(
        forExactRecordType recordType: String
    ) -> SyncComponentKind? {
        for kind in SyncComponentKind.allCases {
            if let allowedType = try? CloudKitRecordCodec.recordType(for: kind),
               allowedType == recordType {
                return kind
            }
        }
        return nil
    }

    private static func managedFailureClass(
        _ failure: SyncTransportFailure
    ) -> JournalManagedRemoteFailureClass {
        switch failure {
        case .networkUnavailable: return .networkUnavailable
        case .networkFailure: return .networkFailure
        case .serviceUnavailable: return .serviceUnavailable
        case .requestRateLimited: return .rateLimited
        case .zoneBusy: return .zoneBusy
        case .partialFailure: return .partialFailure
        case .changeTokenExpired: return .changeTokenExpired
        case .serverRecordChanged: return .serverRecordChanged
        case .quotaExceeded: return .quotaExceeded
        case .notAuthenticated: return .notAuthenticated
        case .accountTemporarilyUnavailable:
            return .accountTemporarilyUnavailable
        case .restricted: return .restrictedOrPermissionFailure
        case .zoneNotFound, .userDeletedZone: return .zoneNotFound
        case .limitExceeded: return .limitExceeded
        case .assetNotAvailable: return .assetUnavailable
        case .missingStagedFile: return .missingLocalAsset
        case .unknown: return .unknown
        }
    }

    private static func managedAuthorityOrder(
        _ lhs: JournalManagedPendingRemoteChange,
        _ rhs: JournalManagedPendingRemoteChange
    ) -> Bool {
        if lhs.ownerKind.rawValue != rhs.ownerKind.rawValue {
            return lhs.ownerKind.rawValue < rhs.ownerKind.rawValue
        }
        if lhs.ownerDigest != rhs.ownerDigest {
            return lhs.ownerDigest < rhs.ownerDigest
        }
        return lhs.logicalDigest < rhs.logicalDigest
    }

    private static func isCanonicalDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

extension CloudKitManagedStoreDeliveryBridgeError:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        let name: String
        switch self {
        case .invalidConfiguration: name = "invalidConfiguration"
        case .callbackScopeMismatch: name = "callbackScopeMismatch"
        case .managedAuthorityMismatch: name = "managedAuthorityMismatch"
        case .duplicateManagedAuthority: name = "duplicateManagedAuthority"
        case .callbackAuthorityMismatch: name = "callbackAuthorityMismatch"
        case .timestampInvalid: name = "timestampInvalid"
        case .retryScheduleOverflow: name = "retryScheduleOverflow"
        }
        return "CloudKitManagedStoreDeliveryBridgeError.\(name)"
    }

    public var debugDescription: String { description }
}

