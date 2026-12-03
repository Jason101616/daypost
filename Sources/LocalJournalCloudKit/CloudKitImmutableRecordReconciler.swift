import CloudKit
import Foundation

public enum CloudKitImmutableRecordCollisionReason: Equatable, Sendable {
    case recordNameMismatch
    case logicalDigestMismatch
    case recordTypeMismatch
    case payloadDigestMismatch
}

public enum CloudKitImmutableRecordRejectionReason: Equatable, Sendable {
    case zoneMismatch
    case accountGenerationMismatch
    case accountScopeMismatch
    case malformedRecord
}

public enum CloudKitImmutableRecordReconciliationDecision: Equatable, Sendable {
    case attachExisting(recordName: String)
    case quarantine(
        recordName: String,
        reason: CloudKitImmutableRecordCollisionReason
    )
    case rejected(CloudKitImmutableRecordRejectionReason)
}

public enum CloudKitImmutableRecordConflictAction: Equatable, Sendable {
    case fetchAndCompare(zoneName: String, recordName: String)
    case reject(CloudKitImmutableRecordRejectionReason)
}

public struct CloudKitImmutableRecordConflictPlan: Equatable, Sendable {
    public let nextAction: CloudKitImmutableRecordConflictAction
    public let allowsSaveBeforeComparison: Bool
    public let allowsOverwrite: Bool

    public init(nextAction: CloudKitImmutableRecordConflictAction) {
        self.nextAction = nextAction
        allowsSaveBeforeComparison = false
        allowsOverwrite = false
    }
}

/// Compares immutable in-memory values after a server collision. It never
/// returns an overwrite instruction and performs no fetch or save itself.
public struct CloudKitImmutableRecordReconciler {
    public let codec: CloudKitRecordCodec
    public let currentAccountSession: CloudKitAccountSessionFence
    public let expectedZoneID: CKRecordZone.ID

    public init(
        codec: CloudKitRecordCodec,
        currentAccountSession: CloudKitAccountSessionFence,
        expectedZoneID: CKRecordZone.ID
    ) {
        self.codec = codec
        self.currentAccountSession = currentAccountSession
        self.expectedZoneID = expectedZoneID
    }

    public func reconcile(
        localRecord: CKRecord,
        serverRecord: CKRecord,
        serverAccountSession: CloudKitAccountSessionFence
    ) -> CloudKitImmutableRecordReconciliationDecision {
        if serverAccountSession.generation != currentAccountSession.generation {
            return .rejected(.accountGenerationMismatch)
        }
        if serverAccountSession.accountScopeDigest
            != currentAccountSession.accountScopeDigest {
            return .rejected(.accountScopeMismatch)
        }
        guard localRecord.recordID.zoneID == expectedZoneID,
              serverRecord.recordID.zoneID == expectedZoneID else {
            return .rejected(.zoneMismatch)
        }
        guard localRecord.recordID.recordName
                == serverRecord.recordID.recordName else {
            return .quarantine(
                recordName: serverRecord.recordID.recordName,
                reason: .recordNameMismatch
            )
        }
        guard localRecord.recordType == serverRecord.recordType else {
            return .quarantine(
                recordName: serverRecord.recordID.recordName,
                reason: .recordTypeMismatch
            )
        }

        let localMaterial: CloudKitRecordMaterial
        let serverMaterial: CloudKitRecordMaterial
        do {
            guard case .decoded(let local) = try codec.decode(localRecord),
                  case .decoded(let server) = try codec.decode(serverRecord) else {
                return .rejected(.malformedRecord)
            }
            localMaterial = local
            serverMaterial = server
        } catch {
            return .rejected(.malformedRecord)
        }
        guard localMaterial.component == serverMaterial.component else {
            return .quarantine(
                recordName: serverRecord.recordID.recordName,
                reason: .logicalDigestMismatch
            )
        }
        guard localMaterial.payload == serverMaterial.payload else {
            return .quarantine(
                recordName: serverRecord.recordID.recordName,
                reason: .payloadDigestMismatch
            )
        }
        return .attachExisting(recordName: serverRecord.recordID.recordName)
    }

    public func planAfterServerRecordChanged(
        localRecord: CKRecord,
        callbackAccountSession: CloudKitAccountSessionFence
    ) -> CloudKitImmutableRecordConflictPlan {
        guard callbackAccountSession.generation
                == currentAccountSession.generation else {
            return CloudKitImmutableRecordConflictPlan(
                nextAction: .reject(.accountGenerationMismatch)
            )
        }
        guard callbackAccountSession.accountScopeDigest
                == currentAccountSession.accountScopeDigest else {
            return CloudKitImmutableRecordConflictPlan(
                nextAction: .reject(.accountScopeMismatch)
            )
        }
        guard localRecord.recordID.zoneID == expectedZoneID else {
            return CloudKitImmutableRecordConflictPlan(
                nextAction: .reject(.zoneMismatch)
            )
        }
        return CloudKitImmutableRecordConflictPlan(
            nextAction: .fetchAndCompare(
                zoneName: expectedZoneID.zoneName,
                recordName: localRecord.recordID.recordName
            )
        )
    }
}
