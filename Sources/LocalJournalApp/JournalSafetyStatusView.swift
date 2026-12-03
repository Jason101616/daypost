import Foundation
import LocalJournalCore
import SwiftUI

/// The journal safety status as an icon first: green check when everything
/// is in iCloud, blue arrows while syncing, orange warning when some writing
/// is not backed up, and a slashed cloud when iCloud is off. Text stays to a
/// short title plus, only when something needs doing, one line.
struct JournalSafetyPresentation: Equatable {
    var systemImage: String
    var tint: Color
    var title: String
    /// One short line, empty when the icon and title say enough.
    var detail: String
    /// The underlying reason for a problem, shown collapsed.
    var technicalDetail: String
    var actionTitle: String

    /// `entryNames` are the entries that exist only on this device;
    /// `attentionSummary` is a plain line for a writer blocker.
    init(
        _ status: JournalSafetyStatus,
        entryNames: [String] = [],
        attentionSummary: String? = nil
    ) {
        let device = Self.deviceName
        actionTitle = "Try Again"
        detail = ""
        technicalDetail = ""
        switch (status.level, status.reason) {
        case (.protected, _):
            systemImage = "checkmark.icloud.fill"
            tint = .green
            title = "Backed up"
        case (.syncing, .uploading(let count)):
            systemImage = "arrow.triangle.2.circlepath.icloud"
            tint = .blue
            title = "Syncing"
            detail = Self.entriesLeft(count)
        case (.syncing, .connectionSlow):
            systemImage = "arrow.triangle.2.circlepath.icloud"
            tint = .blue
            title = "Syncing"
            detail = "Taking longer than usual."
        case (.syncing, _):
            systemImage = "arrow.triangle.2.circlepath.icloud"
            tint = .blue
            title = "Syncing"
        case (.localOnly, .iCloudNotUsed):
            systemImage = "icloud.slash.fill"
            tint = .gray
            title = "iCloud off"
            detail = "This build keeps your journal only on this \(device)."
        case (.localOnly, .iCloudUnavailable):
            systemImage = "icloud.slash.fill"
            tint = .orange
            title = "iCloud unavailable"
            detail = "Sign in to iCloud and turn on iCloud Drive."
        case (.localOnly, .offline):
            systemImage = "wifi.slash"
            tint = .orange
            title = "Offline"
            detail = "Uploads when you're back online."
        case (.localOnly, .entryNotSaved):
            systemImage = "exclamationmark.icloud.fill"
            tint = .orange
            title = "Not saved"
            detail = "This entry hasn't saved yet."
        case (.localOnly, .unprotectedLocalDrafts(let count)):
            systemImage = "exclamationmark.icloud.fill"
            tint = .orange
            title = "Not backed up"
            if let name = entryNames.first, entryNames.count == 1 {
                detail = "“\(name)” is only on this \(device)."
            } else {
                let total = max(count, entryNames.count)
                detail = "\(total) entries are only on this \(device)."
            }
            actionTitle = "Upload Now"
        case (.localOnly, .uploadStalled(let count)):
            systemImage = "exclamationmark.icloud.fill"
            tint = .orange
            title = "Not backed up"
            detail = count > 1
                ? "\(count) entries haven't uploaded yet."
                : "Upload hasn't finished."
        case (.localOnly, .uploadFailed(let message)):
            systemImage = "exclamationmark.icloud.fill"
            tint = .orange
            title = "Not backed up"
            detail = "New writing is only on this \(device)."
            technicalDetail = message
        case (.localOnly, .needsAttention(let message)):
            systemImage = "exclamationmark.icloud.fill"
            tint = .orange
            title = "Not backed up"
            detail = attentionSummary ?? "New writing is only on this \(device)."
            technicalDetail = message
        case (.localOnly, _):
            systemImage = "exclamationmark.icloud.fill"
            tint = .orange
            title = "Not backed up"
            detail = "New writing is only on this \(device)."
        }
    }

    private static func entriesLeft(_ count: Int) -> String {
        switch count {
        case 0: ""
        case 1: "1 entry left"
        default: "\(count) entries left"
        }
    }

    static var deviceName: String {
        #if os(iOS)
        "iPhone"
        #else
        "Mac"
        #endif
    }
}

/// Which question a safety button and its sheet answer. Both read the same
/// scope so the icon and the page can never disagree.
enum JournalSafetyScope: Equatable {
    /// Every journal (the list header).
    case library
    /// One journal in the Journals list.
    case journal(String)
    /// The editor's open entry; nil when it is not a first-install draft, so
    /// other entries' drafts do not make it look unsafe.
    case editor(EntryID?)
}

/// One entry's answer for its list badge, in the header's icon language.
enum JournalEntrySyncState: Equatable {
    case inICloud
    case uploading
    case onlyOnThisDevice
    /// Listed from the iCloud index but not downloaded to this device yet.
    case downloading

    init(level: JournalSafetyLevel) {
        switch level {
        case .protected: self = .inICloud
        case .syncing: self = .uploading
        case .localOnly: self = .onlyOnThisDevice
        }
    }

    var systemImage: String {
        switch self {
        case .inICloud: "checkmark.icloud"
        case .uploading: "arrow.triangle.2.circlepath.icloud"
        case .onlyOnThisDevice: "exclamationmark.icloud"
        case .downloading: "icloud.and.arrow.down"
        }
    }

    var tint: Color {
        switch self {
        case .inICloud: Color.green.opacity(0.7)
        case .uploading: .blue
        case .onlyOnThisDevice: .orange
        case .downloading: .secondary
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .inICloud: "In iCloud"
        case .uploading: "Uploading to iCloud"
        case .onlyOnThisDevice: "Only on this \(JournalSafetyPresentation.deviceName)"
        case .downloading: "Downloading from iCloud"
        }
    }
}

/// A small, quiet icon on each entry row. Its own view, so a changed upload
/// answer re-renders only the badges, not the rows around them.
struct JournalEntrySyncBadge: View {
    @Environment(JournalAppModel.self) private var model
    var entry: JournalEntry
    /// Shown while a tapped row waits for its download.
    var isOpening = false

    var body: some View {
        if isOpening {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Downloading from iCloud")
                .accessibilityIdentifier("entry-sync-badge")
        } else if let state = model.entrySyncState(for: entry) {
            Image(systemName: state.systemImage)
                .font(.caption)
                .foregroundStyle(state.tint)
                .accessibilityLabel(state.accessibilityLabel)
                .accessibilityIdentifier("entry-sync-badge")
        }
    }
}

/// One icon for journal safety: quiet green when everything is in iCloud,
/// blue while syncing, and an orange warning when writing is only local.
struct JournalSafetyStatusButton: View {
    enum Style {
        /// A round icon (list header, editor, Journals rows).
        case icon
        /// Icon plus title (the Mac sidebar).
        case row
    }

    @Environment(JournalAppModel.self) private var model
    var scope: JournalSafetyScope = .library
    /// The editor's own save, so its icon never vouches for an edit that
    /// has not saved.
    var openEntrySave: JournalOpenEntrySaveState = .settled
    var style: Style = .icon
    var accessibilityIdentifier: String
    @State private var showingDetails = false

    var body: some View {
        let status = model.journalSafetyStatus(for: scope, openEntrySave: openEntrySave)
        let presentation = JournalSafetyPresentation(status)
        Button {
            showingDetails = true
        } label: {
            switch style {
            case .icon:
                Image(systemName: presentation.systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(presentation.tint)
                    .frame(width: 32, height: 32)
                    .background(presentation.tint.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            case .row:
                HStack(spacing: 5) {
                    Image(systemName: presentation.systemImage)
                        .foregroundStyle(presentation.tint)
                    Text(presentation.title)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .help(presentation.detail.isEmpty
            ? presentation.title
            : "\(presentation.title) – \(presentation.detail)")
        .accessibilityLabel(presentation.title)
        .accessibilityValue(status.level.rawValue)
        .accessibilityHint("Shows whether your journal is safe if you delete the app")
        .accessibilityIdentifier(accessibilityIdentifier)
        .sheet(isPresented: $showingDetails) {
            JournalSafetyStatusSheet(
                scope: scope,
                openEntrySave: openEntrySave,
                onDone: { showingDetails = false }
            )
                #if os(iOS)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                #else
                .frame(minWidth: 380, minHeight: 300)
                #endif
        }
    }
}

/// Entries that need their own wait or decision. They never stop the rest
/// of the journal from saving; a fork links straight to its merge.
private struct JournalEntryHoldRows: View {
    @Environment(JournalAppModel.self) private var model

    var body: some View {
        let holds = model.productionAccessSnapshot?.entryHolds ?? []
        let forks = model.authoritativeBranchSnapshot
        let changed = holds.filter { $0.reason == .divergence }.count
        let arriving = holds.filter { $0.reason == .arriving }.count
        VStack(alignment: .leading, spacing: 8) {
            if let forks, !forks.conflicts.isEmpty {
                NavigationLink {
                    ScrollView {
                        AuthoritativeBranchConflictsSettingsCard(snapshot: forks)
                            .padding(20)
                    }
                    .navigationTitle("Two Versions")
                } label: {
                    Label(
                        forks.conflicts.count == 1
                            ? "1 entry has two versions"
                            : "\(forks.conflicts.count) entries have two versions",
                        systemImage: "arrow.triangle.branch"
                    )
                }
                .accessibilityIdentifier("journal-safety-two-versions")
            }
            if changed > 0 {
                Label(
                    changed == 1
                        ? "1 entry changed outside Daypost"
                        : "\(changed) entries changed outside Daypost",
                    systemImage: "exclamationmark.triangle"
                )
                .accessibilityIdentifier("journal-safety-changed-entries")
            }
            if arriving > 0 {
                Label(
                    arriving == 1
                        ? "1 entry is still arriving"
                        : "\(arriving) entries are still arriving",
                    systemImage: "icloud.and.arrow.down"
                )
                .accessibilityIdentifier("journal-safety-arriving-entries")
            }
        }
        .font(.subheadline)
    }
}

/// The status page. It reads the live model so the answer updates while it
/// is open, for example after Try Again.
struct JournalSafetyStatusSheet: View {
    @Environment(JournalAppModel.self) private var model
    var scope: JournalSafetyScope = .library
    var openEntrySave: JournalOpenEntrySaveState = .settled
    var onDone: () -> Void
    /// The answer Try Again was tapped on. While the retry runs the page
    /// keeps it, so the button stays in place as "Checking…" instead of
    /// vanishing into an intermediate state.
    @State private var statusBeforeRetry: JournalSafetyStatus?

    var body: some View {
        let liveStatus = model.journalSafetyStatus(for: scope, openEntrySave: openEntrySave)
        let status = model.isRetryingJournalSafety
            ? (statusBeforeRetry ?? liveStatus)
            : liveStatus
        let entryNames = entryNamesAtRisk(for: status)
        let presentation = JournalSafetyPresentation(
            status,
            entryNames: entryNames,
            attentionSummary: model.journalSafetyAttentionSummary
        )
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: presentation.systemImage)
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(presentation.tint)
                            .frame(width: 48, height: 48)
                            .background(presentation.tint.opacity(0.12), in: Circle())
                        Text(presentation.title)
                            .font(.title3.weight(.semibold))
                            .accessibilityIdentifier("journal-safety-title")
                    }

                    if !presentation.detail.isEmpty {
                        Text(presentation.detail)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("journal-safety-detail")
                    }

                    if entryNames.count > 1 {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(entryNames.enumerated()), id: \.offset) { _, name in
                                Label(name, systemImage: "doc.text")
                                    .font(.subheadline)
                                    .lineLimit(1)
                            }
                        }
                        .accessibilityIdentifier("journal-safety-entries")
                    }

                    JournalEntryHoldRows()

                    if status.level != .protected,
                       let confirmed = status.lastConfirmedProtectedAt {
                        Text("Last backed up \(confirmed, style: .relative) ago")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("journal-safety-last-confirmed")
                    }

                    if status.offersRetry {
                        Button {
                            statusBeforeRetry = liveStatus
                            Task {
                                await model.retryJournalSafety()
                                statusBeforeRetry = nil
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if model.isRetryingJournalSafety {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                                Text(model.isRetryingJournalSafety ? "Checking…" : presentation.actionTitle)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(presentation.tint)
                        .disabled(model.isRetryingJournalSafety)
                        .accessibilityIdentifier("journal-safety-retry-button")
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
                        .accessibilityIdentifier("journal-safety-technical-detail")
                    }
                }
                .padding(20)
            }
            .navigationTitle("Journal Safety")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
        .task {
            await model.refreshJournalSafetyScan()
        }
        .accessibilityIdentifier("journal-safety-sheet")
    }

    private func entryNamesAtRisk(for status: JournalSafetyStatus) -> [String] {
        guard case .unprotectedLocalDrafts = status.reason else { return [] }
        return model.journalEntryNamesOnlyOnThisDevice(for: scope)
    }
}
