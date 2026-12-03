import Foundation
import LocalJournalCore

extension JournalProductionAccessPhase {
    var diagnosticCode: String { rawValue }
}

extension JournalProductionAccessBlocker {
    var diagnosticCode: String {
        switch self {
        case .registry(let reason):
            return "registry-\(reason.rawValue)"
        case .registrySnapshotUnavailable:
            return "registry-snapshot-unavailable"
        case .currentDeviceRegistrationRequired:
            return "current-device-registration-required"
        case .requiredDeviceRegistrationMissing:
            return "required-device-registration-missing"
        case .requiredDeviceIncompatible:
            return "required-device-incompatible"
        case .canonicalDiagnostics:
            return "canonical-diagnostics"
        case .conflictScanIncomplete:
            return "conflict-scan-incomplete"
        case .conflictsPresent:
            return "conflicts-present"
        case .branchConflict:
            return "branch-conflict"
        case .branchOperationIncomplete:
            return "branch-operation-incomplete"
        case .branchHistoryUnverified:
            return "branch-history-unverified"
        case .branchOutboxPending:
            return "branch-outbox-pending"
        case .canonicalDivergence:
            return "canonical-divergence"
        case .baselineIncomplete:
            return "baseline-incomplete"
        case .backup(let reason):
            return "backup-\(reason.rawValue)"
        case .inspectionTemporarilyUnavailable(let stage):
            return "inspection-waiting-\(stage.rawValue)"
        case .activationIntentInvalid:
            return "activation-intent-invalid"
        case .rootChanged:
            return "root-changed"
        }
    }

    var userMessage: String {
        switch self {
        case .registry(let reason):
            return registryMessage(reason)
        case .registrySnapshotUnavailable:
            return "The shared writing registry could not be read. Reopen the iCloud journal and try again."
        case .currentDeviceRegistrationRequired:
            return "This installation must be registered again for the current iCloud folder identity."
        case .requiredDeviceRegistrationMissing:
            return "A device required by the current writing approval has not registered yet."
        case .requiredDeviceIncompatible:
            return "A required device must update LocalJournal before shared writing can continue."
        case .canonicalDiagnostics:
            return "One or more journal files require diagnostic review before writing can start."
        case .conflictScanIncomplete:
            return "The conflict scan could not inspect every journal location."
        case .conflictsPresent:
            return "Conflict copies must be reviewed before ordinary editing can start."
        case .branchConflict:
            return "Revision history contains multiple heads that require an explicit merge."
        case .branchOperationIncomplete:
            return "A revision-history operation must finish or recover before writing can continue."
        case .branchHistoryUnverified:
            return "Revision history from another device could not be verified here. Update Daypost on every device."
        case .branchOutboxPending:
            return "A committed revision is still waiting to be published to the shared journal."
        case .canonicalDivergence:
            return "The visible journal files do not match their recorded revision history."
        case .baselineIncomplete:
            return "Revision history has not covered every journal entry yet."
        case .backup(let reason):
            return backupMessage(reason)
        case .inspectionTemporarilyUnavailable:
            return "iCloud is still downloading the small writing-safety metadata. Text edits remain available and are protected locally until upload can resume."
        case .activationIntentInvalid:
            return "The previous writing setup could not be validated. Reopen the iCloud journal and try again."
        case .rootChanged:
            return "The iCloud journal folder changed locally and must be reopened before writing."
        }
    }

    /// One short, plain line for the people using the app: what is going on
    /// and the one thing to do. `userMessage` keeps the precise technical
    /// reason for the collapsed Details.
    var plainMessage: String {
        switch self {
        case .registry(let reason):
            switch reason {
            case .temporarilyUnavailable, .cancelled:
                return Self.waitingForICloud
            case .rootIdentityChanged, .rootBindingMismatch:
                return Self.reopenApp
            case .permissionDenied:
                return "Daypost can't open its iCloud folder. Check iCloud Drive in Settings."
            case .missingDeviceAcknowledgement:
                return Self.waitingForOtherDevice
            case .incompatibleDeviceAcknowledgement:
                return Self.updateOtherDevices
            case .malformedRegistry, .unsafeRegistry, .lineageIncomplete,
                 .divergentLineage, .rollbackDetected:
                return Self.filesNeedChecking
            case .acknowledgementChanged, .activationRequired, .activationRevoked,
                 .invalidCurrentWriter, .currentDeviceNotRequired:
                return Self.setUpAgain
            }
        case .registrySnapshotUnavailable, .inspectionTemporarilyUnavailable:
            return Self.waitingForICloud
        case .activationIntentInvalid, .rootChanged:
            return Self.reopenApp
        case .currentDeviceRegistrationRequired:
            return Self.setUpAgain
        case .requiredDeviceRegistrationMissing:
            return Self.waitingForOtherDevice
        case .requiredDeviceIncompatible:
            return Self.updateOtherDevices
        case .canonicalDiagnostics, .conflictScanIncomplete, .canonicalDivergence,
             .branchHistoryUnverified:
            return Self.filesNeedChecking
        case .conflictsPresent:
            return "Some entries have conflicting copies. Review them in Settings."
        case .branchConflict:
            return "An entry was edited on two devices. Review it in Settings."
        case .branchOperationIncomplete, .branchOutboxPending, .baselineIncomplete:
            return "Finishing earlier changes. Tap Try Again."
        case .backup:
            return "Preparing a safety backup. Tap Try Again."
        }
    }

    private static let waitingForICloud =
        "Waiting for iCloud. Your writing is saved on this device."
    private static let reopenApp = "Close and reopen Daypost."
    private static let waitingForOtherDevice =
        "Waiting for your other device. Open Daypost there."
    private static let updateOtherDevices = "Update Daypost on your other devices."
    private static let filesNeedChecking = "Some journal files need checking. Tap Try Again."
    private static let setUpAgain = "This device needs setting up again. Tap Try Again."

    var isTransientICloudWait: Bool {
        switch self {
        case .inspectionTemporarilyUnavailable,
             .registrySnapshotUnavailable:
            return true
        case .registry(let reason):
            return reason == .temporarilyUnavailable || reason == .cancelled
        default:
            return false
        }
    }

    private func registryMessage(
        _ reason: JournalVersionedWriterReadOnlyReason
    ) -> String {
        switch reason {
        case .rootIdentityChanged, .rootBindingMismatch:
            return "The iCloud journal folder changed locally and must be reopened before writing."
        case .permissionDenied:
            return "Access to the shared writing registry was denied."
        case .temporarilyUnavailable, .cancelled:
            return "The shared writing registry is temporarily unavailable."
        case .malformedRegistry, .unsafeRegistry:
            return "The shared writing registry did not pass its safety checks."
        case .lineageIncomplete, .divergentLineage, .rollbackDetected:
            return "Shared writing history requires recovery before editing can continue."
        case .missingDeviceAcknowledgement:
            return "A required device registration is missing."
        case .incompatibleDeviceAcknowledgement:
            return "A registered device is not compatible with this writing protocol."
        case .acknowledgementChanged:
            return "A device registration changed and must be explicitly approved again."
        case .activationRequired:
            return "Safe writing has not been activated yet."
        case .activationRevoked:
            return "Safe writing approval was revoked."
        case .invalidCurrentWriter, .currentDeviceNotRequired:
            return "This installation is not included in the current writing approval."
        }
    }

    private func backupMessage(
        _ reason: JournalProductionBackupBlocker
    ) -> String {
        switch reason {
        case .notConfigured:
            return "Automatic recovery could not be prepared for this journal."
        case .notReady:
            return "Daypost is still preparing an automatic recovery snapshot."
        case .unavailable:
            return "Automatic recovery storage is temporarily unavailable."
        case .verificationFailed:
            return "The automatic recovery snapshot did not pass verification."
        case .wrongRoot:
            return "The recovery snapshot belongs to a different journal identity."
        case .staleGeneration:
            return "The journal changed while its recovery snapshot was being prepared."
        }
    }
}

extension JournalProductionEntryHold.Reason {
    var editorTitle: String {
        switch self {
        case .arriving: return "Still arriving from iCloud"
        case .branchConflict: return "Two versions"
        case .divergence: return "Changed outside Daypost"
        }
    }

    var editorDetail: String {
        switch self {
        case .arriving:
            return "Edits stay on this device until it arrives."
        case .branchConflict:
            return "Edited on two devices. Pick one or keep both."
        case .divergence:
            return "Edits stay on this device."
        }
    }
}
