import Foundation
import LocalJournalCore

enum JournalManagedRetirementSwitch:
    String,
    CaseIterable,
    Codable,
    Hashable,
    Sendable
{
    case searchCache
    case startupSnapshot
    case timelineCatalog
    case iCloudEntryHydrationCoordinator
    case firstInstallDraftCloudStore
}

struct JournalManagedRetirementSwitchSnapshot:
    Codable,
    Equatable,
    Sendable
{
    let searchCacheRetirementEnabled: Bool
    let startupSnapshotRetirementEnabled: Bool
    let timelineCatalogRetirementEnabled: Bool
    let iCloudEntryHydrationCoordinatorRetirementEnabled: Bool
    let firstInstallDraftCloudStoreRetirementEnabled: Bool

    static let allRetained = Self(enabled: [])

    init(enabled: Set<JournalManagedRetirementSwitch>) {
        searchCacheRetirementEnabled = enabled.contains(.searchCache)
        startupSnapshotRetirementEnabled = enabled.contains(.startupSnapshot)
        timelineCatalogRetirementEnabled = enabled.contains(.timelineCatalog)
        iCloudEntryHydrationCoordinatorRetirementEnabled = enabled.contains(
            .iCloudEntryHydrationCoordinator
        )
        firstInstallDraftCloudStoreRetirementEnabled = enabled.contains(
            .firstInstallDraftCloudStore
        )
    }
}

enum JournalManagedRetirementEvidenceKind:
    String,
    CaseIterable,
    Codable,
    Sendable
{
    case phase9TextRestoreAndCutover
    case phase10ByteExactMediaRestore
    case observationWindowAndTwoBuildMixedVersionPolicy
    case replacementReconstructionAndEquivalence
    case fullExport
    case rollbackDrill
}

enum JournalManagedRetirementEvidenceError: Error, Equatable, Sendable {
    case invalidBinding
}

struct JournalManagedRetirementEvidenceBinding: Equatable, Sendable {
    let scopeDigest: String
    let integratedSourceDigest: String
    let observationGeneration: UInt64

    init(
        scopeDigest: String,
        integratedSourceDigest: String,
        observationGeneration: UInt64
    ) throws {
        guard Self.isCanonicalDigest(scopeDigest),
              Self.isCanonicalDigest(integratedSourceDigest),
              observationGeneration > 0 else {
            throw JournalManagedRetirementEvidenceError.invalidBinding
        }
        self.scopeDigest = scopeDigest
        self.integratedSourceDigest = integratedSourceDigest
        self.observationGeneration = observationGeneration
    }

    fileprivate static func isCanonicalDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}

struct JournalManagedRetirementReceipt: Equatable, Sendable {
    let binding: JournalManagedRetirementEvidenceBinding
}

struct JournalManagedRetirementObservationReceipt: Equatable, Sendable {
    let binding: JournalManagedRetirementEvidenceBinding
    let firstBuildDigest: String
    let secondBuildDigest: String
    let declaredWindowCompleted: Bool
    let mixedVersionPolicyPassed: Bool
}

struct JournalManagedRetirementEvidenceInputs: Equatable, Sendable {
    var phase9TextRestoreAndCutover: JournalManagedRetirementReceipt?
    var phase10ByteExactMediaRestore: JournalManagedRetirementReceipt?
    var observationWindowAndMixedVersion:
        JournalManagedRetirementObservationReceipt?
    var replacementReconstructionAndEquivalence:
        JournalManagedRetirementReceipt?
    var fullExport: JournalManagedRetirementReceipt?
    var rollbackDrill: JournalManagedRetirementReceipt?

    static let none = Self(
        phase9TextRestoreAndCutover: nil,
        phase10ByteExactMediaRestore: nil,
        observationWindowAndMixedVersion: nil,
        replacementReconstructionAndEquivalence: nil,
        fullExport: nil,
        rollbackDrill: nil
    )

    func removing(
        _ kind: JournalManagedRetirementEvidenceKind
    ) -> Self {
        var copy = self
        switch kind {
        case .phase9TextRestoreAndCutover:
            copy.phase9TextRestoreAndCutover = nil
        case .phase10ByteExactMediaRestore:
            copy.phase10ByteExactMediaRestore = nil
        case .observationWindowAndTwoBuildMixedVersionPolicy:
            copy.observationWindowAndMixedVersion = nil
        case .replacementReconstructionAndEquivalence:
            copy.replacementReconstructionAndEquivalence = nil
        case .fullExport:
            copy.fullExport = nil
        case .rollbackDrill:
            copy.rollbackDrill = nil
        }
        return copy
    }

    fileprivate var missingKinds: [JournalManagedRetirementEvidenceKind] {
        JournalManagedRetirementEvidenceKind.allCases.filter { kind in
            switch kind {
            case .phase9TextRestoreAndCutover:
                phase9TextRestoreAndCutover == nil
            case .phase10ByteExactMediaRestore:
                phase10ByteExactMediaRestore == nil
            case .observationWindowAndTwoBuildMixedVersionPolicy:
                observationWindowAndMixedVersion == nil
            case .replacementReconstructionAndEquivalence:
                replacementReconstructionAndEquivalence == nil
            case .fullExport:
                fullExport == nil
            case .rollbackDrill:
                rollbackDrill == nil
            }
        }
    }

    fileprivate var ordinaryReceipts: [JournalManagedRetirementReceipt] {
        [
            phase9TextRestoreAndCutover,
            phase10ByteExactMediaRestore,
            replacementReconstructionAndEquivalence,
            fullExport,
            rollbackDrill,
        ].compactMap { $0 }
    }
}

struct JournalManagedRetirementIncidentState: Equatable, Sendable {
    let unresolvedP0Count: Int
    let unresolvedP1Count: Int
    let observationResetRequired: Bool

    static let clear = Self(
        unresolvedP0Count: 0,
        unresolvedP1Count: 0,
        observationResetRequired: false
    )
}

struct JournalManagedRetirementInternalRequest: Equatable, Sendable {
    let binding: JournalManagedRetirementEvidenceBinding
    let authorizationDigest: String
    let requestedSwitches: Set<JournalManagedRetirementSwitch>
}

enum JournalManagedRetirementDisposition:
    String,
    Codable,
    Equatable,
    Sendable
{
    case deniedMissingEvidence
    case deniedEvidenceMismatch
    case deniedBlockingDefect
    case deniedObservationReset
    case deniedRequestMismatch
    case eligibleButDisabled
    case eligibleForGuardedInternalEnablement
}

enum JournalManagedRetirementDeletionTarget:
    String,
    CaseIterable,
    Codable,
    Sendable
{
    case legacyAuthorityRoots
    case legacyBackups
    case sqliteDatabase
    case sqliteWAL
    case sqliteSHM
    case syncOutbox
    case syncInbox
    case acknowledgementLedger
    case cloudKitRecords
    case cloudKitSchema
    case cloudKitZone
    case mediaBlobs
    case authorityWitnesses
}

struct JournalManagedRetirementDiagnostic:
    Codable,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    let disposition: JournalManagedRetirementDisposition
    let missingEvidence: [JournalManagedRetirementEvidenceKind]
    let switches: JournalManagedRetirementSwitchSnapshot
    let unresolvedP0Count: Int
    let unresolvedP1Count: Int
    let observationResetRequired: Bool

    var description: String {
        "JournalManagedRetirementDiagnostic(redacted)"
    }

    var debugDescription: String { description }
}

struct JournalManagedRetirementDecision: Equatable, Sendable {
    let disposition: JournalManagedRetirementDisposition
    let switches: JournalManagedRetirementSwitchSnapshot
    let diagnostic: JournalManagedRetirementDiagnostic

    func allowsDeletion(
        of target: JournalManagedRetirementDeletionTarget
    ) -> Bool {
        _ = target
        return false
    }
}

struct JournalManagedRetirementPolicy: Sendable {
    func evaluate(
        evidence: JournalManagedRetirementEvidenceInputs,
        incidents: JournalManagedRetirementIncidentState,
        internalRequest: JournalManagedRetirementInternalRequest?
    ) -> JournalManagedRetirementDecision {
        let missing = evidence.missingKinds
        guard missing.isEmpty else {
            return decision(
                .deniedMissingEvidence,
                missing: missing,
                incidents: incidents
            )
        }

        guard incidents.unresolvedP0Count >= 0,
              incidents.unresolvedP1Count >= 0,
              let phase9Binding =
                evidence.phase9TextRestoreAndCutover?.binding,
              evidence.ordinaryReceipts.allSatisfy({
                  $0.binding == phase9Binding
              }),
              let observation =
                evidence.observationWindowAndMixedVersion,
              observation.binding == phase9Binding,
              JournalManagedRetirementEvidenceBinding.isCanonicalDigest(
                observation.firstBuildDigest
              ),
              JournalManagedRetirementEvidenceBinding.isCanonicalDigest(
                observation.secondBuildDigest
              ),
              observation.firstBuildDigest != observation.secondBuildDigest,
              observation.declaredWindowCompleted,
              observation.mixedVersionPolicyPassed else {
            return decision(
                .deniedEvidenceMismatch,
                missing: [],
                incidents: incidents
            )
        }

        guard incidents.unresolvedP0Count == 0,
              incidents.unresolvedP1Count == 0 else {
            return decision(
                .deniedBlockingDefect,
                missing: [],
                incidents: incidents
            )
        }
        guard !incidents.observationResetRequired else {
            return decision(
                .deniedObservationReset,
                missing: [],
                incidents: incidents
            )
        }
        guard let internalRequest else {
            return decision(
                .eligibleButDisabled,
                missing: [],
                incidents: incidents
            )
        }
        guard internalRequest.binding == phase9Binding,
              JournalManagedRetirementEvidenceBinding.isCanonicalDigest(
                internalRequest.authorizationDigest
              ),
              !internalRequest.requestedSwitches.isEmpty else {
            return decision(
                .deniedRequestMismatch,
                missing: [],
                incidents: incidents
            )
        }

        return decision(
            .eligibleForGuardedInternalEnablement,
            switches: JournalManagedRetirementSwitchSnapshot(
                enabled: internalRequest.requestedSwitches
            ),
            missing: [],
            incidents: incidents
        )
    }

    static func allowsDeletion(
        of target: JournalManagedRetirementDeletionTarget
    ) -> Bool {
        _ = target
        return false
    }

    private func decision(
        _ disposition: JournalManagedRetirementDisposition,
        switches: JournalManagedRetirementSwitchSnapshot = .allRetained,
        missing: [JournalManagedRetirementEvidenceKind],
        incidents: JournalManagedRetirementIncidentState
    ) -> JournalManagedRetirementDecision {
        JournalManagedRetirementDecision(
            disposition: disposition,
            switches: switches,
            diagnostic: JournalManagedRetirementDiagnostic(
                disposition: disposition,
                missingEvidence: missing,
                switches: switches,
                unresolvedP0Count: incidents.unresolvedP0Count,
                unresolvedP1Count: incidents.unresolvedP1Count,
                observationResetRequired: incidents.observationResetRequired
            )
        )
    }
}
