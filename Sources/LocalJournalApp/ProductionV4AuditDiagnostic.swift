#if LOCALJOURNAL_PRODUCTION_V4_AUDIT
import CryptoKit
import Foundation
import LocalJournalCore

enum ProductionV4AuditDiagnostic {
    private static let allowedBundleIdentifier =
        DaypostIdentity.bundleIdentifier("LocalJournalICloudAudit")
    private static let auditDirectoryName = "LocalJournalProductionV4Audit"
    private static let ownerFilename = "production-v4-audit-owner.json"
    private static let supportOwnerFilename =
        "production-v4-audit-support-owner.json"
    private static let journalDirectoryName = "journal"
    private static let backupDirectoryName = "backup"
    private static let expectedDeviceCount = 2
    private static let maximumConflictRemediationCount = 512

    private enum Action: String {
        case macRegister = "mac-register"
        case iphoneRegister = "iphone-register"
        case macActivate = "mac-activate"
        case iphoneCreate = "iphone-create"
        case macEditTrash = "mac-edit-trash"
        case iphoneDelete = "iphone-delete"
        case macConverge = "mac-converge"
        case macCleanup = "mac-cleanup"
        case iphoneCleanupVerify = "iphone-cleanup-verify"
        case iphoneOfflineSeed = "iphone-offline-seed"
        case macOfflineObserveSeed = "mac-offline-observe-seed"
        case iphoneOfflineEdit = "iphone-offline-edit"
        case macOfflineEdit = "mac-offline-edit"
        case macOfflineResolve = "mac-offline-resolve"
        case iphoneOfflineVerify = "iphone-offline-verify"
    }

    private struct Owner: Codable, Equatable {
        var schemaVersion: Int
        var runID: UUID
        var bundleIdentifier: String
        var iCloudContainerIdentifier: String
    }

    private struct SupportOwner: Codable, Equatable {
        var schemaVersion: Int
        var runID: UUID
        var bundleIdentifier: String
        var rootIdentityDigest: String
    }

    private struct Context {
        var ownedRoot: URL
        var journalRoot: URL
        var backupRoot: URL
        var supportLocation: JournalRepositorySupportLocation
        var installIdentity: JournalAppInstallIdentity
        var backupProvider: JournalVerifiedProductionBackupProvider
        var controller: JournalProductionAccessController
    }

    private struct Payload: Codable {
        var ok: Bool
        var action: String
        var platform: String
        var bundleIdentifier: String
        var iCloudContainerIdentifier: String
        var runDigest: String
        var phase: String
        var registrationCount: Int
        var requiredDeviceCount: Int
        var canonicalEntryCount: Int
        var canonicalIssueCounts: [String: Int]
        var conflictArtifactCount: Int
        var baselineEntryCount: Int
        var remediatedCanonicalDiagnosticCount: Int
        var remediatedConflictCount: Int
        var archivedConflictDiagnosticCount: Int
        var branchEventCount: Int
        var branchConflictCount: Int
        var branchIncompleteOperationCount: Int
        var backupFileCount: Int
        var backupByteCount: UInt64
        var syntheticEntryPresent: Bool
        var syntheticEntryInTrash: Bool
        var syntheticEntryDeleted: Bool
        var v4Writable: Bool
        var cleanupVerified: Bool
        var mutationMilliseconds: Double
        var backupMilliseconds: Double
        var activationMilliseconds: Double
        var diagnosticRemediationMilliseconds: Double
        var remediationMilliseconds: Double
        var elapsedMilliseconds: Double
        var auditCloneMutationAttempted: Bool
        var productionJournalMutationAttempted: Bool
    }

    private struct Metrics {
        var remediatedConflictCount = 0
        var remediatedCanonicalDiagnosticCount = 0
        var archivedConflictDiagnosticCount = 0
        var backupFileCount = 0
        var backupByteCount: UInt64 = 0
        var mutationMilliseconds = 0.0
        var backupMilliseconds = 0.0
        var activationMilliseconds = 0.0
        var diagnosticRemediationMilliseconds = 0.0
        var remediationMilliseconds = 0.0
        var cleanupVerified = false
        var syntheticEntryDeleted = false
    }

    private struct AuditFailure: Error {
        var stage: String
    }

    static var isRequested: Bool {
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_PRODUCTION_V4_AUDIT"
        ] == "1"
    }

    static func runIfRequested() async -> Int32? {
        guard isRequested else { return nil }
        let startedAt = DispatchTime.now().uptimeNanoseconds

        do {
            let environment = ProcessInfo.processInfo.environment
            let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
            guard bundleIdentifier == allowedBundleIdentifier else {
                throw AuditFailure(stage: "bundle-allowlist")
            }
            guard let rawAction = environment[
                "LOCALJOURNAL_PRODUCTION_V4_AUDIT_ACTION"
            ], let action = Action(rawValue: rawAction),
               let rawRunID = environment[
                "LOCALJOURNAL_PRODUCTION_V4_AUDIT_RUN_ID"
               ], let runID = UUID(uuidString: rawRunID),
               rawRunID == runID.uuidString else {
                throw AuditFailure(stage: "request-contract")
            }
            try validatePlatform(action)

            let roots = try auditRoots(runID: runID)
            let expectedOwner = Owner(
                schemaVersion: 1,
                runID: runID,
                bundleIdentifier: allowedBundleIdentifier,
                iCloudContainerIdentifier: JournalStore.iCloudContainerIdentifier
            )
            var metrics = Metrics()
            var snapshot: JournalProductionAccessSnapshot?
            var branchSnapshot: JournalEntryBranchSnapshot?

            switch action {
            case .macRegister:
                let context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let before = await context.controller.inspect()
                guard registrationDigests(before).isEmpty else {
                    throw AuditFailure(stage: "unexpected-registration-state")
                }
                let operationStart = DispatchTime.now().uptimeNanoseconds
                let ticket: JournalProductionRegistrationTicket
                do {
                    ticket = try await context.controller.issueRegistrationTicket()
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "mac-registration-ticket",
                        error: error
                    ))
                }
                do {
                    snapshot = try await context.controller.registerDevice(ticket)
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "mac-registration-commit",
                        error: error
                    ))
                }
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                guard registrationDigests(snapshot).count == 1 else {
                    throw AuditFailure(stage: "mac-registration")
                }

            case .iphoneRegister:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let before = try await waitForRegistrationCount(
                    expectedDeviceCount - 1,
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                guard !registrationDigests(before).contains(
                    context.installIdentity.deviceIdentityDigest
                ) else {
                    throw AuditFailure(stage: "iphone-registration-preexists")
                }
                let operationStart = DispatchTime.now().uptimeNanoseconds
                let ticket: JournalProductionRegistrationTicket
                do {
                    ticket = try await context.controller.issueRegistrationTicket()
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "iphone-registration-ticket",
                        error: error
                    ))
                }
                do {
                    snapshot = try await context.controller.registerDevice(ticket)
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "iphone-registration-commit",
                        error: error
                    ))
                }
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                guard registrationDigests(snapshot).count == expectedDeviceCount else {
                    throw AuditFailure(stage: "iphone-registration")
                }

            case .macActivate:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let registered = try await waitForRegistrationCount(
                    expectedDeviceCount,
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                var required = registrationDigests(registered)
                guard required.count == expectedDeviceCount,
                      required.contains(
                        context.installIdentity.deviceIdentityDigest
                      ), let scanGeneration = registered.scanGeneration else {
                    throw AuditFailure(stage: "activation-registration-set")
                }

                let backupStart = DispatchTime.now().uptimeNanoseconds
                let backup: JournalBackupResult
                do {
                    backup = try await context.backupProvider.createBackup(
                        for: JournalProductionBackupRequirement(
                            rootID: context.controller.rootID,
                            scanGeneration: scanGeneration
                        )
                    )
                } catch {
                    throw AuditFailure(stage: "activation-backup")
                }
                metrics.backupMilliseconds = elapsedMilliseconds(since: backupStart)
                metrics.backupFileCount = backup.fileCount
                metrics.backupByteCount = backup.totalBytes

                let diagnosticStart = DispatchTime.now().uptimeNanoseconds
                let diagnosticInbox = try await context.controller
                    .canonicalDiagnosticInbox()
                guard diagnosticInbox.coverageComplete else {
                    throw AuditFailure(stage: "canonical-diagnostic-scan")
                }
                if !diagnosticInbox.artifacts.isEmpty {
                    guard let diagnosticGeneration = diagnosticInbox.scanGeneration,
                          diagnosticGeneration == scanGeneration,
                          diagnosticInbox.artifacts.allSatisfy({
                              $0.state == .ready
                          }) else {
                        throw AuditFailure(stage: "canonical-diagnostic-selection")
                    }
                    let selections = diagnosticInbox.artifacts.map {
                        JournalCanonicalDiagnosticRemediationSelection(
                            artifactID: $0.id,
                            scanGeneration: diagnosticGeneration
                        )
                    }
                    switch await context.controller.archiveCanonicalDiagnostics(
                        selections
                    ) {
                    case .archived(let count):
                        guard count == selections.count else {
                            throw AuditFailure(
                                stage: "canonical-diagnostic-archive-count"
                            )
                        }
                        metrics.remediatedCanonicalDiagnosticCount = count
                    case .alreadyArchived:
                        metrics.remediatedCanonicalDiagnosticCount = selections.count
                    case .staleSelection:
                        throw AuditFailure(stage: "canonical-diagnostic-stale")
                    case .outcomePending:
                        throw AuditFailure(stage: "canonical-diagnostic-pending")
                    case .blocked(let blocker):
                        throw AuditFailure(
                            stage: "canonical-diagnostic-blocked-"
                                + productionBlockerStage(blocker)
                        )
                    }
                    let repaired = await context.controller.inspect()
                    guard !repaired.blockers.contains(.canonicalDiagnostics),
                          let repairedGeneration = repaired.scanGeneration else {
                        throw AuditFailure(stage: "canonical-diagnostic-remains")
                    }
                    let refreshedBackup = try await context.backupProvider.createBackup(
                        for: JournalProductionBackupRequirement(
                            rootID: context.controller.rootID,
                            scanGeneration: repairedGeneration
                        )
                    )
                    metrics.backupFileCount = refreshedBackup.fileCount
                    metrics.backupByteCount = refreshedBackup.totalBytes
                }
                metrics.diagnosticRemediationMilliseconds = elapsedMilliseconds(
                    since: diagnosticStart
                )

                let activationStart = DispatchTime.now().uptimeNanoseconds
                // A newly created iCloud directory may be rematerialized after
                // the iPhone first observes it. Rebind this installation to
                // the descriptor root retained by the approval process. This
                // remains an explicit replacement registration on the owned
                // clone and never weakens the registry's root-binding check.
                let replacement: JournalProductionRegistrationTicket
                do {
                    replacement = try await context.controller
                        .issueRegistrationTicket(
                            replacingCurrentRegistration: true
                        )
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "mac-reregistration-ticket",
                        error: error
                    ))
                }
                let rebound: JournalProductionAccessSnapshot
                do {
                    rebound = try await context.controller.registerDevice(
                        replacement
                    )
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "mac-reregistration-commit",
                        error: error
                    ))
                }
                required = registrationDigests(rebound)
                guard required.count == expectedDeviceCount,
                      required.contains(
                        context.installIdentity.deviceIdentityDigest
                      ) else {
                    throw AuditFailure(stage: "mac-reregistration-set")
                }

                let approval: JournalProductionApprovalTicket
                do {
                    approval = try await context.controller.issueApprovalTicket(
                        JournalProductionApprovalRequest(
                            requiredDeviceIdentityDigests: required,
                            minimumCompatibleBuild: currentBuild
                        )
                    )
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "activation-approval-ticket",
                        error: error
                    ))
                }
                snapshot = try await activateWithBoundedRecovery(
                    controller: context.controller,
                    ticket: approval
                )
                metrics.activationMilliseconds = elapsedMilliseconds(
                    since: activationStart
                )

                let remediationStart = DispatchTime.now().uptimeNanoseconds
                do {
                    let result = try await remediateConflicts(context: context)
                    metrics.remediatedConflictCount = result.remediatedCount
                    metrics.archivedConflictDiagnosticCount =
                        result.diagnosticArchivedCount
                    if let backup = result.latestBackup {
                        metrics.backupFileCount = backup.fileCount
                        metrics.backupByteCount = backup.totalBytes
                    }
                } catch let failure as AuditFailure {
                    throw failure
                } catch {
                    throw AuditFailure(stage: "conflict-remediation-unexpected")
                }
                metrics.remediationMilliseconds = elapsedMilliseconds(
                    since: remediationStart
                )
                snapshot = await context.controller.inspect()
                guard snapshot?.isWritable == true else {
                    throw AuditFailure(stage: "activation-not-writable")
                }
                do {
                    _ = try await context.controller.makeMutationService()
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "activation-mutation-service",
                        error: error
                    ))
                }
                let reader = await context.controller.makeReadOnlyRepository()
                do {
                    branchSnapshot = try await reader.branchSnapshot()
                } catch {
                    throw AuditFailure(stage: "activation-branch-snapshot")
                }

            case .iphoneCreate:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let writable = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let reader = await context.controller.makeReadOnlyRepository()
                let before: JournalSnapshot
                do {
                    before = try await reader.snapshot()
                } catch {
                    throw AuditFailure(stage: "iphone-create-snapshot")
                }
                guard !containsSyntheticEntry(before, runID: runID) else {
                    throw AuditFailure(stage: "synthetic-entry-preexists")
                }
                let operationStart = DispatchTime.now().uptimeNanoseconds
                let result = await writable.create(
                    entryID: EntryID(rawValue: runID),
                    dateString: auditDateString,
                    title: syntheticTitle(runID),
                    body: syntheticInitialBody(runID)
                )
                try requireCommitted(result, stage: "iphone-create")
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                emitCheckpoint(action: action, stage: "mutation-committed")
                try await waitForHandshake(
                    stage: "mac-edit-trash-observed",
                    roots: roots,
                    runID: runID
                )
                _ = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                snapshot = await context.controller.inspect()
                branchSnapshot = try await reader.branchSnapshot()

            case .macEditTrash:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let base = try await waitForSyntheticEntry(
                    rootURL: context.journalRoot,
                    runID: runID,
                    inTrash: false,
                    expectedBody: syntheticInitialBody(runID)
                )
                context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let writable = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let reader = await context.controller.makeReadOnlyRepository()
                let operationStart = DispatchTime.now().uptimeNanoseconds
                let saved = await writable.saveText(
                    base: base,
                    title: syntheticTitle(runID),
                    body: syntheticEditedBody(runID)
                )
                try requireCommitted(saved, stage: "mac-edit")
                let edited = try await waitForSyntheticEntry(
                    rootURL: context.journalRoot,
                    runID: runID,
                    inTrash: false,
                    expectedBody: syntheticEditedBody(runID)
                )
                let trashed = await writable.lifecycle(
                    base: edited,
                    action: .moveToTrash
                )
                try requireCommitted(trashed, stage: "mac-trash")
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                try writeHandshake(
                    stage: "mac-edit-trash-observed",
                    roots: roots,
                    runID: runID
                )
                snapshot = await context.controller.inspect()
                branchSnapshot = try await reader.branchSnapshot()

            case .iphoneDelete:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let base = try await waitForSyntheticEntry(
                    rootURL: context.journalRoot,
                    runID: runID,
                    inTrash: true,
                    expectedBody: syntheticEditedBody(runID)
                )
                context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let writable = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let reader = await context.controller.makeReadOnlyRepository()
                let operationStart = DispatchTime.now().uptimeNanoseconds
                let deleted = await writable.lifecycle(
                    base: base,
                    action: .deletePermanently
                )
                try requireCommitted(deleted, stage: "iphone-delete")
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                metrics.syntheticEntryDeleted = true
                emitCheckpoint(action: action, stage: "mutation-committed")
                try await waitForHandshake(
                    stage: "mac-converged",
                    roots: roots,
                    runID: runID
                )
                _ = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                snapshot = await context.controller.inspect()
                branchSnapshot = try await reader.branchSnapshot()

            case .macConverge:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let writable = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                _ = writable
                let reader = await context.controller.makeReadOnlyRepository()
                branchSnapshot = try await waitForSyntheticTombstone(
                    reader: reader,
                    runID: runID
                )
                try writeHandshake(
                    stage: "mac-converged",
                    roots: roots,
                    runID: runID
                )
                snapshot = await context.controller.inspect()
                metrics.syntheticEntryDeleted = true

            case .iphoneOfflineSeed:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let writable = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let reader = await context.controller.makeReadOnlyRepository()
                let before = try await reader.snapshot()
                guard !containsSyntheticEntry(before, runID: runID) else {
                    throw AuditFailure(stage: "offline-seed-preexists")
                }
                let operationStart = DispatchTime.now().uptimeNanoseconds
                try requireCommitted(
                    await writable.create(
                        entryID: EntryID(rawValue: runID),
                        dateString: auditDateString,
                        title: syntheticTitle(runID),
                        body: offlineBaselineBody(runID)
                    ),
                    stage: "offline-seed-create"
                )
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                snapshot = await context.controller.inspect()
                branchSnapshot = try await reader.branchSnapshot()

            case .macOfflineObserveSeed:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                _ = try await waitForSyntheticEntry(
                    rootURL: context.journalRoot,
                    runID: runID,
                    inTrash: false,
                    expectedBody: offlineBaselineBody(runID)
                )
                context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                _ = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let reader = await context.controller.makeReadOnlyRepository()
                snapshot = await context.controller.inspect()
                branchSnapshot = try await reader.branchSnapshot()

            case .iphoneOfflineEdit, .macOfflineEdit:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let base = try await waitForSyntheticEntry(
                    rootURL: context.journalRoot,
                    runID: runID,
                    inTrash: false,
                    expectedBody: offlineBaselineBody(runID)
                )
                context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let writable = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let body = action == .iphoneOfflineEdit
                    ? offlineIPhoneBody(runID)
                    : offlineMacBody(runID)
                let operationStart = DispatchTime.now().uptimeNanoseconds
                try requireCommitted(
                    await writable.saveText(
                        base: base,
                        title: syntheticTitle(runID),
                        body: body
                    ),
                    stage: action.rawValue
                )
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                let reader = await context.controller.makeReadOnlyRepository()
                snapshot = await context.controller.inspect()
                branchSnapshot = try await reader.branchSnapshot()

            case .macOfflineResolve:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let conflictState = try await waitForOfflineBranchConflict(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let operationStart = DispatchTime.now().uptimeNanoseconds
                let resolver: JournalBranchConflictResolutionService
                do {
                    resolver = try await context.controller
                        .makeBranchConflictResolutionService()
                } catch {
                    throw AuditFailure(stage: productionAccessFailureStage(
                        "offline-resolver-service",
                        error: error
                    ))
                }
                try requireCommitted(
                    await resolver.resolve(
                        entryID: EntryID(rawValue: runID),
                        expectedHeadHashes: conflictState.conflict.heads
                            .map(\.eventHash).sorted(),
                        expectedLocators: conflictState.branches
                            .historicalLocators(
                                for: EntryID(rawValue: runID)
                            ),
                        resolution: .snapshot(
                            JournalBranchResolutionContent(
                                locator: conflictState.locator,
                                title: syntheticTitle(runID),
                                body: offlineMergedBody(runID),
                                isStarred: false,
                                pinnedMedia: [],
                                hiddenMedia: [],
                                mediaRefs: [],
                                isTrashed: false
                            )
                        )
                    ),
                    stage: "offline-branch-merge"
                )
                metrics.mutationMilliseconds = elapsedMilliseconds(
                    since: operationStart
                )
                let remediation = try await remediateConflicts(context: context)
                metrics.remediatedConflictCount = remediation.remediatedCount
                metrics.archivedConflictDiagnosticCount =
                    remediation.diagnosticArchivedCount
                if let backup = remediation.latestBackup {
                    metrics.backupFileCount = backup.fileCount
                    metrics.backupByteCount = backup.totalBytes
                }
                snapshot = await context.controller.inspect()
                guard snapshot?.isWritable == true else {
                    throw AuditFailure(stage: "offline-resolve-not-writable")
                }
                let reader = await context.controller.makeReadOnlyRepository()
                branchSnapshot = try await reader.branchSnapshot()
                guard branchSnapshot?.conflicts.isEmpty == true else {
                    throw AuditFailure(stage: "offline-resolve-conflict-remains")
                }

            case .iphoneOfflineVerify:
                var context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                _ = try await waitForSyntheticEntry(
                    rootURL: context.journalRoot,
                    runID: runID,
                    inTrash: false,
                    expectedBody: offlineMergedBody(runID)
                )
                context = try await waitForContext(
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                _ = try await waitForWritable(
                    context: &context,
                    roots: roots,
                    owner: expectedOwner,
                    runID: runID
                )
                let reader = await context.controller.makeReadOnlyRepository()
                snapshot = await context.controller.inspect()
                branchSnapshot = try await reader.branchSnapshot()

            case .macCleanup:
                do {
                    metrics.cleanupVerified = try cleanupOwnedState(
                        roots: roots,
                        owner: expectedOwner,
                        runID: runID
                    )
                } catch let failure as AuditFailure {
                    throw failure
                } catch {
                    throw AuditFailure(stage: "cleanup-unexpected")
                }
                guard metrics.cleanupVerified else {
                    throw AuditFailure(stage: "cleanup-local-verification")
                }

            case .iphoneCleanupVerify:
                metrics.cleanupVerified = await waitForAbsence(roots.owned)
                guard metrics.cleanupVerified else {
                    throw AuditFailure(stage: "cleanup-propagation")
                }
            }

            let state = try await payloadState(
                snapshot: snapshot,
                branches: branchSnapshot,
                roots: roots,
                runID: runID,
                cleanupVerified: metrics.cleanupVerified
            )
            emit(Payload(
                ok: true,
                action: action.rawValue,
                platform: platformName,
                bundleIdentifier: bundleIdentifier,
                iCloudContainerIdentifier: JournalStore.iCloudContainerIdentifier,
                runDigest: sha256(runID.uuidString),
                phase: state.phase,
                registrationCount: state.registrationCount,
                requiredDeviceCount: expectedDeviceCount,
                canonicalEntryCount: state.canonicalEntryCount,
                canonicalIssueCounts: state.canonicalIssueCounts,
                conflictArtifactCount: state.conflictArtifactCount,
                baselineEntryCount: state.baselineEntryCount,
                remediatedCanonicalDiagnosticCount:
                    metrics.remediatedCanonicalDiagnosticCount,
                remediatedConflictCount: metrics.remediatedConflictCount,
                archivedConflictDiagnosticCount:
                    metrics.archivedConflictDiagnosticCount,
                branchEventCount: state.branchEventCount,
                branchConflictCount: state.branchConflictCount,
                branchIncompleteOperationCount: state.branchIncompleteOperationCount,
                backupFileCount: metrics.backupFileCount,
                backupByteCount: metrics.backupByteCount,
                syntheticEntryPresent: state.syntheticEntryPresent,
                syntheticEntryInTrash: state.syntheticEntryInTrash,
                syntheticEntryDeleted: metrics.syntheticEntryDeleted,
                v4Writable: state.v4Writable,
                cleanupVerified: metrics.cleanupVerified,
                mutationMilliseconds: metrics.mutationMilliseconds,
                backupMilliseconds: metrics.backupMilliseconds,
                activationMilliseconds: metrics.activationMilliseconds,
                diagnosticRemediationMilliseconds:
                    metrics.diagnosticRemediationMilliseconds,
                remediationMilliseconds: metrics.remediationMilliseconds,
                elapsedMilliseconds: elapsedMilliseconds(since: startedAt),
                auditCloneMutationAttempted: action != .iphoneCleanupVerify,
                productionJournalMutationAttempted: false
            ))
            return 0
        } catch let failure as AuditFailure {
            fputs(
                "LOCALJOURNAL_PRODUCTION_V4_AUDIT_ERROR stage=\(failure.stage)\n",
                stderr
            )
            fflush(stderr)
            return 2
        } catch is CancellationError {
            fputs(
                "LOCALJOURNAL_PRODUCTION_V4_AUDIT_ERROR stage=cancelled\n",
                stderr
            )
            fflush(stderr)
            return 2
        } catch {
            fputs(
                "LOCALJOURNAL_PRODUCTION_V4_AUDIT_ERROR stage=unexpected\n",
                stderr
            )
            fflush(stderr)
            return 2
        }
    }

    private struct PayloadState {
        var phase: String
        var registrationCount: Int
        var canonicalEntryCount: Int
        var canonicalIssueCounts: [String: Int]
        var conflictArtifactCount: Int
        var baselineEntryCount: Int
        var branchEventCount: Int
        var branchConflictCount: Int
        var branchIncompleteOperationCount: Int
        var syntheticEntryPresent: Bool
        var syntheticEntryInTrash: Bool
        var v4Writable: Bool
    }

    private struct OfflineConflictState {
        var branches: JournalEntryBranchSnapshot
        var conflict: JournalEntryBranchConflict
        var locator: StorageLocator
    }

    private static func payloadState(
        snapshot: JournalProductionAccessSnapshot?,
        branches: JournalEntryBranchSnapshot?,
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        runID: UUID,
        cleanupVerified: Bool
    ) async throws -> PayloadState {
        guard !cleanupVerified else {
            return PayloadState(
                phase: "cleanup",
                registrationCount: 0,
                canonicalEntryCount: 0,
                canonicalIssueCounts: [:],
                conflictArtifactCount: 0,
                baselineEntryCount: 0,
                branchEventCount: 0,
                branchConflictCount: 0,
                branchIncompleteOperationCount: 0,
                syntheticEntryPresent: false,
                syntheticEntryInTrash: false,
                v4Writable: false
            )
        }
        guard let snapshot else {
            throw AuditFailure(stage: "payload-snapshot")
        }
        let repositorySnapshot: JournalSnapshot
        do {
            repositorySnapshot = try await FileJournalRepository(
                rootURL: roots.journal
            ).snapshot()
        } catch {
            throw AuditFailure(stage: "payload-repository-snapshot")
        }
        let id = EntryID(rawValue: runID)
        let present = repositorySnapshot.active.contains { $0.id == id }
        let inTrash = repositorySnapshot.trash.contains { $0.id == id }
        return PayloadState(
            phase: snapshot.phase.rawValue,
            registrationCount: registrationDigests(snapshot).count,
            canonicalEntryCount: snapshot.canonicalEntryCount,
            canonicalIssueCounts: Dictionary(
                grouping: repositorySnapshot.issues,
                by: { $0.kind.rawValue }
            ).mapValues(\.count),
            conflictArtifactCount: snapshot.conflictArtifactCount,
            baselineEntryCount: snapshot.baselineEntryCount,
            branchEventCount: branches?.events.count ?? 0,
            branchConflictCount: branches?.conflicts.count ?? 0,
            branchIncompleteOperationCount:
                branches?.incompleteOperationIDs.count ?? 0,
            syntheticEntryPresent: present || inTrash,
            syntheticEntryInTrash: inTrash,
            v4Writable: snapshot.isWritable
        )
    }

    private static func validatePlatform(_ action: Action) throws {
        #if os(macOS)
        let allowed: Set<Action> = [
            .macRegister,
            .macActivate,
            .macEditTrash,
            .macConverge,
            .macOfflineObserveSeed,
            .macOfflineEdit,
            .macOfflineResolve,
            .macCleanup,
        ]
        #else
        let allowed: Set<Action> = [
            .iphoneRegister,
            .iphoneCreate,
            .iphoneDelete,
            .iphoneOfflineSeed,
            .iphoneOfflineEdit,
            .iphoneOfflineVerify,
            .iphoneCleanupVerify,
        ]
        #endif
        guard allowed.contains(action) else {
            throw AuditFailure(stage: "platform-action")
        }
    }

    private static func auditRoots(
        runID: UUID
    ) throws -> (parent: URL, owned: URL, journal: URL, backup: URL) {
        guard let productionRoot = JournalStore.appICloudRootURL() else {
            throw AuditFailure(stage: "icloud-container-unavailable")
        }
        guard productionRoot.lastPathComponent == "LocalJournal",
              productionRoot.deletingLastPathComponent().lastPathComponent
                == "Documents" else {
            throw AuditFailure(stage: "icloud-container-shape")
        }
        let documentsRoot = productionRoot.deletingLastPathComponent()
        let parent = documentsRoot.appendingPathComponent(
            auditDirectoryName,
            isDirectory: true
        )
        let owned = parent.appendingPathComponent(
            runID.uuidString,
            isDirectory: true
        )
        let journal = owned.appendingPathComponent(
            journalDirectoryName,
            isDirectory: true
        )
        let backup = owned.appendingPathComponent(
            backupDirectoryName,
            isDirectory: true
        )
        guard parent.deletingLastPathComponent() == documentsRoot,
              owned.deletingLastPathComponent() == parent,
              journal.deletingLastPathComponent() == owned,
              backup.deletingLastPathComponent() == owned,
              productionRoot != owned,
              productionRoot != journal else {
            throw AuditFailure(stage: "root-boundary")
        }
        return (parent, owned, journal, backup)
    }

    private static func waitForContext(
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        owner: Owner,
        runID: UUID
    ) async throws -> Context {
        #if os(macOS)
        // The shell creates this task-owned clone locally before launching the
        // audit binary. Calling startDownloadingUbiquitousItem here can block
        // indefinitely inside CloudDocs even though every file is local.
        try validateOwner(at: roots.owned, expected: owner)
        return try makeContext(roots: roots, runID: runID)
        #else
        var lastFailureStage = "owned-clone-propagation"
        for _ in 0..<360 {
            requestDownloadsBelow(roots.owned)
            do {
                try validateOwner(at: roots.owned, expected: owner)
                return try makeContext(roots: roots, runID: runID)
            } catch let failure as AuditFailure {
                lastFailureStage = failure.stage
            } catch {
                lastFailureStage = "owned-clone-context"
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw AuditFailure(stage: lastFailureStage)
        #endif
    }

    private static func makeContext(
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        runID: UUID
    ) throws -> Context {
        var journalDirectory: ObjCBool = false
        var backupDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: roots.journal.path,
            isDirectory: &journalDirectory
        ), journalDirectory.boolValue,
        FileManager.default.fileExists(
            atPath: roots.backup.path,
            isDirectory: &backupDirectory
        ), backupDirectory.boolValue else {
            throw AuditFailure(stage: "owned-clone-shape")
        }
        guard let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw AuditFailure(stage: "application-support")
        }
        let identity: JournalAppInstallIdentity
        do {
            identity = try JournalAppInstallIdentity.loadOrCreate(
                bundleIdentifier: allowedBundleIdentifier,
                applicationSupportBaseURL: applicationSupport
            )
        } catch {
            throw AuditFailure(stage: installIdentityFailureStage(error))
        }
        let rootID: JournalRootID
        do {
            rootID = try JournalRootID.descriptorAnchored(at: roots.journal)
        } catch {
            throw AuditFailure(stage: "descriptor-root-identity")
        }
        let support: JournalRepositorySupportLocation
        do {
            support = try JournalRepositorySupportLocation.applicationSupport(
                for: rootID
            )
        } catch {
            throw AuditFailure(stage: "support-location")
        }
        let writerContext = JournalRepositoryWriterContext(
            writerID: identity.writerID,
            currentBuild: currentBuild,
            deviceIdentityDigest: identity.deviceIdentityDigest,
            rootIdentityDigest: rootID.opaqueValue
        )
        let backupProvider: JournalVerifiedProductionBackupProvider
        do {
            backupProvider = try JournalVerifiedProductionBackupProvider.production(
                sourceRootURL: roots.journal,
                destinationRootURL: roots.backup
            )
        } catch {
            throw AuditFailure(stage: "backup-provider")
        }
        let controller: JournalProductionAccessController
        do {
            controller = try JournalProductionAccessController.production(
                journalRootURL: roots.journal,
                writerContext: writerContext,
                backupProvider: backupProvider
            )
        } catch {
            throw AuditFailure(stage: "production-controller")
        }
        do {
            try prepareSupportOwnership(
                support,
                runID: runID,
                rootID: rootID
            )
        } catch let failure as AuditFailure {
            throw failure
        } catch {
            throw AuditFailure(stage: "support-owner")
        }
        return Context(
            ownedRoot: roots.owned,
            journalRoot: roots.journal,
            backupRoot: roots.backup,
            supportLocation: support,
            installIdentity: identity,
            backupProvider: backupProvider,
            controller: controller
        )
    }

    private static func prepareSupportOwnership(
        _ support: JournalRepositorySupportLocation,
        runID: UUID,
        rootID: JournalRootID
    ) throws {
        let expected = SupportOwner(
            schemaVersion: 1,
            runID: runID,
            bundleIdentifier: allowedBundleIdentifier,
            rootIdentityDigest: rootID.opaqueValue
        )
        let url = support.recoveryRootURL.appendingPathComponent(
            supportOwnerFilename
        )
        if FileManager.default.fileExists(atPath: url.path) {
            let observed = try JSONDecoder().decode(
                SupportOwner.self,
                from: Data(contentsOf: url)
            )
            guard observed == expected else {
                throw AuditFailure(stage: "support-ownership")
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(expected).write(to: url, options: [.atomic])
    }

    private static func validateOwner(at root: URL, expected: Owner) throws {
        let url = root.appendingPathComponent(ownerFilename)
        #if !os(macOS)
        requestDownloadIfNeeded(url)
        #endif
        let observed = try JSONDecoder().decode(
            Owner.self,
            from: Data(contentsOf: url)
        )
        guard observed == expected else {
            throw AuditFailure(stage: "ownership-marker")
        }
    }

    private static func waitForRegistrationCount(
        _ expectedCount: Int,
        context: inout Context,
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        owner: Owner,
        runID: UUID
    ) async throws -> JournalProductionAccessSnapshot {
        for _ in 0..<360 {
            requestDownloadsBelow(roots.owned)
            let observed = await context.controller.inspect()
            if registrationDigests(observed).count == expectedCount {
                return observed
            }
            try await Task.sleep(for: .milliseconds(500))
            context = try await waitForContext(
                roots: roots,
                owner: owner,
                runID: runID
            )
        }
        throw AuditFailure(stage: "registration-propagation")
    }

    private static func waitForWritable(
        context: inout Context,
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        owner: Owner,
        runID: UUID
    ) async throws -> JournalRepositoryMutationService {
        var lastState = "unobserved"
        for _ in 0..<360 {
            requestDownloadsBelow(roots.owned)
            let observed = await context.controller.inspect()
            let blockerState = observed.blockers
                .map(productionBlockerStage)
                .sorted()
                .joined(separator: ",")
            let state = observed.phase.rawValue + ":"
                + (blockerState.isEmpty ? "none" : blockerState)
                + ":canonical=\(observed.canonicalEntryCount)"
                + ":baseline=\(observed.baselineEntryCount)"
            let componentState = await inspectionComponentState(
                context: context
            )
            let detailedState = state + ":component=" + componentState
            if detailedState != lastState {
                print(
                    "LOCALJOURNAL_PRODUCTION_V4_AUDIT_WRITABLE_STATE "
                        + detailedState
                )
                fflush(stdout)
                lastState = detailedState
            }
            if observed.isWritable,
               let service = try? await context.controller.makeMutationService() {
                return service
            }
            try await Task.sleep(for: .milliseconds(500))
            context = try await waitForContext(
                roots: roots,
                owner: owner,
                runID: runID
            )
        }
        throw AuditFailure(stage: "writable-propagation-" + lastState)
    }

    private static func inspectionComponentState(
        context: Context
    ) async -> String {
        let reader = await context.controller.makeReadOnlyRepository()
        do {
            // Run the lossless branch diagnostic first. Normal repository
            // snapshots deliberately collapse every branch-log or capability
            // validation error into `branchHistoryInvalid` for callers.
            _ = try await reader.branchSnapshot()
        } catch {
            return "branches-" + productionRuntimeFailureStage(error)
        }
        do {
            _ = try await reader.snapshot()
        } catch {
            return "repository-" + productionRuntimeFailureStage(error)
        }
        do {
            let conflicts = try JournalConflictInboxScanner(
                rootURL: context.journalRoot
            ).scan()
            guard conflicts.coverage.isComplete, conflicts.issues.isEmpty else {
                return "conflicts-incomplete"
            }
        } catch {
            return "conflicts-" + productionRuntimeFailureStage(error)
        }
        return "repository-branches-conflicts-ok"
    }

    private struct ConflictRemediationResult {
        var remediatedCount: Int
        var diagnosticArchivedCount: Int
        var latestBackup: JournalBackupResult?
    }

    private static func remediateConflicts(
        context: Context
    ) async throws -> ConflictRemediationResult {
        var remediated = 0
        var diagnosticArchived = 0
        var latestBackup: JournalBackupResult?
        while remediated < maximumConflictRemediationCount {
            let inbox = try JournalConflictInboxScanner(
                rootURL: context.journalRoot
            ).scan()
            guard inbox.coverage.isComplete, inbox.issues.isEmpty else {
                throw AuditFailure(stage: "conflict-scan-incomplete")
            }
            guard let artifact = inbox.artifacts.first else {
                return ConflictRemediationResult(
                    remediatedCount: remediated,
                    diagnosticArchivedCount: diagnosticArchived,
                    latestBackup: latestBackup
                )
            }

            let diagnosticSelections = inbox.artifacts.flatMap { artifact in
                artifact.occurrences.compactMap { occurrence ->
                    JournalConflictRemediationSelection? in
                    switch occurrence.state {
                    case .incompletePair, .pairMismatch, .malformed:
                        return JournalConflictRemediationSelection(
                            artifactID: artifact.id,
                            occurrenceToken: occurrence.token,
                            scanGeneration: inbox.generation
                        )
                    default:
                        return nil
                    }
                }
            }
            if !diagnosticSelections.isEmpty {
                let outcome = await context.controller
                    .archiveConflictDiagnostics(diagnosticSelections)
                switch outcome {
                case .archived(let count):
                    guard count == diagnosticSelections.count else {
                        throw AuditFailure(
                            stage: "conflict-diagnostic-archive-count"
                        )
                    }
                case .alreadyArchived:
                    break
                case .staleSelection:
                    throw AuditFailure(stage: "conflict-diagnostic-stale")
                case .outcomePending:
                    throw AuditFailure(stage: "conflict-diagnostic-pending")
                case .blocked(let blocker):
                    throw AuditFailure(
                        stage: "conflict-diagnostic-blocked-"
                            + productionBlockerStage(blocker)
                    )
                }
                diagnosticArchived += diagnosticSelections.count
                remediated += diagnosticSelections.count
                latestBackup = try await refreshVerifiedBackup(context: context)
                continue
            }

            guard artifact.state == .ready,
                  let occurrence = artifact.occurrences.first(where: {
                    $0.state == .ready
                  }) else {
                throw AuditFailure(
                    stage: "conflict-not-remediable-" + artifact.state.rawValue
                )
            }
            let resolution = await context.controller.importAndArchiveConflict(
                JournalConflictRemediationSelection(
                    artifactID: artifact.id,
                    occurrenceToken: occurrence.token,
                    scanGeneration: inbox.generation
                )
            )
            guard case .resolved(_, sourceArchived: true) = resolution else {
                throw AuditFailure(stage: "conflict-remediation")
            }
            remediated += 1
            latestBackup = try await refreshVerifiedBackup(context: context)
        }
        let remaining = try JournalConflictInboxScanner(
            rootURL: context.journalRoot
        )
            .scan().artifacts.count
        guard remaining == 0 else {
            throw AuditFailure(stage: "conflict-remediation-limit")
        }
        return ConflictRemediationResult(
            remediatedCount: remediated,
            diagnosticArchivedCount: diagnosticArchived,
            latestBackup: latestBackup
        )
    }

    private static func refreshVerifiedBackup(
        context: Context
    ) async throws -> JournalBackupResult {
        let observed = await context.controller.inspect()
        guard let generation = observed.scanGeneration else {
            throw AuditFailure(stage: "conflict-backup-generation")
        }
        do {
            return try await context.backupProvider.createBackup(
                for: JournalProductionBackupRequirement(
                    rootID: context.controller.rootID,
                    scanGeneration: generation
                )
            )
        } catch {
            throw AuditFailure(stage: "conflict-backup-refresh")
        }
    }

    private static func waitForSyntheticEntry(
        rootURL: URL,
        runID: UUID,
        inTrash: Bool,
        expectedBody: String
    ) async throws -> VersionedEntry {
        let id = EntryID(rawValue: runID)
        for _ in 0..<360 {
            requestDownloadsBelow(rootURL.deletingLastPathComponent())
            let reader = FileJournalRepository(rootURL: rootURL)
            if let snapshot = try? await reader.snapshot() {
                let entries = inTrash ? snapshot.trash : snapshot.active
                if let value = entries.first(where: { $0.id == id }),
                   value.entry.sidecar.title == syntheticTitle(runID),
                   value.entry.body == expectedBody {
                    return value
                }
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw AuditFailure(stage: "synthetic-entry-propagation")
    }

    private static func waitForOfflineBranchConflict(
        context: inout Context,
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        owner: Owner,
        runID: UUID
    ) async throws -> OfflineConflictState {
        let entryID = EntryID(rawValue: runID)
        var lastState = "unobserved"
        for _ in 0..<360 {
            requestDownloadsBelow(roots.owned)
            let observed = await context.controller.inspect()
            let reader = await context.controller.makeReadOnlyRepository()
            if let branches = try? await reader.branchSnapshot(),
               branches.incompleteOperationIDs.isEmpty,
               let conflict = branches.conflicts.first(where: {
                   $0.entryID == entryID
               }),
               conflict.heads.count == 2 {
                let snapshotHeads = try conflict.heads.compactMap {
                    head -> VersionedEntry? in
                    guard case .snapshot(let content) = head.event.payload else {
                        return nil
                    }
                    return try content.reconstructedVersionedEntry(
                        entryID: entryID
                    )
                }
                let bodies = Set(snapshotHeads.map { $0.entry.body })
                let locators = Set(snapshotHeads.map(\.locator))
                let receiptsComplete = conflict.heads.allSatisfy { head in
                    head.event.projection == nil
                        || branches.projectionReceipt(
                            for: head.event.operationID
                        ) != nil
                }
                let unexpectedBlockers = observed.blockers.filter {
                    $0 != .branchConflict && $0 != .conflictsPresent
                }
                if snapshotHeads.count == 2,
                   bodies == Set([
                       offlineIPhoneBody(runID),
                       offlineMacBody(runID),
                   ]),
                   locators.count == 1,
                   receiptsComplete,
                   unexpectedBlockers.isEmpty,
                   let locator = locators.first {
                    return OfflineConflictState(
                        branches: branches,
                        conflict: conflict,
                        locator: locator
                    )
                }
                lastState = "heads=\(conflict.heads.count)"
                    + ":snapshots=\(snapshotHeads.count)"
                    + ":bodies=\(bodies.count)"
                    + ":receipts=\(receiptsComplete)"
                    + ":blockers=\(unexpectedBlockers.map(productionBlockerStage).joined(separator: ","))"
            } else {
                lastState = observed.phase.rawValue + ":"
                    + observed.blockers.map(productionBlockerStage)
                        .joined(separator: ",")
            }
            print(
                "LOCALJOURNAL_PRODUCTION_V4_AUDIT_OFFLINE_STATE "
                    + lastState
            )
            fflush(stdout)
            try await Task.sleep(for: .milliseconds(500))
            context = try await waitForContext(
                roots: roots,
                owner: owner,
                runID: runID
            )
        }
        throw AuditFailure(stage: "offline-branch-propagation-" + lastState)
    }

    private static func waitForSyntheticTombstone(
        reader: FileJournalRepository,
        runID: UUID
    ) async throws -> JournalEntryBranchSnapshot {
        let id = EntryID(rawValue: runID)
        for _ in 0..<360 {
            requestDownloadsBelow(reader.rootURL)
            if let snapshot = try? await reader.snapshot(),
               !containsSyntheticEntry(snapshot, runID: runID),
               let branches = try? await reader.branchSnapshot() {
                let heads = branches.heads(for: id)
                if heads.count == 1, heads[0].isTombstone,
                   branches.conflicts.isEmpty,
                   branches.incompleteOperationIDs.isEmpty {
                    return branches
                }
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw AuditFailure(stage: "synthetic-tombstone-propagation")
    }

    private static func cleanupOwnedState(
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        owner: Owner,
        runID: UUID
    ) throws -> Bool {
        try validateOwner(at: roots.owned, expected: owner)
        let rootID = try JournalRootID.descriptorAnchored(at: roots.journal)
        let support = try JournalRepositorySupportLocation.applicationSupport(
            for: rootID
        )
        let expectedSupportOwner = SupportOwner(
            schemaVersion: 1,
            runID: runID,
            bundleIdentifier: allowedBundleIdentifier,
            rootIdentityDigest: rootID.opaqueValue
        )
        let supportOwnerURL = support.recoveryRootURL.appendingPathComponent(
            supportOwnerFilename
        )
        if FileManager.default.fileExists(atPath: support.recoveryRootURL.path) {
            let observed = try JSONDecoder().decode(
                SupportOwner.self,
                from: Data(contentsOf: supportOwnerURL)
            )
            guard observed == expectedSupportOwner else {
                throw AuditFailure(stage: "cleanup-support-ownership")
            }
            try FileManager.default.removeItem(at: support.recoveryRootURL)
        }
        try FileManager.default.removeItem(at: roots.owned)
        try? FileManager.default.removeItem(at: roots.parent)
        return !FileManager.default.fileExists(atPath: roots.owned.path)
            && !FileManager.default.fileExists(
                atPath: support.recoveryRootURL.path
            )
    }

    private static func waitForAbsence(_ root: URL) async -> Bool {
        for _ in 0..<360 {
            if !FileManager.default.fileExists(atPath: root.path) { return true }
            requestDownloadIfNeeded(root.deletingLastPathComponent())
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    private static func registrationDigests(
        _ snapshot: JournalProductionAccessSnapshot?
    ) -> [String] {
        guard let snapshot,
              case .available(let registry) = snapshot.registry.status else {
            return []
        }
        return registry.registrations.map(\.deviceIdentityDigest).sorted()
    }

    private static func requireCommitted(
        _ resolution: JournalRepositoryMutationResolution,
        stage: String
    ) throws {
        guard case .committed = resolution else {
            throw AuditFailure(stage: stage)
        }
    }

    private static func containsSyntheticEntry(
        _ snapshot: JournalSnapshot,
        runID: UUID
    ) -> Bool {
        let id = EntryID(rawValue: runID)
        return snapshot.active.contains { $0.id == id }
            || snapshot.trash.contains { $0.id == id }
    }

    private static func requestDownloadsBelow(_ root: URL) {
        #if os(macOS)
        // Reads fault local/synced data in naturally. Avoid CloudDocs'
        // synchronous explicit-download API on macOS because it can block
        // before the audit's own deadline can run.
        _ = root
        #else
        requestDownloadIfNeeded(root)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isUbiquitousItemKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else { return }
        for case let url as URL in enumerator {
            requestDownloadIfNeeded(url)
        }
        #endif
    }

    private static func emitCheckpoint(action: Action, stage: String) {
        print(
            "LOCALJOURNAL_PRODUCTION_V4_AUDIT_CHECKPOINT "
                + "action=\(action.rawValue) stage=\(stage)"
        )
        fflush(stdout)
    }

    private static func writeHandshake(
        stage: String,
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        runID: UUID
    ) throws {
        let url = try handshakeURL(stage: stage, roots: roots)
        let expected = handshakeData(stage: stage, runID: runID)
        let fileSystem = try POSIXJournalFileSystem(rootURL: roots.owned)
        switch try fileSystem.itemType(at: url) {
        case .missing:
            try fileSystem.writeNewRegularFile(expected, to: url)
            try fileSystem.synchronizeRegularFile(at: url)
            try fileSystem.synchronizeDirectory(at: roots.owned)
        case .regularFile:
            guard try fileSystem.readRegularFile(
                at: url,
                maximumBytes: 1_024
            ) == expected else {
                throw AuditFailure(stage: "handshake-collision")
            }
        default:
            throw AuditFailure(stage: "handshake-unsafe-item")
        }
    }

    private static func waitForHandshake(
        stage: String,
        roots: (parent: URL, owned: URL, journal: URL, backup: URL),
        runID: UUID
    ) async throws {
        let url = try handshakeURL(stage: stage, roots: roots)
        let expected = handshakeData(stage: stage, runID: runID)
        for _ in 0..<720 {
            requestDownloadIfNeeded(url)
            if let observed = try? Data(contentsOf: url) {
                guard observed == expected else {
                    throw AuditFailure(stage: "handshake-mismatch")
                }
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw AuditFailure(stage: "handshake-propagation")
    }

    private static func handshakeURL(
        stage: String,
        roots: (parent: URL, owned: URL, journal: URL, backup: URL)
    ) throws -> URL {
        guard stage == "mac-edit-trash-observed" || stage == "mac-converged"
        else { throw AuditFailure(stage: "handshake-stage") }
        return roots.owned.appendingPathComponent(
            "production-v4-audit-handshake-\(stage).bin"
        )
    }

    private static func handshakeData(stage: String, runID: UUID) -> Data {
        Data(
            (
                "LocalJournalProductionV4AuditHandshakeV1\0" + stage + "\0"
                    + sha256(runID.uuidString)
            ).utf8
        )
    }

    private static func installIdentityFailureStage(_ error: Error) -> String {
        guard let failure = error as? JournalAppInstallIdentityError else {
            return "install-identity-unexpected"
        }
        switch failure {
        case .invalidBundleIdentity:
            return "install-identity-bundle"
        case .unavailableApplicationSupport:
            return "install-identity-application-support"
        case .unsafeIdentityDirectory:
            return "install-identity-directory"
        case .unsafeIdentityFile:
            return "install-identity-file"
        case .corruptIdentity:
            return "install-identity-corrupt"
        case .ioFailure:
            return "install-identity-io"
        case .backupExclusionFailed:
            return "install-identity-backup-exclusion"
        }
    }

    private static func productionAccessFailureStage(
        _ prefix: String,
        error: Error
    ) -> String {
        guard let failure = error as? JournalProductionAccessError else {
            return prefix + "-" + productionRuntimeFailureStage(error)
        }
        switch failure {
        case .invalidRequest:
            return prefix + "-invalid-request"
        case .staleTicket:
            return prefix + "-stale-ticket"
        case .replayedTicket:
            return prefix + "-replayed-ticket"
        case .recoveryRequired:
            return prefix + "-recovery-required"
        case .blocked(let blocker):
            return prefix + "-blocked-" + productionBlockerStage(blocker)
        }
    }

    /// Redacts every associated value which could contain a path, entry ID,
    /// operation ID, payload digest, or journal-derived text. Only stable
    /// error families, enum cases, item kinds, and POSIX errno values remain.
    private static func productionRuntimeFailureStage(_ error: Error) -> String {
        if let failure = error as? JournalCanonicalAccessFailure {
            switch failure.reason {
            case .temporarilyUnavailable:
                return "canonical-temporarily-unavailable"
            case .permissionDenied:
                return "canonical-permission-denied"
            case .cancelled:
                return "canonical-cancelled"
            case .staleRoot:
                return "canonical-stale-root"
            }
        }
        if let failure = error as? JournalFileSystemError {
            switch failure {
            case .invalidPath:
                return "filesystem-invalid-path"
            case .pathEscapesRoot:
                return "filesystem-path-escapes-root"
            case .rootUnavailable:
                return "filesystem-root-unavailable"
            case .rootIdentityChanged:
                return "filesystem-root-identity-changed"
            case .unsafeAncestor(_, let actual):
                return "filesystem-unsafe-ancestor-" + actual.rawValue
            case .crossVolume:
                return "filesystem-cross-volume"
            case .unsafeLinkCount:
                return "filesystem-unsafe-link-count"
            case .posix(_, _, let code):
                return "filesystem-posix-" + String(code)
            case .unexpectedItem(_, _, let actual):
                return "filesystem-unexpected-item-" + actual.rawValue
            }
        }
        if let failure = error as? JournalEntryBranchLogError {
            switch failure {
            case .invalidEvent:
                return "branch-invalid-event"
            case .malformedStorage:
                return "branch-malformed-storage"
            case .missingParent:
                return "branch-missing-parent"
            case .operationPayloadMismatch:
                return "branch-operation-payload-mismatch"
            case .conflictingHeads:
                return "branch-conflicting-heads"
            case .reconstructionFailed:
                return "branch-reconstruction-failed"
            }
        }
        if let failure = error as? JournalTransactionError {
            switch failure {
            case .emptyCommand:
                return "transaction-empty-command"
            case .invalidRelativePath:
                return "transaction-invalid-relative-path"
            case .reservedRelativePath:
                return "transaction-reserved-relative-path"
            case .duplicateRelativePath:
                return "transaction-duplicate-relative-path"
            case .unsafeItem(_, let itemType):
                return "transaction-unsafe-item-" + itemType.rawValue
            case .operationIDConflict:
                return "transaction-operation-id-conflict"
            case .malformedArtifact:
                return "transaction-malformed-artifact"
            case .payloadDigestMismatch:
                return "transaction-payload-digest-mismatch"
            case .canonicalStateMismatch:
                return "transaction-canonical-state-mismatch"
            case .rootUnavailable:
                return "transaction-root-unavailable"
            case .rootIdentityChanged:
                return "transaction-root-identity-changed"
            case .invalidRecoveryConfiguration:
                return "transaction-invalid-recovery-configuration"
            case .invalidSemanticCommandDigest:
                return "transaction-invalid-semantic-command-digest"
            case .pendingRecoveryBarrier:
                return "transaction-pending-recovery-barrier"
            case .operationOutcomePending:
                return "transaction-operation-outcome-pending"
            case .recoveryBlocked:
                return "transaction-recovery-blocked"
            case .cleanupFailed:
                return "transaction-cleanup-failed"
            }
        }
        if let failure = error as? JournalVersionedWriterRegistryError {
            switch failure {
            case .invalidRequest:
                return "registry-invalid-request"
            case .requirementsNotMet:
                return "registry-requirements-not-met"
            case .staleRegistration:
                return "registry-stale-registration"
            case .stalePrecondition:
                return "registry-stale-precondition"
            case .activationDowngradeRejected:
                return "registry-activation-downgrade-rejected"
            case .activationUnavailable:
                return "registry-activation-unavailable"
            case .lineageNeedsMerge:
                return "registry-lineage-needs-merge"
            case .unsafeOrMalformedRegistry:
                return "registry-unsafe-or-malformed"
            case .rollbackDetected:
                return "registry-rollback-detected"
            case .operationOutcomePending:
                return "registry-operation-outcome-pending"
            case .rootIdentityChanged:
                return "registry-root-identity-changed"
            case .temporarilyUnavailable:
                return "registry-temporarily-unavailable"
            case .permissionDenied:
                return "registry-permission-denied"
            case .cancelled:
                return "registry-cancelled"
            }
        }
        if let failure = error as? JournalWriterCapabilityFenceError {
            switch failure {
            case .invalidExpectation:
                return "fence-invalid-expectation"
            case .lineageChanged:
                return "fence-lineage-changed"
            case .writerNoLongerAuthorized:
                return "fence-writer-no-longer-authorized"
            case .rollbackDetected:
                return "fence-rollback-detected"
            case .registryUnavailable:
                return "fence-registry-unavailable"
            }
        }
        if let failure = error as? JournalRepositoryError {
            switch failure {
            case .rootUnavailable:
                return "repository-root-unavailable"
            case .recoveryRequired:
                return "repository-recovery-required"
            case .entryNotFound:
                return "repository-entry-not-found"
            case .branchConflict:
                return "repository-branch-conflict"
            case .branchHistoryInvalid:
                return "repository-branch-history-invalid"
            case .canonicalDivergence:
                return "repository-canonical-divergence"
            }
        }
        if error is JournalRepositoryRecoveryError {
            return "repository-recovery-blocked"
        }
        if error is JournalDescriptorRootIdentityError {
            return "descriptor-root-unavailable-or-unsafe"
        }
        return "unexpected"
    }

    /// Approval intent is durable before registry approval and baseline work.
    /// A File Provider or filesystem interruption after that point must resume
    /// the exact intent instead of replaying approval. The retry remains
    /// bounded and emits only content-free terminal stages.
    private static func activateWithBoundedRecovery(
        controller: JournalProductionAccessController,
        ticket: JournalProductionApprovalTicket
    ) async throws -> JournalProductionAccessSnapshot {
        do {
            return try await controller.activate(ticket)
        } catch let failure as JournalProductionAccessError {
            guard failure == .recoveryRequired else {
                throw AuditFailure(stage: productionAccessFailureStage(
                    "activation-commit",
                    error: failure
                ))
            }
        } catch {
            // Any non-contract error escaping this call occurs only after the
            // controller has persisted approvalPending. Resume is the single
            // authorized continuation and never creates another approval.
        }

        var lastError: Error = JournalProductionAccessError.recoveryRequired
        for _ in 0..<12 {
            do {
                let resumed = try await controller.resumeActivation()
                if resumed.phase == .conflictRemediation
                    || resumed.phase == .writable {
                    return resumed
                }
                lastError = JournalProductionAccessError.recoveryRequired
            } catch {
                lastError = error
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw AuditFailure(stage: productionAccessFailureStage(
            "activation-resume",
            error: lastError
        ))
    }

    private static func productionBlockerStage(
        _ blocker: JournalProductionAccessBlocker
    ) -> String {
        switch blocker {
        case .registry(let reason):
            return "registry-" + reason.rawValue
        case .registrySnapshotUnavailable:
            return "registry-snapshot"
        case .currentDeviceRegistrationRequired:
            return "current-device-registration"
        case .requiredDeviceRegistrationMissing:
            return "required-device-registration"
        case .requiredDeviceIncompatible:
            return "required-device-incompatible"
        case .canonicalDiagnostics:
            return "canonical-diagnostics"
        case .conflictScanIncomplete:
            return "conflict-scan"
        case .conflictsPresent:
            return "conflicts-present"
        case .branchConflict:
            return "branch-conflict"
        case .branchOperationIncomplete:
            return "branch-operation"
        case .branchHistoryUnverified:
            return "branch-history-unverified"
        case .branchOutboxPending:
            return "branch-outbox"
        case .canonicalDivergence:
            return "canonical-divergence"
        case .baselineIncomplete:
            return "baseline-incomplete"
        case .backup(let reason):
            return "backup-" + reason.rawValue
        case .inspectionTemporarilyUnavailable(let stage):
            return "inspection-waiting-" + stage.rawValue
        case .activationIntentInvalid:
            return "activation-intent"
        case .rootChanged:
            return "root-changed"
        }
    }

    private static func requestDownloadIfNeeded(_ url: URL) {
        #if os(macOS)
        _ = url
        #else
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey])
        guard values?.isUbiquitousItem == true else { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        #endif
    }

    private static var currentBuild: Int {
        let value = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String
        return value.flatMap(Int.init) ?? 0
    }

    private static let auditDateString = "2099-12-31"

    private static func syntheticTitle(_ runID: UUID) -> String {
        "v4-audit-\(sha256(runID.uuidString).prefix(12))"
    }

    private static func syntheticInitialBody(_ runID: UUID) -> String {
        "iphone-v4:\(sha256("iphone-v4:" + runID.uuidString))"
    }

    private static func syntheticEditedBody(_ runID: UUID) -> String {
        syntheticInitialBody(runID) + "\nmac-v4-converged"
    }

    private static func offlineBaselineBody(_ runID: UUID) -> String {
        "offline-baseline:\(sha256("offline-baseline:" + runID.uuidString))"
    }

    private static func offlineIPhoneBody(_ runID: UUID) -> String {
        offlineBaselineBody(runID)
            + "\niphone-offline:\(sha256("iphone-offline:" + runID.uuidString))"
    }

    private static func offlineMacBody(_ runID: UUID) -> String {
        offlineBaselineBody(runID)
            + "\nmac-offline:\(sha256("mac-offline:" + runID.uuidString))"
    }

    private static func offlineMergedBody(_ runID: UUID) -> String {
        offlineIPhoneBody(runID) + "\n---\n" + offlineMacBody(runID)
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static func elapsedMilliseconds(since startedAt: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
    }

    private static var platformName: String {
        #if os(macOS)
        "macOS"
        #else
        "iPhone"
        #endif
    }

    private static func emit(_ payload: Payload) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8) else { return }
        print("LOCALJOURNAL_PRODUCTION_V4_AUDIT_BEGIN")
        print(json)
        print("LOCALJOURNAL_PRODUCTION_V4_AUDIT_END")
        fflush(stdout)
    }
}
#endif
