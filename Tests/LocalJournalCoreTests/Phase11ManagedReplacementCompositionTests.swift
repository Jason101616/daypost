import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class Phase11ManagedReplacementCompositionTests: XCTestCase {
    func testDocumentLegacyImportAndCompatibilityFixturesAlwaysUseFileRepository()
        throws
    {
        let binding = try evidenceBinding()
        let guarded = retirementDecision(
            disposition: .eligibleForGuardedInternalEnablement,
            enabled: Set(JournalManagedReplacementPath.allCases.map(\.retirementSwitch))
        )

        for mode in [
            JournalManagedReplacementMode.document,
            .legacyImport,
            .compatibilityFixture,
        ] {
            let report = JournalManagedReplacementCompositionPolicy().evaluate(
                input(
                    mode: mode,
                    milestone: .postHour72GuardedInternal,
                    retirement: guarded,
                    binding: binding,
                    receipts: try receipts(binding: binding)
                )
            )

            XCTAssertEqual(report.authority, .fileJournalRepository)
            XCTAssertFalse(report.localSQLiteEditingEnabled)
            XCTAssertFalse(report.managedExportEnabled)
            for path in JournalManagedReplacementPath.allCases {
                let decision = try XCTUnwrap(report.decision(for: path))
                XCTAssertEqual(decision.disposition, .retainedFileRepository)
                XCTAssertFalse(decision.replacementEnabled)
                XCTAssertTrue(decision.compatibilityPathEnabled)
                XCTAssertTrue(decision.compatibilityCodeRetained)
            }
        }
    }

    func testHour72DefaultRetainsEveryManagedCompatibilityPath() throws {
        let binding = try evidenceBinding()
        let guarded = retirementDecision(
            disposition: .eligibleForGuardedInternalEnablement,
            enabled: Set(JournalManagedReplacementPath.allCases.map(\.retirementSwitch))
        )
        let report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .hour72Default,
                retirement: guarded,
                binding: binding,
                receipts: try receipts(binding: binding)
            )
        )

        XCTAssertEqual(report.authority, .managedSQLite)
        for path in JournalManagedReplacementPath.allCases {
            let decision = try XCTUnwrap(report.decision(for: path))
            XCTAssertEqual(decision.disposition, .retainedHour72Default)
            XCTAssertFalse(decision.replacementEnabled)
            XCTAssertTrue(decision.compatibilityPathEnabled)
            XCTAssertTrue(decision.compatibilityCodeRetained)
            XCTAssertFalse(decision.actualRetirementPerformed)
        }
    }

    func testManagedReplacementRequiresExactBoundReconstructionEquivalenceAndObservation()
        throws
    {
        let binding = try evidenceBinding()
        let guarded = retirementDecision(
            disposition: .eligibleForGuardedInternalEnablement,
            enabled: [.searchCache]
        )
        let context = try verificationContext(binding: binding)
        let exact = try verifiedReceipt(
            path: .searchCache,
            binding: binding,
            context: context
        )
        let wrongBinding = try evidenceBinding(scope: digest("9"))
        let mismatches = [
            JournalManagedReplacementReceipt(
                path: .searchCache,
                binding: wrongBinding,
                reconstructedSourceDigest: digest("3"),
                reconstructedReplacementDigest: digest("3"),
                equivalenceSourceDigest: digest("4"),
                equivalenceReplacementDigest: digest("4"),
                observation: try observation(binding: wrongBinding)
            ),
            JournalManagedReplacementReceipt(
                path: .searchCache,
                binding: binding,
                reconstructedSourceDigest: digest("3"),
                reconstructedReplacementDigest: digest("5"),
                equivalenceSourceDigest: digest("4"),
                equivalenceReplacementDigest: digest("4"),
                observation: try observation(binding: binding)
            ),
            JournalManagedReplacementReceipt(
                path: .searchCache,
                binding: binding,
                reconstructedSourceDigest: digest("3"),
                reconstructedReplacementDigest: digest("3"),
                equivalenceSourceDigest: digest("4"),
                equivalenceReplacementDigest: digest("5"),
                observation: try observation(
                    binding: binding,
                    completed: false
                )
            ),
        ]

        for candidate in mismatches + [] {
            let report = JournalManagedReplacementCompositionPolicy().evaluate(
                input(
                    mode: .managed,
                    milestone: .postHour72GuardedInternal,
                    retirement: guarded,
                    binding: binding,
                    receipts: [candidate],
                    verificationContext: context
                )
            )
            XCTAssertEqual(
                report.decision(for: .searchCache)?.disposition,
                .deniedEvidenceMismatch
            )
        }

        let exactReport = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: guarded,
                binding: binding,
                receipts: [exact],
                verificationContext: context
            )
        )
        XCTAssertEqual(
            exactReport.decision(for: .searchCache)?.disposition,
            .replacementSelected
        )
    }

    func testForgedMatchingDigestsCannotSelectReplacementWithoutVerifierIssuedTaskOwnedReceipt()
        throws
    {
        let binding = try evidenceBinding()
        let context = try verificationContext(binding: binding)
        let forged = try receipt(path: .searchCache, binding: binding)
        let report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: retirementDecision(
                    disposition: .eligibleForGuardedInternalEnablement,
                    enabled: [.searchCache]
                ),
                binding: binding,
                receipts: [forged],
                verificationContext: context
            )
        )

        XCTAssertEqual(
            report.decision(for: .searchCache)?.disposition,
            .deniedEvidenceMismatch
        )
        XCTAssertFalse(
            try XCTUnwrap(report.decision(for: .searchCache))
                .replacementEnabled
        )
    }

    func testCallerClaimedTaskOwnershipCannotMintReceiptWithoutVerifiedRunOwnedArtifacts()
        throws
    {
        let binding = try evidenceBinding()
        let claim = try receipt(path: .searchCache, binding: binding)

        XCTAssertThrowsError(
            try JournalManagedReplacementReceiptVerifier().verify(
                claim,
                context: try verificationContext(binding: binding)
            )
        )
    }

    func testVerifierIssuedReceiptBindsEveryFixtureAndGenerationCoordinate()
        throws
    {
        let binding = try evidenceBinding()
        let context = try verificationContext(binding: binding)
        let verified = try verifiedReceipt(
            path: .searchCache,
            binding: binding,
            context: context
        )
        let retirement = retirementDecision(
            disposition: .eligibleForGuardedInternalEnablement,
            enabled: [.searchCache]
        )
        var report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: retirement,
                binding: binding,
                receipts: [verified],
                verificationContext: context
            )
        )
        XCTAssertEqual(
            report.decision(for: .searchCache)?.disposition,
            .replacementSelected
        )

        let oneUseClaim = try receipt(
            path: .searchCache,
            binding: binding
        )
        let oneUseCapability =
            try JournalManagedReplacementArtifactVerifier.issueCapability(
                for: oneUseClaim,
                context: context,
                artifacts: try artifactSet(
                    claim: oneUseClaim,
                    context: context
                )
            )
        _ = try JournalManagedReplacementReceiptVerifier().verify(
            oneUseClaim,
            context: context,
            using: oneUseCapability
        )
        XCTAssertThrowsError(
            try JournalManagedReplacementReceiptVerifier().verify(
                oneUseClaim,
                context: context,
                using: oneUseCapability
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedReplacementVerificationError,
                .capabilityConsumed
            )
        }

        let mismatchedContexts = [
            try verificationContext(
                binding: binding,
                sourceDigest: digest("9"),
                runRootURL: context.runRootURL
            ),
            try verificationContext(
                binding: binding,
                namespaceDigest: digest("9"),
                runRootURL: context.runRootURL
            ),
            try verificationContext(
                binding: binding,
                storeIdentityDigest: digest("9"),
                runRootURL: context.runRootURL
            ),
            try verificationContext(
                binding: binding,
                highWaterGeneration: 2,
                runRootURL: context.runRootURL
            ),
            try verificationContext(
                binding: binding,
                fixtureOwnership: .livePersonalJournal,
                runRootURL: context.runRootURL
            ),
            try verificationContext(
                binding: binding,
                observationGeneration: 2,
                runRootURL: context.runRootURL
            ),
        ]
        for mismatched in mismatchedContexts {
            report = JournalManagedReplacementCompositionPolicy().evaluate(
                input(
                    mode: .managed,
                    milestone: .postHour72GuardedInternal,
                    retirement: retirement,
                    binding: binding,
                    receipts: [verified],
                    verificationContext: mismatched
                )
            )
            XCTAssertEqual(
                report.decision(for: .searchCache)?.disposition,
                .deniedEvidenceMismatch
            )
        }

        let unownedClaim = try receipt(
            path: .searchCache,
            binding: binding
        )
        let unownedContext = try verificationContext(
            binding: binding,
            fixtureOwnership: .unowned
        )
        let unownedArtifacts = try artifactSet(
            claim: unownedClaim,
            context: unownedContext
        )
        XCTAssertThrowsError(
            try JournalManagedReplacementArtifactVerifier.issueCapability(
                for: unownedClaim,
                context: unownedContext,
                artifacts: unownedArtifacts
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedReplacementVerificationError,
                .fixtureOwnershipRequired
            )
        }
    }

    func testGuardedManagedSelectionIsIndependentPerPath() throws {
        let binding = try evidenceBinding()
        let context = try verificationContext(binding: binding)
        let guarded = retirementDecision(
            disposition: .eligibleForGuardedInternalEnablement,
            enabled: [.searchCache, .timelineCatalog]
        )
        let report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: guarded,
                binding: binding,
                receipts: [
                    try verifiedReceipt(
                        path: .searchCache,
                        binding: binding,
                        context: context
                    ),
                    try verifiedReceipt(
                        path: .timelineCatalog,
                        binding: binding,
                        context: context
                    ),
                ],
                verificationContext: context
            )
        )

        XCTAssertEqual(
            report.decision(for: .searchCache)?.disposition,
            .replacementSelected
        )
        XCTAssertEqual(
            report.decision(for: .timelineCatalog)?.disposition,
            .replacementSelected
        )
        for path in JournalManagedReplacementPath.allCases
            where path != .searchCache && path != .timelineCatalog
        {
            XCTAssertEqual(
                report.decision(for: path)?.disposition,
                .deniedRetirementIneligible
            )
        }
    }

    func testEvidenceForOnePathCannotEnableAnother() throws {
        let binding = try evidenceBinding()
        let context = try verificationContext(binding: binding)
        let guarded = retirementDecision(
            disposition: .eligibleForGuardedInternalEnablement,
            enabled: [.searchCache, .startupSnapshot]
        )
        let report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: guarded,
                binding: binding,
                receipts: [
                    try verifiedReceipt(
                        path: .searchCache,
                        binding: binding,
                        context: context
                    ),
                ],
                verificationContext: context
            )
        )

        XCTAssertEqual(
            report.decision(for: .searchCache)?.disposition,
            .replacementSelected
        )
        XCTAssertEqual(
            report.decision(for: .startupSnapshot)?.disposition,
            .deniedEvidenceMismatch
        )
    }

    func testRollbackRestartsOnlyReadOnlyCompatibilityWithoutChangingAuthority()
        throws
    {
        let binding = try evidenceBinding()
        let report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: retirementDecision(
                    disposition: .eligibleForGuardedInternalEnablement,
                    enabled: [.searchCache]
                ),
                binding: binding,
                receipts: [try receipt(path: .searchCache, binding: binding)],
                rollback: JournalManagedReplacementRollbackRequest(
                    paths: [.searchCache],
                    requestedCompatibilityAccess: .readOnly,
                    proposedHighWaterState: .managedCommitted
                )
            )
        )

        let decision = try XCTUnwrap(report.decision(for: .searchCache))
        XCTAssertEqual(decision.disposition, .rollbackCompatibilityRestarted)
        XCTAssertEqual(report.authority, .managedSQLite)
        XCTAssertEqual(report.activeWriterCountAfter, 1)
        XCTAssertEqual(
            report.highWaterStateAfter,
            JournalManagedAuthorityHighWaterState.managedCommitted
        )
        XCTAssertFalse(decision.replacementEnabled)
        XCTAssertTrue(decision.compatibilityPathEnabled)
        XCTAssertEqual(decision.compatibilityAccess, .readOnly)
        XCTAssertFalse(decision.allowsEvidenceDeletion)
    }

    func testRollbackRejectsSecondWriterAndHighWaterRegression() throws {
        let binding = try evidenceBinding()
        let policy = JournalManagedReplacementCompositionPolicy()
        let request = JournalManagedReplacementRollbackRequest(
            paths: [.searchCache],
            requestedCompatibilityAccess: .readWrite,
            proposedHighWaterState: .managedCommitted
        )
        var report = policy.evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: retirementDecision(
                    disposition: .eligibleForGuardedInternalEnablement,
                    enabled: [.searchCache]
                ),
                binding: binding,
                receipts: [try receipt(path: .searchCache, binding: binding)],
                rollback: request
            )
        )
        XCTAssertEqual(
            report.decision(for: .searchCache)?.disposition,
            .deniedRollbackWouldCreateSecondWriter
        )
        XCTAssertEqual(report.activeWriterCountAfter, 1)

        report = policy.evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: retirementDecision(
                    disposition: .eligibleForGuardedInternalEnablement,
                    enabled: [.searchCache]
                ),
                binding: binding,
                receipts: [try receipt(path: .searchCache, binding: binding)],
                rollback: JournalManagedReplacementRollbackRequest(
                    paths: [.searchCache],
                    requestedCompatibilityAccess: .readOnly,
                    proposedHighWaterState: .legacyFileConfirmed
                )
            )
        )
        XCTAssertEqual(
            report.decision(for: .searchCache)?.disposition,
            .deniedRollbackWouldLowerHighWater
        )
        XCTAssertEqual(
            report.highWaterStateAfter,
            JournalManagedAuthorityHighWaterState.managedCommitted
        )
    }

    func testPausedCloudAndMediaKeepLocalSQLiteEditingAndExportUsable()
        throws
    {
        let binding = try evidenceBinding()
        let report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .hour72Default,
                retirement: retirementDecision(
                    disposition: .eligibleButDisabled,
                    enabled: []
                ),
                binding: binding,
                receipts: [],
                services: .allPaused
            )
        )

        XCTAssertFalse(report.services.cloudFetchEnabled)
        XCTAssertFalse(report.services.cloudPublishEnabled)
        XCTAssertFalse(report.services.mediaTransferEnabled)
        XCTAssertTrue(report.localSQLiteEditingEnabled)
        XCTAssertTrue(report.managedExportEnabled)
    }

    func testDiagnosticsAreContentFreeAndNoDecisionRetiresOrDeletes() throws {
        let binding = try evidenceBinding(scope: digest("a"))
        let context = try verificationContext(binding: binding)
        let report = JournalManagedReplacementCompositionPolicy().evaluate(
            input(
                mode: .managed,
                milestone: .postHour72GuardedInternal,
                retirement: retirementDecision(
                    disposition: .eligibleForGuardedInternalEnablement,
                    enabled: [.searchCache]
                ),
                binding: binding,
                receipts: [
                    try verifiedReceipt(
                        path: .searchCache,
                        binding: binding,
                        context: context
                    ),
                ],
                verificationContext: context
            )
        )

        let data = try JSONEncoder().encode(report.diagnostics)
        let encoded = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(encoded.contains(binding.scopeDigest))
        XCTAssertFalse(encoded.contains(binding.integratedSourceDigest))
        XCTAssertEqual(
            String(describing: report.diagnostics),
            "JournalManagedReplacementDiagnostics(redacted)"
        )
        for decision in report.decisions {
            XCTAssertFalse(decision.actualRetirementPerformed)
            XCTAssertFalse(decision.allowsEvidenceDeletion)
        }
    }

    private func input(
        mode: JournalManagedReplacementMode,
        milestone: JournalManagedReplacementMilestone,
        retirement: JournalManagedRetirementDecision,
        binding: JournalManagedRetirementEvidenceBinding,
        receipts: [JournalManagedReplacementReceipt],
        services: JournalManagedReplacementServiceState = .allAvailable,
        rollback: JournalManagedReplacementRollbackRequest? = nil,
        verificationContext:
            JournalManagedReplacementVerificationContext? = nil
    ) -> JournalManagedReplacementCompositionInput {
        JournalManagedReplacementCompositionInput(
            mode: mode,
            milestone: milestone,
            retirementDecision: retirement,
            retirementEvidenceBinding: binding,
            replacementReceipts: receipts,
            authorityHighWaterState: .managedCommitted,
            activeWriterCount: 1,
            services: services,
            rollbackRequest: rollback,
            receiptVerificationContext: verificationContext
        )
    }

    private func retirementDecision(
        disposition: JournalManagedRetirementDisposition,
        enabled: Set<JournalManagedRetirementSwitch>
    ) -> JournalManagedRetirementDecision {
        let switches = JournalManagedRetirementSwitchSnapshot(enabled: enabled)
        return JournalManagedRetirementDecision(
            disposition: disposition,
            switches: switches,
            diagnostic: JournalManagedRetirementDiagnostic(
                disposition: disposition,
                missingEvidence: [],
                switches: switches,
                unresolvedP0Count: 0,
                unresolvedP1Count: 0,
                observationResetRequired: false
            )
        )
    }

    private func receipts(
        binding: JournalManagedRetirementEvidenceBinding
    ) throws -> [JournalManagedReplacementReceipt] {
        try JournalManagedReplacementPath.allCases.map {
            try receipt(path: $0, binding: binding)
        }
    }

    private func receipt(
        path: JournalManagedReplacementPath,
        binding: JournalManagedRetirementEvidenceBinding
    ) throws -> JournalManagedReplacementReceipt {
        let reconstructionDigest = sha256(Self.reconstructionArtifactData)
        let equivalenceDigest = sha256(Self.equivalenceArtifactData)
        return JournalManagedReplacementReceipt(
            path: path,
            binding: binding,
            reconstructedSourceDigest: reconstructionDigest,
            reconstructedReplacementDigest: reconstructionDigest,
            equivalenceSourceDigest: equivalenceDigest,
            equivalenceReplacementDigest: equivalenceDigest,
            observation: try observation(binding: binding)
        )
    }

    private func verifiedReceipt(
        path: JournalManagedReplacementPath,
        binding: JournalManagedRetirementEvidenceBinding,
        context: JournalManagedReplacementVerificationContext
    ) throws -> JournalManagedReplacementReceipt {
        let claim = try receipt(path: path, binding: binding)
        let artifacts = try artifactSet(
            claim: claim,
            context: context
        )
        let capability =
            try JournalManagedReplacementArtifactVerifier.issueCapability(
                for: claim,
                context: context,
                artifacts: artifacts
            )
        return try JournalManagedReplacementReceiptVerifier().verify(
            claim,
            context: context,
            using: capability
        )
    }

    private func verificationContext(
        binding: JournalManagedRetirementEvidenceBinding,
        sourceDigest: String? = nil,
        namespaceDigest: String? = nil,
        storeIdentityDigest: String? = nil,
        highWaterGeneration: UInt64 = 1,
        fixtureOwnership: JournalManagedReplacementFixtureOwnership =
            .taskOwnedFixture,
        observationGeneration: UInt64? = nil,
        runRootURL: URL? = nil
    ) throws -> JournalManagedReplacementVerificationContext {
        let root = runRootURL
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                "LocalJournal-Phase11-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        let resolvedSourceDigest =
            sourceDigest ?? binding.integratedSourceDigest
        let resolvedNamespaceDigest = namespaceDigest ?? digest("7")
        let resolvedStoreIdentityDigest =
            storeIdentityDigest ?? digest("8")
        let resolvedObservationGeneration =
            observationGeneration ?? binding.observationGeneration
        let observationArtifact = JournalManagedReplacementArtifactVerifier
            .observationArtifactData(
                binding: binding,
                reconstructedSourceDigest:
                    sha256(Self.reconstructionArtifactData),
                equivalenceSourceDigest:
                    sha256(Self.equivalenceArtifactData),
                observation: try observation(binding: binding)
            )
        let highWaterArtifact = JournalManagedReplacementArtifactVerifier
            .highWaterArtifactData(
                sourceDigest: resolvedSourceDigest,
                namespaceDigest: resolvedNamespaceDigest,
                storeIdentityDigest: resolvedStoreIdentityDigest,
                state: .managedCommitted,
                generation: highWaterGeneration,
                ownership: fixtureOwnership,
                observationGeneration: resolvedObservationGeneration
            )
        return JournalManagedReplacementVerificationContext(
            runRootURL: root,
            sourceDigest: resolvedSourceDigest,
            namespaceDigest: resolvedNamespaceDigest,
            storeIdentityDigest: resolvedStoreIdentityDigest,
            highWaterState: .managedCommitted,
            highWaterGeneration: highWaterGeneration,
            fixtureOwnership: fixtureOwnership,
            observationGeneration: resolvedObservationGeneration,
            observationArtifactDigest: sha256(observationArtifact),
            highWaterArtifactDigest: sha256(highWaterArtifact)
        )
    }

    private func artifactSet(
        claim: JournalManagedReplacementReceipt,
        context: JournalManagedReplacementVerificationContext
    ) throws -> JournalManagedReplacementArtifactSet {
        let artifacts = JournalManagedReplacementArtifactSet(
            sourceURL: context.runRootURL.appendingPathComponent(
                "source.fixture"
            ),
            reconstructionURL: context.runRootURL.appendingPathComponent(
                "reconstruction.fixture"
            ),
            equivalenceURL: context.runRootURL.appendingPathComponent(
                "equivalence.fixture"
            ),
            observationURL: context.runRootURL.appendingPathComponent(
                "observation.fixture"
            ),
            highWaterURL: context.runRootURL.appendingPathComponent(
                "high-water.fixture"
            )
        )
        try Self.sourceArtifactData.write(
            to: artifacts.sourceURL,
            options: .atomic
        )
        try Self.reconstructionArtifactData.write(
            to: artifacts.reconstructionURL,
            options: .atomic
        )
        try Self.equivalenceArtifactData.write(
            to: artifacts.equivalenceURL,
            options: .atomic
        )
        try JournalManagedReplacementArtifactVerifier
            .observationArtifactData(
                binding: claim.binding,
                reconstructedSourceDigest:
                    claim.reconstructedSourceDigest,
                equivalenceSourceDigest:
                    claim.equivalenceSourceDigest,
                observation: claim.observation
            )
            .write(to: artifacts.observationURL, options: .atomic)
        try JournalManagedReplacementArtifactVerifier
            .highWaterArtifactData(
                sourceDigest: context.sourceDigest,
                namespaceDigest: context.namespaceDigest,
                storeIdentityDigest: context.storeIdentityDigest,
                state: context.highWaterState,
                generation: context.highWaterGeneration,
                ownership: context.fixtureOwnership,
                observationGeneration: context.observationGeneration
            )
            .write(to: artifacts.highWaterURL, options: .atomic)
        return artifacts
    }

    private func observation(
        binding: JournalManagedRetirementEvidenceBinding,
        completed: Bool = true
    ) throws -> JournalManagedRetirementObservationReceipt {
        JournalManagedRetirementObservationReceipt(
            binding: binding,
            firstBuildDigest: digest("5"),
            secondBuildDigest: digest("6"),
            declaredWindowCompleted: completed,
            mixedVersionPolicyPassed: true
        )
    }

    private func evidenceBinding(
        scope: String? = nil,
        source: String? = nil
    ) throws -> JournalManagedRetirementEvidenceBinding {
        try JournalManagedRetirementEvidenceBinding(
            scopeDigest: scope ?? digest("1"),
            integratedSourceDigest:
                source ?? sha256(Self.sourceArtifactData),
            observationGeneration: 1
        )
    }

    private static let sourceArtifactData = Data(
        "LocalJournal Phase11 source fixture\n".utf8
    )
    private static let reconstructionArtifactData = Data(
        "LocalJournal Phase11 reconstruction fixture\n".utf8
    )
    private static let equivalenceArtifactData = Data(
        "LocalJournal Phase11 equivalence fixture\n".utf8
    )

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static func digest(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    private func digest(_ character: Character) -> String {
        Self.digest(character)
    }
}
