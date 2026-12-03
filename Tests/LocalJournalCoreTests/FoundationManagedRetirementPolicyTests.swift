import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedRetirementPolicyTests: XCTestCase {
    func testBuiltInDefaultRetainsEveryReplacementAndDeniesEveryDeletionTarget() {
        let decision = JournalManagedRetirementPolicy().evaluate(
            evidence: .none,
            incidents: .clear,
            internalRequest: nil
        )

        XCTAssertEqual(decision.disposition, .deniedMissingEvidence)
        XCTAssertEqual(
            Set(JournalManagedRetirementSwitch.allCases),
            [
                .searchCache,
                .startupSnapshot,
                .timelineCatalog,
                .iCloudEntryHydrationCoordinator,
                .firstInstallDraftCloudStore,
            ]
        )
        XCTAssertEqual(decision.switches, .allRetained)
        XCTAssertEqual(
            Set(JournalManagedRetirementDeletionTarget.allCases),
            [
                .legacyAuthorityRoots,
                .legacyBackups,
                .sqliteDatabase,
                .sqliteWAL,
                .sqliteSHM,
                .syncOutbox,
                .syncInbox,
                .acknowledgementLedger,
                .cloudKitRecords,
                .cloudKitSchema,
                .cloudKitZone,
                .mediaBlobs,
                .authorityWitnesses,
            ]
        )
        for target in JournalManagedRetirementDeletionTarget.allCases {
            XCTAssertFalse(decision.allowsDeletion(of: target))
            XCTAssertFalse(
                JournalManagedRetirementPolicy.allowsDeletion(of: target)
            )
        }
    }

    func testMissingEachTypedEvidenceDeniesEligibility() throws {
        let complete = try evidence()

        for kind in JournalManagedRetirementEvidenceKind.allCases {
            let decision = JournalManagedRetirementPolicy().evaluate(
                evidence: complete.removing(kind),
                incidents: .clear,
                internalRequest: nil
            )

            XCTAssertEqual(decision.disposition, .deniedMissingEvidence)
            XCTAssertEqual(decision.diagnostic.missingEvidence, [kind])
            XCTAssertEqual(decision.switches, .allRetained)
        }
    }

    func testBindingMismatchAndInvalidTwoBuildObservationFailClosed() throws {
        let expected = try binding()
        let mismatched = try binding(
            scopeDigest: digest("9"),
            sourceDigest: digest("8")
        )
        var inputs = try evidence(binding: expected)
        inputs.fullExport = JournalManagedRetirementReceipt(
            binding: mismatched
        )

        var decision = JournalManagedRetirementPolicy().evaluate(
            evidence: inputs,
            incidents: .clear,
            internalRequest: nil
        )
        XCTAssertEqual(decision.disposition, .deniedEvidenceMismatch)
        XCTAssertEqual(decision.switches, .allRetained)

        inputs = try evidence(binding: expected)
        inputs.observationWindowAndMixedVersion =
            JournalManagedRetirementObservationReceipt(
                binding: expected,
                firstBuildDigest: digest("3"),
                secondBuildDigest: digest("3"),
                declaredWindowCompleted: true,
                mixedVersionPolicyPassed: true
            )
        decision = JournalManagedRetirementPolicy().evaluate(
            evidence: inputs,
            incidents: .clear,
            internalRequest: nil
        )
        XCTAssertEqual(decision.disposition, .deniedEvidenceMismatch)

        inputs.observationWindowAndMixedVersion =
            JournalManagedRetirementObservationReceipt(
                binding: expected,
                firstBuildDigest: digest("3"),
                secondBuildDigest: digest("4"),
                declaredWindowCompleted: false,
                mixedVersionPolicyPassed: true
            )
        decision = JournalManagedRetirementPolicy().evaluate(
            evidence: inputs,
            incidents: .clear,
            internalRequest: nil
        )
        XCTAssertEqual(decision.disposition, .deniedEvidenceMismatch)
    }

    func testP0P1AndObservationResetAlwaysDenyEligibility() throws {
        let complete = try evidence()
        for incidents in [
            JournalManagedRetirementIncidentState(
                unresolvedP0Count: 1,
                unresolvedP1Count: 0,
                observationResetRequired: false
            ),
            JournalManagedRetirementIncidentState(
                unresolvedP0Count: 0,
                unresolvedP1Count: 1,
                observationResetRequired: false
            ),
        ] {
            let decision = JournalManagedRetirementPolicy().evaluate(
                evidence: complete,
                incidents: incidents,
                internalRequest: nil
            )
            XCTAssertEqual(decision.disposition, .deniedBlockingDefect)
            XCTAssertEqual(decision.switches, .allRetained)
        }

        let reset = JournalManagedRetirementPolicy().evaluate(
            evidence: complete,
            incidents: JournalManagedRetirementIncidentState(
                unresolvedP0Count: 0,
                unresolvedP1Count: 0,
                observationResetRequired: true
            ),
            internalRequest: nil
        )
        XCTAssertEqual(reset.disposition, .deniedObservationReset)
        XCTAssertEqual(reset.switches, .allRetained)
    }

    func testCompleteEvidenceWithoutExplicitRequestIsEligibleButDisabled()
        throws
    {
        let decision = JournalManagedRetirementPolicy().evaluate(
            evidence: try evidence(),
            incidents: .clear,
            internalRequest: nil
        )

        XCTAssertEqual(decision.disposition, .eligibleButDisabled)
        XCTAssertEqual(decision.switches, .allRetained)
        XCTAssertTrue(decision.diagnostic.missingEvidence.isEmpty)
    }

    func testExactExplicitInternalRequestEnablesOnlyRequestedReplacementSwitches()
        throws
    {
        let binding = try binding()
        let request = JournalManagedRetirementInternalRequest(
            binding: binding,
            authorizationDigest: digest("7"),
            requestedSwitches: [.searchCache, .timelineCatalog]
        )
        let decision = JournalManagedRetirementPolicy().evaluate(
            evidence: try evidence(binding: binding),
            incidents: .clear,
            internalRequest: request
        )

        XCTAssertEqual(
            decision.disposition,
            .eligibleForGuardedInternalEnablement
        )
        XCTAssertTrue(decision.switches.searchCacheRetirementEnabled)
        XCTAssertFalse(decision.switches.startupSnapshotRetirementEnabled)
        XCTAssertTrue(decision.switches.timelineCatalogRetirementEnabled)
        XCTAssertFalse(
            decision.switches
                .iCloudEntryHydrationCoordinatorRetirementEnabled
        )
        XCTAssertFalse(
            decision.switches
                .firstInstallDraftCloudStoreRetirementEnabled
        )
        for target in JournalManagedRetirementDeletionTarget.allCases {
            XCTAssertFalse(decision.allowsDeletion(of: target))
        }
    }

    func testEmptyOrMismatchedInternalRequestFailsClosed() throws {
        let expected = try binding()
        let evidence = try evidence(binding: expected)
        let requests = [
            JournalManagedRetirementInternalRequest(
                binding: expected,
                authorizationDigest: digest("7"),
                requestedSwitches: []
            ),
            JournalManagedRetirementInternalRequest(
                binding: try binding(
                    scopeDigest: digest("8"),
                    sourceDigest: expected.integratedSourceDigest
                ),
                authorizationDigest: digest("7"),
                requestedSwitches: [.searchCache]
            ),
        ]

        for request in requests {
            let decision = JournalManagedRetirementPolicy().evaluate(
                evidence: evidence,
                incidents: .clear,
                internalRequest: request
            )
            XCTAssertEqual(decision.disposition, .deniedRequestMismatch)
            XCTAssertEqual(decision.switches, .allRetained)
        }
    }

    func testDiagnosticsAndDescriptionsAreContentFree() throws {
        let scopeSecret = digest("a")
        let sourceSecret = digest("b")
        let firstBuildSecret = digest("c")
        let secondBuildSecret = digest("d")
        let authorizationSecret = digest("e")
        let binding = try binding(
            scopeDigest: scopeSecret,
            sourceDigest: sourceSecret
        )
        var evidence = try evidence(binding: binding)
        evidence.observationWindowAndMixedVersion =
            JournalManagedRetirementObservationReceipt(
                binding: binding,
                firstBuildDigest: firstBuildSecret,
                secondBuildDigest: secondBuildSecret,
                declaredWindowCompleted: true,
                mixedVersionPolicyPassed: true
            )
        let decision = JournalManagedRetirementPolicy().evaluate(
            evidence: evidence,
            incidents: .clear,
            internalRequest: JournalManagedRetirementInternalRequest(
                binding: binding,
                authorizationDigest: authorizationSecret,
                requestedSwitches: [.searchCache]
            )
        )

        let diagnosticBytes = try JSONEncoder().encode(decision.diagnostic)
        let diagnostic = String(decoding: diagnosticBytes, as: UTF8.self)
        let description = String(describing: decision.diagnostic)
        for secret in [
            scopeSecret,
            sourceSecret,
            firstBuildSecret,
            secondBuildSecret,
            authorizationSecret,
        ] {
            XCTAssertFalse(diagnostic.contains(secret))
            XCTAssertFalse(description.contains(secret))
        }
        XCTAssertEqual(
            description,
            "JournalManagedRetirementDiagnostic(redacted)"
        )
    }

    private func evidence(
        binding: JournalManagedRetirementEvidenceBinding? = nil
    ) throws -> JournalManagedRetirementEvidenceInputs {
        let binding = try binding ?? self.binding()
        let receipt = JournalManagedRetirementReceipt(binding: binding)
        return JournalManagedRetirementEvidenceInputs(
            phase9TextRestoreAndCutover: receipt,
            phase10ByteExactMediaRestore: receipt,
            observationWindowAndMixedVersion:
                JournalManagedRetirementObservationReceipt(
                    binding: binding,
                    firstBuildDigest: digest("3"),
                    secondBuildDigest: digest("4"),
                    declaredWindowCompleted: true,
                    mixedVersionPolicyPassed: true
                ),
            replacementReconstructionAndEquivalence: receipt,
            fullExport: receipt,
            rollbackDrill: receipt
        )
    }

    private func binding(
        scopeDigest: String? = nil,
        sourceDigest: String? = nil
    ) throws -> JournalManagedRetirementEvidenceBinding {
        try JournalManagedRetirementEvidenceBinding(
            scopeDigest: scopeDigest ?? digest("1"),
            integratedSourceDigest: sourceDigest ?? digest("2"),
            observationGeneration: 1
        )
    }

    private func digest(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }
}
