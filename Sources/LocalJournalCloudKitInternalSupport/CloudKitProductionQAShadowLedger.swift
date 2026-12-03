import Foundation
import LocalJournalCloudKit
import LocalJournalCore

public enum CloudKitProductionQAShadowLedgerError:
    Error,
    Equatable,
    Sendable
{
    case publishAuthorizationRequired
    case namespaceNotBound
    case namespaceAcknowledgementMismatch
    case nonTextComponentForbidden
    case serviceScopeMismatch
    case scopeMismatch
    case corruptSnapshot
}

public struct CloudKitProductionQAShadowLedgerScope:
    Hashable,
    Codable,
    Sendable
{
    public let containerIdentifier: String
    public let accountAlias: String
    public let runID: UUID
    public let taskOwnershipMarker: String
    public let zoneName: String
    public let namespaceID: String
    public let schemaDeploymentReceiptDigest: String
    public let accountSession: CloudKitAccountSessionFence
    public let engineGeneration: Int64

    public init(
        containerIdentifier: String,
        accountAlias: String,
        runID: UUID,
        taskOwnershipMarker: String,
        zoneName: String,
        namespaceID: String,
        schemaDeploymentReceiptDigest: String,
        accountSession: CloudKitAccountSessionFence,
        engineGeneration: Int64
    ) throws {
        let normalizedNamespace = namespaceID.lowercased()
        let normalizedReceipt =
            schemaDeploymentReceiptDigest.lowercased()
        guard !containerIdentifier.isEmpty,
              !accountAlias.isEmpty,
              taskOwnershipMarker
                == "localjournal.production-qa." + runID.uuidString,
              zoneName
                == CloudKitProductionQAShadowGuard.fixedManagedZoneName,
              Self.isDigest(normalizedNamespace),
              Self.isDigest(normalizedReceipt),
              engineGeneration > 0 else {
            throw CloudKitProductionQAShadowLedgerError.scopeMismatch
        }
        self.containerIdentifier = containerIdentifier
        self.accountAlias = accountAlias
        self.runID = runID
        self.taskOwnershipMarker = taskOwnershipMarker
        self.zoneName = zoneName
        self.namespaceID = normalizedNamespace
        self.schemaDeploymentReceiptDigest = normalizedReceipt
        self.accountSession = accountSession
        self.engineGeneration = engineGeneration
    }

    private enum CodingKeys: String, CodingKey {
        case containerIdentifier
        case accountAlias
        case runID
        case taskOwnershipMarker
        case zoneName
        case namespaceID
        case schemaDeploymentReceiptDigest
        case accountSession
        case engineGeneration
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            containerIdentifier: container.decode(
                String.self,
                forKey: .containerIdentifier
            ),
            accountAlias: container.decode(
                String.self,
                forKey: .accountAlias
            ),
            runID: container.decode(UUID.self, forKey: .runID),
            taskOwnershipMarker: container.decode(
                String.self,
                forKey: .taskOwnershipMarker
            ),
            zoneName: container.decode(String.self, forKey: .zoneName),
            namespaceID: container.decode(
                String.self,
                forKey: .namespaceID
            ),
            schemaDeploymentReceiptDigest: container.decode(
                String.self,
                forKey: .schemaDeploymentReceiptDigest
            ),
            accountSession: container.decode(
                CloudKitAccountSessionFence.self,
                forKey: .accountSession
            ),
            engineGeneration: container.decode(
                Int64.self,
                forKey: .engineGeneration
            )
        )
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

public enum CloudKitProductionQAShadowLedgerBindingState:
    String,
    Hashable,
    Codable,
    Sendable
{
    case bindingPrepared
    case boundVerified
}

public struct CloudKitProductionQAShadowLedgerDiagnostic:
    Equatable,
    Codable,
    Sendable
{
    public let snapshotVersion: Int
    public let bindingState:
        CloudKitProductionQAShadowLedgerBindingState
    public let operationCount: Int
    public let requiredComponentCount: Int
    public let acknowledgedComponentCount: Int
}

/// A restartable, content-free outbox ledger for an explicitly authorized
/// one-run Production-QA shadow fixture. It performs no CloudKit or file I/O
/// and cannot change shipping application authority.
public struct CloudKitProductionQAShadowLedger:
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    private static let snapshotVersion = 1

    public private(set) var bindingState:
        CloudKitProductionQAShadowLedgerBindingState
    public let scope: CloudKitProductionQAShadowLedgerScope

    private let authorizedNamespaceAcknowledgementDigest: String
    private var namespaceAcknowledgementDigest: String?
    private var outbox: JournalSyncOutbox

    public init(
        authorization: CloudKitProductionQAShadowAuthorization,
        scope: CloudKitProductionQAShadowLedgerScope
    ) throws {
        guard authorization.authorizesLedgerScope(scope) else {
            throw CloudKitProductionQAShadowLedgerError
                .publishAuthorizationRequired
        }
        guard let authorizedDigest =
                authorization.ledgerServerAcknowledgementDigest,
              Self.isDigest(authorizedDigest) else {
            throw CloudKitProductionQAShadowLedgerError
                .publishAuthorizationRequired
        }
        self.bindingState = .bindingPrepared
        self.scope = scope
        self.authorizedNamespaceAcknowledgementDigest =
            authorizedDigest
        self.namespaceAcknowledgementDigest = nil
        self.outbox = JournalSyncOutbox()
    }

    public init(
        restoring data: Data,
        authorization: CloudKitProductionQAShadowAuthorization,
        expectedScope: CloudKitProductionQAShadowLedgerScope
    ) throws {
        let snapshot: Snapshot
        do {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        } catch {
            throw CloudKitProductionQAShadowLedgerError.corruptSnapshot
        }
        guard snapshot.version == Self.snapshotVersion else {
            throw CloudKitProductionQAShadowLedgerError.corruptSnapshot
        }
        guard snapshot.scope == expectedScope else {
            throw CloudKitProductionQAShadowLedgerError.scopeMismatch
        }
        guard authorization.authorizesLedgerScope(snapshot.scope) else {
            throw CloudKitProductionQAShadowLedgerError
                .publishAuthorizationRequired
        }
        guard let authorizedDigest =
                authorization.ledgerServerAcknowledgementDigest,
              Self.isDigest(authorizedDigest),
              authorizedDigest
                == snapshot.authorizedNamespaceAcknowledgementDigest else {
            throw CloudKitProductionQAShadowLedgerError
                .publishAuthorizationRequired
        }

        self.bindingState = snapshot.bindingState
        self.scope = snapshot.scope
        self.authorizedNamespaceAcknowledgementDigest =
            snapshot.authorizedNamespaceAcknowledgementDigest
        self.namespaceAcknowledgementDigest =
            snapshot.namespaceAcknowledgementDigest
        self.outbox = snapshot.outbox

        guard validatesPersistedState(),
              (try? snapshotData()) == data else {
            throw CloudKitProductionQAShadowLedgerError.corruptSnapshot
        }
    }

    public mutating func markNamespaceBound(
        _ acknowledgement: CloudKitProductionQANamespaceAcknowledgement
    ) throws {
        guard acknowledgementMatchesScope(acknowledgement) else {
            throw CloudKitProductionQAShadowLedgerError
                .namespaceAcknowledgementMismatch
        }
        if let existing = namespaceAcknowledgementDigest,
           existing != acknowledgement.serverAcknowledgementDigest {
            throw CloudKitProductionQAShadowLedgerError
                .namespaceAcknowledgementMismatch
        }
        namespaceAcknowledgementDigest =
            acknowledgement.serverAcknowledgementDigest
        bindingState = .boundVerified
    }

    @discardableResult
    public mutating func enqueue(
        envelope: SyncOperationEnvelope,
        bindings: [SyncRecordBinding]
    ) throws -> Bool {
        try requireBoundNamespace()
        guard envelope.namespaceDigest == scope.namespaceID,
              envelope.accountGeneration
                == scope.accountSession.generation else {
            throw CloudKitProductionQAShadowLedgerError.scopeMismatch
        }
        guard envelope.requiredComponents.allSatisfy({
            Self.isAllowedComponentKind($0.kind)
        }),
        bindings.allSatisfy({
            Self.isAllowedComponentKind($0.component.kind)
        }) else {
            throw CloudKitProductionQAShadowLedgerError
                .nonTextComponentForbidden
        }
        return try outbox.enqueue(
            envelope: envelope,
            bindings: bindings
        )
    }

    public mutating func prepareBatch(
        currentTick: UInt64,
        currentScope: CloudKitSyncEngineServiceScope,
        limit: Int
    ) throws -> [PendingRemoteChange] {
        try requireBoundNamespace()
        try validate(currentScope)
        return outbox.prepareBatch(
            currentTick: currentTick,
            accountGeneration: scope.accountSession.generation,
            limit: limit
        )
    }

    @discardableResult
    public mutating func apply(
        results: [RemoteRecordResult],
        currentTick: UInt64,
        currentScope: CloudKitSyncEngineServiceScope
    ) throws -> [JournalSyncResultApplication] {
        try requireBoundNamespace()
        try validate(currentScope)
        return outbox.apply(
            results: results,
            currentTick: currentTick,
            accountGeneration: scope.accountSession.generation
        )
    }

    public func status(
        operationID: UUID
    ) -> JournalRemoteDurabilityStatus? {
        outbox.status(operationID: operationID)
    }

    public func acknowledgedComponents(
        operationID: UUID
    ) -> Set<SyncComponentID> {
        outbox.acknowledgedComponents(operationID: operationID)
    }

    public func isOperationFullyAcknowledged(
        _ operationID: UUID
    ) -> Bool {
        outbox.status(operationID: operationID) == .acknowledged
    }

    public func requiredComponentCount(operationID: UUID) -> Int {
        outbox.operations.first(where: {
            $0.envelope.operationID == operationID
        })?.envelope.requiredComponents.count ?? 0
    }

    public var diagnostic: CloudKitProductionQAShadowLedgerDiagnostic {
        CloudKitProductionQAShadowLedgerDiagnostic(
            snapshotVersion: Self.snapshotVersion,
            bindingState: bindingState,
            operationCount: outbox.operations.count,
            requiredComponentCount: outbox.operations.reduce(0) {
                $0 + $1.envelope.requiredComponents.count
            },
            acknowledgedComponentCount: outbox.operations.reduce(0) {
                $0 + $1.components.filter {
                    $0.state == .acknowledged
                }.count
            }
        )
    }

    public func snapshotData() throws -> Data {
        try Self.encoder.encode(
            Snapshot(
                version: Self.snapshotVersion,
                bindingState: bindingState,
                scope: scope,
                authorizedNamespaceAcknowledgementDigest:
                    authorizedNamespaceAcknowledgementDigest,
                namespaceAcknowledgementDigest:
                    namespaceAcknowledgementDigest,
                outbox: outbox
            )
        )
    }

    public var description: String {
        "CloudKitProductionQAShadowLedger(redacted)"
    }

    public var debugDescription: String { description }

    private struct Snapshot: Codable {
        let version: Int
        let bindingState:
            CloudKitProductionQAShadowLedgerBindingState
        let scope: CloudKitProductionQAShadowLedgerScope
        let authorizedNamespaceAcknowledgementDigest: String
        let namespaceAcknowledgementDigest: String?
        let outbox: JournalSyncOutbox
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private func acknowledgementMatchesScope(
        _ acknowledgement: CloudKitProductionQANamespaceAcknowledgement
    ) -> Bool {
        acknowledgement.containerIdentifier == scope.containerIdentifier
            && acknowledgement.accountAlias == scope.accountAlias
            && acknowledgement.zoneName == scope.zoneName
            && acknowledgement.namespaceID == scope.namespaceID
            && acknowledgement.runID == scope.runID
            && acknowledgement.schemaDeploymentReceiptDigest
                == scope.schemaDeploymentReceiptDigest
            && Self.isDigest(
                acknowledgement.serverAcknowledgementDigest
            )
            && acknowledgement.serverAcknowledgementDigest
                == authorizedNamespaceAcknowledgementDigest
    }

    private func requireBoundNamespace() throws {
        guard bindingState == .boundVerified,
              let namespaceAcknowledgementDigest,
              Self.isDigest(namespaceAcknowledgementDigest) else {
            throw CloudKitProductionQAShadowLedgerError.namespaceNotBound
        }
    }

    private func validate(
        _ currentScope: CloudKitSyncEngineServiceScope
    ) throws {
        guard currentScope.namespaceID == scope.namespaceID,
              currentScope.accountSession == scope.accountSession,
              currentScope.zoneName == scope.zoneName,
              currentScope.engineGeneration
                == scope.engineGeneration else {
            throw CloudKitProductionQAShadowLedgerError
                .serviceScopeMismatch
        }
    }

    private func validatesPersistedState() -> Bool {
        let hasBoundDigest =
            namespaceAcknowledgementDigest.map(Self.isDigest) ?? false
        guard Self.isDigest(authorizedNamespaceAcknowledgementDigest),
              (bindingState == .boundVerified) == hasBoundDigest else {
            return false
        }
        return outbox.operations.allSatisfy { operation in
            operation.envelope.namespaceDigest == scope.namespaceID
                && operation.envelope.accountGeneration
                    == scope.accountSession.generation
                && operation.envelope.requiredComponents.allSatisfy {
                    Self.isAllowedComponentKind($0.kind)
                }
                && operation.components.allSatisfy {
                    $0.binding.accountGeneration
                        == scope.accountSession.generation
                        && Self.isAllowedComponentKind(
                            $0.binding.component.kind
                        )
                }
        }
    }

    private static func isAllowedComponentKind(
        _ kind: SyncComponentKind
    ) -> Bool {
        switch kind {
        case .operationRoot,
             .operationPage,
             .eventEnvelope,
             .eventChunk,
             .ancestorStub,
             .purgeRoot,
             .purgePage,
             .textManifest:
            return true
        case .namespace, .mediaManifest, .mediaBlob:
            return false
        }
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}
