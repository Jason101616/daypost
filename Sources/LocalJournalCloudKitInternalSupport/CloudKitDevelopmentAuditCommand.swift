import LocalJournalCore
import Foundation

import LocalJournalCloudKit
public enum CloudKitDevelopmentAuditCommandError: Error, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case invalidArguments
    case serviceConstructionFailed
    case serviceOperationFailed
    case invalidServiceCompletion

    public var description: String {
        let category: String
        switch self {
        case .invalidArguments: category = "invalid-arguments"
        case .serviceConstructionFailed: category = "service-construction-failed"
        case .serviceOperationFailed: category = "service-operation-failed"
        case .invalidServiceCompletion:
            category = "invalid-service-completion"
        }
        return "CloudKitDevelopmentAuditCommandError(\(category))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditCommandAction: String, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case macLaunch = "mac-launch"
    case iPhoneLaunch = "iphone-launch"
    case cleanup
    case postCleanup = "post-cleanup"

    public var description: String {
        "CloudKitDevelopmentAuditCommandAction(\(rawValue))"
    }

    public var debugDescription: String { description }

    fileprivate var platform: CloudKitDevelopmentAuditPlatform {
        switch self {
        case .macLaunch, .cleanup: return .macOS
        case .iPhoneLaunch, .postCleanup: return .iPhone
        }
    }
}

public enum CloudKitDevelopmentAuditPlatform: String, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case macOS
    case iPhone

    public var description: String {
        "CloudKitDevelopmentAuditPlatform(\(rawValue))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditCleanupMode: String, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case deleteRecords = "delete-records"
    case deleteZone = "delete-zone"

    public var description: String {
        "CloudKitDevelopmentAuditCleanupMode(\(rawValue))"
    }

    public var debugDescription: String { description }
}

/// Complete, immutable command input passed to the already-authorized service.
/// The service must echo this exact value in its durable completion evidence;
/// it cannot replace the fixture manifest or any account/zone/action scope.
public struct CloudKitDevelopmentAuditCommandInvocation: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let authorization: CloudKitDevelopmentAuditAuthorization
    public let action: CloudKitDevelopmentAuditCommandAction
    public let platform: CloudKitDevelopmentAuditPlatform
    public let cleanupMode: CloudKitDevelopmentAuditCleanupMode
    public let fixtureManifestDigest: String

    public init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        action: CloudKitDevelopmentAuditCommandAction,
        platform: CloudKitDevelopmentAuditPlatform,
        cleanupMode: CloudKitDevelopmentAuditCleanupMode,
        fixtureManifestDigest: String
    ) {
        self.authorization = authorization
        self.action = action
        self.platform = platform
        self.cleanupMode = cleanupMode
        self.fixtureManifestDigest = fixtureManifestDigest
    }

    public var description: String {
        "CloudKitDevelopmentAuditCommandInvocation(redacted)"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditServerConfirmation: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case temporaryZoneOwnershipMarkerRefetched
    case temporaryZoneAbsenceRefetched
    case fixedRunRecordSetRefetched
    case fixedRunRecordsAbsentNamespacePreserved

    public var description: String {
        "CloudKitDevelopmentAuditServerConfirmation(verified)"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditReceiptTransition: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case temporaryZoneOwnershipPersisted
    case temporaryZoneOwnershipObserved
    case temporaryZoneDeletionConfirmed
    case temporaryZoneDeletionObserved
    case fixedRecordOwnershipPersisted
    case fixedRecordDeletionsConfirmed
    case fixedRecordDeletionsObserved

    public var description: String {
        "CloudKitDevelopmentAuditReceiptTransition(verified)"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditCleanupState: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case required
    case confirmed
    case independentlyVerified

    public var description: String {
        "CloudKitDevelopmentAuditCleanupState(verified)"
    }

    public var debugDescription: String { description }
}

/// Typed evidence returned only after the service has durably completed the
/// exact action. A caller-provided Boolean or a nonthrowing no-op is not enough
/// to construct a successful command result.
public struct CloudKitDevelopmentAuditCommandCompletion: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let invocation: CloudKitDevelopmentAuditCommandInvocation
    public let serverConfirmation: CloudKitDevelopmentAuditServerConfirmation
    public let receiptTransition: CloudKitDevelopmentAuditReceiptTransition
    public let cleanupState: CloudKitDevelopmentAuditCleanupState

    public init(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        serverConfirmation: CloudKitDevelopmentAuditServerConfirmation,
        receiptTransition: CloudKitDevelopmentAuditReceiptTransition,
        cleanupState: CloudKitDevelopmentAuditCleanupState
    ) {
        self.invocation = invocation
        self.serverConfirmation = serverConfirmation
        self.receiptTransition = receiptTransition
        self.cleanupState = cleanupState
    }

    public var description: String {
        "CloudKitDevelopmentAuditCommandCompletion(verified)"
    }

    public var debugDescription: String { description }
}

public struct CloudKitDevelopmentAuditCommandResult: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let action: CloudKitDevelopmentAuditCommandAction
    public let platform: CloudKitDevelopmentAuditPlatform
    public let runID: UUID
    public let zoneName: String
    public let fixtureManifestDigest: String

    public var wireLine: String {
        "LOCALJOURNAL_CLOUDKIT_AUDIT_RESULT_V1 "
            + "action=\(action.rawValue) "
            + "platform=\(platform.rawValue) "
            + "run=\(runID.uuidString) "
            + "zone=\(zoneName) status=ok"
    }

    public var description: String {
        "CloudKitDevelopmentAuditCommandResult(status: ok)"
    }

    public var debugDescription: String { description }
}

public protocol CloudKitDevelopmentAuditCommandService: Sendable {
    func perform(
        invocation: CloudKitDevelopmentAuditCommandInvocation
    ) async throws -> CloudKitDevelopmentAuditCommandCompletion
}

public typealias CloudKitDevelopmentAuditCommandServiceFactory = @Sendable (
    CloudKitDevelopmentAuditAuthorization
) throws -> any CloudKitDevelopmentAuditCommandService

/// Pure audited-command boundary. Parsing and Development authorization finish
/// before the injected service factory is allowed to construct any live object.
public enum CloudKitDevelopmentAuditCommand {
    public static let expectedContainerIdentifier =
        DaypostIdentity.iCloudContainer
    public static let expectedAuditBundleIdentifier =
        DaypostIdentity.bundleIdentifier("LocalJournalCloudKitAudit")

    public static func execute(
        arguments: [String],
        environment: [String: String],
        runtimeBundleIdentifier: String,
        runtimePlatform: CloudKitDevelopmentAuditPlatform,
        accountWitnessVerifier:
            CloudKitDevelopmentAuditAccountWitnessVerifier? = nil,
        makeService: CloudKitDevelopmentAuditCommandServiceFactory
    ) async throws -> CloudKitDevelopmentAuditCommandResult {
        let parsed = try parse(arguments: arguments)
        guard runtimeBundleIdentifier == expectedAuditBundleIdentifier,
              runtimePlatform == parsed.platform else {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }
        try validate(environment: environment, against: parsed)
        let realServiceOptIn =
            environment["ALLOW_REAL_CLOUDKIT_DEVELOPMENT_AUDIT"] == "1"

        let authorization: CloudKitDevelopmentAuditAuthorization
        do {
            authorization = try CloudKitDevelopmentAuditGuard.authorize(
                CloudKitDevelopmentAuditPreflight(
                    allowRealDevelopmentAudit: realServiceOptIn,
                    authorizedContainerIdentifier: expectedContainerIdentifier,
                    containerIdentifier: parsed.containerIdentifier,
                    authorizedTaskOwnershipMarker: parsed.expectedOwner,
                    environment: .development,
                    databaseScope: .privateDatabase,
                    accountAlias: parsed.accountAlias,
                    teamIdentifier: parsed.teamIdentifier,
                    deviceIdentifier: parsed.deviceIdentifier,
                    runID: parsed.runID,
                    zoneName: parsed.zoneName,
                    taskOwnershipMarker: parsed.taskOwnershipMarker
                )
            )
        } catch {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }

        let exactCleanupMode: CloudKitDevelopmentAuditCleanupMode =
            authorization.isPerRunZone ? .deleteZone : .deleteRecords
        guard parsed.cleanupMode == exactCleanupMode else {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }

        do {
            guard let accountWitnessVerifier else {
                throw CloudKitDevelopmentAuditCommandError.invalidArguments
            }
            _ = try await accountWitnessVerifier.issueWitness(
                authorization: authorization,
                platform: parsed.platform
            )
        } catch {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }

        let invocation = CloudKitDevelopmentAuditCommandInvocation(
            authorization: authorization,
            action: parsed.action,
            platform: parsed.platform,
            cleanupMode: parsed.cleanupMode,
            fixtureManifestDigest: parsed.fixtureManifestDigest
        )

        let service: any CloudKitDevelopmentAuditCommandService
        do {
            service = try makeService(authorization)
        } catch {
            throw CloudKitDevelopmentAuditCommandError
                .serviceConstructionFailed
        }

        let completion: CloudKitDevelopmentAuditCommandCompletion
        do {
            completion = try await service.perform(invocation: invocation)
        } catch {
            throw CloudKitDevelopmentAuditCommandError.serviceOperationFailed
        }

        guard completion == expectedCompletion(for: invocation) else {
            throw CloudKitDevelopmentAuditCommandError.invalidServiceCompletion
        }

        return CloudKitDevelopmentAuditCommandResult(
            action: parsed.action,
            platform: parsed.platform,
            runID: authorization.runID,
            zoneName: authorization.zoneName,
            fixtureManifestDigest: parsed.fixtureManifestDigest
        )
    }

    private static func parse(arguments: [String]) throws -> ParsedCommand {
        let sentinel = "--localjournal-cloudkit-development-audit"
        let commandArguments: [String]
        if arguments.first == sentinel {
            commandArguments = arguments
        } else if arguments.count >= 2,
                  arguments[1] == sentinel {
            let executable = arguments[0]
            let trimmed = executable.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard !trimmed.isEmpty,
                  trimmed == executable,
                  !executable.hasPrefix("--") else {
                throw CloudKitDevelopmentAuditCommandError.invalidArguments
            }
            commandArguments = Array(arguments.dropFirst())
        } else {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }
        guard commandArguments.first == sentinel,
              commandArguments.dropFirst().allSatisfy({ $0 != sentinel }) else {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }

        let allowedKeys: Set<String> = [
            "--audit-action",
            "--run-id",
            "--zone",
            "--task-owner",
            "--container-id",
            "--environment",
            "--database-scope",
            "--team-id",
            "--account-alias",
            "--device-id",
            "--audit-bundle-id",
            "--cleanup-mode",
            "--fixture-manifest-digest",
        ]
        var values: [String: String] = [:]
        var index = 1
        while index < commandArguments.count {
            guard index + 1 < commandArguments.count else {
                throw CloudKitDevelopmentAuditCommandError.invalidArguments
            }
            let key = commandArguments[index]
            let value = commandArguments[index + 1]
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard allowedKeys.contains(key),
                  values[key] == nil,
                  !trimmed.isEmpty,
                  trimmed == value else {
                throw CloudKitDevelopmentAuditCommandError.invalidArguments
            }
            values[key] = value
            index += 2
        }
        guard values.count == allowedKeys.count,
              let actionRaw = values["--audit-action"],
              let action = CloudKitDevelopmentAuditCommandAction(
                rawValue: actionRaw
              ),
              let runRaw = values["--run-id"],
              let runID = UUID(uuidString: runRaw),
              runRaw == runID.uuidString,
              let zoneName = values["--zone"],
              let taskOwnershipMarker = values["--task-owner"],
              let containerIdentifier = values["--container-id"],
              containerIdentifier == expectedContainerIdentifier,
              values["--environment"] == "Development",
              values["--database-scope"] == "private",
              let teamIdentifier = values["--team-id"],
              let accountAlias = values["--account-alias"],
              let deviceIdentifier = values["--device-id"],
              values["--audit-bundle-id"]
                == expectedAuditBundleIdentifier,
              let cleanupRaw = values["--cleanup-mode"],
              let cleanupMode = CloudKitDevelopmentAuditCleanupMode(
                rawValue: cleanupRaw
              ),
              let fixtureManifestDigest =
                values["--fixture-manifest-digest"],
              isLowercaseSHA256(fixtureManifestDigest)
        else {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }

        let expectedOwner = "localjournal.task-owned.\(runID.uuidString)"
        guard taskOwnershipMarker == expectedOwner else {
            throw CloudKitDevelopmentAuditCommandError.invalidArguments
        }

        return ParsedCommand(
            action: action,
            platform: action.platform,
            runID: runID,
            zoneName: zoneName,
            taskOwnershipMarker: taskOwnershipMarker,
            expectedOwner: expectedOwner,
            containerIdentifier: containerIdentifier,
            teamIdentifier: teamIdentifier,
            accountAlias: accountAlias,
            deviceIdentifier: deviceIdentifier,
            cleanupMode: cleanupMode,
            fixtureManifestDigest: fixtureManifestDigest,
            rawValues: values
        )
    }

    private static func validate(
        environment: [String: String],
        against parsed: ParsedCommand
    ) throws {
        var expected: [String: String] = [
            "ALLOW_REAL_CLOUDKIT_DEVELOPMENT_AUDIT": "1",
            "LOCALJOURNAL_CLOUDKIT_AUDIT_ACTION": parsed.action.rawValue,
            "LOCALJOURNAL_CLOUDKIT_CLEANUP_MODE": parsed.cleanupMode.rawValue,
            "LOCALJOURNAL_CLOUDKIT_AUDIT_PLATFORM": parsed.platform.rawValue,
            "LOCALJOURNAL_CLOUDKIT_ACCOUNT_ALIAS": parsed.accountAlias,
            "LOCALJOURNAL_CLOUDKIT_TEAM_ID": parsed.teamIdentifier,
            "LOCALJOURNAL_CLOUDKIT_DEVICE_ID": parsed.deviceIdentifier,
            "LOCALJOURNAL_CLOUDKIT_CONTAINER_ID": parsed.containerIdentifier,
            "LOCALJOURNAL_CLOUDKIT_ENVIRONMENT": "Development",
            "LOCALJOURNAL_CLOUDKIT_DATABASE_SCOPE": "private",
            "LOCALJOURNAL_CLOUDKIT_RUN_ID": parsed.runID.uuidString,
            "LOCALJOURNAL_CLOUDKIT_ZONE_NAME": parsed.zoneName,
            "LOCALJOURNAL_CLOUDKIT_TASK_OWNER": parsed.taskOwnershipMarker,
            "LOCALJOURNAL_CLOUDKIT_AUDIT_BUNDLE_ID":
                expectedAuditBundleIdentifier,
            "LOCALJOURNAL_CLOUDKIT_FIXTURE_MANIFEST_DIGEST":
                parsed.fixtureManifestDigest,
        ]
        expected["LOCALJOURNAL_CLOUDKIT_AUDIT_ACTION"] =
            parsed.rawValues["--audit-action"]

        for (key, expectedValue) in expected {
            guard environment[key] == expectedValue else {
                throw CloudKitDevelopmentAuditCommandError.invalidArguments
            }
        }
    }

    private static func expectedCompletion(
        for invocation: CloudKitDevelopmentAuditCommandInvocation
    ) -> CloudKitDevelopmentAuditCommandCompletion {
        let isTemporary = invocation.authorization.isPerRunZone
        let serverConfirmation: CloudKitDevelopmentAuditServerConfirmation
        let receiptTransition: CloudKitDevelopmentAuditReceiptTransition
        let cleanupState: CloudKitDevelopmentAuditCleanupState

        switch (isTemporary, invocation.action) {
        case (true, .macLaunch):
            serverConfirmation = .temporaryZoneOwnershipMarkerRefetched
            receiptTransition = .temporaryZoneOwnershipPersisted
            cleanupState = .required
        case (true, .iPhoneLaunch):
            serverConfirmation = .temporaryZoneOwnershipMarkerRefetched
            receiptTransition = .temporaryZoneOwnershipObserved
            cleanupState = .required
        case (true, .cleanup):
            serverConfirmation = .temporaryZoneAbsenceRefetched
            receiptTransition = .temporaryZoneDeletionConfirmed
            cleanupState = .confirmed
        case (true, .postCleanup):
            serverConfirmation = .temporaryZoneAbsenceRefetched
            receiptTransition = .temporaryZoneDeletionObserved
            cleanupState = .independentlyVerified
        case (false, .macLaunch), (false, .iPhoneLaunch):
            serverConfirmation = .fixedRunRecordSetRefetched
            receiptTransition = .fixedRecordOwnershipPersisted
            cleanupState = .required
        case (false, .cleanup):
            serverConfirmation = .fixedRunRecordsAbsentNamespacePreserved
            receiptTransition = .fixedRecordDeletionsConfirmed
            cleanupState = .confirmed
        case (false, .postCleanup):
            serverConfirmation = .fixedRunRecordsAbsentNamespacePreserved
            receiptTransition = .fixedRecordDeletionsObserved
            cleanupState = .independentlyVerified
        }

        return CloudKitDevelopmentAuditCommandCompletion(
            invocation: invocation,
            serverConfirmation: serverConfirmation,
            receiptTransition: receiptTransition,
            cleanupState: cleanupState
        )
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (97...102).contains(byte)
            }
    }
}

private struct ParsedCommand: Sendable {
    let action: CloudKitDevelopmentAuditCommandAction
    let platform: CloudKitDevelopmentAuditPlatform
    let runID: UUID
    let zoneName: String
    let taskOwnershipMarker: String
    let expectedOwner: String
    let containerIdentifier: String
    let teamIdentifier: String
    let accountAlias: String
    let deviceIdentifier: String
    let cleanupMode: CloudKitDevelopmentAuditCleanupMode
    let fixtureManifestDigest: String
    let rawValues: [String: String]
}

