import CryptoKit
import Foundation
import LocalJournalCloudKit

public enum CloudKitProductionQAShadowGuardError:
    Error,
    Equatable,
    Sendable
{
    case explicitOptInRequired
    case containerMismatch
    case productionEnvironmentRequired
    case privateDatabaseRequired
    case accountAllowlistMismatch
    case runOwnershipMismatch
    case fixedManagedZoneRequired
    case namespaceAllowlistMismatch
    case minimumTextFixtureRequired
    case exactCleanupPolicyRequired
    case localSQLiteUIAuthorityRequired
    case fileJournalAuthorityRequired
    case realJournalForbidden
    case invalidFingerprint
    case personalJournalFingerprintChanged
    case schemaDeploymentReceiptMismatch
    case namespaceAcknowledgementRequired
    case namespaceServerRefetchProvenanceRequired
    case namespaceAcknowledgementMismatch
    case cleanupScopeMismatch
}

public enum CloudKitProductionQADataCategory: String, Equatable, Sendable {
    case minimumTextFixture
    case managedMedia
}

public enum CloudKitProductionQACleanupPolicy: String, Equatable, Sendable {
    case exactRunOwnedRecordsOnly
    case wholeZone
}

public enum CloudKitProductionQAUIAuthority: String, Equatable, Sendable {
    case localSQLite
    case remoteReplica
}

public enum CloudKitProductionQALiveJournalAuthority:
    String,
    Equatable,
    Sendable
{
    case fileRepository
    case managedSQLite
}

public enum CloudKitProductionQAShadowAction: String, Equatable, Sendable {
    case namespaceCompareAndCreate
    case publishMinimumTextFixture
    case fetchApplyMinimumTextFixture
    case cleanupRunOwnedRecords
}

/// Content-free evidence supplied by an explicitly authorized external schema
/// deployment workflow. Constructing this value does not deploy or inspect a
/// CloudKit schema.
public struct CloudKitProductionSchemaDeploymentReceipt:
    Equatable,
    Sendable
{
    public let containerIdentifier: String
    public let environment: CloudKitAuditEnvironment
    public let schemaGeneration: Int
    public let sourceCommit: String
    public let additiveReviewDigest: String
    public let dashboardDiffDigest: String
    public let deploymentReceiptDigest: String

    public init(
        containerIdentifier: String,
        environment: CloudKitAuditEnvironment,
        schemaGeneration: Int,
        sourceCommit: String,
        additiveReviewDigest: String,
        dashboardDiffDigest: String,
        deploymentReceiptDigest: String
    ) {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.schemaGeneration = schemaGeneration
        self.sourceCommit = sourceCommit.lowercased()
        self.additiveReviewDigest = additiveReviewDigest.lowercased()
        self.dashboardDiffDigest = dashboardDiffDigest.lowercased()
        self.deploymentReceiptDigest = deploymentReceiptDigest.lowercased()
    }
}

public enum CloudKitProductionQANamespaceVerificationError:
    Error,
    Equatable,
    Sendable
{
    case invalidScope
    case invalidCanonicalPayload
    case saveCallbackCannotAuthorize
    case scopeMismatch
    case fixedRecordMismatch
    case canonicalPayloadMismatch
    case serverRecordDigestMismatch
}

/// The exact content-bearing fields of the fixed namespace record. The
/// description stays redacted because the addressing key is secret material.
public struct CloudKitProductionQANamespaceCanonicalPayload:
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public let namespaceID: String
    public let manifestDigest: String
    public let lineageDigest: String
    public let addressingKey: Data

    public init(
        namespaceID: String,
        manifestDigest: String,
        lineageDigest: String,
        addressingKey: Data
    ) throws {
        let normalizedNamespaceID = namespaceID.lowercased()
        let normalizedManifestDigest = manifestDigest.lowercased()
        let normalizedLineageDigest = lineageDigest.lowercased()
        guard CloudKitProductionQAShadowGuard.isDigest(
                normalizedNamespaceID
              ),
              CloudKitProductionQAShadowGuard.isDigest(
                normalizedManifestDigest
              ),
              CloudKitProductionQAShadowGuard.isDigest(
                normalizedLineageDigest
              ),
              addressingKey.count == 32 else {
            throw CloudKitProductionQANamespaceVerificationError
                .invalidCanonicalPayload
        }
        self.namespaceID = normalizedNamespaceID
        self.manifestDigest = normalizedManifestDigest
        self.lineageDigest = normalizedLineageDigest
        self.addressingKey = addressingKey
    }

    public var description: String {
        "CloudKitProductionQANamespaceCanonicalPayload(redacted)"
    }

    public var debugDescription: String { description }
}

/// Exact expected scope for one fixed-record server readback. This is a pure
/// value and performs no CloudKit operation.
public struct CloudKitProductionQANamespaceVerificationScope:
    Equatable,
    Sendable
{
    public let containerIdentifier: String
    public let environment: CloudKitAuditEnvironment
    public let databaseScope: CloudKitAuditDatabaseScope
    public let accountAlias: String
    public let accountSession: CloudKitAccountSessionFence
    public let runID: UUID
    public let taskOwnershipMarker: String
    public let zoneName: String
    public let schemaDeploymentReceiptDigest: String
    public let payload: CloudKitProductionQANamespaceCanonicalPayload

    public init(
        containerIdentifier: String,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        accountAlias: String,
        accountSession: CloudKitAccountSessionFence,
        runID: UUID,
        taskOwnershipMarker: String,
        zoneName: String,
        schemaDeploymentReceiptDigest: String,
        payload: CloudKitProductionQANamespaceCanonicalPayload
    ) throws {
        let normalizedReceipt =
            schemaDeploymentReceiptDigest.lowercased()
        guard !containerIdentifier.isEmpty,
              environment == .production,
              databaseScope == .privateDatabase,
              !accountAlias.isEmpty,
              taskOwnershipMarker
                == "localjournal.production-qa." + runID.uuidString,
              zoneName
                == CloudKitProductionQAShadowGuard.fixedManagedZoneName,
              CloudKitProductionQAShadowGuard.isDigest(
                normalizedReceipt
              ) else {
            throw CloudKitProductionQANamespaceVerificationError.invalidScope
        }
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.databaseScope = databaseScope
        self.accountAlias = accountAlias
        self.accountSession = accountSession
        self.runID = runID
        self.taskOwnershipMarker = taskOwnershipMarker
        self.zoneName = zoneName
        self.schemaDeploymentReceiptDigest = normalizedReceipt
        self.payload = payload
    }
}

/// Content copied from one SDK read result. Its initializer does not certify
/// origin; only the verifier's serverRefetched path can mint authorization
/// provenance from it.
public struct CloudKitProductionQANamespaceReadback:
    Equatable,
    Sendable
{
    public let containerIdentifier: String
    public let environment: CloudKitAuditEnvironment
    public let databaseScope: CloudKitAuditDatabaseScope
    public let accountAlias: String
    public let accountSession: CloudKitAccountSessionFence
    public let runID: UUID
    public let taskOwnershipMarker: String
    public let zoneName: String
    public let recordName: String
    public let recordType: String
    public let schemaDeploymentReceiptDigest: String
    public let payload: CloudKitProductionQANamespaceCanonicalPayload
    public let serverRecordDigest: String

    public init(
        containerIdentifier: String,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        accountAlias: String,
        accountSession: CloudKitAccountSessionFence,
        runID: UUID,
        taskOwnershipMarker: String,
        zoneName: String,
        recordName: String,
        recordType: String,
        schemaDeploymentReceiptDigest: String,
        payload: CloudKitProductionQANamespaceCanonicalPayload,
        serverRecordDigest: String
    ) {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.databaseScope = databaseScope
        self.accountAlias = accountAlias
        self.accountSession = accountSession
        self.runID = runID
        self.taskOwnershipMarker = taskOwnershipMarker
        self.zoneName = zoneName
        self.recordName = recordName
        self.recordType = recordType
        self.schemaDeploymentReceiptDigest =
            schemaDeploymentReceiptDigest.lowercased()
        self.payload = payload
        self.serverRecordDigest = serverRecordDigest.lowercased()
    }
}

enum CloudKitProductionQANamespaceReadObservation:
    Equatable,
    Sendable
{
    case saveCallback(CloudKitProductionQANamespaceReadback)
    case serverRefetched(CloudKitProductionQANamespaceReadback)
}

fileprivate struct CloudKitProductionQANamespaceServerRefetchProvenance:
    Equatable,
    Sendable
{
    let scope: CloudKitProductionQANamespaceVerificationScope
    let serverRecordDigest: String
    let opaqueAttestationDigest: String
}

/// Pure verifier used after the service has independently refetched the exact
/// fixed record. A save callback is deliberately not an acknowledgement.
public enum CloudKitProductionQANamespaceProvenanceVerifier {
    public static let fixedRecordName = "LJNamespaceV1"
    public static let fixedRecordType = "LJNamespaceV1"

    public static func canonicalServerRecordDigest(
        for scope: CloudKitProductionQANamespaceVerificationScope
    ) -> String {
        digest(
            domain: "localjournal.production-qa.namespace.server-record.v1",
            fields: canonicalFields(
                scope: scope,
                recordName: fixedRecordName,
                recordType: fixedRecordType
            )
        )
    }

    static func verify(
        _ observation: CloudKitProductionQANamespaceReadObservation,
        against expected: CloudKitProductionQANamespaceVerificationScope
    ) throws -> CloudKitProductionQANamespaceAcknowledgement {
        let readback: CloudKitProductionQANamespaceReadback
        switch observation {
        case .saveCallback:
            throw CloudKitProductionQANamespaceVerificationError
                .saveCallbackCannotAuthorize
        case .serverRefetched(let value):
            readback = value
        }

        guard readback.recordName == fixedRecordName,
              readback.recordType == fixedRecordType else {
            throw CloudKitProductionQANamespaceVerificationError
                .fixedRecordMismatch
        }
        guard readback.containerIdentifier
                == expected.containerIdentifier,
              readback.environment == expected.environment,
              readback.environment == .production,
              readback.databaseScope == expected.databaseScope,
              readback.databaseScope == .privateDatabase,
              readback.accountAlias == expected.accountAlias,
              readback.accountSession == expected.accountSession,
              readback.runID == expected.runID,
              readback.taskOwnershipMarker
                == expected.taskOwnershipMarker,
              readback.zoneName == expected.zoneName,
              readback.zoneName
                == CloudKitProductionQAShadowGuard.fixedManagedZoneName,
              readback.schemaDeploymentReceiptDigest
                == expected.schemaDeploymentReceiptDigest else {
            throw CloudKitProductionQANamespaceVerificationError.scopeMismatch
        }
        guard readback.payload == expected.payload else {
            throw CloudKitProductionQANamespaceVerificationError
                .canonicalPayloadMismatch
        }

        let expectedServerRecordDigest =
            canonicalServerRecordDigest(for: expected)
        guard CloudKitProductionQAShadowGuard.isDigest(
                readback.serverRecordDigest
              ),
              readback.serverRecordDigest
                == expectedServerRecordDigest else {
            throw CloudKitProductionQANamespaceVerificationError
                .serverRecordDigestMismatch
        }

        let attestationDigest = digest(
            domain: "localjournal.production-qa.namespace.refetch.v1",
            fields: canonicalFields(
                scope: expected,
                recordName: fixedRecordName,
                recordType: fixedRecordType
            ) + [Data(expectedServerRecordDigest.utf8)]
        )
        return CloudKitProductionQANamespaceAcknowledgement(
            verifiedScope: expected,
            serverAcknowledgementDigest: expectedServerRecordDigest,
            opaqueAttestationDigest: attestationDigest
        )
    }

    fileprivate static func validates(
        _ provenance:
            CloudKitProductionQANamespaceServerRefetchProvenance
    ) -> Bool {
        let expectedServerRecordDigest =
            canonicalServerRecordDigest(for: provenance.scope)
        let expectedAttestationDigest = digest(
            domain: "localjournal.production-qa.namespace.refetch.v1",
            fields: canonicalFields(
                scope: provenance.scope,
                recordName: fixedRecordName,
                recordType: fixedRecordType
            ) + [Data(expectedServerRecordDigest.utf8)]
        )
        return provenance.serverRecordDigest
                == expectedServerRecordDigest
            && provenance.opaqueAttestationDigest
                == expectedAttestationDigest
    }

    private static func canonicalFields(
        scope: CloudKitProductionQANamespaceVerificationScope,
        recordName: String,
        recordType: String
    ) -> [Data] {
        [
            Data(scope.containerIdentifier.utf8),
            Data(scope.environment.rawValue.utf8),
            Data(scope.databaseScope.rawValue.utf8),
            Data(scope.accountAlias.utf8),
            Data(scope.accountSession.accountScopeDigest.utf8),
            Data(String(scope.accountSession.generation.rawValue).utf8),
            Data(scope.runID.uuidString.utf8),
            Data(scope.taskOwnershipMarker.utf8),
            Data(scope.zoneName.utf8),
            Data(recordName.utf8),
            Data(recordType.utf8),
            Data(scope.schemaDeploymentReceiptDigest.utf8),
            Data(scope.payload.namespaceID.utf8),
            Data(scope.payload.manifestDigest.utf8),
            Data(scope.payload.lineageDigest.utf8),
            scope.payload.addressingKey,
        ]
    }

    private static func digest(domain: String, fields: [Data]) -> String {
        var canonical = Data(domain.utf8)
        for field in fields {
            var count = UInt64(field.count).bigEndian
            withUnsafeBytes(of: &count) { bytes in
                canonical.append(contentsOf: bytes)
            }
            canonical.append(field)
        }
        return SHA256.hash(data: canonical).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

/// Exact server-refetched namespace acknowledgement. The guard accepts it only
/// when every scope value matches the one-run allowlist and schema receipt.
public struct CloudKitProductionQANamespaceAcknowledgement:
    Equatable,
    Sendable
{
    public let containerIdentifier: String
    public let accountAlias: String
    public let zoneName: String
    public let namespaceID: String
    public let runID: UUID
    public let schemaDeploymentReceiptDigest: String
    public let serverAcknowledgementDigest: String
    fileprivate let serverRefetchProvenance:
        CloudKitProductionQANamespaceServerRefetchProvenance?

    public init(
        containerIdentifier: String,
        accountAlias: String,
        zoneName: String,
        namespaceID: String,
        runID: UUID,
        schemaDeploymentReceiptDigest: String,
        serverAcknowledgementDigest: String
    ) {
        self.containerIdentifier = containerIdentifier
        self.accountAlias = accountAlias
        self.zoneName = zoneName
        self.namespaceID = namespaceID.lowercased()
        self.runID = runID
        self.schemaDeploymentReceiptDigest =
            schemaDeploymentReceiptDigest.lowercased()
        self.serverAcknowledgementDigest =
            serverAcknowledgementDigest.lowercased()
        self.serverRefetchProvenance = nil
    }

    fileprivate init(
        verifiedScope: CloudKitProductionQANamespaceVerificationScope,
        serverAcknowledgementDigest: String,
        opaqueAttestationDigest: String
    ) {
        self.containerIdentifier = verifiedScope.containerIdentifier
        self.accountAlias = verifiedScope.accountAlias
        self.zoneName = verifiedScope.zoneName
        self.namespaceID = verifiedScope.payload.namespaceID
        self.runID = verifiedScope.runID
        self.schemaDeploymentReceiptDigest =
            verifiedScope.schemaDeploymentReceiptDigest
        self.serverAcknowledgementDigest =
            serverAcknowledgementDigest.lowercased()
        self.serverRefetchProvenance =
            CloudKitProductionQANamespaceServerRefetchProvenance(
                scope: verifiedScope,
                serverRecordDigest:
                    serverAcknowledgementDigest.lowercased(),
                opaqueAttestationDigest: opaqueAttestationDigest
            )
    }
}

/// Pure one-run preflight. It neither constructs a CloudKit service nor grants
/// the shipping runtime an enable path.
public struct CloudKitProductionQAShadowPreflight: Sendable {
    public var allowRealProductionQAAudit: Bool
    public var authorizedContainerIdentifier: String
    public var containerIdentifier: String
    public var environment: CloudKitAuditEnvironment
    public var databaseScope: CloudKitAuditDatabaseScope
    public var authorizedAccountAlias: String
    public var accountAlias: String
    public var authorizedRunID: UUID
    public var runID: UUID
    public var authorizedTaskOwnershipMarker: String
    public var taskOwnershipMarker: String
    public var zoneName: String
    public var authorizedNamespaceID: String
    public var namespaceID: String
    public var dataCategory: CloudKitProductionQADataCategory
    public var cleanupPolicy: CloudKitProductionQACleanupPolicy
    public var uiAuthority: CloudKitProductionQAUIAuthority
    public var liveJournalAuthority: CloudKitProductionQALiveJournalAuthority
    public var includesRealJournal: Bool
    public var personalJournalBeforeFingerprint: String
    public var personalJournalCurrentFingerprint: String
    public var schemaDeploymentReceipt:
        CloudKitProductionSchemaDeploymentReceipt
    public var authorizedSchemaDeploymentReceiptDigest: String
    public var namespaceAcknowledgement:
        CloudKitProductionQANamespaceAcknowledgement?
    public var action: CloudKitProductionQAShadowAction

    public init(
        allowRealProductionQAAudit: Bool,
        authorizedContainerIdentifier: String,
        containerIdentifier: String,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        authorizedAccountAlias: String,
        accountAlias: String,
        authorizedRunID: UUID,
        runID: UUID,
        authorizedTaskOwnershipMarker: String,
        taskOwnershipMarker: String,
        zoneName: String,
        authorizedNamespaceID: String,
        namespaceID: String,
        dataCategory: CloudKitProductionQADataCategory,
        cleanupPolicy: CloudKitProductionQACleanupPolicy,
        uiAuthority: CloudKitProductionQAUIAuthority,
        liveJournalAuthority: CloudKitProductionQALiveJournalAuthority,
        includesRealJournal: Bool,
        personalJournalBeforeFingerprint: String,
        personalJournalCurrentFingerprint: String,
        schemaDeploymentReceipt: CloudKitProductionSchemaDeploymentReceipt,
        authorizedSchemaDeploymentReceiptDigest: String,
        namespaceAcknowledgement:
            CloudKitProductionQANamespaceAcknowledgement?,
        action: CloudKitProductionQAShadowAction
    ) {
        self.allowRealProductionQAAudit = allowRealProductionQAAudit
        self.authorizedContainerIdentifier = authorizedContainerIdentifier
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.databaseScope = databaseScope
        self.authorizedAccountAlias = authorizedAccountAlias
        self.accountAlias = accountAlias
        self.authorizedRunID = authorizedRunID
        self.runID = runID
        self.authorizedTaskOwnershipMarker =
            authorizedTaskOwnershipMarker
        self.taskOwnershipMarker = taskOwnershipMarker
        self.zoneName = zoneName
        self.authorizedNamespaceID = authorizedNamespaceID.lowercased()
        self.namespaceID = namespaceID.lowercased()
        self.dataCategory = dataCategory
        self.cleanupPolicy = cleanupPolicy
        self.uiAuthority = uiAuthority
        self.liveJournalAuthority = liveJournalAuthority
        self.includesRealJournal = includesRealJournal
        self.personalJournalBeforeFingerprint =
            personalJournalBeforeFingerprint.lowercased()
        self.personalJournalCurrentFingerprint =
            personalJournalCurrentFingerprint.lowercased()
        self.schemaDeploymentReceipt = schemaDeploymentReceipt
        self.authorizedSchemaDeploymentReceiptDigest =
            authorizedSchemaDeploymentReceiptDigest.lowercased()
        self.namespaceAcknowledgement = namespaceAcknowledgement
        self.action = action
    }
}

public struct CloudKitProductionQAShadowAuthorization:
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public let action: CloudKitProductionQAShadowAction
    public let dataCategory: CloudKitProductionQADataCategory
    public let uiAuthority: CloudKitProductionQAUIAuthority
    public let liveJournalAuthority:
        CloudKitProductionQALiveJournalAuthority
    public let mayPublishComponents: Bool
    public let includesRealJournal: Bool

    fileprivate let containerIdentifier: String
    fileprivate let accountAlias: String
    fileprivate let zoneName: String
    fileprivate let namespaceID: String
    fileprivate let runID: UUID
    fileprivate let taskOwnershipMarker: String
    fileprivate let schemaDeploymentReceiptDigest: String
    fileprivate let serverAcknowledgementDigest: String?
    fileprivate let accountSession: CloudKitAccountSessionFence?
    fileprivate let namespacePayload:
        CloudKitProductionQANamespaceCanonicalPayload?
    fileprivate let namespaceProvenanceDigest: String?

    public var description: String {
        "CloudKitProductionQAShadowAuthorization(redacted)"
    }

    public var debugDescription: String { description }

    var ledgerServerAcknowledgementDigest: String? {
        serverAcknowledgementDigest
    }

    func authorizesLedgerScope(
        _ scope: CloudKitProductionQAShadowLedgerScope
    ) -> Bool {
        action == .publishMinimumTextFixture
            && dataCategory == .minimumTextFixture
            && uiAuthority == .localSQLite
            && liveJournalAuthority == .fileRepository
            && mayPublishComponents
            && !includesRealJournal
            && containerIdentifier == scope.containerIdentifier
            && accountAlias == scope.accountAlias
            && zoneName == scope.zoneName
            && namespaceID == scope.namespaceID
            && runID == scope.runID
            && taskOwnershipMarker == scope.taskOwnershipMarker
            && schemaDeploymentReceiptDigest
                == scope.schemaDeploymentReceiptDigest
            && accountSession == scope.accountSession
            && namespacePayload?.namespaceID == scope.namespaceID
            && CloudKitProductionQAShadowGuard.isDigest(
                namespaceProvenanceDigest ?? ""
            )
    }

    func authorizesNamespaceAcknowledgement(
        _ acknowledgement: CloudKitProductionQANamespaceAcknowledgement,
        for scope: CloudKitProductionQAShadowLedgerScope
    ) -> Bool {
        authorizesLedgerScope(scope)
            && acknowledgement.containerIdentifier == containerIdentifier
            && acknowledgement.accountAlias == accountAlias
            && acknowledgement.zoneName == zoneName
            && acknowledgement.namespaceID == namespaceID
            && acknowledgement.runID == runID
            && acknowledgement.schemaDeploymentReceiptDigest
                == schemaDeploymentReceiptDigest
            && acknowledgement.serverRefetchProvenance?.scope.accountSession
                == accountSession
            && acknowledgement.serverRefetchProvenance?.scope.payload
                == namespacePayload
            && acknowledgement.serverRefetchProvenance?
                .opaqueAttestationDigest == namespaceProvenanceDigest
            && acknowledgement.serverRefetchProvenance.map(
                CloudKitProductionQANamespaceProvenanceVerifier.validates
            ) == true
            && CloudKitProductionQAShadowGuard.isDigest(
                acknowledgement.serverAcknowledgementDigest
            )
            && acknowledgement.serverAcknowledgementDigest
                == serverAcknowledgementDigest
    }
}

public enum CloudKitProductionQAShadowGuard {
    public static let fixedManagedZoneName = "LocalJournalManagedV1"

    public static func authorize(
        _ preflight: CloudKitProductionQAShadowPreflight
    ) throws -> CloudKitProductionQAShadowAuthorization {
        guard preflight.allowRealProductionQAAudit else {
            throw CloudKitProductionQAShadowGuardError.explicitOptInRequired
        }
        guard !preflight.authorizedContainerIdentifier.isEmpty,
              preflight.containerIdentifier
                == preflight.authorizedContainerIdentifier else {
            throw CloudKitProductionQAShadowGuardError.containerMismatch
        }
        guard preflight.environment == .production else {
            throw CloudKitProductionQAShadowGuardError
                .productionEnvironmentRequired
        }
        guard preflight.databaseScope == .privateDatabase else {
            throw CloudKitProductionQAShadowGuardError.privateDatabaseRequired
        }
        guard !preflight.authorizedAccountAlias.isEmpty,
              preflight.accountAlias == preflight.authorizedAccountAlias else {
            throw CloudKitProductionQAShadowGuardError
                .accountAllowlistMismatch
        }
        guard preflight.runID == preflight.authorizedRunID,
              !preflight.authorizedTaskOwnershipMarker.isEmpty,
              preflight.taskOwnershipMarker
                == preflight.authorizedTaskOwnershipMarker,
              preflight.taskOwnershipMarker
                == "localjournal.production-qa."
                    + preflight.runID.uuidString else {
            throw CloudKitProductionQAShadowGuardError.runOwnershipMismatch
        }
        guard preflight.zoneName == fixedManagedZoneName else {
            throw CloudKitProductionQAShadowGuardError
                .fixedManagedZoneRequired
        }
        guard isDigest(preflight.authorizedNamespaceID),
              preflight.namespaceID == preflight.authorizedNamespaceID else {
            throw CloudKitProductionQAShadowGuardError
                .namespaceAllowlistMismatch
        }
        guard preflight.dataCategory == .minimumTextFixture else {
            throw CloudKitProductionQAShadowGuardError
                .minimumTextFixtureRequired
        }
        guard preflight.cleanupPolicy == .exactRunOwnedRecordsOnly else {
            throw CloudKitProductionQAShadowGuardError
                .exactCleanupPolicyRequired
        }
        guard preflight.uiAuthority == .localSQLite else {
            throw CloudKitProductionQAShadowGuardError
                .localSQLiteUIAuthorityRequired
        }
        guard preflight.liveJournalAuthority == .fileRepository else {
            throw CloudKitProductionQAShadowGuardError
                .fileJournalAuthorityRequired
        }
        guard !preflight.includesRealJournal else {
            throw CloudKitProductionQAShadowGuardError.realJournalForbidden
        }
        guard isDigest(preflight.personalJournalBeforeFingerprint),
              isDigest(preflight.personalJournalCurrentFingerprint) else {
            throw CloudKitProductionQAShadowGuardError.invalidFingerprint
        }
        guard preflight.personalJournalBeforeFingerprint
                == preflight.personalJournalCurrentFingerprint else {
            throw CloudKitProductionQAShadowGuardError
                .personalJournalFingerprintChanged
        }
        try validateSchemaReceipt(preflight)

        let mayPublishComponents: Bool
        let verifiedProvenance:
            CloudKitProductionQANamespaceServerRefetchProvenance?
        switch preflight.action {
        case .namespaceCompareAndCreate:
            mayPublishComponents = false
            verifiedProvenance = nil
        case .publishMinimumTextFixture,
             .fetchApplyMinimumTextFixture,
             .cleanupRunOwnedRecords:
            guard let acknowledgement =
                    preflight.namespaceAcknowledgement else {
                throw CloudKitProductionQAShadowGuardError
                    .namespaceAcknowledgementRequired
            }
            guard let provenance =
                    acknowledgement.serverRefetchProvenance,
                  CloudKitProductionQANamespaceProvenanceVerifier.validates(
                    provenance
                  ) else {
                throw CloudKitProductionQAShadowGuardError
                    .namespaceServerRefetchProvenanceRequired
            }
            guard isDigest(acknowledgement.serverAcknowledgementDigest),
                  acknowledgement.containerIdentifier
                    == preflight.containerIdentifier,
                  acknowledgement.accountAlias == preflight.accountAlias,
                  acknowledgement.zoneName == preflight.zoneName,
                  acknowledgement.namespaceID == preflight.namespaceID,
                  acknowledgement.runID == preflight.runID,
                  acknowledgement.schemaDeploymentReceiptDigest
                    == preflight.schemaDeploymentReceipt
                        .deploymentReceiptDigest,
                  provenance.scope.containerIdentifier
                    == preflight.containerIdentifier,
                  provenance.scope.environment == preflight.environment,
                  provenance.scope.databaseScope
                    == preflight.databaseScope,
                  provenance.scope.accountAlias == preflight.accountAlias,
                  provenance.scope.runID == preflight.runID,
                  provenance.scope.taskOwnershipMarker
                    == preflight.taskOwnershipMarker,
                  provenance.scope.zoneName == preflight.zoneName,
                  provenance.scope.schemaDeploymentReceiptDigest
                    == preflight.schemaDeploymentReceipt
                        .deploymentReceiptDigest,
                  provenance.scope.payload.namespaceID
                    == preflight.namespaceID,
                  provenance.serverRecordDigest
                    == acknowledgement.serverAcknowledgementDigest else {
                throw CloudKitProductionQAShadowGuardError
                    .namespaceAcknowledgementMismatch
            }
            mayPublishComponents =
                preflight.action == .publishMinimumTextFixture
            verifiedProvenance = provenance
        }

        return CloudKitProductionQAShadowAuthorization(
            action: preflight.action,
            dataCategory: preflight.dataCategory,
            uiAuthority: preflight.uiAuthority,
            liveJournalAuthority: preflight.liveJournalAuthority,
            mayPublishComponents: mayPublishComponents,
            includesRealJournal: preflight.includesRealJournal,
            containerIdentifier: preflight.containerIdentifier,
            accountAlias: preflight.accountAlias,
            zoneName: preflight.zoneName,
            namespaceID: preflight.namespaceID,
            runID: preflight.runID,
            taskOwnershipMarker: preflight.taskOwnershipMarker,
            schemaDeploymentReceiptDigest:
                preflight.schemaDeploymentReceipt.deploymentReceiptDigest,
            serverAcknowledgementDigest:
                preflight.namespaceAcknowledgement?
                    .serverAcknowledgementDigest,
            accountSession: verifiedProvenance?.scope.accountSession,
            namespacePayload: verifiedProvenance?.scope.payload,
            namespaceProvenanceDigest:
                verifiedProvenance?.opaqueAttestationDigest
        )
    }

    private static func validateSchemaReceipt(
        _ preflight: CloudKitProductionQAShadowPreflight
    ) throws {
        let receipt = preflight.schemaDeploymentReceipt
        guard receipt.containerIdentifier == preflight.containerIdentifier,
              receipt.environment == .production,
              receipt.schemaGeneration > 0,
              isCommit(receipt.sourceCommit),
              isDigest(receipt.additiveReviewDigest),
              isDigest(receipt.dashboardDiffDigest),
              isDigest(receipt.deploymentReceiptDigest),
              receipt.deploymentReceiptDigest
                == preflight.authorizedSchemaDeploymentReceiptDigest else {
            throw CloudKitProductionQAShadowGuardError
                .schemaDeploymentReceiptMismatch
        }
    }

    fileprivate static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private static func isCommit(_ value: String) -> Bool {
        (value.count == 40 || value.count == 64)
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}

public struct CloudKitProductionQARunOwnedRecord:
    Equatable,
    Sendable
{
    public let recordName: String
    public let recordType: String
    public let taskOwnershipMarker: String

    public init(
        recordName: String,
        recordType: String,
        taskOwnershipMarker: String
    ) {
        self.recordName = recordName
        self.recordType = recordType
        self.taskOwnershipMarker = taskOwnershipMarker
    }
}

public enum CloudKitProductionQACleanupAction: Equatable, Sendable {
    case deleteWholeZone
    case deleteRecords([CloudKitProductionQARunOwnedRecord])
}

public struct CloudKitProductionQACleanupGuard: Sendable {
    private static let allowedTextRecordTypes = Set([
        "LJOperationV1",
        "LJOperationPageV1",
        "LJEventEnvelopeV1",
        "LJEventChunkV1",
        "LJRedactedEventStubV1",
        "LJPurgeFenceV1",
        "LJPurgeFencePageV1",
        "LJRedactionManifestV1",
    ])

    public let authorization: CloudKitProductionQAShadowAuthorization

    public init(authorization: CloudKitProductionQAShadowAuthorization) {
        self.authorization = authorization
    }

    public func validate(_ action: CloudKitProductionQACleanupAction) throws {
        guard authorization.action == .cleanupRunOwnedRecords else {
            throw CloudKitProductionQAShadowGuardError.cleanupScopeMismatch
        }
        switch action {
        case .deleteWholeZone:
            throw CloudKitProductionQAShadowGuardError.cleanupScopeMismatch
        case .deleteRecords(let records):
            guard !records.isEmpty,
                  records.allSatisfy({
                      !$0.recordName.isEmpty
                        && $0.recordName != "LJNamespaceV1"
                        && $0.recordType != "LJNamespaceV1"
                        && Self.allowedTextRecordTypes.contains($0.recordType)
                        && $0.taskOwnershipMarker
                            == authorization.taskOwnershipMarker
                  }),
                  Set(records.map(\.recordName)).count == records.count else {
                throw CloudKitProductionQAShadowGuardError.cleanupScopeMismatch
            }
        }
    }
}
