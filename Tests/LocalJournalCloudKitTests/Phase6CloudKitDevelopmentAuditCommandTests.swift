import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitDevelopmentAuditCommandTests: XCTestCase {
    private let runID = UUID(
        uuidString: "63000000-0000-4000-8000-000000000003"
    )!
    private let containerID = "iCloud.com.example.daypost"
    private let auditBundleID = "com.example.daypost.LocalJournalCloudKitAudit"
    private let fixtureManifestDigest = String(repeating: "a", count: 64)
    private let qaAccountIdentity =
        "1b628c9e269f9c88e6f8872b4601a6f64904dcf710f33542f56f9823f0e77a73"

    func testAccountAliasWithoutVerifierCannotConstructOrInvokeService() async {
        let service = RecordingCommandService()
        let factory = RecordingCommandServiceFactory(service: service)

        do {
            _ = try await executeWithAccountWitness(
                arguments: validArguments(action: "mac-launch"),
                environment: validEnvironment(action: "mac-launch"),
                runtimePlatform: .macOS,
                accountWitness: nil,
                factory: factory
            )
            XCTFail("An account alias alone must not authorize the service.")
        } catch {
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditCommandError,
                .invalidArguments
            )
        }

        XCTAssertEqual(factory.constructionCount, 0)
        let calls = await service.callsSnapshot()
        XCTAssertTrue(calls.isEmpty)
    }

    func testAccountWitnessScopeAndBothPlatformIdentitiesFailClosedBeforeFactory()
        async
    {
        let valid = TestAccountWitnessAuthorization(
            expectedContainerIdentifier: containerID,
            expectedEnvironment: .development,
            expectedDatabaseScope: .privateDatabase,
            expectedAccountAlias: "qa-account-a",
            expectedTeamIdentifier: "LOCALJOURNALTEAM",
            expectedQAIdentity: qaAccountIdentity,
            authorizedMacIdentity: qaAccountIdentity,
            authorizedIPhoneIdentity: qaAccountIdentity,
            observedIdentity: qaAccountIdentity
        )
        let invalid: [TestAccountWitnessAuthorization] = [
            valid.replacing(expectedContainerIdentifier: .some(nil)),
            valid.replacing(
                expectedContainerIdentifier: "iCloud.personal.unowned"
            ),
            valid.replacing(expectedEnvironment: .some(nil)),
            valid.replacing(expectedEnvironment: .production),
            valid.replacing(expectedDatabaseScope: .some(nil)),
            valid.replacing(expectedDatabaseScope: .publicDatabase),
            valid.replacing(expectedDatabaseScope: .sharedDatabase),
            valid.replacing(expectedAccountAlias: .some(nil)),
            valid.replacing(expectedAccountAlias: "qa-account-b"),
            valid.replacing(expectedTeamIdentifier: .some(nil)),
            valid.replacing(expectedTeamIdentifier: "OTHERTEAM"),
            valid.replacing(expectedQAIdentity: .some(nil)),
            valid.replacing(
                expectedQAIdentity: String(repeating: "2", count: 64)
            ),
            valid.replacing(authorizedMacIdentity: .some(nil)),
            valid.replacing(
                authorizedMacIdentity: String(repeating: "3", count: 64)
            ),
            valid.replacing(authorizedIPhoneIdentity: .some(nil)),
            valid.replacing(
                authorizedIPhoneIdentity: String(repeating: "4", count: 64)
            ),
            valid.replacing(observedIdentity: .some(nil)),
            valid.replacing(
                observedIdentity: String(repeating: "5", count: 64)
            ),
        ]

        for accountWitness in invalid {
            let service = RecordingCommandService()
            let factory = RecordingCommandServiceFactory(service: service)
            do {
                _ = try await executeWithAccountWitness(
                    arguments: validArguments(action: "mac-launch"),
                    environment: validEnvironment(action: "mac-launch"),
                    runtimePlatform: .macOS,
                    accountWitness: accountWitness,
                    factory: factory
                )
                XCTFail("Mismatched account witness authorized the service.")
            } catch {
                XCTAssertEqual(
                    error as? CloudKitDevelopmentAuditCommandError,
                    .invalidArguments
                )
            }
            XCTAssertEqual(factory.constructionCount, 0)
            let calls = await service.callsSnapshot()
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testVerifierIssuedWitnessAllowsExactMacAndIPhoneAccountScopes()
        async throws
    {
        let accountWitness = TestAccountWitnessAuthorization(
            expectedContainerIdentifier: containerID,
            expectedEnvironment: .development,
            expectedDatabaseScope: .privateDatabase,
            expectedAccountAlias: "qa-account-a",
            expectedTeamIdentifier: "LOCALJOURNALTEAM",
            expectedQAIdentity: qaAccountIdentity,
            authorizedMacIdentity: qaAccountIdentity,
            authorizedIPhoneIdentity: qaAccountIdentity,
            observedIdentity: qaAccountIdentity
        )

        for (action, platform) in [
            ("mac-launch", CloudKitDevelopmentAuditPlatform.macOS),
            ("iphone-launch", .iPhone),
        ] {
            let service = RecordingCommandService()
            let factory = RecordingCommandServiceFactory(service: service)
            _ = try await executeWithAccountWitness(
                arguments: validArguments(action: action),
                environment: validEnvironment(action: action),
                runtimePlatform: platform,
                accountWitness: accountWitness,
                factory: factory
            )

            XCTAssertEqual(factory.constructionCount, 1)
            let calls = await service.callsSnapshot()
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testAllExactActionsAuthorizeThenConstructServiceAndBuildWireResult()
        async throws
    {
        let cases: [(
            action: String,
            platform: CloudKitDevelopmentAuditPlatform
        )] = [
            ("mac-launch", .macOS),
            ("iphone-launch", .iPhone),
            ("cleanup", .macOS),
            ("post-cleanup", .iPhone),
        ]

        for item in cases {
            let service = RecordingCommandService()
            let factory = RecordingCommandServiceFactory(service: service)

            let result = try await CloudKitDevelopmentAuditCommand.execute(
                arguments: validArguments(action: item.action),
                environment: validEnvironment(action: item.action),
                runtimeBundleIdentifier: auditBundleID,
                runtimePlatform: item.platform,
                accountWitnessVerifier: validAccountWitnessVerifier(),
                makeService: { authorization in
                    try factory.makeService(authorization)
                }
            )

            XCTAssertEqual(factory.constructionCount, 1)
            XCTAssertEqual(factory.authorizations.count, 1)
            XCTAssertEqual(factory.authorizations[0].runID, runID)
            XCTAssertEqual(factory.authorizations[0].containerIdentifier, containerID)
            XCTAssertEqual(factory.authorizations[0].zoneName, perRunZone)
            XCTAssertEqual(factory.authorizations[0].taskOwnershipMarker, owner)
            XCTAssertEqual(result.platform, item.platform)
            XCTAssertEqual(result.fixtureManifestDigest, fixtureManifestDigest)
            XCTAssertEqual(
                result.wireLine,
                "LOCALJOURNAL_CLOUDKIT_AUDIT_RESULT_V1 action=\(item.action) "
                    + "platform=\(item.platform.rawValue) "
                    + "run=\(runID.uuidString) zone=\(perRunZone) status=ok"
            )
            let calls = await service.callsSnapshot()
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls[0].action.rawValue, item.action)
            XCTAssertEqual(calls[0].platform, item.platform)
            XCTAssertEqual(calls[0].cleanupMode, .deleteZone)
        }
    }

    func testBothZoneLanesRequireExactDurableCompletionForEveryAction()
        async throws
    {
        let cases: [(String, String, String)] = [
            ("mac-launch", perRunZone, "delete-zone"),
            ("iphone-launch", perRunZone, "delete-zone"),
            ("cleanup", perRunZone, "delete-zone"),
            ("post-cleanup", perRunZone, "delete-zone"),
            ("mac-launch", CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
             "delete-records"),
            ("iphone-launch", CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
             "delete-records"),
            ("cleanup", CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
             "delete-records"),
            ("post-cleanup", CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
             "delete-records"),
        ]

        for (action, zone, cleanupMode) in cases {
            let service = RecordingCommandService()
            let factory = RecordingCommandServiceFactory(service: service)
            var arguments = replacing(
                key: "--zone",
                with: zone,
                in: validArguments(action: action, cleanupMode: cleanupMode)
            )
            arguments = replacing(
                key: "--fixture-manifest-digest",
                with: fixtureManifestDigest,
                in: arguments
            )

            let result = try await CloudKitDevelopmentAuditCommand.execute(
                arguments: arguments,
                environment: validEnvironment(
                    action: action,
                    cleanupMode: cleanupMode,
                    zoneName: zone
                ),
                runtimeBundleIdentifier: auditBundleID,
                runtimePlatform: expectedPlatform(for: action),
                accountWitnessVerifier: validAccountWitnessVerifier(),
                makeService: { authorization in
                    try factory.makeService(authorization)
                }
            )

            XCTAssertEqual(result.fixtureManifestDigest, fixtureManifestDigest)
            XCTAssertEqual(factory.constructionCount, 1)
            let calls = await service.callsSnapshot()
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testNoOpAndMismatchedDurableEvidenceNeverProduceStatusOK() async {
        for mutation in CompletionMutation.allCases where mutation != .exact {
            let service = RecordingCommandService(completionMutation: mutation)
            let factory = RecordingCommandServiceFactory(service: service)
            do {
                _ = try await CloudKitDevelopmentAuditCommand.execute(
                    arguments: validArguments(action: "mac-launch"),
                    environment: validEnvironment(action: "mac-launch"),
                    runtimeBundleIdentifier: auditBundleID,
                    runtimePlatform: .macOS,
                    accountWitnessVerifier: validAccountWitnessVerifier(),
                    makeService: { authorization in
                        try factory.makeService(authorization)
                    }
                )
                XCTFail("Mismatched completion \(mutation) produced status=ok.")
            } catch {
                XCTAssertEqual(
                    error as? CloudKitDevelopmentAuditCommandError,
                    .invalidServiceCompletion
                )
            }
            XCTAssertEqual(factory.constructionCount, 1)
        }
    }

    func testFixtureManifestDigestIsExactAndRequiredBeforeFactory() async {
        let invalidDigests = [
            "",
            String(repeating: "a", count: 63),
            String(repeating: "a", count: 65),
            String(repeating: "A", count: 64),
            String(repeating: "g", count: 64),
        ]
        for digest in invalidDigests {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            await assertRejectedBeforeFactory(
                arguments: replacing(
                    key: "--fixture-manifest-digest",
                    with: digest,
                    in: validArguments(action: "mac-launch")
                ),
                factory: factory
            )
        }

        let missingFactory = RecordingCommandServiceFactory(
            service: RecordingCommandService()
        )
        await assertRejectedBeforeFactory(
            arguments: removing(
                key: "--fixture-manifest-digest",
                from: validArguments(action: "mac-launch")
            ),
            factory: missingFactory
        )

        let mismatchFactory = RecordingCommandServiceFactory(
            service: RecordingCommandService()
        )
        var environment = validEnvironment(action: "mac-launch")
        environment["LOCALJOURNAL_CLOUDKIT_FIXTURE_MANIFEST_DIGEST"] =
            String(repeating: "b", count: 64)
        await assertRejectedBeforeFactory(
            arguments: validArguments(action: "mac-launch"),
            environment: environment,
            factory: mismatchFactory
        )
    }

    func testFullProcessArgumentsAllowOneExecutableBeforeExactSentinel()
        async throws
    {
        let service = RecordingCommandService()
        let factory = RecordingCommandServiceFactory(service: service)
        let processArguments = ["/task-owned/LocalJournal"]
            + validArguments(action: "mac-launch")

        _ = try await CloudKitDevelopmentAuditCommand.execute(
            arguments: processArguments,
            environment: validEnvironment(action: "mac-launch"),
            runtimeBundleIdentifier: auditBundleID,
            runtimePlatform: .macOS,
            accountWitnessVerifier: validAccountWitnessVerifier(),
            makeService: { authorization in
                try factory.makeService(authorization)
            }
        )

        XCTAssertEqual(factory.constructionCount, 1)

        for invalidPrefix in [
            ["", "--localjournal-cloudkit-development-audit"],
            ["--unexpected", "--localjournal-cloudkit-development-audit"],
            ["first", "second", "--localjournal-cloudkit-development-audit"],
        ] {
            let rejectedFactory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            let suffix = Array(validArguments(action: "mac-launch").dropFirst())
            await assertRejectedBeforeFactory(
                arguments: invalidPrefix + suffix,
                factory: rejectedFactory
            )
        }
    }

    func testMatchingRunnerEnvironmentIsAcceptedAndAnyMismatchFailsBeforeFactory()
        async throws
    {
        let service = RecordingCommandService()
        let successFactory = RecordingCommandServiceFactory(service: service)
        _ = try await CloudKitDevelopmentAuditCommand.execute(
            arguments: validArguments(action: "mac-launch"),
            environment: validEnvironment(action: "mac-launch"),
            runtimeBundleIdentifier: auditBundleID,
            runtimePlatform: .macOS,
            accountWitnessVerifier: validAccountWitnessVerifier(),
            makeService: { authorization in
                try successFactory.makeService(authorization)
            }
        )
        XCTAssertEqual(successFactory.constructionCount, 1)

        for key in validEnvironment(action: "mac-launch").keys.sorted() {
            var environment = validEnvironment(action: "mac-launch")
            environment[key] = "mismatch-secret-\(key)"
            let factory = RecordingCommandServiceFactory(service: service)

            await assertRejectedBeforeFactory(
                arguments: validArguments(action: "mac-launch"),
                environment: environment,
                factory: factory
            )
        }
    }

    func testEveryExpectedEnvironmentKeyIsRequiredBeforeFactory() async {
        let complete = validEnvironment(action: "mac-launch")

        for key in complete.keys.sorted() {
            var missing = complete
            missing.removeValue(forKey: key)
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )

            await assertRejectedBeforeFactory(
                arguments: validArguments(action: "mac-launch"),
                environment: missing,
                factory: factory
            )
        }
    }

    func testRuntimeBundleAndPlatformMustMatchAuthorizedCommandBeforeFactory()
        async
    {
        for bundleIdentifier in [
            "",
            "com.example.daypost.LocalJournal",
            "com.example.daypost.LocalJournalFree",
            "com.example.daypost.LocalJournalCloudKitAudit.extra",
        ] {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            await assertRejectedBeforeFactory(
                arguments: validArguments(action: "mac-launch"),
                environment: validEnvironment(action: "mac-launch"),
                runtimeBundleIdentifier: bundleIdentifier,
                runtimePlatform: .macOS,
                factory: factory
            )
        }

        for (action, wrongPlatform) in [
            ("mac-launch", CloudKitDevelopmentAuditPlatform.iPhone),
            ("cleanup", .iPhone),
            ("iphone-launch", .macOS),
            ("post-cleanup", .macOS),
        ] {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            await assertRejectedBeforeFactory(
                arguments: validArguments(action: action),
                environment: validEnvironment(action: action),
                runtimeBundleIdentifier: auditBundleID,
                runtimePlatform: wrongPlatform,
                factory: factory
            )
        }
    }

    func testDuplicateUnknownMissingEmptyAndMalformedArgumentsFailBeforeFactory()
        async
    {
        let requiredKeys = [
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

        var invalid: [[String]] = []
        for key in requiredKeys {
            var duplicate = validArguments(action: "mac-launch")
            duplicate.append(contentsOf: [key, value(for: key)])
            invalid.append(duplicate)

            invalid.append(removing(key: key, from: validArguments(action: "mac-launch")))
            invalid.append(replacing(key: key, with: "", in: validArguments(action: "mac-launch")))
            invalid.append(replacing(key: key, with: "   ", in: validArguments(action: "mac-launch")))
        }
        invalid.append([])
        invalid.append(Array(validArguments(action: "mac-launch").dropFirst()))
        invalid.append(validArguments(action: "mac-launch") + ["--unknown", "value"])
        invalid.append(validArguments(action: "mac-launch") + ["unexpected-positional"])
        invalid.append(
            validArguments(action: "mac-launch")
                + ["--localjournal-cloudkit-development-audit"]
        )

        for arguments in invalid {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            await assertRejectedBeforeFactory(
                arguments: arguments,
                factory: factory
            )
        }
    }

    func testUnknownActionsAndWrongPlatformEnvironmentFailBeforeFactory() async {
        for action in ["", "unknown", "Mac-launch", "iphone", "purge"] {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            await assertRejectedBeforeFactory(
                arguments: validArguments(action: action),
                factory: factory
            )
        }

        for platform in ["", "mac", "iOS", "MacOS", "iPhone-simulator"] {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            var environment = validEnvironment(action: "iphone-launch")
            environment["LOCALJOURNAL_CLOUDKIT_AUDIT_PLATFORM"] = platform
            await assertRejectedBeforeFactory(
                arguments: validArguments(action: "iphone-launch"),
                environment: environment,
                factory: factory
            )
        }
    }

    func testProductionNonPrivateWrongContainerAndWrongBundleFailBeforeFactory()
        async
    {
        let mutations: [(String, String)] = [
            ("--environment", "Production"),
            ("--environment", "development"),
            ("--database-scope", "public"),
            ("--database-scope", "shared"),
            ("--container-id", "iCloud.personal.unowned"),
            ("--audit-bundle-id", "com.example.daypost.LocalJournal"),
            ("--audit-bundle-id", "com.example.daypost.LocalJournalFree"),
        ]

        for (key, replacement) in mutations {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            await assertRejectedBeforeFactory(
                arguments: replacing(
                    key: key,
                    with: replacement,
                    in: validArguments(action: "mac-launch")
                ),
                factory: factory
            )
        }
    }

    func testRunZoneOwnerAndCleanupMustDescribeOneExactAuthorizedScope() async {
        let invalidScopes: [[String]] = [
            replacing(
                key: "--run-id",
                with: "not-a-uuid",
                in: validArguments(action: "cleanup")
            ),
            replacing(
                key: "--zone",
                with: "LocalJournalAuditV1-00000000-0000-4000-8000-000000000000",
                in: validArguments(action: "cleanup")
            ),
            replacing(
                key: "--zone",
                with: "PersonalJournalZone",
                in: validArguments(action: "cleanup")
            ),
            replacing(
                key: "--task-owner",
                with: "localjournal.task-owned.other",
                in: validArguments(action: "cleanup")
            ),
            replacing(
                key: "--cleanup-mode",
                with: "none",
                in: validArguments(action: "cleanup")
            ),
            replacing(
                key: "--cleanup-mode",
                with: "delete-zone",
                in: replacing(
                    key: "--zone",
                    with: CloudKitDevelopmentAuditGuard.fixedManagedZoneName,
                    in: validArguments(action: "cleanup")
                )
            ),
            replacing(
                key: "--cleanup-mode",
                with: "delete-records",
                in: validArguments(action: "cleanup")
            ),
        ]

        for arguments in invalidScopes {
            let factory = RecordingCommandServiceFactory(
                service: RecordingCommandService()
            )
            await assertRejectedBeforeFactory(
                arguments: arguments,
                factory: factory
            )
        }
    }

    func testPerRunDeleteZoneAndFixedZoneDeleteRecordsAreTheOnlyCleanupVariants()
        async throws
    {
        for (zone, cleanupMode) in [
            (perRunZone, "delete-zone"),
            (CloudKitDevelopmentAuditGuard.fixedManagedZoneName, "delete-records"),
        ] {
            let service = RecordingCommandService()
            let factory = RecordingCommandServiceFactory(service: service)
            var arguments = replacing(
                key: "--cleanup-mode",
                with: cleanupMode,
                in: validArguments(action: "cleanup")
            )
            arguments = replacing(key: "--zone", with: zone, in: arguments)

            _ = try await CloudKitDevelopmentAuditCommand.execute(
                arguments: arguments,
                environment: validEnvironment(
                    action: "cleanup",
                    cleanupMode: cleanupMode,
                    zoneName: zone
                ),
                runtimeBundleIdentifier: auditBundleID,
                runtimePlatform: .macOS,
                accountWitnessVerifier: validAccountWitnessVerifier(),
                makeService: { authorization in
                    try factory.makeService(authorization)
                }
            )

            XCTAssertEqual(factory.constructionCount, 1)
        }
    }

    func testServiceConstructionAndOperationFailuresAreContentFree() async {
        let secret = "raw-identity-payload-must-not-leak"
        let constructionFactory = RecordingCommandServiceFactory(
            service: RecordingCommandService(),
            constructionError: SecretCommandError(secret: secret)
        )
        await assertErrorIsContentFree(
            arguments: validArguments(action: "mac-launch"),
            factory: constructionFactory,
            expected: .serviceConstructionFailed,
            forbidden: secret
        )

        let operationFactory = RecordingCommandServiceFactory(
            service: RecordingCommandService(
                operationError: SecretCommandError(secret: secret)
            )
        )
        await assertErrorIsContentFree(
            arguments: validArguments(action: "mac-launch"),
            factory: operationFactory,
            expected: .serviceOperationFailed,
            forbidden: secret
        )
    }

    func testDescriptionsAndErrorsNeverContainRawArgumentsOrIdentity() async throws {
        let rawIdentity = "qa-account-secret-sentinel"
        let arguments = replacing(
            key: "--account-alias",
            with: rawIdentity,
            in: validArguments(action: "mac-launch")
        )
        let factory = RecordingCommandServiceFactory(
            service: RecordingCommandService()
        )
        let result = try await CloudKitDevelopmentAuditCommand.execute(
            arguments: arguments,
            environment: validEnvironment(
                action: "mac-launch",
                accountAlias: rawIdentity
            ),
            runtimeBundleIdentifier: auditBundleID,
            runtimePlatform: .macOS,
            accountWitnessVerifier: validAccountWitnessVerifier(
                accountAlias: rawIdentity
            ),
            makeService: { authorization in
                try factory.makeService(authorization)
            }
        )

        for value in [
            result.description,
            result.debugDescription,
            CloudKitDevelopmentAuditCommandAction.macLaunch.description,
            CloudKitDevelopmentAuditCleanupMode.deleteRecords.description,
            CloudKitDevelopmentAuditCommandError.invalidArguments.description,
        ] {
            XCTAssertFalse(value.contains(rawIdentity), value)
            XCTAssertFalse(value.contains(perRunZone), value)
            XCTAssertFalse(value.contains(containerID), value)
            XCTAssertFalse(value.contains(auditBundleID), value)
            XCTAssertFalse(value.contains("payload"), value.lowercased())
        }

        var invalid = arguments
        invalid.append(contentsOf: ["--account-alias", rawIdentity])
        do {
            _ = try await CloudKitDevelopmentAuditCommand.execute(
                arguments: invalid,
                environment: validEnvironment(
                    action: "mac-launch",
                    accountAlias: rawIdentity
                ),
                runtimeBundleIdentifier: auditBundleID,
                runtimePlatform: .macOS,
                accountWitnessVerifier: validAccountWitnessVerifier(
                    accountAlias: rawIdentity
                ),
                makeService: { authorization in
                    try factory.makeService(authorization)
                }
            )
            XCTFail("Expected duplicate raw identity to be rejected.")
        } catch {
            let text = String(describing: error)
            XCTAssertFalse(text.contains(rawIdentity), text)
            XCTAssertFalse(text.contains(perRunZone), text)
        }
    }

    private var perRunZone: String {
        "LocalJournalAuditV1-\(runID.uuidString)"
    }

    private var owner: String {
        "localjournal.task-owned.\(runID.uuidString)"
    }

    private func validArguments(
        action: String,
        cleanupMode: String = "delete-zone"
    ) -> [String] {
        [
            "--localjournal-cloudkit-development-audit",
            "--audit-action", action,
            "--run-id", runID.uuidString,
            "--zone", perRunZone,
            "--task-owner", owner,
            "--container-id", containerID,
            "--environment", "Development",
            "--database-scope", "private",
            "--team-id", "LOCALJOURNALTEAM",
            "--account-alias", "qa-account-a",
            "--device-id", "qa-device-udid",
            "--audit-bundle-id", auditBundleID,
            "--cleanup-mode", cleanupMode,
            "--fixture-manifest-digest", fixtureManifestDigest,
        ]
    }

    private func validEnvironment(
        action: String,
        cleanupMode: String = "delete-zone",
        zoneName: String? = nil,
        accountAlias: String = "qa-account-a"
    ) -> [String: String] {
        let platform = action == "mac-launch" || action == "cleanup"
            ? "macOS"
            : "iPhone"
        return [
            "ALLOW_REAL_CLOUDKIT_DEVELOPMENT_AUDIT": "1",
            "LOCALJOURNAL_CLOUDKIT_AUDIT_ACTION": action,
            "LOCALJOURNAL_CLOUDKIT_CLEANUP_MODE": cleanupMode,
            "LOCALJOURNAL_CLOUDKIT_AUDIT_PLATFORM": platform,
            "LOCALJOURNAL_CLOUDKIT_ACCOUNT_ALIAS": accountAlias,
            "LOCALJOURNAL_CLOUDKIT_TEAM_ID": "LOCALJOURNALTEAM",
            "LOCALJOURNAL_CLOUDKIT_DEVICE_ID": "qa-device-udid",
            "LOCALJOURNAL_CLOUDKIT_CONTAINER_ID": containerID,
            "LOCALJOURNAL_CLOUDKIT_ENVIRONMENT": "Development",
            "LOCALJOURNAL_CLOUDKIT_DATABASE_SCOPE": "private",
            "LOCALJOURNAL_CLOUDKIT_RUN_ID": runID.uuidString,
            "LOCALJOURNAL_CLOUDKIT_ZONE_NAME": zoneName ?? perRunZone,
            "LOCALJOURNAL_CLOUDKIT_TASK_OWNER": owner,
            "LOCALJOURNAL_CLOUDKIT_AUDIT_BUNDLE_ID": auditBundleID,
            "LOCALJOURNAL_CLOUDKIT_FIXTURE_MANIFEST_DIGEST":
                fixtureManifestDigest,
        ]
    }

    private func value(for key: String) -> String {
        let arguments = validArguments(action: "mac-launch")
        return arguments[arguments.firstIndex(of: key)! + 1]
    }

    private func removing(key: String, from arguments: [String]) -> [String] {
        var copy = arguments
        let index = copy.firstIndex(of: key)!
        copy.removeSubrange(index...(index + 1))
        return copy
    }

    private func replacing(
        key: String,
        with value: String,
        in arguments: [String]
    ) -> [String] {
        var copy = arguments
        let index = copy.firstIndex(of: key)!
        copy[index + 1] = value
        return copy
    }

    private func assertRejectedBeforeFactory(
        arguments: [String],
        environment: [String: String]? = nil,
        runtimeBundleIdentifier: String? = nil,
        runtimePlatform: CloudKitDevelopmentAuditPlatform? = nil,
        factory: RecordingCommandServiceFactory,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let action = argumentValue("--audit-action", in: arguments)
                ?? "mac-launch"
            _ = try await CloudKitDevelopmentAuditCommand.execute(
                arguments: arguments,
                environment: environment ?? validEnvironment(action: action),
                runtimeBundleIdentifier:
                    runtimeBundleIdentifier ?? auditBundleID,
                runtimePlatform:
                    runtimePlatform ?? expectedPlatform(for: action),
                accountWitnessVerifier: validAccountWitnessVerifier(),
                makeService: { authorization in
                    try factory.makeService(authorization)
                }
            )
            XCTFail("Expected fail-closed rejection.", file: file, line: line)
        } catch {
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditCommandError,
                .invalidArguments,
                file: file,
                line: line
            )
        }
        XCTAssertEqual(factory.constructionCount, 0, file: file, line: line)
    }

    private func assertErrorIsContentFree(
        arguments: [String],
        factory: RecordingCommandServiceFactory,
        expected: CloudKitDevelopmentAuditCommandError,
        forbidden: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await CloudKitDevelopmentAuditCommand.execute(
                arguments: arguments,
                environment: validEnvironment(
                    action: argumentValue("--audit-action", in: arguments)
                        ?? "mac-launch"
                ),
                runtimeBundleIdentifier: auditBundleID,
                runtimePlatform: expectedPlatform(
                    for: argumentValue("--audit-action", in: arguments)
                        ?? "mac-launch"
                ),
                accountWitnessVerifier: validAccountWitnessVerifier(),
                makeService: { authorization in
                    try factory.makeService(authorization)
                }
            )
            XCTFail("Expected service failure.", file: file, line: line)
        } catch {
            XCTAssertEqual(
                error as? CloudKitDevelopmentAuditCommandError,
                expected,
                file: file,
                line: line
            )
            let text = String(describing: error)
            XCTAssertFalse(text.contains(forbidden), text, file: file, line: line)
            XCTAssertFalse(text.contains(perRunZone), text, file: file, line: line)
        }
    }

    private func argumentValue(_ key: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: key),
              index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private func expectedPlatform(
        for action: String
    ) -> CloudKitDevelopmentAuditPlatform {
        action == "iphone-launch" || action == "post-cleanup"
            ? .iPhone
            : .macOS
    }

    private func validAccountWitnessVerifier(
        accountAlias: String = "qa-account-a"
    ) -> CloudKitDevelopmentAuditAccountWitnessVerifier {
        let identity = try! CloudKitStableAccountIdentity(
            recordName: qaAccountIdentity
        )
        return CloudKitDevelopmentAuditAccountWitnessVerifier(
            configuration:
                CloudKitDevelopmentAuditAccountWitnessConfiguration(
                    expectedContainerIdentifier: containerID,
                    expectedEnvironment: .development,
                    expectedDatabaseScope: .privateDatabase,
                    expectedAccountAlias: accountAlias,
                    expectedTeamIdentifier: "LOCALJOURNALTEAM",
                    expectedQAIdentity: identity,
                    authorizedMacIdentity: identity,
                    authorizedIPhoneIdentity: identity
                ),
            identitySource: FixedStableAccountIdentitySource(identity: identity)
        )
    }

    private func executeWithAccountWitness(
        arguments: [String],
        environment: [String: String],
        runtimePlatform: CloudKitDevelopmentAuditPlatform,
        accountWitness: TestAccountWitnessAuthorization?,
        factory: RecordingCommandServiceFactory
    ) async throws -> CloudKitDevelopmentAuditCommandResult {
        let verifier: CloudKitDevelopmentAuditAccountWitnessVerifier?
        if let accountWitness {
            let observedIdentity = try accountWitness.observedIdentity.map {
                try CloudKitStableAccountIdentity(recordName: $0)
            }
            verifier = CloudKitDevelopmentAuditAccountWitnessVerifier(
                configuration:
                    CloudKitDevelopmentAuditAccountWitnessConfiguration(
                        expectedContainerIdentifier:
                            accountWitness.expectedContainerIdentifier,
                        expectedEnvironment:
                            accountWitness.expectedEnvironment,
                        expectedDatabaseScope:
                            accountWitness.expectedDatabaseScope,
                        expectedAccountAlias:
                            accountWitness.expectedAccountAlias,
                        expectedTeamIdentifier:
                            accountWitness.expectedTeamIdentifier,
                        expectedQAIdentity:
                            try accountWitness.expectedQAIdentity.map {
                                try CloudKitStableAccountIdentity(recordName: $0)
                            },
                        authorizedMacIdentity:
                            try accountWitness.authorizedMacIdentity.map {
                                try CloudKitStableAccountIdentity(recordName: $0)
                            },
                        authorizedIPhoneIdentity:
                            try accountWitness.authorizedIPhoneIdentity.map {
                                try CloudKitStableAccountIdentity(recordName: $0)
                            }
                    ),
                identitySource: FixedStableAccountIdentitySource(
                    identity: observedIdentity
                )
            )
        } else {
            verifier = nil
        }
        return try await CloudKitDevelopmentAuditCommand.execute(
            arguments: arguments,
            environment: environment,
            runtimeBundleIdentifier: auditBundleID,
            runtimePlatform: runtimePlatform,
            accountWitnessVerifier: verifier,
            makeService: { authorization in
                try factory.makeService(authorization)
            }
        )
    }
}

private struct FixedStableAccountIdentitySource:
    CloudKitStableAccountIdentitySource, Sendable {
    let identity: CloudKitStableAccountIdentity?

    func stableAccountIdentity() async throws
        -> CloudKitStableAccountIdentity? {
        identity
    }
}

private struct TestAccountWitnessAuthorization: Sendable {
    let expectedContainerIdentifier: String?
    let expectedEnvironment: CloudKitAuditEnvironment?
    let expectedDatabaseScope: CloudKitAuditDatabaseScope?
    let expectedAccountAlias: String?
    let expectedTeamIdentifier: String?
    let expectedQAIdentity: String?
    let authorizedMacIdentity: String?
    let authorizedIPhoneIdentity: String?
    let observedIdentity: String?

    func replacing(
        expectedContainerIdentifier: String?? = nil,
        expectedEnvironment: CloudKitAuditEnvironment?? = nil,
        expectedDatabaseScope: CloudKitAuditDatabaseScope?? = nil,
        expectedAccountAlias: String?? = nil,
        expectedTeamIdentifier: String?? = nil,
        expectedQAIdentity: String?? = nil,
        authorizedMacIdentity: String?? = nil,
        authorizedIPhoneIdentity: String?? = nil,
        observedIdentity: String?? = nil
    ) -> Self {
        Self(
            expectedContainerIdentifier:
                expectedContainerIdentifier ?? self.expectedContainerIdentifier,
            expectedEnvironment:
                expectedEnvironment ?? self.expectedEnvironment,
            expectedDatabaseScope:
                expectedDatabaseScope ?? self.expectedDatabaseScope,
            expectedAccountAlias:
                expectedAccountAlias ?? self.expectedAccountAlias,
            expectedTeamIdentifier:
                expectedTeamIdentifier ?? self.expectedTeamIdentifier,
            expectedQAIdentity:
                expectedQAIdentity ?? self.expectedQAIdentity,
            authorizedMacIdentity:
                authorizedMacIdentity ?? self.authorizedMacIdentity,
            authorizedIPhoneIdentity:
                authorizedIPhoneIdentity ?? self.authorizedIPhoneIdentity,
            observedIdentity: observedIdentity ?? self.observedIdentity
        )
    }
}

private final class RecordingCommandServiceFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let service: RecordingCommandService
    private let constructionError: (any Error)?
    private var storedAuthorizations: [CloudKitDevelopmentAuditAuthorization] = []

    init(
        service: RecordingCommandService,
        constructionError: (any Error)? = nil
    ) {
        self.service = service
        self.constructionError = constructionError
    }

    var constructionCount: Int {
        lock.withLock { storedAuthorizations.count }
    }

    var authorizations: [CloudKitDevelopmentAuditAuthorization] {
        lock.withLock { storedAuthorizations }
    }

    func makeService(
        _ authorization: CloudKitDevelopmentAuditAuthorization
    ) throws -> any CloudKitDevelopmentAuditCommandService {
        lock.withLock { storedAuthorizations.append(authorization) }
        if let constructionError { throw constructionError }
        return service
    }
}

private actor RecordingCommandService: CloudKitDevelopmentAuditCommandService {
    struct Call: Equatable, Sendable {
        let action: CloudKitDevelopmentAuditCommandAction
        let platform: CloudKitDevelopmentAuditPlatform
        let cleanupMode: CloudKitDevelopmentAuditCleanupMode
    }

    private let operationError: (any Error)?
    private let completionMutation: CompletionMutation
    private var calls: [Call] = []

    init(
        operationError: (any Error)? = nil,
        completionMutation: CompletionMutation = .exact
    ) {
        self.operationError = operationError
        self.completionMutation = completionMutation
    }

    func perform(
        invocation: CloudKitDevelopmentAuditCommandInvocation
    ) async throws -> CloudKitDevelopmentAuditCommandCompletion {
        calls.append(
            Call(
                action: invocation.action,
                platform: invocation.platform,
                cleanupMode: invocation.cleanupMode
            )
        )
        if let operationError { throw operationError }
        return completionMutation.completion(for: invocation)
    }

    func callsSnapshot() -> [Call] { calls }
}

private enum CompletionMutation: String, CaseIterable, Sendable {
    case exact
    case noDurableEvidence
    case wrongActionScope
    case wrongFixtureManifest
    case wrongServerConfirmation
    case wrongReceiptTransition
    case wrongCleanupState

    func completion(
        for invocation: CloudKitDevelopmentAuditCommandInvocation
    ) -> CloudKitDevelopmentAuditCommandCompletion {
        let expected = expectedCompletion(for: invocation)
        switch self {
        case .exact:
            return expected
        case .noDurableEvidence:
            return CloudKitDevelopmentAuditCommandCompletion(
                invocation: invocation,
                serverConfirmation: .temporaryZoneAbsenceRefetched,
                receiptTransition: .temporaryZoneDeletionObserved,
                cleanupState: .independentlyVerified
            )
        case .wrongActionScope:
            return CloudKitDevelopmentAuditCommandCompletion(
                invocation: CloudKitDevelopmentAuditCommandInvocation(
                    authorization: invocation.authorization,
                    action: .cleanup,
                    platform: .macOS,
                    cleanupMode: invocation.cleanupMode,
                    fixtureManifestDigest: invocation.fixtureManifestDigest
                ),
                serverConfirmation: expected.serverConfirmation,
                receiptTransition: expected.receiptTransition,
                cleanupState: expected.cleanupState
            )
        case .wrongFixtureManifest:
            return CloudKitDevelopmentAuditCommandCompletion(
                invocation: CloudKitDevelopmentAuditCommandInvocation(
                    authorization: invocation.authorization,
                    action: invocation.action,
                    platform: invocation.platform,
                    cleanupMode: invocation.cleanupMode,
                    fixtureManifestDigest: String(repeating: "b", count: 64)
                ),
                serverConfirmation: expected.serverConfirmation,
                receiptTransition: expected.receiptTransition,
                cleanupState: expected.cleanupState
            )
        case .wrongServerConfirmation:
            return CloudKitDevelopmentAuditCommandCompletion(
                invocation: invocation,
                serverConfirmation: .temporaryZoneAbsenceRefetched,
                receiptTransition: expected.receiptTransition,
                cleanupState: expected.cleanupState
            )
        case .wrongReceiptTransition:
            return CloudKitDevelopmentAuditCommandCompletion(
                invocation: invocation,
                serverConfirmation: expected.serverConfirmation,
                receiptTransition: .temporaryZoneDeletionObserved,
                cleanupState: expected.cleanupState
            )
        case .wrongCleanupState:
            return CloudKitDevelopmentAuditCommandCompletion(
                invocation: invocation,
                serverConfirmation: expected.serverConfirmation,
                receiptTransition: expected.receiptTransition,
                cleanupState: .independentlyVerified
            )
        }
    }

    private func expectedCompletion(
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
}

private struct SecretCommandError: Error, Sendable {
    let secret: String
}
