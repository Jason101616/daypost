import Foundation
import LocalJournalCloudKit

public enum CloudKitDevelopmentAuditGuardError: Error, Equatable, Sendable {
    case containerMismatch
    case taskOwnershipMismatch
    case realServiceOptInRequired
    case developmentEnvironmentRequired
    case privateDatabaseRequired
    case missingAccountAlias
    case missingTeamIdentifier
    case missingDeviceIdentifier
    case missingRunID
    case missingTaskOwnershipMarker
    case zoneDoesNotMatchRun
    case ambiguousZoneOwnership
    case cleanupScopeMismatch
    case wholeZoneDeletionForbidden
    case recordOwnershipMismatch
}

/// Pure preflight input. Possessing this value performs no CloudKit operation.
public struct CloudKitDevelopmentAuditPreflight: Sendable {
    public var allowRealDevelopmentAudit: Bool
    public var authorizedContainerIdentifier: String
    public var containerIdentifier: String
    public var authorizedTaskOwnershipMarker: String
    public var environment: CloudKitAuditEnvironment
    public var databaseScope: CloudKitAuditDatabaseScope
    public var accountAlias: String?
    public var teamIdentifier: String?
    public var deviceIdentifier: String?
    public var runID: UUID?
    public var zoneName: String
    public var taskOwnershipMarker: String?

    public init(
        allowRealDevelopmentAudit: Bool,
        authorizedContainerIdentifier: String,
        containerIdentifier: String,
        authorizedTaskOwnershipMarker: String,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        accountAlias: String?,
        teamIdentifier: String?,
        deviceIdentifier: String?,
        runID: UUID?,
        zoneName: String,
        taskOwnershipMarker: String?
    ) {
        self.allowRealDevelopmentAudit = allowRealDevelopmentAudit
        self.authorizedContainerIdentifier = authorizedContainerIdentifier
        self.containerIdentifier = containerIdentifier
        self.authorizedTaskOwnershipMarker = authorizedTaskOwnershipMarker
        self.environment = environment
        self.databaseScope = databaseScope
        self.accountAlias = accountAlias
        self.teamIdentifier = teamIdentifier
        self.deviceIdentifier = deviceIdentifier
        self.runID = runID
        self.zoneName = zoneName
        self.taskOwnershipMarker = taskOwnershipMarker
    }
}

public struct CloudKitDevelopmentAuditAuthorization: Equatable, Sendable {
    public let containerIdentifier: String
    public let accountAlias: String
    public let teamIdentifier: String
    public let deviceIdentifier: String
    public let runID: UUID
    public let zoneName: String
    public let taskOwnershipMarker: String
    public let isPerRunZone: Bool
}

public enum CloudKitDevelopmentAuditGuard {
    public static let fixedManagedZoneName = "LocalJournalManagedV1"

    public static func authorize(
        _ preflight: CloudKitDevelopmentAuditPreflight
    ) throws -> CloudKitDevelopmentAuditAuthorization {
        guard preflight.allowRealDevelopmentAudit else {
            throw CloudKitDevelopmentAuditGuardError.realServiceOptInRequired
        }
        guard preflight.containerIdentifier
                == preflight.authorizedContainerIdentifier else {
            throw CloudKitDevelopmentAuditGuardError.containerMismatch
        }
        guard preflight.environment == .development else {
            throw CloudKitDevelopmentAuditGuardError
                .developmentEnvironmentRequired
        }
        guard preflight.databaseScope == .privateDatabase else {
            throw CloudKitDevelopmentAuditGuardError.privateDatabaseRequired
        }
        guard let accountAlias = nonempty(preflight.accountAlias) else {
            throw CloudKitDevelopmentAuditGuardError.missingAccountAlias
        }
        guard let teamIdentifier = nonempty(preflight.teamIdentifier) else {
            throw CloudKitDevelopmentAuditGuardError.missingTeamIdentifier
        }
        guard let deviceIdentifier = nonempty(preflight.deviceIdentifier) else {
            throw CloudKitDevelopmentAuditGuardError.missingDeviceIdentifier
        }
        guard let runID = preflight.runID else {
            throw CloudKitDevelopmentAuditGuardError.missingRunID
        }
        guard let ownershipMarker = nonempty(preflight.taskOwnershipMarker) else {
            throw CloudKitDevelopmentAuditGuardError.missingTaskOwnershipMarker
        }
        guard ownershipMarker == preflight.authorizedTaskOwnershipMarker else {
            throw CloudKitDevelopmentAuditGuardError.taskOwnershipMismatch
        }

        let exactPerRunZone = "LocalJournalAuditV1-\(runID.uuidString)"
        let isPerRunZone: Bool
        if preflight.zoneName == exactPerRunZone {
            isPerRunZone = true
        } else if preflight.zoneName == fixedManagedZoneName {
            isPerRunZone = false
        } else if preflight.zoneName.hasPrefix("LocalJournalAuditV1-") {
            throw CloudKitDevelopmentAuditGuardError.zoneDoesNotMatchRun
        } else {
            throw CloudKitDevelopmentAuditGuardError.ambiguousZoneOwnership
        }

        return CloudKitDevelopmentAuditAuthorization(
            containerIdentifier: preflight.containerIdentifier,
            accountAlias: accountAlias,
            teamIdentifier: teamIdentifier,
            deviceIdentifier: deviceIdentifier,
            runID: runID,
            zoneName: preflight.zoneName,
            taskOwnershipMarker: ownershipMarker,
            isPerRunZone: isPerRunZone
        )
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

public enum CloudKitDevelopmentCleanupAction: Equatable, Sendable {
    case deleteWholeZone(zoneName: String, taskOwnershipMarker: String)
    case deleteRecords(zoneName: String, recordOwnershipMarkers: [String])
}

public struct CloudKitDevelopmentCleanupGuard: Sendable {
    public let authorization: CloudKitDevelopmentAuditAuthorization

    public init(authorization: CloudKitDevelopmentAuditAuthorization) {
        self.authorization = authorization
    }

    public func validate(_ action: CloudKitDevelopmentCleanupAction) throws {
        switch action {
        case .deleteWholeZone(let zoneName, let ownershipMarker):
            guard authorization.isPerRunZone else {
                throw CloudKitDevelopmentAuditGuardError
                    .wholeZoneDeletionForbidden
            }
            guard zoneName == authorization.zoneName,
                  ownershipMarker == authorization.taskOwnershipMarker else {
                throw CloudKitDevelopmentAuditGuardError.cleanupScopeMismatch
            }
        case .deleteRecords(let zoneName, let ownershipMarkers):
            guard zoneName == authorization.zoneName else {
                throw CloudKitDevelopmentAuditGuardError.cleanupScopeMismatch
            }
            guard !ownershipMarkers.isEmpty,
                  ownershipMarkers.allSatisfy({
                      $0 == authorization.taskOwnershipMarker
                  }) else {
                throw CloudKitDevelopmentAuditGuardError.recordOwnershipMismatch
            }
        }
    }
}
