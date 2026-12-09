import Foundation
import LocalJournalCore
import SwiftUI
import UniformTypeIdentifiers

struct AuthoritativeBranchConflictsSettingsCard: View {
    let snapshot: JournalEntryBranchSnapshot

    var body: some View {
        GroupBox("Two Versions") {
            VStack(alignment: .leading, spacing: 12) {
                Label(
                    snapshot.conflicts.count == 1
                        ? "1 entry was edited on two devices"
                        : "\(snapshot.conflicts.count) entries were edited on two devices",
                    systemImage: "arrow.triangle.branch"
                )
                Text("Keep both, or pick one.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                ForEach(snapshot.conflicts, id: \.entryID) { conflict in
                    AuthoritativeBranchConflictSettingsCard(
                        conflict: conflict
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AuthoritativeBranchConflictSettingsCard: View {
    @Environment(JournalAppModel.self) private var model
    let conflict: JournalEntryBranchConflict
    @State private var pendingDeletionHash: String?
    @State private var pendingKeepHash: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(conflict.heads.count) versions")
                    .font(.headline)
                Spacer()
                if isThisEntryResolving {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task {
                        await model.resolveAuthoritativeBranchConflict(
                            conflict,
                            strategy: .mergeAllText
                        )
                    }
                } label: {
                    Label("Keep Both", systemImage: "arrow.triangle.merge")
                }
                .controlSize(.small)
                .disabled(isAnyEntryResolving || snapshotEntries.isEmpty)
                .accessibilityIdentifier(
                    "branch-conflict-merge-\(conflict.entryID.description)"
                )
            }

            ForEach(conflict.heads, id: \.eventHash) { head in
                VStack(alignment: .leading, spacing: 6) {
                    switch head.event.payload {
                    case .snapshot(let content):
                        if let entry = try? content.reconstructedVersionedEntry(
                            entryID: conflict.entryID
                        ) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(
                                    entry.entry.sidecar.title.isEmpty
                                        ? "Untitled version"
                                        : entry.entry.sidecar.title
                                )
                                .font(.callout.weight(.semibold))
                                Spacer()
                                Text(
                                    entry.entry.sidecar.updatedAt.formatted(
                                        date: .abbreviated,
                                        time: .shortened
                                    )
                                )
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                            Text(
                                entry.entry.body.isEmpty
                                    ? "No body text"
                                    : entry.entry.body
                            )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            HStack {
                                Text(versionMetadata(entry))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Use This One") {
                                    pendingKeepHash = head.eventHash
                                }
                                .controlSize(.small)
                                .disabled(isAnyEntryResolving)
                            }
                        } else {
                            Label(
                                "This version could not be reconstructed.",
                                systemImage: "exclamationmark.shield.fill"
                            )
                            .foregroundStyle(.orange)
                        }
                    case .tombstone:
                        HStack {
                            Label(
                                "Deleted on another device",
                                systemImage: "trash"
                            )
                            Spacer()
                            Button("Keep Deletion", role: .destructive) {
                                pendingDeletionHash = head.eventHash
                            }
                            .controlSize(.small)
                            .disabled(isAnyEntryResolving)
                        }
                    }
                }
                .padding(10)
                .background(
                    .secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8)
                )
            }
        }
        .padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .confirmationDialog(
            "Keep the offline deletion?",
            isPresented: Binding(
                get: { pendingDeletionHash != nil },
                set: { if !$0 { pendingDeletionHash = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Keep Deletion", role: .destructive) {
                guard let eventHash = pendingDeletionHash else { return }
                pendingDeletionHash = nil
                Task {
                    await model.resolveAuthoritativeBranchConflict(
                        conflict,
                        strategy: .keepHead(eventHash: eventHash)
                    )
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeletionHash = nil
            }
        } message: {
            Text("The entry is deleted on every device.")
        }
        // Replacing a version is the one choice that hides text, so it is
        // confirmed like the deletion.
        .confirmationDialog(
            "Use this version?",
            isPresented: Binding(
                get: { pendingKeepHash != nil },
                set: { if !$0 { pendingKeepHash = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Use This One", role: .destructive) {
                guard let eventHash = pendingKeepHash else { return }
                pendingKeepHash = nil
                Task {
                    await model.resolveAuthoritativeBranchConflict(
                        conflict,
                        strategy: .keepHead(eventHash: eventHash)
                    )
                }
            }
            Button("Keep Both") {
                pendingKeepHash = nil
                Task {
                    await model.resolveAuthoritativeBranchConflict(
                        conflict,
                        strategy: .mergeAllText
                    )
                }
            }
            .disabled(snapshotEntries.isEmpty)
            Button("Cancel", role: .cancel) {
                pendingKeepHash = nil
            }
        } message: {
            Text("The other version is replaced.")
        }
    }

    private var isThisEntryResolving: Bool {
        model.resolvingAuthoritativeBranchEntryID == conflict.entryID
    }

    private var isAnyEntryResolving: Bool {
        model.resolvingAuthoritativeBranchEntryID != nil
    }

    private var snapshotEntries: [VersionedEntry] {
        conflict.heads.compactMap { head in
            guard case .snapshot(let content) = head.event.payload else {
                return nil
            }
            return try? content.reconstructedVersionedEntry(
                entryID: conflict.entryID
            )
        }
    }

    private func versionMetadata(_ entry: VersionedEntry) -> String {
        var parts = ["revision \(entry.revision.sequence)"]
        if entry.entry.sidecar.mediaRefs.count > 0 {
            parts.append("\(entry.entry.sidecar.mediaRefs.count) media")
        }
        if entry.entry.sidecar.isStarred { parts.append("starred") }
        if entry.entry.sidecar.isTrashed { parts.append("in Trash") }
        return parts.joined(separator: " • ")
    }
}

private struct ConflictInboxSettingsCard: View {
    @Environment(JournalAppModel.self) private var model
    let inbox: JournalConflictInboxSnapshot

    var body: some View {
        GroupBox("Conflict Inbox") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(
                        "\(inbox.artifacts.count) conflict artifacts",
                        systemImage: "doc.on.doc.fill"
                    )
                    Spacer()
                    if model.isRefreshingConflictInbox {
                        ProgressView().controlSize(.small)
                    }
                    Button {
                        Task { await model.refreshConflictInbox() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(model.isRefreshingConflictInbox)
                    .accessibilityIdentifier("conflict-inbox-refresh")
                }
                Text("Resolve creates a deterministic new journal entry, then transactionally moves the exact source pair into Daypost's reversible conflict archive. Nothing is permanently deleted.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !inbox.coverage.isComplete {
                    Label(
                        "The scan is incomplete. Imports remain blocked until every conflict namespace is readable.",
                        systemImage: "exclamationmark.shield.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(.orange)
                }
                ForEach(
                    Array(inbox.artifacts.enumerated()),
                    id: \.element.id.rawValue
                ) { index, artifact in
                    ConflictArtifactSettingsCard(
                        artifactIndex: index,
                        artifact: artifact
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ConflictArtifactSettingsCard: View {
    let artifactIndex: Int
    let artifact: JournalConflictArtifact

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(artifact.logicalDate)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            LabeledContent("State") {
                Text(stateTitle)
                    .foregroundStyle(stateColor)
            }
            if let content = artifact.content {
                Text(content.body.isEmpty ? "No body text" : content.body)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Text(metadataSummary(content.metadata))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(
                Array(artifact.occurrences.enumerated()),
                id: \.element.token.rawValue
            ) { index, occurrence in
                ConflictOccurrenceSettingsRow(
                    artifactIndex: artifactIndex,
                    occurrenceIndex: index,
                    artifact: artifact,
                    occurrence: occurrence
                )
            }
        }
        .padding(12)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var title: String {
        guard let title = artifact.content?.title,
              !title.isEmpty else { return "Untitled conflict" }
        return title
    }

    private var stateColor: Color {
        artifact.state == .ready ? .secondary : .orange
    }

    private var stateTitle: String {
        switch artifact.state {
        case .ready: return "Ready to import"
        case .incompletePair: return "Markdown or sidecar is missing"
        case .pairMismatch: return "Markdown and sidecar do not match"
        case .malformed: return "Content is malformed"
        case .permissionDenied: return "Permission denied"
        case .notDownloaded: return "Waiting for download"
        case .temporarilyUnavailable: return "Temporarily unavailable"
        case .disappearedDuringScan, .changedDuringScan: return "Changed during scan"
        case .tooLarge: return "File exceeds the safety limit"
        case .unsafeItem: return "Unsafe filesystem item"
        }
    }

    private func metadataSummary(_ metadata: JournalConflictMetadataSummary) -> String {
        var parts = ["\(metadata.mediaReferenceCount) media refs"]
        if metadata.isStarred { parts.append("starred") }
        if metadata.isTrashed { parts.append("from Trash") }
        return parts.joined(separator: " • ")
    }
}

private struct ConflictOccurrenceSettingsRow: View {
    @Environment(JournalAppModel.self) private var model
    let artifactIndex: Int
    let occurrenceIndex: Int
    let artifact: JournalConflictArtifact
    let occurrence: JournalConflictOccurrence

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Copy \(occurrenceIndex + 1)")
                    .font(.callout.weight(.medium))
                Text("\(collectionTitle) • \(sourceTitle)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task {
                    await model.importConflictCopy(
                        artifact: artifact,
                        occurrence: occurrence
                    )
                }
            } label: {
                if isImporting {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Resolve Safely", systemImage: "checkmark.shield")
                }
            }
            .controlSize(.small)
            .disabled(!canImport)
            .accessibilityIdentifier(
                "conflict-import-\(artifactIndex)-\(occurrenceIndex)"
            )
        }
    }

    private var isImporting: Bool {
        model.importingConflictOccurrenceToken == occurrence.token
    }

    private var canImport: Bool {
        occurrence.state == .ready
            && model.productionAccessSnapshot?.phase == .conflictRemediation
            && model.importingConflictOccurrenceToken == nil
    }

    private var collectionTitle: String {
        occurrence.collection == .entries ? "Journal" : "Trash"
    }

    private var sourceTitle: String {
        occurrence.source == .numberedCopy ? "duplicate copy" : "sync conflict"
    }
}

struct SettingsView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selectingJournalRoot = false
    @State private var selectingExternalRoot = false
    @State private var selectingExternalBackupRoot = false
    @State private var showingResetConfirmation = false
    @State private var templateDraftID = UUID()
    @State private var templateDraftTitle = "Trip Recap"
    @State private var templateDraftBody = "## Highlights\n- \n\n## Details\n- \n\n## People\n- "
    @State private var showingTemplateDeleteConfirmation = false
    @State private var locationNameDraftKey: String?
    @State private var locationNameDraft = ""
    @State private var showingAdvancedSettings = false
    @State private var showingJournalsManager = false
    /// Shown as the Me tab, where there is nothing to dismiss.
    private let isTab: Bool

    init(isTab: Bool = false) {
        self.isTab = isTab
    }

    @ViewBuilder
    var body: some View {
        if Self.showsEngineeringSettings {
            engineeringSettingsBody
        } else {
            productSettingsBody
        }
    }

    private static var showsEngineeringSettings: Bool {
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_ENGINEERING_SETTINGS"
        ] == "1"
    }

    /// Where the code Daypost's AI connections are derived from lives.
    static let openMinisURL = URL(string: "https://github.com/OpenMinis/OpenMinis")!
    private static var versionLine: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (\(build))"
    }

    private static let aboutLinks: [(title: String, symbol: String, id: String, url: URL)] = [
        ("Community (Discord)", "bubble.left.and.bubble.right", "settings-about-discord",
         URL(string: "https://discord.gg/rhCkUMNS4")!),
        ("Source code (GitHub)", "chevron.left.forwardslash.chevron.right", "settings-about-source",
         URL(string: "https://github.com/Jason101616/daypost")!),
        ("Website", "globe", "settings-about-website",
         URL(string: "https://jason101616.github.io/daypost-support/")!),
    ]

    private var productSettingsBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(isTab ? "Me" : "Settings")
                        .font(isTab ? .largeTitle.weight(.black) : .title2.weight(.semibold))
                    Spacer()
                    if !isTab {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("settings-done")
                    }
                }

                if isTab {
                    GroupBox("Journals") {
                        Button {
                            showingJournalsManager = true
                        } label: {
                            HStack {
                                Text("Manage journals")
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("me-journals")
                        #if os(iOS)
                        if #available(iOS 18.0, *) {
                            Divider()
                            Button {
                                FootprintRouter.shared.showsWelcome = true
                            } label: {
                                Text("Show the welcome pages")
                                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("me-welcome")
                        }
                        #endif
                    }
                    .sheet(isPresented: $showingJournalsManager) {
                        JournalsManagerSheet(onDone: { showingJournalsManager = false })
                            .environment(model)
                    }
                }

                if model.usesCustomJournalFolder {
                    GroupBox("Sync") {
                        VStack(alignment: .leading, spacing: 12) {
                            customJournalFolderSyncRows
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    productSyncSection
                }

                if let branches = model.authoritativeBranchSnapshot,
                   !branches.conflicts.isEmpty {
                    AuthoritativeBranchConflictsSettingsCard(snapshot: branches)
                }

                if let inbox = model.conflictInboxSnapshot,
                   !inbox.artifacts.isEmpty {
                    ConflictInboxSettingsCard(inbox: inbox)
                }

                FootprintSettingsSection()

                DiaryAISettingsSection()
                AssistantSettingsSection()

                GroupBox("Privacy") {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(
                            isOn: Binding(
                                get: { model.isLocationSurfacesEnabled },
                                set: { model.isLocationSurfacesEnabled = $0 }
                            )
                        ) {
                            Label(
                                "Show map and location labels",
                                systemImage: "mappin.and.ellipse"
                            )
                        }
                        Text(locationPrivacyHint)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Divider()
                        AnalyticsPrivacyRows()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("About") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Self.aboutLinks, id: \.id) { link in
                            Link(destination: link.url) {
                                Label(link.title, systemImage: link.symbol)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityIdentifier(link.id)
                        }
                        Divider()
                        Text(Self.versionLine)
                            .accessibilityIdentifier("me-about-version")
                        Text("© 2026 Daypost")
                            .accessibilityIdentifier("settings-about-copyright")
                        Text("Portions derived from OpenMinis (GPL-3.0)")
                        Link("github.com/OpenMinis/OpenMinis", destination: Self.openMinisURL)
                            .font(.callout)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("me-row-about")
            }
            .padding(20)
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
        )
        #endif
        .accessibilityIdentifier("settings-product")
    }

    private var engineeringSettingsBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Settings")
                        .font(.title2.weight(.semibold))
                    Spacer()
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings-done")
                }

                GroupBox("Journal") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Sync Folder") {
                            Text("iCloud Drive LocalJournal")
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("Folder") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(model.store.rootURL.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack {
                                    #if os(macOS)
                                    Button {
                                        chooseJournalFolder()
                                    } label: {
                                        Label("Choose Folder", systemImage: "folder")
                                    }
                                    .accessibilityIdentifier("settings-choose-journal-folder")
                                    Button {
                                        PlatformOpen.open(model.store.rootURL)
                                    } label: {
                                        Label("Open", systemImage: "arrow.up.right.square")
                                    }
                                    #else
                                    Label("Managed by iCloud", systemImage: "icloud")
                                        .foregroundStyle(.secondary)
                                    #endif
                                }
                                .controlSize(.small)
                            }
                        }
                        LabeledContent("Sync") {
                            Text(model.syncSummary)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        LabeledContent("Status") {
                            Label(
                                model.journalFolderHealth.isWritable ? "Ready" : model.journalFolderHealth.title,
                                systemImage: model.journalFolderHealth.isWritable ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                            )
                            .foregroundStyle(model.journalFolderHealth.isWritable ? .green : .orange)
                        }
                        Text(journalFolderHint)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let warning = journalFolderWarning {
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let access = model.productionAccessSnapshot {
                    GroupBox("Editing Safety") {
                        VStack(alignment: .leading, spacing: 12) {
                            LabeledContent("Mode") {
                                HStack(spacing: 8) {
                                    Text(productionAccessTitle(access))
                                    if model.isUpdatingProductionAccess {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                            }
                            LabeledContent("Coverage") {
                                Text("\(access.baselineEntryCount) of \(access.canonicalEntryCount) entries")
                                    .foregroundStyle(.secondary)
                            }
                            if access.conflictArtifactCount > 0 {
                                Label(
                                    "\(access.conflictArtifactCount) conflict copies require review before ordinary editing can start.",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(productionAccessHint(access))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if !access.blockers.isEmpty {
                                VStack(alignment: .leading, spacing: 7) {
                                    ForEach(
                                        Array(access.blockers.enumerated()),
                                        id: \.offset
                                    ) { _, blocker in
                                        Label(
                                            blocker.userMessage,
                                            systemImage: "exclamationmark.circle"
                                        )
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .accessibilityIdentifier(
                                    "editing-safety-blocker-details"
                                )
                            }
                            HStack {
                                if needsDevicePreparation(access) {
                                    Button {
                                        Task {
                                            await model.prepareThisDeviceForProductionWriting()
                                        }
                                    } label: {
                                        Label("Prepare This Device", systemImage: "laptopcomputer.and.iphone")
                                    }
                                }
                                if access.phase == .approvalRequired {
                                    Button {
                                        Task { await model.activateProductionWriting() }
                                    } label: {
                                        Label("Activate Safe Writing", systemImage: "checkmark.shield")
                                    }
                                    .disabled(hasBackupBlocker(access))
                                    .help(
                                        hasBackupBlocker(access)
                                            ? "Create a verified external backup first."
                                            : "Approve revision-safe writing for this journal."
                                    )
                                }
                                Button {
                                    Task { await model.refreshProductionAccess() }
                                } label: {
                                    Label("Refresh", systemImage: "arrow.clockwise")
                                }
                            }
                            .controlSize(.small)
                            .disabled(model.isUpdatingProductionAccess)
                            if !model.statusMessage.isEmpty {
                                Label(
                                    "Latest action: \(model.statusMessage)",
                                    systemImage: "info.circle"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier(
                                    "editing-safety-action-status"
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if let branches = model.authoritativeBranchSnapshot,
                   !branches.conflicts.isEmpty {
                    AuthoritativeBranchConflictsSettingsCard(
                        snapshot: branches
                    )
                }

                if let inbox = model.conflictInboxSnapshot,
                   !inbox.artifacts.isEmpty {
                    ConflictInboxSettingsCard(inbox: inbox)
                }

                GroupBox("Photos") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Permission") {
                            HStack(spacing: 8) {
                                Text(model.permissionState.displayName)
                                if model.isRequestingPhotoPermission {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                        HStack {
                            Button {
                                PlatformOpen.openPhotoSettings()
                            } label: {
                                Label("Photo Settings", systemImage: "gearshape")
                            }
                            .accessibilityIdentifier("settings-photo-settings")
                        }
                        Text(photosSourceHint)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                #if os(macOS)
                GroupBox("External Backup") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Folder") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(model.externalBackupPath.isEmpty ? "Not selected" : model.externalBackupPath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                HStack {
                                    Button {
                                        chooseExternalBackupFolder()
                                    } label: {
                                        Label("Choose Backup Folder", systemImage: "externaldrive")
                                    }
                                    Button {
                                        Task { await model.backupJournalToExternal() }
                                    } label: {
                                        Label(model.isBackingUpJournal ? "Backing Up..." : "Back Up Journal", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                    .disabled(
                                        !model.hasExternalBackupFolderAccess
                                            || model.isBackingUpJournal
                                    )
                                    .accessibilityIdentifier(
                                        "settings-back-up-journal"
                                    )
                                }
                                .controlSize(.small)
                            }
                        }
                        if let message = model.externalBackupStatusMessage {
                            Label(message, systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier(
                                    "external-backup-status"
                                )
                        }
                        Text("Verified, immutable generations of the complete journal namespace, including conflict and writer history. Photos originals are not copied.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                #endif

                GroupBox("Location Privacy") {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(
                            isOn: Binding(
                                get: { model.isLocationSurfacesEnabled },
                                set: { model.isLocationSurfacesEnabled = $0 }
                            )
                        ) {
                            Label("Show map and location labels", systemImage: "mappin.and.ellipse")
                        }
                        Text(locationPrivacyHint)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                DisclosureGroup(isExpanded: $showingAdvancedSettings) {
                    VStack(alignment: .leading, spacing: 18) {
                        GroupBox("Journal Folder Tools") {
                            VStack(alignment: .leading, spacing: 12) {
                                LabeledContent("Storage") {
                                    Text(model.storageSummary)
                                }
                                LabeledContent("Folder") {
                                    Text(model.store.rootURL.path)
                                        .font(.caption)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack {
                                        Button {
                                            PlatformOpen.copyText(model.store.rootURL.path)
                                            model.statusMessage = "Copied journal folder path"
                                        } label: {
                                            Label("Copy Path", systemImage: "doc.on.doc")
                                        }
                                        Button {
                                            model.verifyJournalFolder()
                                        } label: {
                                            Label("Check", systemImage: "checkmark.circle")
                                        }
                                        Button {
                                            showingResetConfirmation = true
                                        } label: {
                                            Label("Reset", systemImage: "arrow.counterclockwise")
                                        }
                                        Button {
                                            Task { await model.refreshPhotoPermission() }
                                        } label: {
                                            Label(model.isRequestingPhotoPermission ? "Waiting..." : "Refresh Photos", systemImage: "photo.on.rectangle")
                                        }
                                        .disabled(model.isRequestingPhotoPermission)
                                    }
                                }
                                .controlSize(.small)
                                Text(model.journalFolderHealth.detail)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        GroupBox("Named Places") {
                            VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("\(model.knownLocationSummaries.count) places")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let selectedLocationSummary {
                                Text(selectedLocationSummary.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        if model.knownLocationSummaries.isEmpty {
                            Text("Places appear here after indexed media has GPS metadata. Give frequent locations names so Map, Timeline, and Place Note use readable labels.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(model.knownLocationSummaries) { summary in
                                        Button {
                                            loadLocationNameDraft(summary)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(model.displayLocationTitle(for: summary))
                                                    .font(.caption.weight(.medium))
                                                    .lineLimit(1)
                                                Text(summary.detail)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 6)
                                            .background(
                                                summary.clusterKey == locationNameDraftKey ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.10),
                                                in: RoundedRectangle(cornerRadius: 8)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            LabeledContent("Original") {
                                Text(selectedLocationSummary?.fallbackLabel ?? "Select a place")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .textSelection(.enabled)
                            }

                            TextField("Place name", text: $locationNameDraft)
                                .textFieldStyle(.roundedBorder)

                            HStack {
                                Button {
                                    guard let key = locationNameDraftKey else { return }
                                    Task { await model.saveLocationName(clusterKey: key, name: locationNameDraft) }
                                } label: {
                                    Label("Save Place", systemImage: "square.and.arrow.down")
                                }
                                .disabled(locationNameDraftKey == nil)

                                Button(role: .destructive) {
                                    guard let key = locationNameDraftKey else { return }
                                    Task {
                                        await model.deleteLocationName(clusterKey: key)
                                        locationNameDraft = ""
                                    }
                                } label: {
                                    Label("Clear Name", systemImage: "trash")
                                }
                                .disabled(selectedLocationSummary?.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                            }
                            .controlSize(.small)

                            Text("Named places are saved as `location-names.json` in the selected journal folder. They change only journal labels, not photo or video metadata.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                #if os(macOS)
                GroupBox("External SSD Media") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Folder") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(model.externalRootPath.isEmpty ? "Not selected" : model.externalRootPath)
                                    .font(.caption)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button {
                                    chooseExternalMediaFolder()
                                } label: {
                                    Label("Choose", systemImage: "externaldrive")
                                }
                            }
                        }
                        Button {
                            Task { await model.scanExternalMedia() }
                        } label: {
                            Label(model.isScanningExternalMedia ? "Scanning..." : "Scan Selected Day", systemImage: "magnifyingglass")
                        }
                        .disabled(model.externalRootPath.isEmpty || model.isScanningExternalMedia)
                        Text("Use this only for originals you keep outside Photos, such as exported camera media on an external drive.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                #endif

                GroupBox("Templates") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("\(model.customTemplates.count) custom")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                startNewTemplate()
                            } label: {
                                Label("New", systemImage: "plus")
                            }
                        }
                        .controlSize(.small)

                        if !model.customTemplates.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(model.customTemplates) { template in
                                        Button {
                                            loadTemplateDraft(template)
                                        } label: {
                                            Text(template.title)
                                                .lineLimit(1)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(
                                                    template.id == templateDraftID ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.10),
                                                    in: Capsule()
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        TextField("Template title", text: $templateDraftTitle)
                            .textFieldStyle(.roundedBorder)

                        TextEditor(text: $templateDraftBody)
                            .font(.body)
                            .frame(minHeight: 120)
                            .padding(8)
                            .background(.background)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(.quaternary)
                            )

                        HStack {
                            Button {
                                Task {
                                    await model.saveTemplate(
                                        id: templateDraftID,
                                        title: templateDraftTitle,
                                        body: templateDraftBody
                                    )
                                }
                            } label: {
                                Label("Save Template", systemImage: "square.and.arrow.down")
                            }
                            .disabled(!templateDraftIsUsable)

                            Button(role: .destructive) {
                                showingTemplateDeleteConfirmation = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .disabled(!selectedTemplateExists)
                        }
                        .controlSize(.small)

                        Text("Custom templates are saved as `templates.json` in the selected journal folder and appear in Quick Start > Template.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("Diagnostics") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Current Day") {
                            Text(DateFormatting.dayString(from: model.selectedDate))
                        }
                        LabeledContent("Media") {
                            Text(model.selectedEntryMediaSummary)
                        }
                        LabeledContent("Last Refresh") {
                            Text(model.mediaRefreshSummary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                Button {
                                    PlatformOpen.copyText(model.diagnosticReport)
                                    model.statusMessage = "Copied diagnostics"
                                } label: {
                                    Label("Copy Diagnostics", systemImage: "stethoscope")
                                }
                                Button {
                                    model.verifyJournalFolder()
                                } label: {
                                    Label("Check Folder", systemImage: "checkmark.circle")
                                }
                                Button {
                                    Task { await model.refreshPhotoPermission() }
                                } label: {
                                    Label("Refresh Photos", systemImage: "photo.on.rectangle")
                                }
                                .disabled(model.isRequestingPhotoPermission)
                            }
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                        LabeledContent("Build") {
                            Text(model.buildModeSummary)
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Label("Advanced", systemImage: "slider.horizontal.3")
                        .font(.headline)
                }
                .accessibilityIdentifier("settings-advanced")
            }
        }
        .padding(24)
        .accessibilityIdentifier("settings-sheet")
        #if os(macOS)
        .fileImporter(
            isPresented: $selectingJournalRoot,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await model.setJournalRoot(url) }
            }
        }
        .fileImporter(
            isPresented: $selectingExternalRoot,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.setExternalRoot(url)
            }
        }
        #endif
        .confirmationDialog(
            "Reset journal folder?",
            isPresented: $showingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset Folder", role: .destructive) {
                Task { await model.resetJournalRoot() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This changes Local Journal back to its default folder. It does not delete the Markdown or JSON files in the current folder.")
        }
        .confirmationDialog(
            "Delete this template?",
            isPresented: $showingTemplateDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Template", role: .destructive) {
                if let template = selectedTemplate {
                    Task {
                        await model.deleteTemplate(template)
                        startNewTemplate()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the template from `templates.json`. It does not change entries where the template was already inserted.")
        }
        .onAppear {
            if let first = model.customTemplates.first {
                loadTemplateDraft(first)
            }
            if locationNameDraftKey == nil, let first = model.knownLocationSummaries.first {
                loadLocationNameDraft(first)
            }
        }
    }

    @MainActor
    private func chooseJournalFolder() {
        #if os(macOS)
        if let url = PlatformOpen.chooseFolder(
            title: "Choose Journal Folder",
            message: "Choose the LocalJournal folder that contains your Markdown entries and sidecar JSON files.",
            defaultURL: model.store.rootURL
        ) {
            Task { await model.setJournalRoot(url) }
        }
        #endif
    }

    @MainActor
    private func chooseExternalMediaFolder() {
        #if os(macOS)
        if let url = PlatformOpen.chooseFolder(
            title: "Choose External Media Folder",
            message: "Choose a folder that contains original media outside Photos.",
            defaultURL: model.externalRootPath.isEmpty ? nil : URL(fileURLWithPath: model.externalRootPath, isDirectory: true)
        ) {
            model.setExternalRoot(url)
        }
        #else
        selectingExternalRoot = true
        #endif
    }

    @MainActor
    private func chooseExternalBackupFolder() {
        #if os(macOS)
        if let url = PlatformOpen.chooseFolder(
            title: "Choose Daypost Backup Folder",
            message: "Choose a separate folder for verified, immutable Daypost backup generations. Photos originals are not copied.",
            defaultURL: model.externalBackupPath.isEmpty ? URL(fileURLWithPath: "/Volumes", isDirectory: true) : URL(fileURLWithPath: model.externalBackupPath, isDirectory: true)
        ) {
            Task { await model.setExternalBackupRoot(url) }
        }
        #else
        selectingExternalBackupRoot = true
        #endif
    }

    /// A folder the user picked on the Mac is not LocalJournal's iCloud
    /// container, so it must never read as syncing; offer the way back.
    @ViewBuilder
    private var customJournalFolderSyncRows: some View {
        LabeledContent("iCloud Sync") {
            Label("Off", systemImage: "folder")
                .foregroundStyle(Color.orange)
        }
        Text("This folder isn't synced by Daypost.")
            .font(.callout)
            .foregroundStyle(.secondary)
        Button {
            Task { await model.resetJournalRoot() }
        } label: {
            Label("Use iCloud", systemImage: "icloud")
        }
        .disabled(model.hasUnsavedEditorDraft)
        .accessibilityIdentifier("settings-use-icloud-folder")
    }

    /// The same answer as the safety icon (issue #4): one vocabulary on
    /// every screen, a short line, Try Again only when it can help, and the
    /// technical reason collapsed.
    private var productSyncSection: some View {
        let status = model.journalSafetyStatus
        var entryNames: [String] = []
        if case .unprotectedLocalDrafts = status.reason {
            entryNames = model.journalEntryNamesOnlyOnThisDevice(for: .library)
        }
        let presentation = JournalSafetyPresentation(
            status,
            entryNames: entryNames,
            attentionSummary: model.journalSafetyAttentionSummary
        )
        return GroupBox("Sync") {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("iCloud Sync") {
                    Label(presentation.title, systemImage: presentation.systemImage)
                        .foregroundStyle(presentation.tint)
                        .accessibilityIdentifier("settings-sync-status")
                }
                if !presentation.detail.isEmpty {
                    Text(presentation.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if status.offersRetry {
                    Button {
                        Task { await model.retryJournalSafety() }
                    } label: {
                        HStack(spacing: 6) {
                            if model.isRetryingJournalSafety {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(model.isRetryingJournalSafety ? "Checking…" : presentation.actionTitle)
                        }
                    }
                    .disabled(model.isRetryingJournalSafety)
                    .accessibilityIdentifier("settings-sync-retry")
                }
                if !presentation.technicalDetail.isEmpty {
                    DisclosureGroup("Details") {
                        Text(presentation.technicalDetail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Text("Your journal syncs through Daypost's private iCloud container.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func needsDevicePreparation(
        _ access: JournalProductionAccessSnapshot
    ) -> Bool {
        access.phase == .prepareDevices
            || access.blockers.contains(.currentDeviceRegistrationRequired)
    }

    private func hasBackupBlocker(
        _ access: JournalProductionAccessSnapshot
    ) -> Bool {
        access.blockers.contains { blocker in
            if case .backup = blocker {
                return true
            }
            return false
        }
    }

    private func productionAccessTitle(
        _ access: JournalProductionAccessSnapshot
    ) -> String {
        if access.blockers.contains(where: \.isTransientICloudWait) {
            return "Finishing iCloud sync"
        }
        switch access.phase {
        case .readOnlyInspection: return "Read-only inspection"
        case .prepareDevices: return "Device preparation required"
        case .approvalRequired: return "Approval required"
        case .approvalPending: return "Finishing approval"
        case .baselineBootstrap: return "Preparing revision history"
        case .conflictRemediation: return "Conflict review required"
        case .writable: return "Revision-safe writing active"
        case .blocked: return "Safely blocked"
        }
    }

    private func productionAccessHint(
        _ access: JournalProductionAccessSnapshot
    ) -> String {
        if access.blockers.contains(where: \.isTransientICloudWait) {
            return "Entries are available now. Text edits are protected locally and upload automatically when the small writing-safety files finish downloading."
        }
        switch access.phase {
        case .readOnlyInspection:
            return "Daypost is inspecting this journal without changing shared files."
        case .prepareDevices:
            return "Explicitly register this installation before it can participate in the shared revision history."
        case .approvalRequired:
            #if os(macOS)
            return "Create a verified external backup, then explicitly approve the first revision-safe writer."
            #else
            return "Initial activation and its verified backup must be completed on the Mac app."
            #endif
        case .approvalPending, .baselineBootstrap:
            return "A previously authorized operation is being reconciled. It is safe to close and reopen the app."
        case .conflictRemediation:
            return "Conflict copies remain visible and ordinary mutations stay disabled until they are explicitly reviewed."
        case .writable:
            return "Every mutation is revision-checked, transactionally persisted, and fenced to the active writer lineage."
        case .blocked:
            return "Daypost found a safety condition that must be resolved before shared writes can continue."
        }
    }

    private func conflictStateTitle(
        _ state: JournalConflictArtifactState
    ) -> String {
        switch state {
        case .ready: return "Ready to import"
        case .incompletePair: return "Markdown or sidecar is missing"
        case .pairMismatch: return "Markdown and sidecar do not match"
        case .malformed: return "Content is malformed"
        case .permissionDenied: return "Permission denied"
        case .notDownloaded: return "Waiting for download"
        case .temporarilyUnavailable: return "Temporarily unavailable"
        case .disappearedDuringScan: return "Changed during scan"
        case .tooLarge: return "File exceeds the safety limit"
        case .changedDuringScan: return "Changed during scan"
        case .unsafeItem: return "Unsafe filesystem item"
        }
    }

    private func conflictTitle(_ artifact: JournalConflictArtifact) -> String {
        guard let title = artifact.content?.title,
              !title.isEmpty else { return "Untitled conflict" }
        return title
    }

    private func conflictCollectionTitle(
        _ collection: JournalConflictCollection
    ) -> String {
        collection == .entries ? "Journal" : "Trash"
    }

    private func conflictSourceTitle(
        _ source: JournalConflictArtifactSource
    ) -> String {
        source == .numberedCopy ? "duplicate copy" : "sync conflict"
    }

    private var journalFolderHint: String {
        #if os(macOS)
        return "Recommended: Daypost iCloud container. The Mac app migrates old iCloud Drive > LocalJournal files into the app container so iPhone can read the same Markdown, JSON, entry IDs, media refs, and trash state."
        #else
        return "Recommended: Daypost iCloud container. Photos stay in Photos; this only syncs journal text and media references."
        #endif
    }

    private var journalFolderWarning: String? {
        #if os(macOS)
        if model.store.rootURL.path.hasPrefix("/Volumes/") {
            return "This Mac can use this folder, but iPhone cannot directly sync to a Mac attached SSD. Use iCloud Drive for cross-device journal sync."
        }
        #endif
        return nil
    }

    private var photosSourceHint: String {
        #if os(macOS)
        return "Photo/video originals live in the Mac System Photos Library. Local Journal uses PhotoKit and never reads the .photoslibrary package directly."
        #else
        return "Photo/video originals live in the iPhone Photos Library and sync through iCloud Photos. Local Journal uses PhotoKit and stores only media references."
        #endif
    }

    private var locationPrivacyHint: String {
        if model.isLocationSurfacesEnabled {
            return "Location labels and Map view are visible when media has GPS metadata. Originals and metadata remain where they already are."
        }
        return "Map view, coordinate labels, Place suggestions, diagnostics coordinates, and inserted entry-media location text are hidden. Existing metadata is not deleted."
    }

    private var templateDraftIsUsable: Bool {
        !templateDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !templateDraftBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var selectedTemplate: JournalTemplate? {
        model.customTemplates.first { $0.id == templateDraftID }
    }

    private var selectedTemplateExists: Bool {
        selectedTemplate != nil
    }

    private var selectedLocationSummary: LocationNameSummary? {
        guard let locationNameDraftKey else { return nil }
        return model.knownLocationSummaries.first { $0.clusterKey == locationNameDraftKey }
    }

    private func loadTemplateDraft(_ template: JournalTemplate) {
        templateDraftID = template.id
        templateDraftTitle = template.title
        templateDraftBody = template.body
    }

    private func startNewTemplate() {
        templateDraftID = UUID()
        templateDraftTitle = "Trip Recap"
        templateDraftBody = "## Highlights\n- \n\n## Details\n- \n\n## People\n- "
    }

    private func loadLocationNameDraft(_ summary: LocationNameSummary) {
        locationNameDraftKey = summary.clusterKey
        locationNameDraft = summary.name
    }
}
