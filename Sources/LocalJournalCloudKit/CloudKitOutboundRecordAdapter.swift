import CloudKit
import Foundation
import LocalJournalCore

public enum CloudKitOutboundPreparationBlockReason: Equatable, Sendable {
    case namespacePublishBlocked(CloudKitNamespaceBootstrapFailure)
    case componentBindingMismatch
    case opaqueRecordNameMismatch
    case accountGenerationMismatch
}

public struct CloudKitOutboundPreparedRecord {
    public let change: PendingRemoteChange
    public let material: CloudKitRecordMaterial
    public let record: CKRecord
}

public enum CloudKitOutboundPreparationDecision {
    case prepared(CloudKitOutboundPreparedRecord)
    case blocked(CloudKitOutboundPreparationBlockReason)
}

public enum CloudKitOutboundServiceResult {
    case saved(CKRecord)
    case failed(any Error)
}

public enum CloudKitOutboundCallbackDecision: Equatable, Sendable {
    case accepted(RemoteRecordResult)
    case rejectedRecordName(String)
    case rejectedRecordType(String)
    case rejectedStaleAttempt(String)
    case rejectedStaleGeneration(String)
    case rejectedAccountScope(String)
}

/// Converts transport-neutral pending work to one immutable CKRecord and
/// converts one per-record callback back only after every exact fence passes.
public struct CloudKitOutboundRecordAdapter {
    public let codec: CloudKitRecordCodec
    public let currentSession: CloudKitAccountSessionFence
    public let namespaceBindingState: CloudKitNamespaceBindingState
    public let fixedNamespaceAcknowledged: Bool
    public let confirmedAddressingKey: Data?

    public init(
        codec: CloudKitRecordCodec,
        currentSession: CloudKitAccountSessionFence,
        namespaceBindingState: CloudKitNamespaceBindingState,
        fixedNamespaceAcknowledged: Bool,
        confirmedAddressingKey: Data?
    ) {
        self.codec = codec
        self.currentSession = currentSession
        self.namespaceBindingState = namespaceBindingState
        self.fixedNamespaceAcknowledged = fixedNamespaceAcknowledged
        self.confirmedAddressingKey = confirmedAddressingKey
    }

    public func prepare(
        change: PendingRemoteChange,
        material: CloudKitRecordMaterial
    ) throws -> CloudKitOutboundPreparationDecision {
        let authorization = CloudKitNamespaceBootstrapPolicy
            .authorizeCanonicalPublish(
                bindingState: namespaceBindingState,
                currentSession: currentSession,
                fixedNamespaceAcknowledged: fixedNamespaceAcknowledged,
                confirmedAddressingKey: confirmedAddressingKey
            )
        guard case .authorized = authorization else {
            guard case .blocked(let reason) = authorization else {
                preconditionFailure("Unknown namespace authorization state")
            }
            return .blocked(.namespacePublishBlocked(reason))
        }
        guard change.binding.accountGeneration == currentSession.generation else {
            return .blocked(.accountGenerationMismatch)
        }
        guard material.component == change.binding.component else {
            return .blocked(.componentBindingMismatch)
        }
        guard material.opaqueRecordName
                == change.binding.opaqueRecordName else {
            return .blocked(.opaqueRecordNameMismatch)
        }
        return .prepared(
            CloudKitOutboundPreparedRecord(
                change: change,
                material: material,
                record: try codec.encode(material)
            )
        )
    }

    public func callback(
        prepared: CloudKitOutboundPreparedRecord,
        currentChange: PendingRemoteChange,
        callbackSession: CloudKitAccountSessionFence,
        serviceResult: CloudKitOutboundServiceResult
    ) -> CloudKitOutboundCallbackDecision {
        let recordName = prepared.change.binding.opaqueRecordName
        guard callbackSession.generation == currentSession.generation,
              currentChange.binding.accountGeneration
                == currentSession.generation else {
            return .rejectedStaleGeneration(recordName)
        }
        guard callbackSession.accountScopeDigest
                == currentSession.accountScopeDigest else {
            return .rejectedAccountScope(recordName)
        }
        guard prepared.change.binding == currentChange.binding,
              prepared.change.operationID == currentChange.operationID,
              prepared.change.semanticDigest == currentChange.semanticDigest,
              prepared.change.attempt == currentChange.attempt,
              prepared.change.leaseToken == currentChange.leaseToken else {
            return .rejectedStaleAttempt(recordName)
        }

        let outcome: RemoteRecordOutcome
        switch serviceResult {
        case .saved(let record):
            guard record.recordID == prepared.record.recordID else {
                return .rejectedRecordName(record.recordID.recordName)
            }
            guard record.recordType == prepared.record.recordType else {
                return .rejectedRecordType(record.recordType)
            }
            outcome = .success
        case .failed(let error):
            outcome = .failure(
                CloudKitTransportFailureClassifier.classify(error)
            )
        }

        let gateDecision = CloudKitRecordCallbackGate(
            currentSession: currentSession
        ).result(
            for: currentChange,
            savedRecordName: prepared.record.recordID.recordName,
            callbackSession: callbackSession,
            outcome: outcome
        )
        switch gateDecision {
        case .accepted(let result):
            return .accepted(result)
        case .rejectedRecordName(let name):
            return .rejectedRecordName(name)
        case .rejectedStaleGeneration(let name):
            return .rejectedStaleGeneration(name)
        case .rejectedAccountScope(let name):
            return .rejectedAccountScope(name)
        }
    }
}
